#!/usr/bin/env bash
# Record-less teardown --copy tests (fm-teardown-by-path-audit).
set -u

# shellcheck source=tests/fm-teardown-by-path-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-by-path-helpers.sh"

# An unreadable projects folder is not an empty one: a gone copy with an audit line is not reported done
# while the folder that lists the clones cannot be read. A link to nothing is unreadable for any user; a
# listing that fails is made by a ls that fails for that folder.
test_by_path_refuses_a_gone_copy_when_the_projects_folder_cannot_be_read() {
  local shape case_dir rc
  for shape in dangling-link listing-fails; do
    make_by_path_case "by-path-projects-$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-projects-$shape: the removal that leaves the audit line must succeed: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "by-path-projects-$shape: the copy was not removed"
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-projects-$shape: with a readable folder a finished removal is reported: $(cat "$case_dir/stderr")"
    assert_grep 'is already gone, and this run removed nothing' "$case_dir/stderr" "by-path-projects-$shape: no finished-removal message with a readable folder"
    case "$shape" in
      dangling-link)
        rm -rf "$BP_HOME/projects"
        ln -s "$case_dir/no-such-folder" "$BP_HOME/projects" ;;
      listing-fails)
        cat > "$case_dir/fakebin/ls" <<SH
#!/usr/bin/env bash
for last; do :; done
if [ "\$last" = "$BP_HOME/projects" ]; then echo 'ls: cannot read the folder' >&2; exit 1; fi
exec /bin/ls "\$@"
SH
        chmod +x "$case_dir/fakebin/ls" ;;
    esac
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-projects-$shape: a gone copy must not be reported done while the projects folder cannot be read: $(cat "$case_dir/stderr")"
    assert_grep 'could not be read' "$case_dir/stderr" "by-path-projects-$shape: the refusal does not say the folder could not be read"
    if grep -Fq 'already gone' "$case_dir/stderr"; then fail "by-path-projects-$shape: a gone copy was reported done"; fi
    assert_equals 1 "$(wc -l < "$case_dir/data/record-less-copy-removals.log" | tr -d ' ')" "by-path-projects-$shape: the refused rerun changed the audit record"
  done
  pass 'teardown --copy does not report a gone copy done while the projects folder cannot be read'
}
# A bare repository whose every file the copy's own repository tracks and holds unmodified is landed
# content (a fixture) and does not count as another repository; with one untracked ref, one untracked
# object or one modified file, or when git cannot be read about it, it counts and the run refuses. The
# fixture sits under ignored .claude, force-added, so the clean proof does not see an untracked file
# there and only the scan can. The same scan serves the ordinary held close
# (tests/fm-teardown-cleanup.test.sh).
test_by_path_counts_a_bare_repository_only_when_git_does_not_hold_it_landed() {
  local shape case_dir rc nested head
  for shape in tracked-clean untracked-ref untracked-object modified-file unreadable; do
    make_by_path_case "by-path-bare-tracked-$shape"
    case_dir=$BP_CASE
    printf '%s\n' .claude/ >> "$(git -C "$BP_CLONE" rev-parse --path-format=absolute --git-path info/exclude)"
    nested=$BP_COPY/.claude/fixtures/repo.git
    mkdir -p "${nested%/*}"
    git clone -q --bare "$case_dir/project" "$nested" || fail "by-path-bare-tracked-$shape: cannot create the bare fixture"
    git -C "$BP_COPY" add -f .claude/fixtures/repo.git
    git -C "$BP_COPY" commit -qm 'track a bare fixture repository'
    git -C "$BP_COPY" push -q origin HEAD:main || fail "by-path-bare-tracked-$shape: cannot land the fixture commit on origin"
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    head=$(git --git-dir="$nested" rev-parse HEAD)
    case "$shape" in
      untracked-ref) printf '%s\n' "$head" > "$nested/refs/heads/untracked-ref" ;;
      untracked-object) printf 'an object nothing tracks\n' | git --git-dir="$nested" hash-object -w --stdin >/dev/null ;;
      modified-file) printf 'changed after it was committed\n' >> "$nested/description" ;;
      unreadable)
        cat > "$case_dir/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" --ignored=traditional "*) echo 'fatal: cannot read the status' >&2; exit 128 ;; esac
exec "$REAL_GIT_FOR_TEST" "\$@"
SH
        chmod +x "$case_dir/fakebin/git" ;;
    esac
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$shape" = tracked-clean ]; then
      expect_code 0 "$rc" "by-path-bare-tracked-$shape: a tracked, clean bare fixture must not stop the removal: $(cat "$case_dir/stderr")"
      assert_absent "$BP_COPY" "by-path-bare-tracked-$shape: the copy was not removed"
    else
      expect_code 1 "$rc" "by-path-bare-tracked-$shape: a bare repository git does not hold landed must refuse: $(cat "$case_dir/stderr")"
      git --git-dir="$nested" cat-file -e "$head" || fail "by-path-bare-tracked-$shape: the bare repository lost its commit"
      case "$shape" in
        untracked-ref | untracked-object | unreadable)
          assert_grep "$nested" "$case_dir/stderr" "by-path-bare-tracked-$shape: the refusal does not name the bare repository" ;;
      esac
      by_path_assert_untouched "$case_dir" "by-path-bare-tracked-$shape"
    fi
  done
  pass 'teardown --copy ignores a tracked, clean bare fixture and refuses one with an untracked ref, an untracked object, a modified file or an unreadable status'
}
# A process that begins holding the copy after the first holder scan has returned and before the
# removal. The proofs the mode reuses read working directories again (pids_with_cwd_under), so a
# late cwd is refused by them; a late open file is refused only by the holder scan that runs again
# immediately before the audit line and the removal. A gated fake lsof starts the holder at that
# exact point: the first full scan answers truly, and only then does the holder start.
test_by_path_refuses_a_holder_that_starts_after_the_first_scan() {
  local shape case_dir rc pid
  for shape in open-file cwd; do
    make_by_path_case "by-path-late-$shape"
    case_dir=$BP_CASE
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
# Only the gated run carries BP_LATE_DIR; the rerun after the holder stops scans truly.
if [ "${1:-}" = -nP ] && [ -n "${BP_LATE_DIR:-}" ] && [ ! -e "$BP_LATE_DIR/first-scan-done" ]; then
  : > "$BP_LATE_DIR/first-scan-done"
  out=$("$REAL_LSOF_FOR_TEST" "$@"); rc=$?
  if [ "$BP_LATE_SHAPE" = open-file ]; then
    bash -c 'exec 3< "$1" && echo $$ > "$2" && exec sleep 300' bash "$BP_LATE_COPY/.git" "$BP_LATE_DIR/late.pid" >/dev/null 2>&1 </dev/null &
  else
    (cd "$BP_LATE_COPY" && exec bash -c 'echo $$ > "$1" && exec sleep 300' bash "$BP_LATE_DIR/late.pid") >/dev/null 2>&1 </dev/null &
  fi
  # The holder writes its pid or exits, so the wait ends either way.
  until [ -s "$BP_LATE_DIR/late.pid" ]; do kill -0 "$!" 2>/dev/null || break; sleep 0.05; done
  printf '%s\n' "$out"
  exit "$rc"
fi
exec "$REAL_LSOF_FOR_TEST" "$@"
SH
    chmod +x "$case_dir/fakebin/lsof"
    rc=0
    BP_LATE_SHAPE=$shape BP_LATE_DIR=$case_dir BP_LATE_COPY=$BP_COPY \
      run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    [ -s "$case_dir/late.pid" ] || fail "by-path-late-$shape: the gated lsof never started the late holder"
    pid=$(cat "$case_dir/late.pid")
    teardown_fixture_track "$pid"
    assert_present "$case_dir/first-scan-done" "by-path-late-$shape: the first scan did not run"
    expect_code 1 "$rc" "by-path-late-$shape: a holder that started after the first scan must still refuse: $(cat "$case_dir/stderr")"
    if [ "$shape" = open-file ]; then
      assert_grep "is in use: process $pid " "$case_dir/stderr" "by-path-late-$shape: the repeated scan did not name the late holder"
    else
      assert_grep 'rule=process-cwd-owner' "$case_dir/stderr" "by-path-late-$shape: the reused proof did not refuse the late cwd"
    fi
    by_path_assert_untouched "$case_dir" "by-path-late-$shape"
    kill -0 "$pid" 2>/dev/null || fail "by-path-late-$shape: the run signalled the late holder"
    teardown_fixture_stop "$pid"
    rc=0
    run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "by-path-late-$shape: the copy must go once the late holder is gone: $(cat "$case_dir/stderr")"
    assert_absent "$BP_COPY" "by-path-late-$shape: the idle copy was not removed"
  done
  pass 'teardown --copy refuses a holder that starts after the first scan: a late cwd by the reused proof, a late open file by the scan repeated before the removal'
}
# lsof prints a backslash as \\ and, under a C locale, every non-ASCII byte as \xNN, so a holder of a copy
# whose path holds both is matched only once its name is decoded. The open-file shape is caught by the holder
# scan; the cwd shape is hidden from that scan by a filtering lsof, so only the reused cwd proof
# (pids_with_cwd_under) can catch it.
test_by_path_matches_a_holder_whose_path_lsof_escapes() {
  local shape case_dir rc pid moved
  for shape in open-file cwd; do
    make_by_path_case "by-path-escaped-$shape"
    case_dir=$BP_CASE
    moved="${BP_COPY%/*}/Jos$(printf '\303\251') a\\b"
    git -C "$BP_CLONE" worktree move "$BP_COPY" "$moved" || fail "by-path-escaped-$shape: cannot move the copy to an escaped name"
    BP_COPY=$(cd "$moved" && pwd -P)
    BP_HEAD=$(git -C "$BP_COPY" rev-parse HEAD)
    if [ "$shape" = open-file ]; then
      bash -c 'exec 3< "$1"; echo $$ > "$2"; exec sleep 300' bash "$BP_COPY/.git" "$case_dir/holder.pid" >/dev/null 2>&1 </dev/null &
    else
      (cd "$BP_COPY" && exec bash -c 'echo $$ > "$1"; exec sleep 300' bash "$case_dir/holder.pid") >/dev/null 2>&1 </dev/null &
      cat > "$case_dir/fakebin/lsof" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = -nP ] || exec "$REAL_LSOF_FOR_TEST" "$@"
"$REAL_LSOF_FOR_TEST" "$@" | awk -v hide="p$(cat "$BP_ESCAPED_PID_FILE")" '/^p/ { skip = ($0 == hide) } !skip'
exit "${PIPESTATUS[0]}"
SH
      chmod +x "$case_dir/fakebin/lsof"
    fi
    fm_test_wait_until --while-alive "$!" --progress-file "$case_dir/holder.pid" -- test -s "$case_dir/holder.pid" || fail "by-path-escaped-$shape: the holder did not start"
    pid=$(cat "$case_dir/holder.pid")
    teardown_fixture_track "$pid"
    rc=0
    LC_ALL=C LANG=C BP_ESCAPED_PID_FILE=$case_dir/holder.pid \
      run_by_path "$case_dir" "$BP_COPY" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "by-path-escaped-$shape: a holder under an escaped name must refuse: $(cat "$case_dir/stderr")"
    if [ "$shape" = open-file ]; then
      assert_grep "is in use: process $pid " "$case_dir/stderr" "by-path-escaped-$shape: the holder scan did not name the holder"
    else
      assert_grep 'rule=process-cwd-owner' "$case_dir/stderr" "by-path-escaped-$shape: the cwd proof did not refuse the holder"
    fi
    by_path_assert_untouched "$case_dir" "by-path-escaped-$shape"
    kill -0 "$pid" 2>/dev/null || fail "by-path-escaped-$shape: the run signalled the holder"
    teardown_fixture_stop "$pid"
  done
  pass 'teardown --copy refuses a holder under a name lsof escapes, through the holder scan and the cwd proof'
}

teardown_test_cases=(
test_by_path_refuses_a_gone_copy_when_the_projects_folder_cannot_be_read
test_by_path_counts_a_bare_repository_only_when_git_does_not_hold_it_landed
test_by_path_refuses_a_holder_that_starts_after_the_first_scan
test_by_path_matches_a_holder_whose_path_lsof_escapes
)
fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
