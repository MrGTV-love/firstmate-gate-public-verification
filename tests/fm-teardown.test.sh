#!/usr/bin/env bash
# Teardown landed-work proof, backlog close, and task archive tests.
set -u
unset FM_TASKS_AXI_BIN

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"

test_local_only_fork_remote_allows() {
  local case_dir rc leftover
  case_dir=$(make_case fork-allow)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "fix the thing"
  add_fork_with_pushed_branch "$case_dir"
  # The supervision branch's bounded per-task outcome cache is a footprint of
  # the retired task, not a record anything reads after it is gone.
  printf 'fm-branch-outcome-index-v1\t5\t0\t-\n' > "$case_dir/state/.task-x1.branch-outcome-index"
  printf 'gen=g1\n' > "$case_dir/state/task-x1.control-exit"
  printf '%s\tattempt\n' "$(date +%s)" > "$case_dir/state/.session-end-relaunch-task-x1"
  printf 'g1\t1\trelaunched\n' > "$case_dir/state/.session-end-handled-task-x1"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "fork-allow: teardown should succeed when HEAD is on a fork remote"
  ! grep -q REFUSED "$case_dir/stderr" || fail "fork-allow: teardown printed a REFUSED line"
  [ ! -e "$case_dir/state/.task-x1.branch-outcome-index" ] \
    || fail "fork-allow: teardown left the task's branch outcome index behind"
  for leftover in task-x1.control-exit .session-end-relaunch-task-x1 .session-end-handled-task-x1; do
    [ ! -e "$case_dir/state/$leftover" ] \
      || fail "fork-allow: teardown left the task's $leftover behind"
  done
  # The supervision branch reports the teardown it just performed AFTER the
  # task's records are gone (bin/fm-branch-prompt.sh); that report must be
  # stored, must publish its ready sequence, and must not recreate the index.
  post_seq=$(FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-branch-outcome.sh" append \
    --task task-x1 --verdict captain --summary 'PR merged and cleaned up') \
    || fail "fork-allow: post-teardown branch report was refused"
  [ "$post_seq" = 1 ] || fail "fork-allow: post-teardown branch report got seq $post_seq, expected 1"
  grep -q '"task":"task-x1"' "$case_dir/state/branch-outcomes.jsonl" \
    || fail "fork-allow: post-teardown branch report was not stored"
  [ ! -e "$case_dir/state/.task-x1.branch-outcome-index" ] \
    || fail "fork-allow: post-teardown branch report recreated the retired task index"
  [ "$(cat "$case_dir/state/.branch-outcome-index-ready")" = 1 ] \
    || fail "fork-allow: post-teardown branch report did not publish its ready sequence"
  fm_test_wait_until --progress-file "$case_dir/state/home-summary.json" -- jq -e --arg id task-x1 "
    .schema == \"fm-secondmate-home-summary.v1\"
    and all(.endpoints[]; .id != \$id)
  " "$case_dir/state/home-summary.json" \
    || fail "successful task teardown did not publish the task's removal from the home summary ledger"
  pass "local-only worktree with HEAD on a fork remote is torn down and the home summary is refreshed"
}

# A successful teardown publishes the home summary only as a side effect, so it
# must not wait for a refresh already in flight. Hold the refresh lock with a
# 20-second deadline: a blocking trigger would wait that deadline out and record
# a failure; a detached one records nothing and leaves its marker.
test_teardown_does_not_wait_for_the_home_summary_refresh() {
  local case_dir rc holder marker
  case_dir=$(make_case summary-detach)
  write_meta "$case_dir" local-only ship
  wt_commit "$case_dir" "fix the thing"
  add_fork_with_pushed_branch "$case_dir"
  marker="$case_dir/state/.test-summary-lock-held"
  FM_ROOT_OVERRIDE="$ROOT" FM_STATE_OVERRIDE="$case_dir/state" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    fm_lock_acquire_wait "$2/state/.home-summary-refresh.lock"
    : > "$3"
    sleep 120
  ' _ "$ROOT" "$case_dir" "$marker" &
  holder=$!
  fm_test_wait_until --while-alive "$holder" -- test -e "$marker" || { kill "$holder" 2>/dev/null; fail "could not hold the refresh lock"; }
  rc=0
  FM_HOME_SUMMARY_TIMEOUT=20 run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "teardown should succeed with a refresh in flight"
  fm_test_wait_until --progress-file "$case_dir/state/.home-summary-refresh.pending" -- test -e "$case_dir/state/.home-summary-refresh.pending" \
    || { kill "$holder" 2>/dev/null; fail "the teardown trigger left no marker for the refresh in flight"; }
  sleep 2
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  [ ! -s "$case_dir/state/.home-summary-refresh.log" ] \
    || fail "teardown waited out a refresh and recorded a failure: $(cat "$case_dir/state/.home-summary-refresh.log")"
  pass "teardown does not wait for the home summary refresh"
}

test_teardown_closes_the_backlog_item_itself() {
  local case_dir out
  case_dir=$(make_case tasks-axi-close)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  mkdir -p "$case_dir/state/.nm-read-cache-task-x1"
  printf 'entry\n' > "$case_dir/state/.nm-read-cache-task-x1/status"

  out=$(run_teardown "$case_dir") || fail "teardown failed with a real backlog"
  assert_absent "$case_dir/state/.nm-read-cache-task-x1" \
    "teardown left the task's no-mistakes read cache behind"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "teardown returned success while its backlog item was still open: $(backlog_row_state "$case_dir")"
  assert_grep 'https://github.com/example/repo/pull/7' "$case_dir/data/backlog.md" \
    "closed backlog item did not record the task's PR"
  assert_absent "$case_dir/state/task-x1.backlog-close" \
    "a landed close left its pending-close record behind"
  printf '%s\n' "$out" | grep -F 'bin/fm-tasks-axi.sh ready' >/dev/null \
    || fail "teardown dropped the dependency-cleared follow-up: $out"
  printf '%s\n' "$out" | grep -F 'check date gates' >/dev/null \
    || fail "teardown did not preserve date-gate check: $out"
  printf '%s\n' "$out" | grep -F 'Run tasks-axi done' >/dev/null \
    && fail "teardown still asked a later turn to close the item it already closed: $out"
  pass "teardown closes its own backlog item before reporting success"
}

test_teardown_records_task_closed_once() {
  local case_dir rc=0
  case_dir=$(make_case ledger-closed)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  : > "$case_dir/config/fleet-ledger"

  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "teardown failed with the ledger on: $(cat "$case_dir/stderr")"
  [ "$(backlog_row_state "$case_dir")" = "done" ] || fail "the backlog item was not closed"
  assert_equals '["task-x1","merged_pr","https://github.com/example/repo/pull/7",true]' \
    "$(ledger_closed_rows "$case_dir")" "task.closed record"

  # A second teardown finds no task record and closes nothing.
  run_teardown "$case_dir" > /dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "a repeated teardown unexpectedly succeeded"
  assert_equals 1 "$(ledger_closed_rows "$case_dir" | wc -l | tr -d ' ')" "task.closed records after a repeated teardown"
  pass "ledger on: a completed teardown records one task.closed with the PR, and a repeat records none"
}

test_teardown_closed_record_names_each_evidence_kind() {
  local case_dir
  # A local-only landing is recorded as local main, with no PR.
  case_dir=$(make_case ledger-closed-local)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" feature.txt landed "merged work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  seed_backlog_in_flight "$case_dir"
  : > "$case_dir/config/fleet-ledger"
  run_teardown "$case_dir" > /dev/null 2> "$case_dir/stderr" || fail "local-only teardown failed: $(cat "$case_dir/stderr")"
  assert_equals '["task-x1","local_main",null,true]' "$(ledger_closed_rows "$case_dir")" "local-only task.closed record"

  # A captain's drop is recorded as the drop file.
  case_dir=$(make_case ledger-closed-drop)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" unlanded.txt "unlanded work" "unlanded work"
  seed_backlog_in_flight "$case_dir"
  : > "$case_dir/config/fleet-ledger"
  printf 'Drop it, the plan changed.\n' > "$case_dir/drop.txt"
  run_teardown "$case_dir" --force --drop-file "$case_dir/drop.txt" > /dev/null 2> "$case_dir/stderr" \
    || fail "forced drop teardown failed: $(cat "$case_dir/stderr")"
  assert_equals '["task-x1","drop_file",null,true]' "$(ledger_closed_rows "$case_dir")" "dropped task.closed record"
  pass "ledger on: the closed record names local main and a captain's drop as its evidence"
}

test_teardown_refusal_and_failing_ledger_leave_teardown_alone() {
  local case_dir off_dir rc=0 normalized_on normalized_off
  # A refused teardown closes nothing and records nothing.
  case_dir=$(make_case ledger-closed-refused)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" unlanded.txt "unlanded work" "unpushed work"
  seed_backlog_in_flight "$case_dir"
  : > "$case_dir/config/fleet-ledger"
  run_teardown "$case_dir" > /dev/null 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "ledger-closed-refused: teardown should refuse"
  assert_equals "" "$(ledger_closed_rows "$case_dir")" "task.closed records after a refused teardown"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] || fail "a refused teardown moved its backlog item"

  # An unwritable ledger changes neither the exit status nor the output.
  case_dir=$(make_case ledger-closed-failing)
  off_dir=$(make_case ledger-closed-off)
  for dir in "$case_dir" "$off_dir"; do
    write_meta "$dir" no-mistakes ship
    printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$dir/state/task-x1.meta"
    seed_backlog_in_flight "$dir"
  done
  : > "$case_dir/config/fleet-ledger"
  mkdir "$case_dir/state/fleet-ledger.jsonl"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "ledger-closed-failing: an unwritable ledger must not fail teardown"
  [ "$(backlog_row_state "$case_dir")" = "done" ] || fail "the backlog item was not closed when the ledger failed"
  assert_grep 'fm-fleet-ledger: could not record closed for task-x1' "$case_dir/stderr" "the failed ledger write was not reported"
  run_teardown "$off_dir" > "$off_dir/stdout" 2> "$off_dir/stderr" || fail "flag-off teardown failed"
  normalized_on=$(sed "s#$case_dir#CASE#g" "$case_dir/stdout")
  normalized_off=$(sed "s#$off_dir#CASE#g" "$off_dir/stdout")
  assert_equals "$normalized_off" "$normalized_on" "teardown stdout with an unwritable ledger and with the flag absent"
  # Each failing ledger write (cleaned_up, then closed) costs exactly one line.
  assert_equals 1 "$(grep -c 'could not record closed for task-x1' "$case_dir/stderr")" "closed-record failure lines on stderr"
  assert_equals 2 "$(grep -c 'fm-fleet-ledger' "$case_dir/stderr")" "ledger lines on stderr"
  pass "a refused teardown records nothing, and an unwritable ledger costs one stderr line without changing teardown"
}

test_teardown_closes_a_gerrit_task_with_its_change_url_as_a_note() {
  local case_dir out real_tasks_axi gerrit_url=https://gerrit.example.com/c/project/+/12345
  case_dir=$(make_case tasks-axi-close-gerrit)
  write_meta "$case_dir" no-mistakes ship
  printf 'pr=%s\n' "$gerrit_url" >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  # Pin the refusal tasks-axi applies to a --pr link that is not a canonical
  # GitHub pull request, so this case keeps reproducing whatever the installed
  # release accepts.
  real_tasks_axi=$(command -v tasks-axi)
  cat > "$case_dir/fakebin/tasks-axi" <<SH
#!/usr/bin/env bash
previous=
for arg in "\$@"; do
  if [ "\$previous" = --pr ] && ! [[ "\$arg" =~ ^https://github\.com/[^/]+/[^/]+/pull/[0-9]+\$ ]]; then
    echo "error: \"Task pr link must be a canonical pull request URL\""
    exit 1
  fi
  previous=\$arg
done
exec "$real_tasks_axi" "\$@"
SH
  chmod +x "$case_dir/fakebin/tasks-axi"

  out=$(run_teardown "$case_dir" 2>&1) || fail "teardown of a landed Gerrit task failed: $out"
  [ "$(backlog_row_state "$case_dir")" = "done" ] \
    || fail "teardown left a landed Gerrit task's backlog item at $(backlog_row_state "$case_dir"): $out"
  tasks-axi show task-x1 --file "$case_dir/data/backlog.md" --full \
    | grep -F "body: \"Gerrit change $gerrit_url\"" >/dev/null \
    || fail "closed Gerrit backlog item did not record its change URL as a note"
  assert_absent "$case_dir/state/task-x1.backlog-close" \
    "a landed Gerrit close left its pending-close record behind"

  case_dir=$(make_case tasks-axi-close-github-under-refusal)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  seed_backlog_in_flight "$case_dir"
  cp "$TMP_ROOT/tasks-axi-close-gerrit/fakebin/tasks-axi" "$case_dir/fakebin/tasks-axi"
  out=$(run_teardown "$case_dir" 2>&1) || fail "teardown of a landed GitHub task failed: $out"
  tasks-axi show task-x1 --file "$case_dir/data/backlog.md" \
    | grep -F 'links: "pr:https://github.com/example/repo/pull/7"' >/dev/null \
    || fail "a GitHub pull request no longer closed as the item's pr link"
  pass "teardown closes a landed Gerrit task with its change URL as a note and a GitHub task with --pr"
}

test_teardown_manual_backend_leaves_the_backlog_to_the_operator() {
  local case_dir out backlog_path
  case_dir=$(make_case tasks-axi-manual-optout)
  write_meta "$case_dir" no-mistakes ship
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$case_dir/state/task-x1.meta"
  printf '%s\n' manual > "$case_dir/config/backlog-backend"
  seed_backlog_in_flight "$case_dir"

  out=$(run_teardown "$case_dir") || fail "teardown failed with manual backlog backend"
  [ "$(backlog_row_state "$case_dir")" = in_flight ] \
    || fail "manual backlog backend was mutated by teardown anyway"
  backlog_path=$(cd "$case_dir/data" && pwd -P)/backlog.md
  printf '%s\n' "$out" | grep -F "Update $backlog_path - move task-x1 to Done" >/dev/null \
    || fail "teardown did not prompt manual backlog update under opt-out: $out"
  pass "teardown honors config/backlog-backend=manual and still finishes cleanly"
}

test_local_only_truly_unpushed_refuses() {
  local case_dir rc
  case_dir=$(make_case truly-unpushed)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" unlanded.txt "unlanded work" "unpushed work"
  # No fork, no push to origin, not merged into main.

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "truly-unpushed: teardown should refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "truly-unpushed: no REFUSED line in stderr"
  pass "local-only worktree with truly unpushed work is refused (safety preserved)"
}

test_local_only_merged_to_local_main_allows() {
  local case_dir rc variant wt_head
  for variant in unpushed pushed offline no-remote; do
    case_dir=$(make_case "merged-main-$variant")
    write_meta "$case_dir" local-only ship
    wt_commit_file "$case_dir" feature.txt landed "merged work"
    wt_head=$(git -C "$case_dir/wt" rev-parse HEAD)
    git -C "$case_dir/project" update-ref refs/heads/main "$wt_head"
    if [ "$variant" = pushed ]; then
      git -C "$case_dir/wt" push -q origin fm/task-x1
    elif [ "$variant" = no-remote ]; then
      git -C "$case_dir/wt" remote remove origin
    elif [ "$variant" = offline ]; then
      git -C "$case_dir/wt" remote set-url origin "$case_dir/nonexistent-origin"
    fi
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "merged-main-$variant: local landing refused: $(cat "$case_dir/stderr")"
    ! grep -q REFUSED "$case_dir/stderr" || fail "merged-main-$variant: teardown printed a refusal"
  done
  pass "local main landing succeeds independently of pushed and remote availability"
}

test_no_mistakes_pushed_branch_without_merge_refuses() {
  local case_dir rc words
  case_dir=$(make_case nm-origin)
  write_meta "$case_dir" no-mistakes ship
  seed_backlog_in_flight "$case_dir"
  wt_commit_file "$case_dir" feature.txt hello "shippable work"
  # The branch reached origin, but no PR merged it and main lacks its content: recoverable, not delivered.
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "nm-origin: a pushed but unmerged ship must refuse"
  grep -q "a pushed branch alone is not completion" "$case_dir/stderr" || fail "nm-origin: the refusal did not say pushed is not landed"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "nm-origin: the refusal removed the task record"

  # Without the captain's words, --force is refused too, and nothing is discarded.
  rc=0
  run_teardown "$case_dir" --force > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "nm-origin: --force without the captain's words must refuse"
  grep -q "requires --drop-file" "$case_dir/stderr" || fail "nm-origin: the refusal did not ask for the captain's words"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "nm-origin: a refused --force removed the task record"

  # With the words, the discard proceeds: the words are kept, and the row records a drop.
  words="$case_dir/words.txt"
  printf 'Drop it; the premise is gone.\n' > "$words"
  rc=0
  (umask 022; run_teardown "$case_dir" --force --drop-file "$words") > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "nm-origin: a drop with the captain's words must complete: $(cat "$case_dir/stderr")"
  cmp -s "$words" "$case_dir/data/task-x1/captain-drop.md" || fail "nm-origin: the captain's exact words were not retained"
  assert_equals 600 "$(teardown_test_file_mode "$case_dir/data/task-x1/captain-drop.md")" "nm-origin: the captain's words are readable by other users"
  grep -F "[x] task-x1" "$case_dir/data/backlog.md" >/dev/null || fail "nm-origin: the dropped row was not closed"
  grep -E '^[[:space:]]+dropped$' "$case_dir/data/backlog.md" >/dev/null || fail "nm-origin: the row does not record the fixed drop note"
  pass "a pushed but unmerged ship refuses, and only the captain's own words discard it"
}

test_drop_file_without_force_is_a_usage_error() {
  local case_dir rc
  case_dir=$(make_case drop-no-force)
  write_meta "$case_dir" no-mistakes ship
  rc=0
  run_teardown "$case_dir" --drop-file "$(fm_test_drop_file)" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 2 "$rc" "drop-no-force: --drop-file alone must be a usage error"
  rc=0
  run_teardown "$case_dir" --force --drop-file "$case_dir/empty.txt" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "drop-no-force: an unreadable words file must refuse"
  [ -e "$case_dir/state/task-x1.meta" ] || fail "drop-no-force: a refusal removed the task record"
  pass "--drop-file needs --force and a readable words file"
}

# The private run directory must share a filesystem with the data folder only
# when a writer renames into it: a captain's drop record on a data folder that
# reports another device refuses at entry and changes nothing, and a plain
# landed close with no such writer completes there.
test_cross_device_data_folder_refuses_only_a_rename_into_it() {
  local case_dir rc words before after
  case_dir=$(make_case xdev-data-drop)
  write_meta "$case_dir" no-mistakes ship
  seed_backlog_in_flight "$case_dir"
  wt_commit_file "$case_dir" feature.txt hello "shippable work"
  git -C "$case_dir/wt" push -q origin fm/task-x1
  git -C "$case_dir/project" fetch -q origin
  words="$case_dir/words.txt"
  printf 'Drop it; the premise is gone.\n' > "$words"
  teardown_test_fake_other_device "$case_dir/fakebin" "$case_dir/data"
  before=$(cd "$case_dir" && find state data wt -name .git -prune -o -type f ! -name '*.lock' ! -name '.guard-watcher-stale-banner' -print | LC_ALL=C sort | xargs shasum -a 256)
  rc=0
  run_teardown "$case_dir" --force --drop-file "$words" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "xdev-data-drop: a drop record on another filesystem must refuse"
  assert_grep "are not on one filesystem" "$case_dir/stderr" "xdev-data-drop: the refusal did not name the filesystem split"
  assert_absent "$case_dir/data/task-x1/captain-drop.md" "xdev-data-drop: the refusal wrote the drop record"
  after=$(cd "$case_dir" && find state data wt -name .git -prune -o -type f ! -name '*.lock' ! -name '.guard-watcher-stale-banner' -print | LC_ALL=C sort | xargs shasum -a 256)
  assert_equals "$before" "$after" "xdev-data-drop: the refusal changed the world"
  [ -z "$(find "$case_dir/state" -maxdepth 1 -name '.teardown-run.*')" ] || fail "xdev-data-drop: the refusal left its private run directory"

  case_dir=$(make_case xdev-data-plain)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" feature.txt landed "merged work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  teardown_test_fake_other_device "$case_dir/fakebin" "$case_dir/data"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "xdev-data-plain: a close with no rename into the data folder must complete: $(cat "$case_dir/stderr")"
  assert_absent "$case_dir/state/task-x1.meta" "xdev-data-plain: the task was not retired"
  pass "a data folder on another filesystem refuses a drop record at entry and lets a plain landed close through"
}

# A device read that fails refuses at entry whatever stat printed, and says the
# filesystem could not be read, rather than calling it a filesystem split.
test_unreadable_device_refuses_at_entry() {
  local case_dir rc real
  case_dir=$(make_case xdev-unreadable)
  write_meta "$case_dir" local-only ship
  wt_commit_file "$case_dir" feature.txt landed "merged work"
  git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
  real=$(command -v stat)
  cat > "$case_dir/fakebin/stat" <<SH
#!/usr/bin/env bash
if [ "\$#" = 3 ] && [ "\$2" = %d ]; then
  case "\$3" in "$case_dir/state"|"$case_dir/state"/*) "$real" "\$@"; echo "$case_dir/stat-reached" > "$case_dir/stat-reached"; exit 1 ;; esac
fi
exec "$real" "\$@"
SH
  chmod +x "$case_dir/fakebin/stat"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  assert_present "$case_dir/stat-reached" "xdev-unreadable: the failing device read was never made"
  expect_code 1 "$rc" "xdev-unreadable: a failed device read must refuse: $(cat "$case_dir/stderr")"
  assert_grep "could not be read" "$case_dir/stderr" "xdev-unreadable: the refusal did not say the filesystem could not be read"
  assert_no_grep "not on one filesystem" "$case_dir/stderr" "xdev-unreadable: an unread device was reported as a filesystem split"
  assert_present "$case_dir/state/task-x1.meta" "xdev-unreadable: the refusal removed the task record"
  [ -z "$(find "$case_dir/state" -maxdepth 1 -name '.teardown-run.*')" ] || fail "xdev-unreadable: the refusal left its private run directory"
  pass "a device read that fails refuses at entry and says the filesystem could not be read"
}

# The captain's words are published 0600 whatever the words file's own mode,
# as the base staged them in a 0600 file before copying.
test_drop_record_is_owner_only_whatever_the_words_mode() {
  local case_dir rc words mode
  for mode in 400 755; do
    case_dir=$(make_case "drop-mode-$mode")
    write_meta "$case_dir" no-mistakes ship
    seed_backlog_in_flight "$case_dir"
    wt_commit_file "$case_dir" feature.txt hello "shippable work"
    git -C "$case_dir/wt" push -q origin fm/task-x1
    git -C "$case_dir/project" fetch -q origin
    words="$case_dir/words.txt"
    printf 'Drop it; the premise is gone.\n' > "$words"
    chmod "$mode" "$words"
    rc=0
    (umask 022; run_teardown "$case_dir" --force --drop-file "$words") > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "drop-mode-$mode: a drop with the captain's words must complete: $(cat "$case_dir/stderr")"
    cmp -s "$words" "$case_dir/data/task-x1/captain-drop.md" || fail "drop-mode-$mode: the captain's exact words were not retained"
    assert_equals 600 "$(teardown_test_file_mode "$case_dir/data/task-x1/captain-drop.md")" \
      "drop-mode-$mode: the captain's words are not exactly owner read-write"
  done
  pass "the captain's words are published 0600 whatever the words file's own mode"
}

test_forced_dirty_landed_deliverables_retain_captain_words() {
  local case_dir kind delivery mode rc words
  for delivery in ship scout local-only; do
    case_dir=$(make_case "forced-dirty-landed-$delivery")
    kind=$delivery
    mode=no-mistakes
    if [ "$delivery" = local-only ]; then kind=ship; mode=local-only; fi
    write_meta "$case_dir" "$mode" "$kind"
    seed_backlog_in_flight "$case_dir" "$kind"
    if [ "$kind" = ship ]; then
      wt_commit_file "$case_dir" feature.txt landed "landed feature"
      if [ "$delivery" = local-only ]; then
        git -C "$case_dir/project" update-ref refs/heads/main "$(git -C "$case_dir/wt" rev-parse HEAD)"
        git -C "$case_dir/wt" remote set-url origin "$case_dir/nonexistent-origin"
      else
        append_pr_meta_for_current_head "$case_dir"
        add_gh_pr_merged_for_head "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
      fi
    else
      mkdir -p "$case_dir/data/task-x1"
      printf 'Delivered investigation report.\n' > "$case_dir/data/task-x1/report.md"
    fi
    printf 'uncommitted scratch\n' > "$case_dir/wt/scratch.txt"
    words="$case_dir/words.txt"
    printf 'Discard the remaining scratch; keep the delivered result.\n' > "$words"
    rc=0
    run_teardown "$case_dir" --force --drop-file "$words" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "forced-dirty-$kind: authorized cleanup refused: $(cat "$case_dir/stderr")"
    cmp -s "$words" "$case_dir/data/task-x1/captain-drop.md" || fail "forced-dirty-$kind: exact captain words were lost"
    [ "$(backlog_row_state "$case_dir")" = "done" ] || fail "forced-dirty-$kind: backlog was not closed"
    if [ "$kind" = ship ]; then
      grep -Eq '^[[:space:]]+dropped$' "$case_dir/data/backlog.md" || fail "forced-dirty-$delivery: ship did not record the fixed drop note"
      assert_no_grep 'local main' "$case_dir/data/backlog.md" "forced-dirty-$delivery: ship retained a landing label instead of dropped"
      assert_no_grep 'https://github.com/example/repo/pull/7' "$case_dir/data/backlog.md" "forced-dirty-$delivery: ship retained a landing label instead of dropped"
    else
      ! grep -Eq '^[[:space:]]+dropped$' "$case_dir/data/backlog.md" || fail "forced-dirty-scout: delivered report was mislabeled dropped"
      assert_grep 'task-x1/report.md' "$case_dir/data/backlog.md" "forced-dirty-scout: report completion was lost"
      assert_present "$case_dir/data/task-x1/report.md" "forced-dirty-scout: delivered report was removed"
    fi
  done
  pass "forced dirty ships record dropped and scouts retain delivered reports, with exact captain words retained for both"
}

test_scout_report_must_be_a_regular_nonempty_file() {
  local case_dir rc
  case_dir=$(make_case scout-report-file)
  write_meta "$case_dir" no-mistakes scout
  mkdir -p "$case_dir/data/task-x1/report.md"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "scout-report-file: a directory named report.md is not a report"
  rmdir "$case_dir/data/task-x1/report.md"
  : > "$case_dir/data/task-x1/report.md"
  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "scout-report-file: an empty report is not a report"
  grep -q "has no report" "$case_dir/stderr" || fail "scout-report-file: the refusal did not name the missing report"
  pass "a scout completes only with a regular non-empty report"
}

test_no_mistakes_truly_unpushed_refuses() {
  local case_dir rc
  case_dir=$(make_case nm-unpushed)
  write_meta "$case_dir" no-mistakes ship
  # Real content that is not pushed, has no PR (default gh-axi mock), and never
  # landed on origin/main: genuinely unlanded work that must still refuse.
  wt_commit_file "$case_dir" feature.txt hello "unpushed work"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "nm-unpushed: teardown should refuse"
  grep -q REFUSED "$case_dir/stderr" || fail "nm-unpushed: no REFUSED line in stderr"
  pass "no-mistakes worktree with genuinely unlanded work is refused (safety preserved)"
}

test_squash_merged_branch_deleted_allows() {
  local case_dir rc pr_head
  case_dir=$(make_case squash-merged)
  write_meta "$case_dir" no-mistakes ship
  # Real branch content that is NOT pushed and NOT on origin/main: a squash merge
  # rewrote it into a different commit on main and auto-deleted the head branch, so
  # HEAD is unreachable from every remote-tracking branch. The matching merged PR is
  # the only signal that the work landed.
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_for_current_head "$case_dir"
  pr_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "squash-merged: teardown should succeed when the PR is merged"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-merged: teardown printed a REFUSED line"
  pass "squash-merged + deleted-branch worktree (PR merged) is torn down (the fix)"
}

test_task_archives_reap_only_carried_refs() {
  local case_dir base submitted replayed pipeline rc=0 name
  case_dir=$(make_case archive-carried)
  write_meta "$case_dir" no-mistakes ship
  base=$(git -C "$case_dir/wt" rev-parse HEAD)
  wt_commit_file "$case_dir" 'feature file.txt' alpha "add feature"
  submitted=$(git -C "$case_dir/wt" rev-parse HEAD)
  replayed=$(printf 'replayed feature\n' | git -C "$case_dir/project" commit-tree \
    "$(git -C "$case_dir/wt" rev-parse "HEAD^{tree}")" -p "$base")
  wt_commit_file "$case_dir" later.txt beta "pipeline follow-up"
  pipeline=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" branch archive/task-x1-submitted-0a0a0a01 "$submitted"
  git -C "$case_dir/project" branch archive/task-x1-submitted-0a0a0a02 "$replayed"
  git -C "$case_dir/project" branch archive/task-x1-pipeline-0b0b0b01 "$pipeline"
  git -C "$case_dir/project" branch archive/other-pipeline-final "$pipeline"
  git -C "$case_dir/project" branch archive/task-x1 "$submitted"
  git -C "$case_dir/project" branch unrelated "$pipeline"
  land_archive_fixture_pr "$case_dir"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "carried archives: teardown failed: $(cat "$case_dir/stderr")"
  for name in submitted-0a0a0a01 submitted-0a0a0a02 pipeline-0b0b0b01; do
    assert_archive_ref "$case_dir" "archive/task-x1-$name" ""
    assert_grep "reaped archive/task-x1-$name" "$case_dir/stderr" "carried archive was not named"
  done
  assert_archive_ref "$case_dir" archive/other-pipeline-final "$pipeline"
  assert_archive_ref "$case_dir" archive/task-x1 "$submitted"
  assert_archive_ref "$case_dir" unrelated "$pipeline"
  pass "teardown reaps only this task's ancestor and patch-equivalent archives carried by the squash"
}

test_task_archives_ignore_other_tasks_and_non_custody_names() {
  local case_dir head rc=0 name
  case_dir=$(make_case archive-prefix)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt alpha "feature"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" branch archive/task-x1-pipeline-0b0b0b01 "$head"
  for name in task-x1-2-pipeline-0b0b0b02 task-x1-2-submitted-0a0a0a02 \
    task-x1-pipeline-final task-x1-pipeline-0B0B0B03 task-x1-pipeline-0b0b0b044 \
    task-x1-submitted-0a0a0a05-extra; do
    git -C "$case_dir/project" branch "archive/$name" "$head"
  done
  land_archive_fixture_pr "$case_dir"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "prefix archives: teardown failed: $(cat "$case_dir/stderr")"
  assert_archive_ref "$case_dir" archive/task-x1-pipeline-0b0b0b01 ""
  assert_grep 'reaped archive/task-x1-pipeline-0b0b0b01' "$case_dir/stderr" "own archive was not named"
  for name in task-x1-2-pipeline-0b0b0b02 task-x1-2-submitted-0a0a0a02 \
    task-x1-pipeline-final task-x1-pipeline-0B0B0B03 task-x1-pipeline-0b0b0b044 \
    task-x1-submitted-0a0a0a05-extra; do
    assert_archive_ref "$case_dir" "archive/$name" "$head"
    if grep -qF "archive/$name" "$case_dir/stderr"; then
      fail "archive/$name belongs to another task or is not a custody name but was named"
    fi
  done
  pass "teardown judges only the task's exact custody archive names, never another task's"
}

test_task_archives_keep_links_to_other_refs() {
  local case_dir base head rc=0 archives
  case_dir=$(make_case archive-links)
  write_meta "$case_dir" no-mistakes ship
  base=$(git -C "$case_dir/wt" rev-parse HEAD)
  wt_commit_file "$case_dir" feature.txt alpha "feature"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" branch fm/other-symref "$base"
  git -C "$case_dir/project" branch fm/other-symlink "$base"
  git -C "$case_dir/project" branch archive/task-x1-submitted-0a0a0a01 "$head"
  git -C "$case_dir/project" symbolic-ref refs/heads/archive/task-x1-submitted-0a0a0a02 refs/heads/fm/other-symref
  archives="$case_dir/project/.git/refs/heads/archive"
  ln -s ../fm/other-symlink "$archives/task-x1-pipeline-0b0b0b01"
  land_archive_fixture_pr "$case_dir"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "linked archives: teardown failed: $(cat "$case_dir/stderr")"
  assert_archive_ref "$case_dir" archive/task-x1-submitted-0a0a0a01 ""
  assert_grep 'reaped archive/task-x1-submitted-0a0a0a01' "$case_dir/stderr" "ordinary archive was not reaped"
  assert_archive_ref "$case_dir" fm/other-symref "$base"
  assert_archive_ref "$case_dir" fm/other-symlink "$base"
  [ "$(git -C "$case_dir/project" symbolic-ref refs/heads/archive/task-x1-submitted-0a0a0a02)" = refs/heads/fm/other-symref ] \
    || fail "symbolic archive was not kept"
  [ -L "$archives/task-x1-pipeline-0b0b0b01" ] || fail "symlinked archive was not kept"
  assert_grep 'keeping archive/task-x1-submitted-0a0a0a02' "$case_dir/stderr" "symbolic archive was not named"
  assert_grep 'keeping archive/task-x1-pipeline-0b0b0b01' "$case_dir/stderr" "symlinked archive was not named"
  pass "archives that link to another ref stay named and never reap the linked branch"
}

test_task_archives_keep_unproven_and_checked_out_refs() {
  local case_dir landed extra merge edited rc=0 name
  case_dir=$(make_case archive-unproven)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt alpha "landed feature"
  landed=$(git -C "$case_dir/wt" rev-parse HEAD)
  wt_commit_file "$case_dir" extra.txt unlanded "unlanded archive edit"
  extra=$(git -C "$case_dir/wt" rev-parse HEAD)
  # git cherry ignores merges: this archive has only a merge above the PR head,
  # but that merge's tree contains an edit absent from both its parents.
  merge=$(commit_tree_from_wt_head "$case_dir" "$landed" "empty second parent")
  edited=$(printf 'edited merge\n' | git -C "$case_dir/project" commit-tree \
    "$(git -C "$case_dir/wt" rev-parse "HEAD^{tree}")" -p "$landed" -p "$merge")
  git -C "$case_dir/project" branch archive/task-x1-submitted-0a0a0a03 "$extra"
  git -C "$case_dir/project" branch archive/task-x1-pipeline-0b0b0b02 "$edited"
  git -C "$case_dir/wt" reset -q --hard "$landed"
  git -C "$case_dir/project" branch archive/task-x1-pipeline-0b0b0b03 "$landed"
  git -C "$case_dir/project" worktree add -q "$case_dir/archive-held" archive/task-x1-pipeline-0b0b0b03
  git -C "$case_dir/project" branch archive/task-x1-pipeline-0b0b0b04 "$landed"
  land_archive_fixture_pr "$case_dir"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "unproven archives must not prevent landed task cleanup: $(cat "$case_dir/stderr")"
  assert_archive_ref "$case_dir" archive/task-x1-submitted-0a0a0a03 "$extra"
  assert_archive_ref "$case_dir" archive/task-x1-pipeline-0b0b0b02 "$edited"
  assert_archive_ref "$case_dir" archive/task-x1-pipeline-0b0b0b03 "$landed"
  assert_archive_ref "$case_dir" archive/task-x1-pipeline-0b0b0b04 ""
  for name in submitted-0a0a0a03 pipeline-0b0b0b02 pipeline-0b0b0b03; do
    assert_grep "keeping archive/task-x1-$name" "$case_dir/stderr" "retained archive was not named"
  done
  [ "$(git -C "$case_dir/archive-held" symbolic-ref HEAD)" = refs/heads/archive/task-x1-pipeline-0b0b0b03 ] \
    || fail "archive cleanup detached another copy"
  pass "unlanded edits, cherry-invisible merge edits, and checked-out archives stay named and intact"
}

test_task_archives_require_matching_squash_content() {
  local shape case_dir head merge rc
  for shape in different missing; do
    case_dir=$(make_case "archive-squash-$shape")
    write_meta "$case_dir" no-mistakes ship
    wt_commit_file "$case_dir" feature.txt alpha "feature"
    head=$(git -C "$case_dir/wt" rev-parse HEAD)
    git -C "$case_dir/project" branch archive/task-x1-pipeline-0b0b0b01 "$head"
    append_pr_meta_url "$case_dir"
    if [ "$shape" = different ]; then
      land_on_origin_main "$case_dir" feature.txt different
      git -C "$case_dir/project" fetch -q origin
      merge=$(git -C "$case_dir/project" rev-parse origin/main)
    else
      merge=
    fi
    add_gh_pr_merged_for_head "$case_dir" "$head" "$merge"
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "$shape squash: ordinary landing proof should still pass: $(cat "$case_dir/stderr")"
    assert_archive_ref "$case_dir" archive/task-x1-pipeline-0b0b0b01 "$head"
    assert_grep 'keeping archive/task-x1-pipeline-0b0b0b01' "$case_dir/stderr" "$shape squash: archive not named"
  done
  pass "even ancestor archives stay when squash content differs or the merge object is unproven"
}

test_task_archives_include_deleted_and_literal_paths_in_merge_proof() {
  local shape case_dir base head merge rc archive file=':(literal)renamed file.txt'
  for shape in matching restored-source; do
    case_dir=$(make_case "archive-deleted-$shape")
    write_meta "$case_dir" no-mistakes ship
    printf 'rename me\n' > "$case_dir/project/old.txt"
    git -C "$case_dir/project" add old.txt
    git -C "$case_dir/project" commit -qm "baseline file"
    git -C "$case_dir/project" push -q origin main
    base=$(git -C "$case_dir/project" rev-parse HEAD)
    git -C "$case_dir/wt" reset -q --hard "$base"
    git -C "$case_dir/wt" --literal-pathspecs mv -- old.txt "$file"
    git -C "$case_dir/wt" commit -qm rename
    head=$(git -C "$case_dir/wt" rev-parse HEAD)
    archive=archive/task-x1-pipeline-0b0b0b05
    git -C "$case_dir/project" branch "$archive" "$head"
    if [ "$shape" = matching ]; then
      land_archive_fixture_pr "$case_dir"
    else
      # The destination matches, but the squash did not carry the deletion.
      # Treat both PR and squash path sets as literal filenames, not pathspecs.
      printf 'rename me\n' > "$case_dir/project/$file"
      git -C "$case_dir/project" --literal-pathspecs add -- "$file"
      git -C "$case_dir/project" commit -qm "incomplete rename squash"
      merge=$(git -C "$case_dir/project" rev-parse HEAD)
      git -C "$case_dir/project" push -q origin main
      append_pr_meta_url "$case_dir"
      add_gh_pr_merged_for_head "$case_dir" "$head" "$merge"
    fi
    rc=0
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "$shape rename: task landing proof should pass: $(cat "$case_dir/stderr")"
    if [ "$shape" = matching ]; then
      assert_archive_ref "$case_dir" "$archive" ""
      assert_grep "reaped $archive" "$case_dir/stderr" "matching rename was not reaped"
    else
      assert_archive_ref "$case_dir" "$archive" "$head"
      assert_grep "keeping $archive" "$case_dir/stderr" "incomplete rename was not named"
    fi
  done
  pass "archive merge proof includes deleted paths and treats pathspec-like filenames literally"
}

test_task_archives_survive_refusal_and_forced_discard() {
  local case_dir head rc=0
  case_dir=$(make_case archive-refused)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt unlanded "unlanded feature"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" branch archive/task-x1-submitted-0a0a0a04 "$head"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "archive cleanup must not precede landing proof"
  assert_archive_ref "$case_dir" archive/task-x1-submitted-0a0a0a04 "$head"
  assert_refusal_retained_task_state "$case_dir" archive-refused "$head"
  rc=0
  run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" \
    > "$case_dir/forced.stdout" 2> "$case_dir/forced.stderr" || rc=$?
  expect_code 0 "$rc" "authorized discard failed: $(cat "$case_dir/forced.stderr")"
  assert_archive_ref "$case_dir" archive/task-x1-submitted-0a0a0a04 "$head"
  pass "landing refusal and forced discard never reap recovery archives"
}

test_task_archives_keep_refs_when_forge_is_unreachable() {
  local case_dir head rc=0
  case_dir=$(make_case archive-offline)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt alpha "feature"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/project" branch archive/task-x1-pipeline-0b0b0b01 "$head"
  land_on_origin_main "$case_dir" feature.txt alpha
  append_pr_meta_url "$case_dir"
  add_gh_axi_error "$case_dir"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "content landing fallback failed: $(cat "$case_dir/stderr")"
  assert_archive_ref "$case_dir" archive/task-x1-pipeline-0b0b0b01 "$head"
  assert_grep 'keeping archive/task-x1-pipeline-0b0b0b01' "$case_dir/stderr" "offline archive not named"
  pass "content-only landing with an unreachable forge keeps and names recovery archives"
}

test_squash_merged_pr_allows_when_head_ancestor_of_pr_head() {
  local case_dir rc local_head pr_head
  case_dir=$(make_case squash-ancestor)
  write_meta "$case_dir" no-mistakes ship
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  append_pr_meta_url "$case_dir"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes follow-up")
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "squash-ancestor: teardown should succeed when local HEAD is in the merged PR head"
  ! grep -q REFUSED "$case_dir/stderr" || fail "squash-ancestor: teardown printed a REFUSED line"
  pass "squash-merged PR accepts a local HEAD that is an ancestor of the final PR head"
}

test_no_pr_recorded_discovers_merged_pr_by_branch_allows() {
  local case_dir rc local_head pr_head
  case_dir=$(make_case no-pr-branch-discovery)
  write_meta "$case_dir" no-mistakes ship
  # Reproduces the real false-refusal report exactly, with NO pr=/pr_head=
  # recorded in meta at all (fm-pr-check.sh was never run, e.g. a yolo merge on
  # a repo with no PR CI so the "checks green" trigger that fires it never
  # happened): a branch with a commit, a no-mistakes auto-fix commit pushed on
  # top that never made it back into the local worktree, a squash merge onto
  # main under a brand-new SHA, and the head branch deleted (simulated here by
  # never pushing fm/task-x1 at all, so no refs/remotes/origin/fm/task-x1
  # exists to make HEAD "reachable").
  wt_commit_file "$case_dir" feature.txt hello "add feature"
  local_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  pr_head=$(commit_tree_from_wt_head "$case_dir" "$local_head" "no-mistakes auto-fix")
  land_on_origin_main "$case_dir" feature.txt hello
  add_gh_pr_merged_for_head "$case_dir" "$pr_head"
  seed_backlog_in_flight "$case_dir"
  # No append_pr_meta_* call: state/task-x1.meta has no pr= or pr_head= line.

  ! grep -qE '^(pr|pr_head)=' "$case_dir/state/task-x1.meta" \
    || fail "no-pr-branch-discovery: test setup bug, meta unexpectedly has a pr= line"

  rc=0
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "no-pr-branch-discovery: teardown should succeed by discovering the merged PR from the branch name"
  ! grep -q REFUSED "$case_dir/stderr" || fail "no-pr-branch-discovery: teardown printed a REFUSED line"
  assert_grep 'https://github.com/example/repo/pull/7' "$case_dir/data/backlog.md" \
    "no-pr-branch-discovery: resolved PR URL was not recorded on completion"
  pass "teardown discovers a merged PR by branch name and tears down when no pr= was ever recorded"
}

teardown_test_cases=(
test_local_only_fork_remote_allows
test_teardown_does_not_wait_for_the_home_summary_refresh
test_teardown_closes_the_backlog_item_itself
test_teardown_records_task_closed_once
test_teardown_closed_record_names_each_evidence_kind
test_teardown_refusal_and_failing_ledger_leave_teardown_alone
test_teardown_closes_a_gerrit_task_with_its_change_url_as_a_note
test_teardown_manual_backend_leaves_the_backlog_to_the_operator
test_local_only_truly_unpushed_refuses
test_local_only_merged_to_local_main_allows
test_no_mistakes_pushed_branch_without_merge_refuses
test_cross_device_data_folder_refuses_only_a_rename_into_it
test_unreadable_device_refuses_at_entry
test_drop_record_is_owner_only_whatever_the_words_mode
test_drop_file_without_force_is_a_usage_error
test_forced_dirty_landed_deliverables_retain_captain_words
test_scout_report_must_be_a_regular_nonempty_file
test_no_mistakes_truly_unpushed_refuses
test_squash_merged_branch_deleted_allows
test_task_archives_reap_only_carried_refs
test_task_archives_ignore_other_tasks_and_non_custody_names
test_task_archives_keep_unproven_and_checked_out_refs
test_task_archives_keep_links_to_other_refs
test_task_archives_require_matching_squash_content
test_task_archives_include_deleted_and_literal_paths_in_merge_proof
test_task_archives_survive_refusal_and_forced_discard
test_task_archives_keep_refs_when_forge_is_unreachable
test_squash_merged_pr_allows_when_head_ancestor_of_pr_head
test_no_pr_recorded_discovers_merged_pr_by_branch_allows
)

fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
