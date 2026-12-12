#!/usr/bin/env bash
# Teardown kept-copy helper unit tests (split from tests/fm-teardown-closeout.test.sh).
set -u

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"

# kept_helper_env: the shell text a helper-level case evals in its subshell: the libraries
# bin/fm-teardown.sh sources for this route, then stand-ins for the creation lock (a file in
# the case directory), the landed-work test and the telemetry, and a closeout driver stand-in
# that counts its calls in $KC/calls, writes one tar per call in $KC/tars and answers with the
# JSON in $KC/answer, in which @ARCHIVE@ and @SHA@ stand for the tar it wrote and its SHA-256.
kept_helper_env() {
  cat <<'SH'
set +e
for l in fm-task-copy-lib fm-lock-lib fm-refuse-lib fm-teardown-nested-lib; do
  # shellcheck source=/dev/null
  . "$ROOT/bin/$l.sh" || exit 9
done
ID=task-x1
DATA=$KC/data
TEARDOWN_NESTED_COPIES=("$KC/copy")
teardown_copy_lock_file() {
  TEARDOWN_FOREIGN_LOCK_FILE=$KC/lock
  TEARDOWN_FOREIGN_LOCK=$(cat "$KC/lock")
  return 0
}
teardown_vernant_lock_pid() { printf '%s\n' 1; }
teardown_landed() { [ ! -e "$KC/unlanded" ]; }
teardown_own_nested_other_repos() { return 0; }
teardown_friction_outcome() { :; }
report_worktree_dirt() { :; }
teardown_refuse_copy() { printf 'REFUSED: %s\n' "$2" >&2; return 1; }
teardown_foreign_copy_present() { return 1; }
teardown_closeout_ready_in() { return 0; }
teardown_run_closeout() {
  local n tar sha
  # A plan call (Main 2056) answers like the real driver for a tree with unique ignored files,
  # unless $KC/plan-answer and $KC/plan-exit say otherwise; it is counted in $KC/plan-calls.
  if [ "${3:-}" = plan ]; then
    printf '%s\n' "$2" >> "$KC/plan-calls"
    TEARDOWN_CLOSEOUT_STDOUT=$(cat "$KC/plan-answer" 2>/dev/null || printf '%s' '{"allowed": true, "ignored_payload_disposition": "archive_then_retain_tree"}')
    TEARDOWN_CLOSEOUT_OUT=$TEARDOWN_CLOSEOUT_STDOUT
    return "$(cat "$KC/plan-exit" 2>/dev/null || echo 0)"
  fi
  n=$(( $(cat "$KC/calls" 2>/dev/null || echo 0) + 1 ))
  printf '%s\n' "$n" > "$KC/calls"
  mkdir -p "$KC/tars"
  tar=$KC/tars/$n.tar
  printf 'archive %s\n' "$n" > "$tar"
  sha=$(teardown_ignored_sha256 "$tar")
  [ ! -e "$KC/after" ] || . "$KC/after"
  TEARDOWN_CLOSEOUT_STDOUT=$(sed -e "s#@ARCHIVE@#$tar#g" -e "s#@SHA@#$sha#g" "$KC/answer")
  TEARDOWN_CLOSEOUT_OUT=$TEARDOWN_CLOSEOUT_STDOUT
  return "$(cat "$KC/exit" 2>/dev/null || echo 3)"
}
# $KC/after-preserve, when present, runs right after the product's own preserve writer
# (whichever name it has), to change the copy or the preserve at that boundary.
if [ -e "$KC/after-preserve" ]; then
  for kept_fn in teardown_own_preserve teardown_preserve_ignored; do
    declare -F "$kept_fn" >/dev/null || continue
    eval "kept_orig_$(declare -f "$kept_fn")"
    eval "$kept_fn() { kept_orig_$kept_fn \"\$@\"; local r=\$?; . \"\$KC/after-preserve\"; return \$r; }"
    break
  done
fi
SH
}

# kept_helper_case <dir>: a scratch copy (a Git repository with one commit and one ignored file
# preservation selects, notes/unique.dat), a creation-lock file and the recorded answer shape of
# the driver for it (two unique .claude paths and a verified archive).
kept_helper_case() {
  local kc=$1
  mkdir -p "$kc/copy/notes" "$kc/copy/.claude/channel-outbox" "$kc/data"
  git -C "$kc/copy" init -q
  printf 'tracked\n' > "$kc/copy/tracked.txt"
  git -C "$kc/copy" add tracked.txt
  git -C "$kc/copy" -c user.email=t@t -c user.name=t commit -qm base
  printf '%s\n' '.claude/' 'notes/' >> "$kc/copy/.git/info/exclude"
  printf 'only here\n' > "$kc/copy/notes/unique.dat"
  printf 'one\n' > "$kc/copy/.claude/channel-outbox/a.jsonl"
  printf 'vernant-session-active owner=launcher:1 launcher=1\n' > "$kc/lock"
  kept_helper_answer "$kc" '[".claude/channel-outbox/a.jsonl"]' 1
}

# kept_helper_answer <dir> <unique-json> <path-count> [<archive-path-json>]: the driver's answer.
kept_helper_answer() {
  local copy
  copy=$(cd "$1/copy" && pwd -P)
  printf '{"allowed": false, "ignored_payload_disposition": "archive_then_retain_tree", "ignored_payload_preservation": [{"archive_path": %s, "archive_sha256": "@SHA@", "path_count": %s, "restore_verified": true, "stage": "ordinary_cleanup"}], "reason": "cleanup_ignored_payload_archived_tree_retained", "retained_worktree_path": "%s", "tracked_uncovered_paths": [], "uncovered_paths": [], "untracked_uncovered_paths": [], "unique_ignored_paths": %s}\n' \
    "${4:-\"@ARCHIVE@\"}" "$3" "$copy" "$2" > "$1/answer"
}

# kept_helper_dispose <dir> <runs>: runs teardown_own_copy_dispose <runs> times, each in a fresh
# shell (a new teardown run), and prints one line per run: its exit status, whether it closed
# around the copy, and the driver calls so far.
kept_helper_dispose() {
  local kc=$1 runs=$2 copy
  copy=$(cd "$kc/copy" && pwd -P)
  for _ in $(seq 1 "$runs"); do
    KC=$kc ROOT=$ROOT COPY=$copy bash -c "$(kept_helper_env)"'
TEARDOWN_NESTED_COPIES=("$COPY")
# A product whose dispose needs the proof'"'"'s lock note (round 4) gets it here, so the round-4
# product is judged on the same path; the current product has no such note.
! declare -F teardown_lock_proved_note >/dev/null || { teardown_copy_lock_file "$COPY"; teardown_lock_proved_note "$COPY"; }
teardown_own_copy_dispose "$KC" "$COPY" 2>>"$KC/stderr"
rc=$?
kept=no
! teardown_copy_retained "$COPY" || kept=yes
printf "rc=%s kept=%s calls=%s\n" "$rc" "$kept" "$(cat "$KC/calls" 2>/dev/null || echo 0)"
' | tee -a "$kc/runs"
  done
  # VC: each run's observation, written by the run itself, when FM_RETAINED_EVIDENCE names a file.
  if [ -n "${FM_RETAINED_EVIDENCE:-}" ]; then
    printf '%s | case=%s | runs: %s | tars=%s | preserves=%s | refusal-records=%s | causes: %s\n' \
      "${FUNCNAME[1]:-?}" "${kc##*/}" "$(tail -n "$runs" "$kc/runs" | paste -sd ';' -)" \
      "$(find "$kc/tars" -name '*.tar' 2>/dev/null | wc -l | tr -d ' ')" \
      "$(find "$kc/data/task-x1/nested-copy-preserved" -mindepth 1 -maxdepth 1 -type d ! -name '.*' 2>/dev/null | wc -l | tr -d ' ')" \
      "$(find "$kc/data/task-x1/closeout-refused" -type f ! -name '.*' 2>/dev/null | wc -l | tr -d ' ')" \
      "$(grep -o 'REFUSED: .\{0,160\}' "$kc/stderr" 2>/dev/null | tail -n 2 | paste -sd '|' -)" >> "$FM_RETAINED_EVIDENCE"
  fi
}

# (c) and (d) helper level, the controls of every case below: a valid kept answer closes around
# the copy with one driver call, the record carries the answer and the state, the copy is not
# changed, and a second run judges the record again without the driver.
test_kept_copy_helper_a_valid_answer_is_recorded_once_and_judged_again_without_the_driver() {
  local tmp kc out rec before after
  tmp=$(fm_test_tmproot kept-helper-valid)
  kc=$tmp/case
  kept_helper_case "$kc"
  before=$(cd "$kc/copy" && find . -path ./.git -prune -o -type f -print | LC_ALL=C sort | xargs shasum -a 256)
  out=$(kept_helper_dispose "$kc" 2)
  assert_equals $'rc=0 kept=yes calls=1\nrc=0 kept=yes calls=1' "$out" "kept-helper-valid: a valid kept answer must close once and be judged again without the driver: $(cat "$kc/stderr")"
  rec=$(find "$kc/data/copy-sweep/retained" -type f | head -n 1)
  assert_present "$rec" "kept-helper-valid: no record was written"
  assert_equals "copy=$(cd "$kc/copy" && pwd -P)" "$(sed -n 2p "$rec")" "kept-helper-valid: the record does not name the copy"
  assert_equals "task slot preserve reason recorded-at head status-sha256 payload-sha256 answer-base64" "$(sed -n '5,$p' "$rec" | sed 's/=.*//' | paste -sd ' ' -)" "kept-helper-valid: the record does not hold exactly its fields"
  assert_equals "$kc/tars/1.tar" "$(sed -n 's/^answer-base64=//p' "$rec" | perl -MMIME::Base64 -0777 -ne 'print decode_base64($_)' | jq -r '.ignored_payload_preservation[-1].archive_path')" "kept-helper-valid: the record does not carry the driver's answer"
  after=$(cd "$kc/copy" && find . -path ./.git -prune -o -type f -print | LC_ALL=C sort | xargs shasum -a 256)
  assert_equals "$before" "$after" "kept-helper-valid: the kept copy changed"
  rm -rf "$tmp"
  pass "a valid kept answer is recorded once with the answer and the state, closes around the unchanged copy, and is judged again on the next run without the driver"
}

# F6 (1), (b): an answer that keeps the copy but names an empty unique path, or a recorded archive
# whose SHA-256 does not match, inside the copy, or of a different path count, is recorded at once
# and refused; the unchanged retry refuses again from the record and asks the driver nothing.
test_kept_copy_helper_an_invalid_kept_answer_is_recorded_and_never_asked_again() {
  local tmp kc out shape
  tmp=$(fm_test_tmproot kept-helper-invalid)
  for shape in empty-path wrong-sha inside-copy count; do
    kc=$tmp/$shape
    kept_helper_case "$kc"
    case "$shape" in
      empty-path) kept_helper_answer "$kc" '[""]' 1 ;;
      wrong-sha) sed -i.bak 's/@SHA@/0000000000000000000000000000000000000000000000000000000000000000/' "$kc/answer" ;;
      inside-copy)
        # The stand-in names a copy of its tar placed in the copy's own .git folder: inside the
        # copy, and a change neither its status nor its payload fingerprint sees.
        # shellcheck disable=SC2016 # expanded by the stand-in driver's shell.
        printf 'cp "$tar" "$KC/copy/.git/in.tar"; tar=$KC/copy/.git/in.tar; sha=$(teardown_ignored_sha256 "$tar")\n' > "$kc/after"
        ;;
      count) kept_helper_answer "$kc" '[".claude/channel-outbox/a.jsonl"]' 2 ;;
    esac
    out=$(kept_helper_dispose "$kc" 3)
    assert_equals $'rc=1 kept=no calls=1\nrc=1 kept=no calls=1\nrc=1 kept=no calls=1' "$out" "kept-helper-invalid-$shape: an invalid kept answer must refuse and never ask the driver again: $(cat "$kc/stderr")"
    assert_equals 1 "$(find "$kc/data/copy-sweep/retained" -type f | wc -l | tr -d ' ')" "kept-helper-invalid-$shape: the kept answer was not recorded once"
    assert_equals 1 "$(find "$kc/tars" -name '*.tar' | wc -l | tr -d ' ')" "kept-helper-invalid-$shape: more than one archive was written"
    assert_grep 'REFUSED' "$kc/stderr" "kept-helper-invalid-$shape: the refusal named no cause"
    assert_present "$kc/copy/notes/unique.dat" "kept-helper-invalid-$shape: the copy lost a file"
  done
  rm -rf "$tmp"
  pass "a kept answer with an empty path, an archive whose hash does not match, an archive inside the copy or a wrong path count is recorded once and refused, and two unchanged retries ask the driver nothing"
}

# F6 (2), (c): the driver is asked only when its answer can be recorded. A record folder that is
# searchable but not writable, a record that exists but cannot be read, and a copy whose
# repository cannot be read each refuse before the driver; the repaired state asks it once.
test_kept_copy_helper_the_driver_is_asked_only_when_its_answer_can_be_recorded() {
  local tmp kc out shape rec
  tmp=$(fm_test_tmproot kept-helper-unrecordable)
  for shape in unwritable-folder unreadable-record unreadable-copy; do
    # A permission bit does not stop root, so the two permission shapes need another user.
    case "$shape" in unwritable-folder|unreadable-record) [ "$(id -u)" != 0 ] || continue ;; esac
    kc=$tmp/$shape
    kept_helper_case "$kc"
    mkdir -p "$kc/data/copy-sweep/retained"
    rec=$kc/data/copy-sweep/retained/$(printf '%s' "$(cd "$kc/copy" && pwd -P)" | shasum -a 256 | awk '{print $1}')
    case "$shape" in
      unwritable-folder) chmod 555 "$kc/data/copy-sweep/retained" ;;
      unreadable-record) printf 'x\n' > "$rec"; chmod 000 "$rec" ;;
      unreadable-copy) mv "$kc/copy/.git" "$kc/copy/.git-aside" ;;
    esac
    out=$(kept_helper_dispose "$kc" 2)
    assert_equals $'rc=1 kept=no calls=0\nrc=1 kept=no calls=0' "$out" "kept-helper-unrecordable-$shape: the driver was asked while its answer could not be recorded: $(cat "$kc/stderr")"
    assert_absent "$kc/tars" "kept-helper-unrecordable-$shape: an archive was written"
    case "$shape" in
      unwritable-folder) chmod 755 "$kc/data/copy-sweep/retained" ;;
      unreadable-record) chmod 644 "$rec"; rm -f "$rec" ;;
      unreadable-copy) mv "$kc/copy/.git-aside" "$kc/copy/.git" ;;
    esac
    out=$(kept_helper_dispose "$kc" 2)
    assert_equals $'rc=0 kept=yes calls=1\nrc=0 kept=yes calls=1' "$out" "kept-helper-unrecordable-$shape: the repaired state did not ask the driver exactly once: $(cat "$kc/stderr")"
  done
  rm -rf "$tmp"
  pass "a record folder that cannot be written, a record that cannot be read and a copy whose repository cannot be read each refuse before the driver, and the repaired state asks it once"
}

# (a) and (d) from the record: a kept copy refused because it is not landed stays refused on
# the unchanged retry without the driver, and closes without the driver once its cause has gone.
# A preserve that lost a selected file is rebuilt by the next run's preservation and the record
# then closes, again without the driver.
test_kept_copy_helper_a_refused_kept_copy_is_judged_again_from_its_record() {
  local tmp kc out
  tmp=$(fm_test_tmproot kept-helper-rejudge)
  kc=$tmp/unlanded
  kept_helper_case "$kc"
  : > "$kc/unlanded"
  out=$(kept_helper_dispose "$kc" 2)
  assert_equals $'rc=1 kept=no calls=1\nrc=1 kept=no calls=1' "$out" "kept-helper-rejudge-unlanded: an unlanded kept copy must refuse and not be asked again: $(cat "$kc/stderr")"
  assert_grep 'not landed' "$kc/stderr" "kept-helper-rejudge-unlanded: the refusal did not name the cause"
  rm -f "$kc/unlanded"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=0 kept=yes calls=1' "$out" "kept-helper-rejudge-unlanded: the landed copy did not close from its record: $(cat "$kc/stderr")"
  kc=$tmp/preserve
  kept_helper_case "$kc"
  # shellcheck disable=SC2016 # expanded by the stand-in driver's shell.
  printf 'rm -f "$DATA/$ID/nested-copy-preserved/"*/files/notes/unique.dat\n' > "$kc/after"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=1 kept=no calls=1' "$out" "kept-helper-rejudge-preserve: a preserve without a selected file must refuse: $(cat "$kc/stderr")"
  assert_grep 'does not hold every ignored file' "$kc/stderr" "kept-helper-rejudge-preserve: the refusal did not name the preserve"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=0 kept=yes calls=1' "$out" "kept-helper-rejudge-preserve: the rebuilt preserve did not close from the record: $(cat "$kc/stderr")"
  rm -rf "$tmp"
  pass "a refused kept copy is judged again from its record without the driver: it stays refused while its cause holds and closes once the cause has gone"
}

# Main 1889: on a retry whose record matches, the kept copy is no swept root of the retire step:
# no run is concluded, no agent retired and no process scanned or signalled in it, while every
# other root is swept as before. The retire phase of teardown_nested_slot runs with its steps
# replaced by recorders.
test_kept_copy_helper_the_retire_step_leaves_a_matching_kept_copy_out() {
  local tmp log
  tmp=$(fm_test_tmproot kept-helper-retire)
  mkdir -p "$tmp/wt" "$tmp/slot/kept" "$tmp/slot/other" "$tmp/tasktmp"
  log=$tmp/log
  # The extraction runs outside the -c text: bash 3.2 misparses a parenthesis in a sed
  # pattern inside eval "$(...)".
  sed -n '/^teardown_nested_slot() {/,/^}/p' "$ROOT/bin/fm-teardown.sh" > "$tmp/fn.sh"
  KC=$tmp ROOT=$ROOT LOG=$log bash -c '
set +e
for l in fm-task-copy-lib fm-lock-lib fm-refuse-lib fm-teardown-nested-lib; do . "$ROOT/bin/$l.sh" || exit 9; done
. "$KC/fn.sh"
WT=$KC/wt; TEARDOWN_RETURN_SLOT=$KC/slot; TASK_TMP=$KC/tasktmp
TEARDOWN_NESTED_COPIES=("$KC/slot/kept" "$KC/slot/other")
conclude_task_no_mistakes_run() { printf "conclude %s\n" "$1" >> "$LOG"; }
retire_task_private_nm_launch_agents() { printf "agents %s\n" "$1" >> "$LOG"; }
task_reap_preflight() { printf "preflight %s\n" "$*" >> "$LOG"; }
teardown_foreign_procs_retire() { printf "foreign-procs\n" >> "$LOG"; }
reap_task_worktree_processes() { shift; printf "reap %s\n" "$*" >> "$LOG"; }
teardown_retained_copy_held() { [ "$1" = "$KC/slot/kept" ]; }
teardown_retained_matches() { [ "$1" = "$KC/slot/kept" ]; }
teardown_nested_slot retire
' 2>"$tmp/stderr"
  kept_assert_lacks "$tmp/slot/kept" "$log" "kept-helper-retire: the retire step reached the matching kept copy: $(cat "$log")"
  assert_grep "conclude $tmp/slot/other" "$log" "kept-helper-retire: another nested copy was not swept: $(cat "$log" "$tmp/stderr")"
  assert_grep "conclude $tmp/wt" "$log" "kept-helper-retire: the task's worktree was not swept"
  assert_grep "reap $tmp/wt $tmp/slot $tmp/slot/other $tmp/tasktmp" "$log" "kept-helper-retire: the reaper's roots are not the other roots"
  assert_grep "preflight $tmp/wt $tmp/slot $tmp/slot/other $tmp/tasktmp" "$log" "kept-helper-retire: the preflight's roots are not the reaper's"
  [ "$(grep -n '^preflight ' "$log" | head -n 1 | cut -d: -f1)" -lt "$(grep -n '^conclude ' "$log" | head -n 1 | cut -d: -f1)" ] \
    || fail "kept-helper-retire: the preflight did not run before the first run was concluded: $(cat "$log")"
  rm -rf "$tmp"
  pass "on a retry whose record matches, the retire step concludes, retires and reaps every root but the kept copy"
}

# Main 1889: on a retry whose record matches, the proof of the kept copy still runs (and still
# refuses what it refuses), but nothing it queues for the retire signal is kept; another locked
# own copy's queue is kept.
test_kept_copy_helper_the_proof_queues_no_signal_for_a_matching_kept_copy() {
  local tmp out
  tmp=$(fm_test_tmproot kept-helper-queue)
  mkdir -p "$tmp/kept" "$tmp/other"
  out=$(KC=$tmp ROOT=$ROOT bash -c '
set +e
for l in fm-task-copy-lib fm-lock-lib fm-refuse-lib fm-teardown-nested-lib; do . "$ROOT/bin/$l.sh" || exit 9; done
TEARDOWN_NESTED_COPIES=("$KC/kept" "$KC/other")
TEARDOWN_FOREIGN_PROCS=()
printf "vernant-session-active owner=launcher:1 launcher=1\n" > "$KC/lock"
teardown_copy_lock_file() { TEARDOWN_FOREIGN_LOCK_FILE=$KC/lock; TEARDOWN_FOREIGN_LOCK=$(cat "$KC/lock"); return 0; }
teardown_vernant_lock_pid() { printf "1\n"; }
teardown_foreign_copy_unowned() { TEARDOWN_FOREIGN_PROCS+=("4242	identity	$1"); return 0; }
teardown_retained_copy_held() { [ "$1" = "$KC/kept" ]; }
teardown_retained_matches() { [ "$1" = "$KC/kept" ]; }
teardown_refuse_copy() { printf "REFUSED: %s\n" "$2" >&2; return 1; }
teardown_closeout_ready_in() { return 0; }
teardown_run_closeout() { TEARDOWN_CLOSEOUT_STDOUT="{\"allowed\": true}"; TEARDOWN_CLOSEOUT_OUT=$TEARDOWN_CLOSEOUT_STDOUT; return 0; }
teardown_own_locked_copies_prove; rc=$?
printf "rc=%s\n" "$rc"
printf "%s\n" "${TEARDOWN_FOREIGN_PROCS[@]}"
' 2>&1)
  assert_equals "rc=0"$'\n'"4242	identity	$tmp/other" "$out" "kept-helper-queue: the proof kept a signal queued for the matching kept copy, or dropped another copy's"
  rm -rf "$tmp"
  pass "on a retry whose record matches, the kept copy's proof runs but queues nothing for the retire signal, and another copy's queue stays"
}

# F7, sweep side: a retained receipt that is not a regular readable file (here a readable
# directory) is never stale, so --apply never clears it, and another home's such receipt holds
# the copy; a regular matching receipt is the control, and a receipt whose copy is gone is stale.
test_kept_copy_helper_a_receipt_that_is_not_a_regular_file_still_holds_the_copy() {
  local tmp out
  tmp=$(fm_test_tmproot kept-helper-receipt)
  mkdir -p "$tmp/copy" "$tmp/own/data" "$tmp/other/state" "$tmp/other/data/copy-sweep/retained"
  git -C "$tmp/copy" init -q
  sed -n '/^receipt_is_stale() {/,/^}/p; /^other_home_dir_blocked() {/,/^}/p; /^other_home_retained() {/,/^}/p' "$ROOT/bin/fm-copy-sweep.sh" > "$tmp/fn.sh"
  out=$(KC=$tmp ROOT=$ROOT bash -c '
set +e
for l in fm-task-copy-lib fm-lock-lib fm-refuse-lib fm-teardown-nested-lib; do . "$ROOT/bin/$l.sh" || exit 9; done
. "$KC/fn.sh"
printf "vernant-session-active owner=launcher:1 launcher=1\n" > "$KC/lock"
teardown_copy_lock_file() { TEARDOWN_FOREIGN_LOCK_FILE=$KC/lock; return 0; }
DATA_DIR=$KC/own/data; CHECK_ID=copy-sweep
FM_LOCAL_FIRSTMATE_STATES=("$KC/other/state")
copy=$(cd "$KC/copy" && pwd -P)
rec=$(teardown_retained_receipt "$KC/other/data" "$copy")
printf "lock-sha256=%s\ncopy=%s\nidentity=%s\nkept\n" "$(teardown_ignored_sha256 "$KC/lock")" "$copy" "$(copy_identity "$copy")" > "$rec"
receipt_is_stale "$rec"; printf "regular-stale=%s\n" "$?"
CLASS=; other_home_retained "$copy"; printf "regular-held=%s %s\n" "$?" "$CLASS"
rm -f "$rec"; mkdir "$rec"
receipt_is_stale "$rec"; printf "directory-stale=%s\n" "$?"
CLASS=; other_home_retained "$copy"; printf "directory-held=%s %s\n" "$?" "$CLASS"
rmdir "$rec"
printf "lock-sha256=%s\ncopy=%s/gone\nidentity=1:1\nkept\n" "$(teardown_ignored_sha256 "$KC/lock")" "$copy" > "$KC/gone-receipt"
receipt_is_stale "$KC/gone-receipt"; printf "gone-stale=%s\n" "$?"
' 2>/dev/null)
  assert_equals $'regular-stale=1\nregular-held=0 HELD-LOCKED\ndirectory-stale=1\ndirectory-held=0 HELD-LOCKED\ngone-stale=0' "$out" "kept-helper-receipt: a receipt that is not a regular file did not hold the copy, or a control changed"
  rm -rf "$tmp"
  pass "a retained receipt that is not a regular readable file is never stale and another home's such receipt holds the copy, while a matching receipt holds and a gone copy's receipt is stale"
}

# kept_tree <dir>: one line per file, symlink and FIFO under <dir> (type, path, SHA-256 or the
# link target's bytes in hex), sorted, read independently of the product.

# kept_preserve_base <dir>: the first preserve directory of the case's copy.
kept_preserve_base() {
  printf '%s/data/task-x1/nested-copy-preserved/%s\n' "$1" "$(printf '%s' "$(cd "$1/copy" && pwd -P)" | shasum -a 256 | awk '{print $1}')"
}

# Item 1 (C2 unchanged, closed end state): a retry of a task whose close completed around a kept
# copy is told it is already closed, naming the record, before any copy lookup; a task record
# that is damaged rather than gone, a task record still present, a pending backlog close, or a
# kept copy's record without the mark of a completed close is not a completed close.
test_kept_copy_helper_a_retry_of_a_closed_task_says_it_is_already_closed() {
  local tmp kc out shape
  tmp=$(fm_test_tmproot kept-helper-closed)
  for shape in closed meta-damaged meta-present close-pending not-marked; do
    kc=$tmp/$shape
    kept_helper_case "$kc"
    out=$(kept_helper_dispose "$kc" 1)
    assert_equals 'rc=0 kept=yes calls=1' "$out" "kept-helper-closed-$shape: the kept copy did not close: $(cat "$kc/stderr")"
    mkdir -p "$kc/state"
    case "$shape" in
      meta-damaged) mkdir "$kc/state/task-x1.meta" ;;
      meta-present) printf 'kind=ship\n' > "$kc/state/task-x1.meta" ;;
      close-pending) printf 'id=task-x1\n' > "$kc/state/task-x1.backlog-close" ;;
    esac
    out=$(KC=$kc ROOT=$ROOT COPY="$(cd "$kc/copy" && pwd -P)" SHAPE=$shape bash -c "$(kept_helper_env)"'
. "$ROOT/bin/fm-backlog-transition-lib.sh" 2>/dev/null || true
TEARDOWN_RETAINED=("$COPY")
[ "$SHAPE" = not-marked ] || teardown_retained_mark_closed 2>>"$KC/stderr"
teardown_lookups=0
teardown_copy_lock_file() { teardown_lookups=$((teardown_lookups + 1)); return 1; }
TEARDOWN_RETAINED=()
if teardown_retained_closed_note "$KC/state/task-x1.meta" "$KC/state" 2>>"$KC/stderr"; then printf "closed lookups=%s\n" "$teardown_lookups"; else printf "refused rc=%s\n" "$?"; fi
' 2>&1)
    case "$shape" in
      closed)
        assert_contains "$out" "teardown task-x1: already closed" "kept-helper-closed: a retry of a closed task did not say it is already closed: $out"
        assert_contains "$out" "$(find "$kc/data/copy-sweep/retained" -type f | head -n 1)" "kept-helper-closed: the message does not name the record: $out"
        assert_contains "$out" "closed lookups=0" "kept-helper-closed: a copy was looked up: $out"
        ;;
      *)
        assert_contains "$out" "refused rc=" "kept-helper-closed-$shape: a task that is not proved closed was reported closed: $out"
        case "$out" in *"already closed"*) fail "kept-helper-closed-$shape: printed already closed: $out" ;; esac
        ;;
    esac
    assert_equals 1 "$(cat "$kc/calls")" "kept-helper-closed-$shape: the driver was asked again"
  done
  rm -rf "$tmp"
  pass "a retry of a task closed around a kept copy says it is already closed, names the record and looks up no copy, and a damaged or present task record, a pending backlog close or an unmarked record does not"
}

# Item 2 (C2 changed, A-8): no earlier preserved byte is overwritten or removed, and a new ignored
# entry under .claude or .opencode, a name differing only after a tab and a symlink whose target
# ends in a newline are copied into teardown's own preserve. A changed payload asks the driver
# once (P3) and is preserved beside the earlier preserve, which stays byte for byte as it was;
# the same payload again asks nothing, and a return to the earlier payload asks once and reuses
# the earlier preserve. Also: a pre-existing preserve of the copy, a preserve that did not hold,
# and a refusal after the driver's answer each leave every earlier preserved byte in place.
test_kept_copy_helper_a_changed_copy_is_preserved_beside_its_earlier_preserve_which_is_never_replaced() {
  local tmp kc out base first second dirs
  tmp=$(fm_test_tmproot kept-helper-beside)
  kc=$tmp/change
  kept_helper_case "$kc"
  printf '%s\n' '.opencode/' >> "$kc/copy/.git/info/exclude"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=0 kept=yes calls=1' "$out" "kept-helper-beside: the first run did not close: $(cat "$kc/stderr")"
  base=$(kept_preserve_base "$kc")
  assert_equals 'only here' "$(cat "$base/files/notes/unique.dat" 2>/dev/null)" "kept-helper-beside: the first preserve is not at the base path in the files/ and meta/ layout"
  assert_equals 'one' "$(cat "$base/files/.claude/channel-outbox/a.jsonl" 2>/dev/null)" "kept-helper-beside: the .claude entry is not in teardown's own preserve"
  first=$(kept_tree "$base")
  # The new population: a new .opencode entry, a new .claude entry, two names that differ only
  # after a tab, a symlink whose target ends in a newline, and changed bytes of a selected file.
  mkdir -p "$kc/copy/.opencode"
  printf 'oc\n' > "$kc/copy/.opencode/new.json"
  printf 'two\n' > "$kc/copy/.claude/channel-outbox/b.jsonl"
  printf 'tab-a\n' > "$kc/copy/notes/x	a"
  printf 'tab-b\n' > "$kc/copy/notes/x	b"
  perl -e 'symlink("target\n", $ARGV[0]) or die' "$kc/copy/notes/link"
  printf 'changed\n' > "$kc/copy/notes/unique.dat"
  out=$(kept_helper_dispose "$kc" 2)
  assert_equals $'rc=0 kept=yes calls=2\nrc=0 kept=yes calls=2' "$out" "kept-helper-beside: a changed payload must ask once and then nothing: $(cat "$kc/stderr")"
  assert_equals "$first" "$(kept_tree "$base")" "kept-helper-beside: the earlier preserve changed"
  dirs=$(find "$kc/data/task-x1/nested-copy-preserved" -mindepth 1 -maxdepth 1 -type d ! -name '.*' | LC_ALL=C sort)
  assert_equals 2 "$(printf '%s\n' "$dirs" | wc -l | tr -d ' ')" "kept-helper-beside: the changed payload was not preserved in one directory beside the first: $dirs"
  second=$(printf '%s\n' "$dirs" | grep -v -x -F "$base")
  case "$second" in "$base".????????????????) ;; *) fail "kept-helper-beside: the beside directory is not named by 16 characters of the payload fingerprint: $second" ;; esac
  assert_equals 'oc' "$(cat "$second/files/.opencode/new.json" 2>/dev/null)" "kept-helper-beside: the new .opencode entry is not preserved"
  assert_equals 'two' "$(cat "$second/files/.claude/channel-outbox/b.jsonl" 2>/dev/null)" "kept-helper-beside: the new .claude entry is not preserved"
  assert_equals 'tab-a tab-b' "$(cat "$second/files/notes/x	a" 2>/dev/null) $(cat "$second/files/notes/x	b" 2>/dev/null)" "kept-helper-beside: the tab names are not preserved apart"
  assert_equals "$(printf 'target\n' | od -An -tx1 | tr -d ' \n')" "$(perl -e 'print unpack("H*", readlink($ARGV[0]) // "")' "$second/files/notes/link")" "kept-helper-beside: the symlink's trailing newline was not preserved"
  assert_equals 'changed' "$(cat "$second/files/notes/unique.dat")" "kept-helper-beside: the changed bytes are not preserved"
  assert_equals "$(sed -n 's/^preserve=//p' "$(find "$kc/data/copy-sweep/retained" -type f | head -n 1)")" "$second" "kept-helper-beside: the record does not name the preserve that holds the copy"
  # A return to the earlier payload is a change (P3): it asks once and reuses the first preserve.
  rm -rf "$kc/copy/.opencode" "$kc/copy/.claude/channel-outbox/b.jsonl" "$kc/copy/notes/x	a" "$kc/copy/notes/x	b" "$kc/copy/notes/link"
  printf 'only here\n' > "$kc/copy/notes/unique.dat"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=0 kept=yes calls=3' "$out" "kept-helper-beside: a return to the earlier payload must ask once: $(cat "$kc/stderr")"
  assert_equals 2 "$(find "$kc/data/task-x1/nested-copy-preserved" -mindepth 1 -maxdepth 1 -type d ! -name '.*' | wc -l | tr -d ' ')" "kept-helper-beside: the earlier payload made a third preserve"
  assert_equals "$first" "$(kept_tree "$base")" "kept-helper-beside: the earlier preserve changed on the return"
  # A pre-existing preserve of the copy (an earlier teardown's) is kept as it is.
  kc=$tmp/existing
  kept_helper_case "$kc"
  base=$(kept_preserve_base "$kc")
  mkdir -p "$base/files/notes"
  printf 'earlier bytes\n' > "$base/files/notes/unique.dat"
  printf 'earlier only\n' > "$base/files/notes/gone.dat"
  first=$(kept_tree "$base")
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=0 kept=yes calls=1' "$out" "kept-helper-beside-existing: the close failed: $(cat "$kc/stderr")"
  assert_equals "$first" "$(kept_tree "$base")" "kept-helper-beside-existing: the pre-existing preserve changed"
  # A pre-existing preserve that agrees with the copy is kept and only gains what it lacks: its
  # files and every SHA256SUMS line it had stay as they were, and the copied-in file's line is added.
  kc=$tmp/agreeing
  kept_helper_case "$kc"
  base=$(kept_preserve_base "$kc")
  mkdir -p "$base/files/notes" "$base/meta"
  printf 'only here\n' > "$base/files/notes/unique.dat"
  printf '%s\n' "$(cd "$kc/copy" && pwd -P)" > "$base/meta/copy-path"
  printf 'an earlier line an older run wrote\n%s  notes/unique.dat\n' "$(printf 'only here\n' | shasum -a 256 | awk '{print $1}')" > "$base/meta/SHA256SUMS"
  cp "$base/meta/SHA256SUMS" "$kc/sums.before"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=0 kept=yes calls=1' "$out" "kept-helper-beside-agreeing: the close failed: $(cat "$kc/stderr")"
  assert_equals 1 "$(find "$kc/data/task-x1/nested-copy-preserved" -mindepth 1 -maxdepth 1 -type d ! -name '.*' | wc -l | tr -d ' ')" "kept-helper-beside-agreeing: an agreeing preserve was not reused"
  assert_equals "$(cat "$kc/sums.before")" "$(head -n 2 "$base/meta/SHA256SUMS")" "kept-helper-beside-agreeing: an earlier SHA256SUMS line changed"
  assert_grep "$(printf 'one\n' | shasum -a 256 | awk '{print $1}')  .claude/channel-outbox/a.jsonl" "$base/meta/SHA256SUMS" "kept-helper-beside-agreeing: the copied-in file has no SHA256SUMS line"
  assert_equals 'only here' "$(cat "$base/files/notes/unique.dat")" "kept-helper-beside-agreeing: an earlier preserved file changed"
  # A preserve that did not hold (a selected file lost from it during the driver call): the run
  # refuses, the unchanged retry asks nothing and preserves beside it, and the damaged
  # preserve keeps every byte it still had.
  kc=$tmp/unheld
  kept_helper_case "$kc"
  # shellcheck disable=SC2016 # expanded by the stand-in driver's shell.
  printf 'rm -f "$DATA/$ID/nested-copy-preserved/"*/files/notes/unique.dat\n' > "$kc/after"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=1 kept=no calls=1' "$out" "kept-helper-beside-unheld: a preserve that does not hold must refuse: $(cat "$kc/stderr")"
  rm -f "$kc/after"
  base=$(kept_preserve_base "$kc")
  first=$(kept_tree "$base")
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=0 kept=yes calls=1' "$out" "kept-helper-beside-unheld: the unchanged retry must close beside it without the driver: $(cat "$kc/stderr")"
  assert_equals "$first" "$(kept_tree "$base")" "kept-helper-beside-unheld: the earlier preserve changed"
  # A refusal after the driver's answer (not landed), then a changed payload: asked once more,
  # and the earlier preserve stays.
  kc=$tmp/refused
  kept_helper_case "$kc"
  : > "$kc/unlanded"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=1 kept=no calls=1' "$out" "kept-helper-beside-refused: an unlanded kept copy must refuse: $(cat "$kc/stderr")"
  base=$(kept_preserve_base "$kc")
  first=$(kept_tree "$base")
  rm -f "$kc/unlanded"
  printf 'changed\n' > "$kc/copy/notes/unique.dat"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=0 kept=yes calls=2' "$out" "kept-helper-beside-refused: the changed copy must ask once and close: $(cat "$kc/stderr")"
  assert_equals "$first" "$(kept_tree "$base")" "kept-helper-beside-refused: the earlier preserve changed"
  rm -rf "$tmp"
  pass "a changed kept copy is preserved beside its earlier preserve, with new .claude and .opencode entries, tab names and a newline-ended link target, and no earlier preserved byte is ever overwritten or removed"
}

# Item 2, a copy with nothing selected (only .claude files): its preserve is made when its payload
# is copied in, and every later run reuses that one preserve, its record unchanged.
test_kept_copy_helper_a_copy_with_nothing_selected_keeps_one_preserve_across_retries() {
  local tmp kc out rec
  tmp=$(fm_test_tmproot kept-helper-unselected)
  kc=$tmp/case
  kept_helper_case "$kc"
  rm -f "$kc/copy/notes/unique.dat"
  rmdir "$kc/copy/notes"
  : > "$kc/unlanded"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=1 kept=no calls=1' "$out" "kept-helper-unselected: an unlanded kept copy must refuse: $(cat "$kc/stderr")"
  rm -f "$kc/unlanded"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=0 kept=yes calls=1' "$out" "kept-helper-unselected: the landed copy must close from its record: $(cat "$kc/stderr")"
  rec=$(find "$kc/data/copy-sweep/retained" -type f | head -n 1)
  cp "$rec" "$kc/record.closed"
  out=$(kept_helper_dispose "$kc" 2)
  assert_equals $'rc=0 kept=yes calls=1\nrc=0 kept=yes calls=1' "$out" "kept-helper-unselected: later runs must close without the driver: $(cat "$kc/stderr")"
  assert_equals 1 "$(find "$kc/data/task-x1/nested-copy-preserved" -mindepth 1 -maxdepth 1 -type d ! -name '.*' | wc -l | tr -d ' ')" "kept-helper-unselected: a later run made a second preserve"
  cmp -s "$kc/record.closed" "$rec" || fail "kept-helper-unselected: a later run rewrote the record: $(diff "$kc/record.closed" "$rec")"
  assert_equals 'one' "$(cat "$(kept_preserve_base "$kc")/files/.claude/channel-outbox/a.jsonl" 2>/dev/null)" "kept-helper-unselected: the .claude file is not in the preserve"
  rm -rf "$tmp"
  pass "a kept copy with nothing selected gets one preserve when its payload is copied in, and later runs reuse it with the record unchanged"
}

# kept_preserve_dirs <dir>: the case's preserve directories, one per line, sorted.
kept_preserve_dirs() {
  find "$1/data/task-x1/nested-copy-preserved" -mindepth 1 -maxdepth 1 -type d ! -name '.*' 2>/dev/null | LC_ALL=C sort
}

# kept_preserve_trees <dirs>: kept_tree of each directory named in <dirs> (one per line).
kept_preserve_trees() {
  local d
  while IFS= read -r d; do
    [ -n "$d" ] || continue
    printf '== %s\n' "$d"
    kept_tree "$d"
  done <<< "$1"
}

# kept_selected_states_case <dir> <exit>: kept_helper_case with a top-level .cache/ that the
# default selection keeps and the payload fingerprint leaves out, and the driver's exit code.
kept_selected_states_case() {
  kept_helper_case "$1"
  printf '%s\n' '.cache/' >> "$1/copy/.git/info/exclude"
  mkdir -p "$1/copy/.cache"
  printf 'A\n' > "$1/copy/.cache/x"
  printf '%s\n' "$2" > "$1/exit"
}

# kept_selected_states_run <dir> <want> <dirs-after> <label>: one run; the run's line must be
# <want>, there must then be <dirs-after> preserve directories, and every directory that existed
# before the run must be byte for byte as it was.
kept_selected_states_run() {
  local kc=$1 want=$2 count=$3 label=$4 before trees out
  before=$(kept_preserve_dirs "$kc")
  trees=$(kept_preserve_trees "$before")
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals "$want" "$out" "$label: the run did not progress as expected: $(cat "$kc/stderr")"
  assert_equals "$count" "$(kept_preserve_dirs "$kc" | wc -l | tr -d ' ')" "$label: wrong number of preserve directories: $(kept_preserve_dirs "$kc")"
  assert_equals "$trees" "$(kept_preserve_trees "$before")" "$label: an earlier preserve directory changed"
}

# Main 2007 (R7-1), released route: three selected states of .cache/x with one payload
# fingerprint each keep one preserve directory, in <sha256>, <sha256>.<P16> and <sha256>.<P16>.2;
# a run whose selected state equals an earlier one reuses its directory and builds nothing, and
# the third state is preserved and asks the driver instead of refusing on every retry.
test_kept_copy_helper_each_distinct_selected_state_keeps_one_preserve_on_the_released_route() {
  local tmp kc base third
  tmp=$(fm_test_tmproot kept-helper-states-released)
  kc=$tmp/case
  kept_selected_states_case "$kc" 4
  kept_selected_states_run "$kc" 'rc=1 kept=no calls=1' 1 "kept-helper-states-released-A"
  base=$(kept_preserve_base "$kc")
  assert_equals 'A' "$(cat "$base/files/.cache/x" 2>/dev/null)" "kept-helper-states-released: the first state is not in the first preserve"
  printf 'B\n' > "$kc/copy/.cache/x"
  kept_selected_states_run "$kc" 'rc=1 kept=no calls=2' 2 "kept-helper-states-released-B"
  kept_selected_states_run "$kc" 'rc=1 kept=no calls=3' 2 "kept-helper-states-released-B-again"
  printf 'C\n' > "$kc/copy/.cache/x"
  printf '0\n' > "$kc/exit"
  kept_selected_states_run "$kc" 'rc=0 kept=no calls=4' 3 "kept-helper-states-released-C"
  third=$(kept_preserve_dirs "$kc" | grep -x -F -v "$base" | grep '\.2$')
  case "$third" in "$base".????????????????.2) ;; *) fail "kept-helper-states-released: the third preserve is not <sha256>.<P16>.2: $(kept_preserve_dirs "$kc")" ;; esac
  assert_equals 'C' "$(cat "$third/files/.cache/x" 2>/dev/null)" "kept-helper-states-released: the third state is not in the third preserve"
  rm -rf "$tmp"
  pass "on the released route each distinct selected state keeps one preserve directory in the next free name, an equal state reuses its directory, and no earlier directory changes"
}

# Main 2007 (R7-1), kept route: the record matches while the selected-only .cache/x changes
# twice; each run closes from the record without the driver, the last in <sha256>.<P16>.2, and
# no earlier preserve directory changes.
test_kept_copy_helper_each_distinct_selected_state_keeps_one_preserve_on_the_kept_route() {
  local tmp kc base
  tmp=$(fm_test_tmproot kept-helper-states-kept)
  kc=$tmp/case
  kept_selected_states_case "$kc" 3
  kept_selected_states_run "$kc" 'rc=0 kept=yes calls=1' 1 "kept-helper-states-kept-A"
  base=$(kept_preserve_base "$kc")
  printf 'B\n' > "$kc/copy/.cache/x"
  kept_selected_states_run "$kc" 'rc=0 kept=yes calls=1' 2 "kept-helper-states-kept-B"
  printf 'C\n' > "$kc/copy/.cache/x"
  kept_selected_states_run "$kc" 'rc=0 kept=yes calls=1' 3 "kept-helper-states-kept-C"
  case "$(kept_preserve_dirs "$kc" | grep '\.2$')" in "$base".????????????????.2) ;; *) fail "kept-helper-states-kept: the third preserve is not <sha256>.<P16>.2: $(kept_preserve_dirs "$kc")" ;; esac
  assert_equals 'C' "$(cat "$(kept_preserve_dirs "$kc" | grep '\.2$')/files/.cache/x" 2>/dev/null)" "kept-helper-states-kept: the third state is not in the third preserve"
  assert_equals "$(kept_preserve_dirs "$kc" | grep '\.2$')" "$(sed -n 's/^preserve=//p' "$(find "$kc/data/copy-sweep/retained" -type f | head -n 1)")" "kept-helper-states-kept: the record does not name the preserve that holds the copy"
  rm -rf "$tmp"
  pass "on the kept route each distinct selected state keeps one preserve directory in the next free name and the task closes from its record without the driver"
}

# Main 2056: the entry proof's plan call (PR 366) and the kept route. For an own locked copy, an
# allowed plan whose disposition is archive_then_retain_tree (the real driver's answer for a tree
# with unique ignored files) is not an entry refusal: the copy goes on to the kept route and
# closes. Every other plan refusal still refuses at entry: not allowed, a non-zero exit with the
# keep-tree answer, no verdict. A copy whose record still matches asks the driver nothing, not
# even a plan.
test_kept_copy_helper_the_entry_plan_lets_a_kept_own_copy_through_and_a_matching_record_skips_it() {
  local tmp kc out shape copy
  tmp=$(fm_test_tmproot kept-helper-plan)
  for shape in keep-tree not-allowed keep-tree-nonzero no-verdict allowed matching; do
    kc=$tmp/$shape
    kept_helper_case "$kc"
    case "$shape" in
      not-allowed) printf '%s' '{"allowed": false, "reason": "cleanup_policy_not_allowed"}' > "$kc/plan-answer"; echo 3 > "$kc/plan-exit" ;;
      keep-tree-nonzero) echo 3 > "$kc/plan-exit" ;;
      no-verdict) printf '%s' 'no verdict here' > "$kc/plan-answer" ;;
      allowed) printf '%s' '{"allowed": true}' > "$kc/plan-answer" ;;
      matching)
        out=$(kept_helper_dispose "$kc" 1)
        assert_equals 'rc=0 kept=yes calls=1' "$out" "kept-helper-plan-matching: the first close failed: $(cat "$kc/stderr")"
        ;;
    esac
    copy=$(cd "$kc/copy" && pwd -P)
    out=$(KC=$kc ROOT=$ROOT COPY=$copy bash -c "$(kept_helper_env)"'
TEARDOWN_NESTED_COPIES=("$COPY")
mkdir -p "$KC/slot"
TEARDOWN_RETURN_SLOT=$KC/slot
TEARDOWN_FOREIGN_PROCS=()
teardown_foreign_copy_unowned() { return 0; }
prove=0; teardown_own_locked_copies_prove 2>>"$KC/stderr" || prove=$?
dispose=-
if [ "$prove" = 0 ]; then dispose=0; teardown_own_copy_dispose "$KC/slot" "$COPY" 2>>"$KC/stderr" || dispose=$?; fi
kept=no; ! teardown_copy_retained "$COPY" || kept=yes
printf "prove=%s dispose=%s kept=%s calls=%s plans=%s\n" "$prove" "$dispose" "$kept" "$(cat "$KC/calls" 2>/dev/null || echo 0)" "$(if [ -f "$KC/plan-calls" ]; then wc -l < "$KC/plan-calls" | tr -d " "; else echo 0; fi)"
')
    [ -n "${FM_RETAINED_EVIDENCE:-}" ] && printf '%s | case=%s | %s\n' "${FUNCNAME[0]}" "$shape" "$out" >> "$FM_RETAINED_EVIDENCE"
    case "$shape" in
      keep-tree) assert_equals 'prove=0 dispose=0 kept=yes calls=1 plans=1' "$out" "kept-helper-plan-keep-tree: an own copy the plan says the driver keeps must reach the kept route and close: $(cat "$kc/stderr")" ;;
      allowed) assert_equals 'prove=0 dispose=0 kept=yes calls=1 plans=1' "$out" "kept-helper-plan-allowed: the allowed plan must go on: $(cat "$kc/stderr")" ;;
      matching) assert_equals 'prove=0 dispose=0 kept=yes calls=1 plans=0' "$out" "kept-helper-plan-matching: a copy whose record matches asked the driver for a plan: $(cat "$kc/stderr")" ;;
      *)
        assert_equals 'prove=1 dispose=- kept=no calls=0 plans=1' "$out" "kept-helper-plan-$shape: the plan refusal must refuse at entry: $(cat "$kc/stderr")"
        assert_grep "would not release it" "$kc/stderr" "kept-helper-plan-$shape: the entry refusal does not name the plan"
        ;;
    esac
  done
  rm -rf "$tmp"
  pass "an own locked copy whose plan keeps the tree reaches the kept route and closes, every other plan refusal refuses at entry, and a matching record asks for no plan"
}

# Item 3 (C2 post-driver, Main 006): when the copy's record cannot be written, the close refuses
# and a refusal record names the copy, its state and the cause in data/<task>/closeout-refused/;
# every unchanged retry adds no driver call; once the record can be written the next run asks
# once (P2), closes and deletes the refusal record. Before the driver the record folder is probed
# first, so that run asks nothing; after the driver, a failed write keeps the answer in the
# refusal record.
test_kept_copy_helper_a_record_that_cannot_be_written_leaves_a_refusal_record() {
  local tmp kc out shape rdir refused
  [ "$(id -u)" != 0 ] || { pass "skipped as root: a permission bit does not stop root"; return 0; }
  tmp=$(fm_test_tmproot kept-helper-refused)
  for shape in before-driver after-driver; do
    kc=$tmp/$shape
    kept_helper_case "$kc"
    rdir=$kc/data/copy-sweep/retained
    mkdir -p "$rdir"
    refused=$kc/data/task-x1/closeout-refused/$(printf '%s' "$(cd "$kc/copy" && pwd -P)" | shasum -a 256 | awk '{print $1}')
    case "$shape" in
      before-driver)
        chmod 555 "$rdir"
        out=$(kept_helper_dispose "$kc" 2)
        assert_equals $'rc=1 kept=no calls=0\nrc=1 kept=no calls=0' "$out" "kept-helper-refused-$shape: the driver was asked while the record could not be written: $(cat "$kc/stderr")"
        ;;
      after-driver)
        # The stand-in takes the folder's write bit away after its answer, as a disk that fills does.
        printf 'chmod 555 "%s"\n' "$rdir" > "$kc/after"
        out=$(kept_helper_dispose "$kc" 1)
        rm -f "$kc/after"
        out=$out$'\n'$(kept_helper_dispose "$kc" 1)
        assert_equals $'rc=1 kept=no calls=1\nrc=1 kept=no calls=1' "$out" "kept-helper-refused-$shape: an unchanged retry asked the driver again: $(cat "$kc/stderr")"
        assert_grep 'answer-base64=' "$refused" "kept-helper-refused-$shape: the refusal record does not hold the driver's answer"
        ;;
    esac
    assert_present "$refused" "kept-helper-refused-$shape: no refusal record was written"
    assert_grep "copy=$(cd "$kc/copy" && pwd -P)" "$refused" "kept-helper-refused-$shape: the refusal record does not name the copy"
    assert_grep 'cause=' "$refused" "kept-helper-refused-$shape: the refusal record names no cause"
    assert_grep 'payload-sha256=' "$refused" "kept-helper-refused-$shape: the refusal record holds no payload fingerprint"
    assert_grep 'REFUSED' "$kc/stderr" "kept-helper-refused-$shape: the refusal printed no cause line"
    chmod 755 "$rdir"
    out=$(kept_helper_dispose "$kc" 2)
    case "$shape" in
      before-driver) assert_equals $'rc=0 kept=yes calls=1\nrc=0 kept=yes calls=1' "$out" "kept-helper-refused-$shape: once writable the next run must ask once and close: $(cat "$kc/stderr")" ;;
      after-driver) assert_equals $'rc=0 kept=yes calls=2\nrc=0 kept=yes calls=2' "$out" "kept-helper-refused-$shape: once writable the next run must ask once more (P2) and close: $(cat "$kc/stderr")" ;;
    esac
    assert_absent "$refused" "kept-helper-refused-$shape: the refusal record outlived its cause"
  done
  rm -rf "$tmp"
  pass "a kept copy whose record cannot be written refuses with a durable refusal record, unchanged retries ask the driver nothing, and once writable the next run asks once, closes and deletes the refusal record"
}

# Item 4 (C3 (c), C2 post-driver): every path the driver names is judged as it wrote it and its
# bytes are checked against the copy in the task's preserve. The first or the second of two
# named paths differing in the preserve, a selected-only file changed after it was preserved,
# and a preserved selected file removed after it was verified each refuse with the task kept;
# a named path the preserve lacks is copied in, checked and closes. Each name that is not an
# object inside the copy refuses, recorded (unchanged retries ask nothing); an in-copy link, a
# link to the copy's root and a real directory named with a trailing slash close.
test_kept_copy_helper_every_driver_named_path_is_judged_as_written_and_checked_against_the_copy() {
  local tmp kc out shape json count want base
  tmp=$(fm_test_tmproot kept-helper-named)
  for shape in first-differs second-differs selected-changed selected-removed lacking \
      absolute dotdot empty-component dot dir-symlink link-outside link-dangling link-slash file-slash only-slashes \
      in-copy-link root-link dir-slash; do
    kc=$tmp/$shape
    kept_helper_case "$kc"
    printf 'two\n' > "$kc/copy/.claude/channel-outbox/b.jsonl"
    base=$(kept_preserve_base "$kc")
    json='[".claude/channel-outbox/a.jsonl", ".claude/channel-outbox/b.jsonl"]' count=2 want=refuse
    case "$shape" in
      first-differs) printf 'mkdir -p "%s/.claude/channel-outbox" && printf "different\\n" > "%s/.claude/channel-outbox/a.jsonl"\n' "$base/files" "$base/files" > "$kc/after" ;;
      second-differs) printf 'mkdir -p "%s/.claude/channel-outbox" && printf "different\\n" > "%s/.claude/channel-outbox/b.jsonl"\n' "$base/files" "$base/files" > "$kc/after" ;;
      selected-changed) printf 'printf "changed\\n" > "%s/notes/unique.dat"\n' "$kc/copy" > "$kc/after-preserve" ;;
      selected-removed) printf 'rm -f "%s/notes/unique.dat"\n' "$base/files" > "$kc/after" ;;
      lacking)
        # .cache is in the regenerable class, so the preserve does not select it before the
        # driver names it; the named file is copied in and checked.
        mkdir -p "$kc/copy/.cache"; printf 'blob\n' > "$kc/copy/.cache/blob"
        printf '%s\n' '.cache/' >> "$kc/copy/.git/info/exclude"
        json='[".claude/channel-outbox/a.jsonl", ".cache/blob"]' want=close
        ;;
      absolute) json='["/etc/hosts", ".claude/channel-outbox/b.jsonl"]' ;;
      dotdot) json='[".claude/channel-outbox/a.jsonl", ".claude/../outside.dat"]' ;;
      empty-component) json='[".claude//channel-outbox/a.jsonl", ".claude/channel-outbox/b.jsonl"]' ;;
      dot) json='["./.claude/channel-outbox/a.jsonl", ".claude/channel-outbox/b.jsonl"]' ;;
      dir-symlink) ln -s channel-outbox "$kc/copy/.claude/via"; json='[".claude/via/a.jsonl", ".claude/channel-outbox/b.jsonl"]' ;;
      link-outside) ln -s /etc "$kc/copy/.claude/out"; json='[".claude/out", ".claude/channel-outbox/b.jsonl"]' ;;
      link-dangling) ln -s missing.jsonl "$kc/copy/.claude/dang"; json='[".claude/dang", ".claude/channel-outbox/b.jsonl"]' ;;
      link-slash) ln -s channel-outbox "$kc/copy/.claude/dl"; json='[".claude/dl/", ".claude/channel-outbox/b.jsonl"]' ;;
      file-slash) json='[".claude/channel-outbox/a.jsonl/", ".claude/channel-outbox/b.jsonl"]' ;;
      only-slashes) json='["///", ".claude/channel-outbox/b.jsonl"]' ;;
      in-copy-link) ln -s channel-outbox/a.jsonl "$kc/copy/.claude/inl"; json='[".claude/inl", ".claude/channel-outbox/b.jsonl"]' want=close ;;
      root-link) ln -s .. "$kc/copy/.claude/root"; json='[".claude/root", ".claude/channel-outbox/b.jsonl"]' want=close ;;
      dir-slash) json='[".claude/channel-outbox/"]' count=1 want=close ;;
    esac
    kept_helper_answer "$kc" "$json" "$count"
    out=$(kept_helper_dispose "$kc" 2)
    case "$want" in
      close)
        assert_equals $'rc=0 kept=yes calls=1\nrc=0 kept=yes calls=1' "$out" "kept-helper-named-$shape: the case must close: $(cat "$kc/stderr")"
        [ "$shape" != lacking ] || assert_equals 'blob' "$(cat "$base/files/.cache/blob" 2>/dev/null)" "kept-helper-named-lacking: the named file the preserve lacked was not copied in"
        ;;
      refuse)
        case "$shape" in
          selected-changed) assert_equals 'rc=1 kept=no calls=0' "$(printf '%s\n' "$out" | head -n 1)" "kept-helper-named-$shape: a file changed after it was preserved must refuse before the driver: $(cat "$kc/stderr")" ;;
          first-differs|second-differs|selected-removed) assert_equals 'rc=1 kept=no calls=1' "$(printf '%s\n' "$out" | head -n 1)" "kept-helper-named-$shape: the case must refuse after the driver: $(cat "$kc/stderr")" ;;
          *) assert_equals $'rc=1 kept=no calls=1\nrc=1 kept=no calls=1' "$out" "kept-helper-named-$shape: the name must refuse, recorded, and the retry ask nothing: $(cat "$kc/stderr")" ;;
        esac
        assert_grep 'REFUSED' "$kc/stderr" "kept-helper-named-$shape: the refusal printed no cause"
        assert_present "$kc/copy/.claude/channel-outbox/a.jsonl" "kept-helper-named-$shape: the copy lost a file"
        ;;
    esac
  done
  rm -rf "$tmp"
  pass "every driver-named path is judged as written and checked against the copy: mismatches, late changes, lost preserved files and names that are not objects inside the copy refuse, a lacking named file is copied in, and in-copy links and a trailing-slash directory close"
}

# Item 5 (C9 (a), F2): on the released route, a file changed after it was preserved refuses
# before the driver (no call, the copy stays) and the next run preserves it again; the unchanged
# control is released with the preserve holding its bytes; and a preserve that loses bytes while
# the driver releases the copy is caught after the release, the task not closed.
test_kept_copy_helper_a_file_changed_after_it_was_preserved_is_never_released_unpreserved() {
  local tmp kc out shape base
  tmp=$(fm_test_tmproot kept-helper-release)
  for shape in changed unchanged preserve-lost; do
    kc=$tmp/$shape
    kept_helper_case "$kc"
    printf '0\n' > "$kc/exit"
    base=$(kept_preserve_base "$kc")
    case "$shape" in
      changed) printf 'printf "new source\\n" > "%s/notes/unique.dat"\n' "$kc/copy" > "$kc/after-preserve" ;;
      preserve-lost) printf 'printf "lost\\n" > "%s/notes/unique.dat"\n' "$base/files" > "$kc/after" ;;
    esac
    out=$(kept_helper_dispose "$kc" 1)
    case "$shape" in
      changed)
        assert_equals 'rc=1 kept=no calls=0' "$out" "kept-helper-release-changed: a file changed after it was preserved reached the driver: $(cat "$kc/stderr")"
        assert_equals 'new source' "$(cat "$kc/copy/notes/unique.dat")" "kept-helper-release-changed: the copy's current bytes are gone"
        rm -f "$kc/after-preserve"
        out=$(kept_helper_dispose "$kc" 1)
        assert_equals 'rc=0 kept=no calls=1' "$out" "kept-helper-release-changed: the next run did not preserve and release: $(cat "$kc/stderr")"
        grep -R -q -F 'new source' "$kc/data/task-x1/nested-copy-preserved" || fail "kept-helper-release-changed: the current bytes were not preserved before the release"
        ;;
      unchanged)
        assert_equals 'rc=0 kept=no calls=1' "$out" "kept-helper-release-unchanged: the control was not released: $(cat "$kc/stderr")"
        assert_equals 'only here' "$(cat "$base/files/notes/unique.dat")" "kept-helper-release-unchanged: the preserve does not hold the released bytes"
        ;;
      preserve-lost)
        assert_equals 'rc=1 kept=no calls=1' "$out" "kept-helper-release-preserve-lost: a release whose preserve lost bytes closed: $(cat "$kc/stderr")"
        assert_grep 'no longer holds' "$kc/stderr" "kept-helper-release-preserve-lost: the refusal does not name the preserve"
        ;;
    esac
  done
  rm -rf "$tmp"
  pass "a file changed after it was preserved is never released unpreserved: it refuses before the driver and is preserved by the next run, the unchanged copy is released with its bytes held, and a preserve that loses bytes during the release is caught"
}

# F10: a root ignored file named like one of the preserve's own files (copy-path, SHA256SUMS) is
# preserved byte for byte and the kept copy closes; its preserve holds the payload in files/ and
# its meta/SHA256SUMS lists every preserved file there. Every copy uses that layout (PR 366).
test_kept_copy_helper_root_files_named_like_the_preserves_own_files_are_preserved() {
  local tmp kc out base
  tmp=$(fm_test_tmproot kept-helper-reserved)
  kc=$tmp/reserved
  kept_helper_case "$kc"
  printf '%s\n' '/SHA256SUMS' '/copy-path' >> "$kc/copy/.git/info/exclude"
  printf 'the project'"'"'s own sums\n' > "$kc/copy/SHA256SUMS"
  printf 'the project'"'"'s own copy-path\n' > "$kc/copy/copy-path"
  out=$(kept_helper_dispose "$kc" 2)
  assert_equals $'rc=0 kept=yes calls=1\nrc=0 kept=yes calls=1' "$out" "kept-helper-reserved: root files named like the preserve's own files must close: $(cat "$kc/stderr")"
  base=$(kept_preserve_base "$kc")
  assert_equals "the project's own sums" "$(cat "$base/files/SHA256SUMS" 2>/dev/null)" "kept-helper-reserved: SHA256SUMS of the copy is not preserved byte for byte"
  assert_equals "the project's own copy-path" "$(cat "$base/files/copy-path" 2>/dev/null)" "kept-helper-reserved: copy-path of the copy is not preserved byte for byte"
  assert_equals "$(cd "$kc/copy" && pwd -P)" "$(cat "$base/meta/copy-path")" "kept-helper-reserved: the preserve's own copy-path does not name the copy"
  (cd "$base/files" && shasum -a 256 -c ../meta/SHA256SUMS >/dev/null 2>&1) || fail "kept-helper-reserved: the preserve's SHA256SUMS does not check: $(cat "$base/meta/SHA256SUMS")"
  assert_grep '  SHA256SUMS' "$base/meta/SHA256SUMS" "kept-helper-reserved: SHA256SUMS does not list the payload's SHA256SUMS"
  kc=$tmp/ordinary
  kept_helper_case "$kc"
  out=$(kept_helper_dispose "$kc" 1)
  assert_equals 'rc=0 kept=yes calls=1' "$out" "kept-helper-reserved-ordinary: the control did not close: $(cat "$kc/stderr")"
  base=$(kept_preserve_base "$kc")
  assert_equals 'only here' "$(cat "$base/files/notes/unique.dat" 2>/dev/null)" "kept-helper-reserved-ordinary: an ordinary copy's preserve does not hold its file in files/"
  assert_grep '  notes/unique.dat' "$base/meta/SHA256SUMS" "kept-helper-reserved-ordinary: meta/SHA256SUMS does not list the preserved file"
  rm -rf "$tmp"
  pass "root files named copy-path and SHA256SUMS are preserved byte for byte in files/ and the kept copy closes, and an ordinary copy uses the same files/ and meta/ layout"
}

teardown_test_cases=(
test_kept_copy_helper_a_valid_answer_is_recorded_once_and_judged_again_without_the_driver
test_kept_copy_helper_an_invalid_kept_answer_is_recorded_and_never_asked_again
test_kept_copy_helper_the_driver_is_asked_only_when_its_answer_can_be_recorded
test_kept_copy_helper_a_refused_kept_copy_is_judged_again_from_its_record
test_kept_copy_helper_the_retire_step_leaves_a_matching_kept_copy_out
test_kept_copy_helper_the_proof_queues_no_signal_for_a_matching_kept_copy
test_kept_copy_helper_a_receipt_that_is_not_a_regular_file_still_holds_the_copy
test_kept_copy_helper_a_retry_of_a_closed_task_says_it_is_already_closed
test_kept_copy_helper_a_changed_copy_is_preserved_beside_its_earlier_preserve_which_is_never_replaced
test_kept_copy_helper_a_copy_with_nothing_selected_keeps_one_preserve_across_retries
test_kept_copy_helper_each_distinct_selected_state_keeps_one_preserve_on_the_released_route
test_kept_copy_helper_each_distinct_selected_state_keeps_one_preserve_on_the_kept_route
test_kept_copy_helper_the_entry_plan_lets_a_kept_own_copy_through_and_a_matching_record_skips_it
test_kept_copy_helper_a_record_that_cannot_be_written_leaves_a_refusal_record
test_kept_copy_helper_every_driver_named_path_is_judged_as_written_and_checked_against_the_copy
test_kept_copy_helper_a_file_changed_after_it_was_preserved_is_never_released_unpreserved
test_kept_copy_helper_root_files_named_like_the_preserves_own_files_are_preserved
)

set -e
fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
