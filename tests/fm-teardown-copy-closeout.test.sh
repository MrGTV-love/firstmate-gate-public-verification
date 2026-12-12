#!/usr/bin/env bash
# Post-close preservation, bare-repo held-close, skipped-copy window-notice, and
# malformed lease-alias tests for bin/fm-teardown.sh.
# Shared fixtures: tests/fm-teardown-helpers.sh.
# Usage: bash tests/fm-teardown-copy-closeout.test.sh [test_function_name ...]

set -eu

# shellcheck source=tests/fm-teardown-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-teardown-helpers.sh"

test_typed_preservation_exit_completes_cleanup() {
  local rc exclude route line preserved ownership operation root want
  # A foreign copy that holds ignored bytes is held and never reaches preservation
  # (test_a_foreign_copy_with_only_unique_ignored_files_is_held_and_the_slot_is_not_returned)
  # unless the hold cannot apply to it, as inside the task's own nested copy.
  for ownership in own inside; do
  route=
  dead_launcher_pid
  make_own_locked_copy_case "typed-$ownership-preservation-route" enclosing "$FOREIGN_DEAD_PID"
  if [ "$ownership" = inside ]; then
    git -C "$FOREIGN_CASE/project" worktree add -q -b fm/inner-lane "$FOREIGN_COPY/.claude/worktrees/fc-inner" main
    FOREIGN_COPY=$FOREIGN_COPY/.claude/worktrees/fc-inner
  fi
  exclude=$(git -C "$FOREIGN_COPY" rev-parse --path-format=absolute --git-path info/exclude)
  printf 'unique.dat\n' >> "$exclude"
  printf 'unique retained bytes\n' > "$FOREIGN_COPY/unique.dat"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FOREIGN_CASE/fakebin/cp"
  chmod +x "$FOREIGN_CASE/fakebin/cp"
  run_foreign_teardown rc
  expect_code 1 "$rc" "failed preservation must keep refusing"
  assert_foreign_copy_untouched typed-preservation-route
  assert_equals 'unique retained bytes' "$(cat "$FOREIGN_COPY/unique.dat")" 'unproven ignored bytes changed'
  assert_no_grep 'human-only-exit:' "$FOREIGN_CASE/stderr" 'an unforced run must keep its printed completing command'
  assert_grep 'it was not removed. Restore readable source and writable preservation storage, then run the completing command.' "$FOREIGN_CASE/stderr" \
    'an unforced run lost the guidance that names its completing command'
  jq -es 'length == 1 and .[0].schema == "fm-friction.v1" and .[0].rule_id == "ignored-bytes-preserved" and .[0].exit_kind == "machine" and .[0].execution_kind == "test"' \
    "$FOREIGN_CASE/home/state/friction.jsonl" >/dev/null || fail 'preservation refusal was absent or counted twice'
  while IFS= read -r line; do
    case "$line" in 'completing-command: '*) route=${line#completing-command: } ;; esac
  done < "$FOREIGN_CASE/stderr"
  [ -n "$route" ] || fail 'preservation refusal omitted its executable completing command'
  operation=$(jq -r '.operation_id' "$FOREIGN_CASE/home/state/friction.jsonl")
  case "$route" in
    "FM_FRICTION_OPERATION_ID=$operation FM_FRICTION_EPISODE_ID=$operation "*) ;;
    *) fail "printed route does not carry the refusal's operation and episode: $route" ;;
  esac
  # The route is run as printed from a shell with none of the root overrides, so it must carry the
  # state, data and config folders this run used (the fixture sets all three, none the home default).
  for root in state data config; do
    printf -v want ' FM_%s_OVERRIDE=%q ' "$(printf '%s' "$root" | tr '[:lower:]' '[:upper:]')" "$FOREIGN_CASE/$root"
    case "$route" in *"$want"*) ;; *) fail "printed route does not carry$want: $route" ;; esac
  done
  # While storage is still broken the route is refused again, as another
  # attempt of the same operation that prints the same route.
  run_printed_route "$route" rc
  expect_code 1 "$rc" "printed route must keep refusing while storage is broken: $(cat "$FOREIGN_CASE/completed.stderr")"
  assert_equals "$route" "$(sed -n 's/^completing-command: //p' "$FOREIGN_CASE/completed.stderr")" 'a repeated refusal printed a different route'
  jq -es --arg op "$operation" 'map(.outcome) == ["blocked", "retried", "blocked"] and (map(.operation_id) | unique == [$op])' \
    "$FOREIGN_CASE/home/state/friction.jsonl" >/dev/null || fail 'a refused retry was not one more attempt of the same operation'
  # Restore storage, then execute the printed route through the real teardown graph.
  rm "$FOREIGN_CASE/fakebin/cp"
  run_printed_route "$route" rc
  expect_code 0 "$rc" "printed route failed after storage restored: $(cat "$FOREIGN_CASE/completed.stderr")"
  assert_absent "$FOREIGN_COPY" 'printed route did not retire copy'
  assert_absent "$FOREIGN_CASE/state/task-x1.meta" 'printed route did not close task'
  preserved=$(find "$FOREIGN_CASE/data/task-x1/nested-copy-preserved" -name unique.dat -type f)
  assert_equals 'unique retained bytes' "$(cat "$preserved")" 'completing route lost ignored bytes'
  assert_absent "$FOREIGN_CASE/home/data" 'the printed route wrote under the home data folder, not the one the run used'
  jq -es --arg op "$operation" '
      map(.outcome) == ["blocked", "retried", "blocked", "retried", "retry-succeeded", "completed"]
      and (map(.operation_id) | unique == [$op]) and (map(.episode_id) | unique == [$op])
      and (map(.rule_id) | unique == ["ignored-bytes-preserved"]) and (map(.subject.identity) | unique | length == 1)
      and (map(.event_id) | unique | length == 6) and all(.execution_kind == "test")
      and (.[:4] | all(.elapsed_ms == null)) and (.[4:] | all(.elapsed_ms | type == "number" and . >= 0))' \
    "$FOREIGN_CASE/home/state/friction.jsonl" >/dev/null \
    || fail "a refusal and its successful retry must be one operation ending in retry-succeeded and completed: $(cat "$FOREIGN_CASE/home/state/friction.jsonl")"
  done
  pass 'the typed preservation refusal of an own copy and of a foreign copy inside it retains unique bytes, and its printed command completes cleanup after storage repair as one operation'
}
# A recorded task closed in a home whose state, data and config folders are the home's own defaults
# prints the completing command it always printed, with no root override on it, and that text run
# as printed from a shell with none of the overrides completes the close. The fixture's roots are
# moved into the home so the run's overrides are the defaults; the typed case above runs the same
# refusal with roots that differ and shows each one printed.
test_the_completing_command_of_a_default_home_close_carries_no_root_override() {
  local rc exclude route line root preserved want
  dead_launcher_pid
  make_own_locked_copy_case default-roots-route enclosing "$FOREIGN_DEAD_PID"
  for root in state data config; do
    mkdir -p "$FOREIGN_CASE/home/$root"
    cp -R "$FOREIGN_CASE/$root/." "$FOREIGN_CASE/home/$root/"
    rm -rf "${FOREIGN_CASE:?}/$root"
  done
  FOREIGN_ROOTS_BASE=$FOREIGN_CASE/home
  exclude=$(git -C "$FOREIGN_COPY" rev-parse --path-format=absolute --git-path info/exclude)
  printf 'unique.dat\n' >> "$exclude"
  printf 'unique retained bytes\n' > "$FOREIGN_COPY/unique.dat"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FOREIGN_CASE/fakebin/cp"
  chmod +x "$FOREIGN_CASE/fakebin/cp"
  run_foreign_teardown rc
  expect_code 1 "$rc" "default-roots: failed preservation must keep refusing: $(cat "$FOREIGN_CASE/stderr")"
  assert_present "$FOREIGN_COPY/unique.dat" 'default-roots: the ignored file was lost'
  route=
  while IFS= read -r line; do
    case "$line" in 'completing-command: '*) route=${line#completing-command: } ;; esac
  done < "$FOREIGN_CASE/stderr"
  [ -n "$route" ] || fail 'default-roots: the refusal omitted its completing command'
  route=$(printf '%s\n' "$route" | sed 's/^FM_FRICTION_OPERATION_ID=[^ ]* FM_FRICTION_EPISODE_ID=[^ ]* //')
  printf -v want 'FM_HOME=%q bash %q task-x1' "$FOREIGN_CASE/home" "$ROOT/bin/fm-teardown.sh"
  assert_equals "$want" "$route" 'default-roots: the printed command is not the one printed before roots were carried'
  case "$route" in *OVERRIDE*) fail "default-roots: a default root was printed as an override: $route" ;; esac
  rm "$FOREIGN_CASE/fakebin/cp"
  run_printed_route "$route" rc
  expect_code 0 "$rc" "default-roots: the printed command failed after storage was restored: $(cat "$FOREIGN_CASE/completed.stderr")"
  assert_absent "$FOREIGN_COPY" 'default-roots: the printed command did not retire the copy'
  assert_absent "$FOREIGN_CASE/home/state/task-x1.meta" 'default-roots: the printed command did not close the task'
  preserved=$(find "$FOREIGN_CASE/home/data/task-x1/nested-copy-preserved" -name unique.dat -type f)
  assert_equals 'unique retained bytes' "$(cat "$preserved")" 'default-roots: the printed command lost the ignored bytes'
  unset FOREIGN_ROOTS_BASE
  pass 'the completing command of a default-home close carries no root override and completes the close when run as printed'
}
# A home, state, data and config folder given relative to the directory a run starts in is printed in the
# completing command as the absolute folder it named, so the printed text works from any directory: run from
# another folder with none of the overrides, it completes against the folders the refused run used.
test_the_completing_command_names_the_absolute_roots_of_a_relative_roots_close() {
  local rc exclude route line root want preserved base
  dead_launcher_pid
  make_own_locked_copy_case relative-roots-route enclosing "$FOREIGN_DEAD_PID"
  base=$(cd "$FOREIGN_CASE" && pwd -P)
  exclude=$(git -C "$FOREIGN_COPY" rev-parse --path-format=absolute --git-path info/exclude)
  printf 'unique.dat\n' >> "$exclude"
  printf 'unique retained bytes\n' > "$FOREIGN_COPY/unique.dat"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FOREIGN_CASE/fakebin/cp"
  chmod +x "$FOREIGN_CASE/fakebin/cp"
  FOREIGN_RELATIVE_ROOTS=1
  run_foreign_teardown rc
  unset FOREIGN_RELATIVE_ROOTS
  expect_code 1 "$rc" "relative-roots: failed preservation must keep refusing: $(cat "$FOREIGN_CASE/stderr")"
  route=
  while IFS= read -r line; do
    case "$line" in 'completing-command: '*) route=${line#completing-command: } ;; esac
  done < "$FOREIGN_CASE/stderr"
  [ -n "$route" ] || fail "relative-roots: the refusal omitted its completing command: $(cat "$FOREIGN_CASE/stderr")"
  printf -v want ' FM_HOME=%q ' "$base/home"
  case "$route" in *"$want"*) ;; *) fail "relative-roots: the printed command does not name the absolute home$want: $route" ;; esac
  for root in state data config; do
    printf -v want ' FM_%s_OVERRIDE=%q ' "$(printf '%s' "$root" | tr '[:lower:]' '[:upper:]')" "$base/$root"
    case "$route" in *"$want"*) ;; *) fail "relative-roots: the printed command does not name the absolute folder$want: $route" ;; esac
  done
  case "$route" in *=state\ *|*=data\ *|*=config\ *|*FM_HOME=home\ *) fail "relative-roots: the printed command names a relative folder: $route" ;; esac
  rm "$FOREIGN_CASE/fakebin/cp"
  mkdir -p "$FOREIGN_CASE/elsewhere"
  FOREIGN_REPLAY_DIR=$FOREIGN_CASE/elsewhere
  run_printed_route "$route" rc
  unset FOREIGN_REPLAY_DIR
  expect_code 0 "$rc" "relative-roots: the printed command failed from another folder: $(cat "$FOREIGN_CASE/completed.stderr")"
  assert_absent "$FOREIGN_COPY" 'relative-roots: the printed command did not retire the copy'
  assert_absent "$FOREIGN_CASE/state/task-x1.meta" 'relative-roots: the printed command did not close the task of the refused run'
  preserved=$(find "$FOREIGN_CASE/data/task-x1/nested-copy-preserved" -name unique.dat -type f)
  assert_equals 'unique retained bytes' "$(cat "$preserved")" 'relative-roots: the printed command lost the ignored bytes'
  assert_equals '' "$(ls -A "$FOREIGN_CASE/elsewhere")" 'relative-roots: the printed command wrote into the folder it was run from'
  pass 'a completing command names absolute folders for relative roots and completes the close from another directory'
}
# A bare repository carries no .git entry, so the scan every caller shares (the held close of an
# own nested copy here, teardown --copy in tests/fm-teardown.test.sh) finds it by its HEAD, objects
# and refs together. A commit only that repository holds would go with the copy.
test_a_held_close_refuses_when_an_own_nested_copy_holds_a_bare_repository() {
  local rc second nested commit
  make_own_locked_copy_case held-bare-repo enclosing
  printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$FOREIGN_CASE/state/task-x1.meta"
  add_gh_pr_merged_for_head "$FOREIGN_CASE" "$(git -C "$FOREIGN_CASE/project" rev-parse main)"
  seed_backlog_in_flight "$FOREIGN_CASE"
  second=$FOREIGN_SLOT/.claude/worktrees/fc-two
  git -C "$FOREIGN_CASE/project" worktree add -q -b fm/other-lane "$second" main
  held_foreign_unlanded "$second"
  nested=$FOREIGN_COPY/.claude/backup.git
  mkdir -p "$FOREIGN_COPY/.claude"
  git clone -q --bare "$FOREIGN_CASE/project" "$nested" || fail 'held-bare-repo: cannot create the bare repository'
  commit=$(git --git-dir="$nested" commit-tree 'HEAD^{tree}' -p HEAD -m 'unlanded commit only a bare repository holds') \
    || fail 'held-bare-repo: cannot create the commit'
  git --git-dir="$nested" update-ref refs/heads/unlanded "$commit"
  held_snapshot "$FOREIGN_CASE" "$second"
  run_foreign_teardown rc
  expect_code 1 "$rc" "held-bare-repo: a held close must not remove an own copy that holds a bare repository: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "Git repository $nested inside task task-x1's nested copy $FOREIGN_COPY" "$FOREIGN_CASE/stderr" \
    "held-bare-repo: the refusal did not name the bare repository: $(cat "$FOREIGN_CASE/stderr")"
  assert_grep "nothing was removed" "$FOREIGN_CASE/stderr" 'held-bare-repo: the refusal did not say nothing was removed'
  assert_present "$FOREIGN_COPY" 'held-bare-repo: the own nested copy was removed'
  git --git-dir="$nested" cat-file -e "$commit" || fail 'held-bare-repo: the bare repository lost its commit'
  assert_equals "$commit" "$(git --git-dir="$nested" rev-parse refs/heads/unlanded)" 'held-bare-repo: the bare repository ref moved'
  assert_present "$FOREIGN_CASE/state/task-x1.meta" 'held-bare-repo: the task record was removed'
  held_assert_untouched held-bare-repo "$FOREIGN_CASE" "$second"
  pass 'a held close refuses, with nothing removed, when an own nested copy holds a bare repository'
}
# A bare repository whose every file the enclosing repository tracks and holds unmodified is landed
# content, a fixture, and does not count as another repository: the held close goes ahead. The same
# bare repository with one untracked ref, one untracked object or one modified file counts and the
# close refuses with nothing removed, and so does one whose tracked file was changed behind an index
# flag (assume-unchanged or skip-worktree), which git status does not show. The scan is the one
# teardown --copy uses too (tests/fm-teardown.test.sh).
test_a_held_close_counts_a_bare_repository_only_when_git_does_not_hold_it_landed() {
  local rc shape second nested head
  for shape in tracked-clean untracked-ref untracked-object modified-file assume-unchanged skip-worktree; do
    make_own_locked_copy_case "held-bare-tracked-$shape" enclosing
    printf '%s\n' 'pr=https://github.com/example/repo/pull/7' >> "$FOREIGN_CASE/state/task-x1.meta"
    seed_backlog_in_flight "$FOREIGN_CASE"
    nested=$FOREIGN_COPY/.claude/fixtures/repo.git
    mkdir -p "${nested%/*}"
    git clone -q --bare "$FOREIGN_CASE/project" "$nested" || fail "held-bare-tracked-$shape: cannot create the bare fixture"
    git -C "$FOREIGN_COPY" add -f .claude/fixtures/repo.git
    git -C "$FOREIGN_COPY" -c user.email=t@t -c user.name=t commit -qm 'track a bare fixture repository'
    git -C "$FOREIGN_CASE/project" update-ref refs/heads/main "$(git -C "$FOREIGN_COPY" rev-parse HEAD)"
    add_gh_pr_merged_for_head "$FOREIGN_CASE" "$(git -C "$FOREIGN_COPY" rev-parse HEAD)"
    head=$(git --git-dir="$nested" rev-parse HEAD)
    case "$shape" in
      untracked-ref) printf '%s\n' "$head" > "$nested/refs/heads/untracked-ref" ;;
      untracked-object) printf 'an object nothing tracks\n' | git --git-dir="$nested" hash-object -w --stdin >/dev/null ;;
      modified-file) printf 'changed after it was committed\n' >> "$nested/description" ;;
      assume-unchanged|skip-worktree)
        git -C "$FOREIGN_COPY" update-index "--$shape" .claude/fixtures/repo.git/description
        printf 'changed behind an index flag\n' >> "$nested/description"
        # The fixture bites: git status does not show the edit the flag hides.
        [ -z "$(git -C "$FOREIGN_COPY" status --porcelain=v1 -uall --ignored=traditional -- .claude/fixtures/repo.git)" ] \
          || fail "held-bare-tracked-$shape: git status still shows the flagged edit, so the fixture does not hide it" ;;
    esac
    second=$FOREIGN_SLOT/.claude/worktrees/fc-two
    git -C "$FOREIGN_CASE/project" worktree add -q -b fm/other-lane "$second" main
    held_foreign_unlanded "$second"
    held_snapshot "$FOREIGN_CASE" "$second"
    run_foreign_teardown rc
    if [ "$shape" = tracked-clean ]; then
      expect_code 0 "$rc" "held-bare-tracked-$shape: a tracked, clean bare fixture must not stop a held close: $(cat "$FOREIGN_CASE/stderr")"
      held_assert_closed "held-bare-tracked-$shape"
      assert_absent "$FOREIGN_COPY" "held-bare-tracked-$shape: the own nested copy survived"
    else
      expect_code 1 "$rc" "held-bare-tracked-$shape: a bare repository git does not hold landed must stop a held close: $(cat "$FOREIGN_CASE/stderr")"
      assert_present "$FOREIGN_COPY" "held-bare-tracked-$shape: the own nested copy was removed"
      git --git-dir="$nested" cat-file -e "$head" || fail "held-bare-tracked-$shape: the bare repository lost its commit"
      assert_present "$FOREIGN_CASE/state/task-x1.meta" "held-bare-tracked-$shape: the task record was removed"
      case "$shape" in
        untracked-ref | untracked-object | assume-unchanged | skip-worktree)
          assert_grep "Git repository $nested inside task task-x1's nested copy $FOREIGN_COPY" "$FOREIGN_CASE/stderr" \
            "held-bare-tracked-$shape: the refusal did not name the bare repository: $(cat "$FOREIGN_CASE/stderr")" ;;
      esac
      held_assert_untouched "held-bare-tracked-$shape" "$FOREIGN_CASE" "$second"
    fi
  done
  pass 'a held close ignores a tracked, clean bare fixture and refuses one with an untracked ref, an untracked object, a modified file or an edit an index flag hides'
}

# assert_skipped_notices_claim_nothing <case-dir> <world>: no acquisition-pane note in the run's stderr says a window is
# gone or closed, or that teardown did not establish something.
assert_skipped_notices_claim_nothing() {  # <case-dir> <world>
  local line
  while IFS= read -r line; do
    case "$line" in
      *gone*|*closed*|*'did not establish'*) fail "skipped-notice-$2: a notice claims a window state: $line" ;;
    esac
  done < <(grep -o 'acquisition pane [^)]*)' "$1/stderr")
  grep -q 'acquisition pane [^)]*)' "$1/stderr" || fail "skipped-notice-$2: no acquisition-pane note was printed"
}

# Copies a spawn skipped and left leased (bin/fm-spawn.sh) are released by teardown only when the copy is clean and
# landed, nobody runs in it, and its lease still names this task's holder (the spawn end and
# bin/fm-release-skipped-copies.sh release eligible target-only skips under their own proofs: tests/fm-release-skipped-copies.test.sh).
test_skipped_copies_are_released_only_when_clean_and_landed() {
  local case_dir landed unlanded other busy log rec rc=0 canon
  case_dir=$(make_case skipped-copies)
  write_meta "$case_dir" no-mistakes ship
  mkdir -p "$case_dir/data/task-x1"
  landed="$case_dir/skip-landed" unlanded="$case_dir/skip-unlanded" other="$case_dir/skip-other-holder" busy="$case_dir/skip-busy"
  for dir in "$landed" "$unlanded" "$other" "$busy"; do
    git -C "$case_dir/project" worktree add -q --detach "$dir" main
  done
  printf 'work only in this copy\n' > "$unlanded/only-here.txt"
  git -C "$unlanded" add only-here.txt
  git -C "$unlanded" -c user.email=t@t -c user.name=t commit -q -m 'work only here'
  log="$case_dir/treehouse.log"
  rec="$case_dir/data/task-x1/skipped-copies.tsv"
  : > "$rec"
  : > "$log"
  {
    printf '['
    sep=
    for dir in "$landed" "$unlanded" "$other" "$busy"; do
      canon=$(cd "$dir" && pwd -P)
      holder='firstmate-skipped:task-x1'
      [ "$dir" != "$other" ] || holder='someone-else'
      procs='[]'
      [ "$dir" != "$busy" ] || procs='[{"pid": 1}]'
      printf '%s{"path": "%s", "lease_holder": "%s", "processes": %s}' "$sep" "$canon" "$holder" "$procs"
      sep=,
      # The busy copy's row names the acquisition pane the spawn left open on it (the fifth column).
      if [ "$dir" = "$busy" ]; then
        printf '%s\tdirty_tree\tfirstmate-skipped:task-x1\t1\t@41\n' "$dir" >> "$rec"
      else
        printf '%s\tdirty_tree\tfirstmate-skipped:task-x1\t1\n' "$dir" >> "$rec"
      fi
    done
    printf ']\n'
  } > "$case_dir/pool.json"
  # Two rows the spawn wrote for copies it passed over (another holder's lease): one names the acquisition pane, one is
  # an older four-column row.
  printf '%s\tpassed over\tholder-with-pane\t1\t@42\n%s\tpassed over\tholder-old-row\t1\n' \
    "$case_dir/passed-with-pane" "$case_dir/passed-old-row" >> "$rec"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> '$log'
case "\${1:-}" in status) cat '$case_dir/pool.json' ;; esac
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "skipped-copies: teardown should complete"$'\n'"$(cat "$case_dir/stderr")"
  grep -Fxq "notice: the record row for $case_dir/passed-with-pane names holder 'holder-with-pane', not this task's firstmate-skipped:task-x1 or task-x1; that lease is not this task's, so nothing is returned and the row is left as it is (acquisition pane @42 of the spawn stood in it; teardown does not check that window, so it may still be live)" "$case_dir/stderr" \
    || fail "skipped-copies: the notice for a passed-over row did not name its acquisition pane"$'\n'"$(cat "$case_dir/stderr")"
  grep -Fxq "notice: the record row for $case_dir/passed-old-row names holder 'holder-old-row', not this task's firstmate-skipped:task-x1 or task-x1; that lease is not this task's, so nothing is returned and the row is left as it is" "$case_dir/stderr" \
    || fail "skipped-copies: the notice for a passed-over row without a pane changed"$'\n'"$(cat "$case_dir/stderr")"
  grep -Fxq "$case_dir/passed-with-pane"$'\t'"passed over"$'\t'"holder-with-pane"$'\t'"1"$'\t'"@42" "$rec" \
    || fail "skipped-copies: the passed-over row with a pane was not kept as it was"$'\n'"$(cat "$rec")"
  grep -Fxq "$case_dir/passed-old-row"$'\t'"passed over"$'\t'"holder-old-row"$'\t'"1" "$rec" \
    || fail "skipped-copies: the four-column passed-over row was not kept as it was"$'\n'"$(cat "$rec")"
  ! grep -Fq "return $case_dir/passed-with-pane" "$log" \
    || fail "skipped-copies: the passed-over lease with a pane was returned"$'\n'"$(cat "$log")"
  ! grep -Fq "return $case_dir/passed-old-row" "$log" \
    || fail "skipped-copies: the four-column passed-over lease was returned"$'\n'"$(cat "$log")"
  grep -Fq "process(es) are running inside it (acquisition pane @41 of the spawn stood in it; teardown does not check that window, so it may still be live)" "$case_dir/stderr" \
    || fail "skipped-copies: the refusal for the busy copy did not name its acquisition pane"$'\n'"$(cat "$case_dir/stderr")"
  grep -Fxq "$busy"$'\t'"dirty_tree"$'\t'"firstmate-skipped:task-x1"$'\t'"1"$'\t'"@41" "$rec" \
    || fail "skipped-copies: the busy copy's row lost its acquisition pane"$'\n'"$(cat "$rec")"
  grep -Fxq "$unlanded"$'\t'"dirty_tree"$'\t'"firstmate-skipped:task-x1"$'\t'"1" "$rec" \
    || fail "skipped-copies: a four-column row was not kept as it was"$'\n'"$(cat "$rec")"
  canon=$(cd "$landed" && pwd -P)
  grep -Fq "return $canon --if-lease-holder firstmate-skipped:task-x1" "$log" || fail "skipped-copies: the clean, landed copy was not released"$'\n'"$(cat "$log")"
  for dir in "$unlanded" "$other" "$busy"; do
    canon=$(cd "$dir" && pwd -P)
    ! grep -Fq "return $canon" "$log" || fail "skipped-copies: $dir was released although it is not clean and landed, or not this task's"
  done
  grep -Fq "$unlanded" "$rec" || fail "skipped-copies: the unlanded copy's record was dropped"
  grep -Fq "$busy" "$rec" || fail "skipped-copies: the busy copy's record was dropped"
  ! grep -Fq "$landed" "$rec" || fail "skipped-copies: the released copy's record was kept"
  grep -Fq "release it by hand" "$case_dir/stderr" || fail "skipped-copies: no manual release command was printed for a kept copy"
  pass "teardown releases a skipped copy only when it is clean and landed, idle, and still this task's lease"
}
# The skipped-copy notices name the acquisition pane recorded in each row and make no claim about its window: teardown
# does not check it, so every notice gives the same text in every world and on every backend, and none says the window
# is gone or closed. Four tmux worlds (rows @41 and @42; the task window firstmate:fm-task-x1):
#   gone    - the close succeeds and the pane listing holds @42 but not @41.
#   listed  - the close returns success but the listing still holds @41 and @42.
#   fails   - the close is refused under --force and the window stays listed; its one pane shell is read.
#   noread  - the close succeeds but the pane listing fails.
# One Herdr world: the recorded pane was already gone before teardown and the close attempt fails.
test_a_skipped_copy_notice_claims_the_window_closed_only_when_it_closed() {
  local case_dir rec rc busy canon world note
  note="teardown does not check that window, so it may still be live"
  for world in gone listed fails noread; do
    case_dir=$(make_case "skipped-notice-close-$world")
    write_meta "$case_dir" no-mistakes ship
    mkdir -p "$case_dir/data/task-x1"
    busy="$case_dir/skip-busy"
    git -C "$case_dir/project" worktree add -q --detach "$busy" main
    canon=$(cd "$busy" && pwd -P)
    rec="$case_dir/data/task-x1/skipped-copies.tsv"
    printf '%s\tdirty_tree\tfirstmate-skipped:task-x1\t1\t@41\n%s\tpassed over\tholder-with-pane\t1\t@42\n' \
      "$busy" "$case_dir/passed-with-pane" > "$rec"
    printf '[{"path": "%s", "lease_holder": "firstmate-skipped:task-x1", "processes": [{"pid": 1}]}]\n' "$canon" > "$case_dir/pool.json"
    cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
case "\${1:-}" in status) cat '$case_dir/pool.json' ;; esac
exit 0
SH
    cat > "$case_dir/fakebin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in *'#{pane_pid}'*) printf 'fm-task-x1|%%1|%s\n' "\$(cat '$case_dir/pane-pid')"; exit 0 ;; esac
case "\${1:-}" in
  kill-window) [ "$world" = fails ] && { echo refused >&2; exit 1; } ;;
  list-windows) [ "$world" = fails ] && { printf '%s\n' fm-task-x1; exit 0; } ;;
  list-panes)
    case "$world" in
      listed|fails) printf '%s\n' @41 %7 @42 %8 ;;
      noread) echo 'lost server' >&2; exit 1 ;;
      *) printf '%s\n' @42 %8 ;;
    esac
    exit 0
    ;;
esac
exit 0
SH
    chmod +x "$case_dir/fakebin/treehouse" "$case_dir/fakebin/tmux"
    rc=0
    if [ "$world" = fails ]; then
      run_teardown "$case_dir" --force --drop-file "$FM_TEST_DROP_WORDS" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      expect_code 0 "$rc" "skipped-notice-$world: the forced teardown should complete"$'\n'"$(cat "$case_dir/stderr")"
      assert_grep "could not be closed" "$case_dir/stderr" "skipped-notice-$world: the forced run did not report the failed close"
    else
      run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
      expect_code 0 "$rc" "skipped-notice-$world: teardown should complete"$'\n'"$(cat "$case_dir/stderr")"
    fi
    grep -Fq "process(es) are running inside it (acquisition pane @41 of the spawn stood in it; $note)" "$case_dir/stderr" \
      || fail "skipped-notice-$world: the busy-copy warning for @41 did not say '$note'"$'\n'"$(cat "$case_dir/stderr")"
    grep -Fq "that lease is not this task's, so nothing is returned and the row is left as it is (acquisition pane @42 of the spawn stood in it; $note)" "$case_dir/stderr" \
      || fail "skipped-notice-$world: the passed-over notice for @42 did not say '$note'"$'\n'"$(cat "$case_dir/stderr")"
    assert_skipped_notices_claim_nothing "$case_dir" "$world"
  done

  # Herdr: the recorded pane default:wG:pQ was already gone before teardown, and the close attempt fails.
  world=herdr-gone
  case_dir=$(make_case "skipped-notice-close-$world")
  write_meta "$case_dir" no-mistakes ship
  configure_flat_herdr_teardown_case "$case_dir"
  # shellcheck disable=SC2016 # the sed program matches the stub's literal text, not an expansion here
  sed -i.bak 's/^    : > "\${FM_FAKE_HERDR_CLOSED:?}"$/    echo "close refused" >\&2; exit 1/' "$case_dir/fakebin/herdr"
  rm -f "$case_dir/fakebin/herdr.bak"
  grep -Fq 'close refused' "$case_dir/fakebin/herdr" || fail "skipped-notice-$world: the Herdr stub's close was not made to fail"
  : > "$case_dir/herdr-closed"
  : > "$case_dir/herdr.log"
  mkdir -p "$case_dir/data/task-x1"
  busy="$case_dir/skip-busy"
  git -C "$case_dir/project" worktree add -q --detach "$busy" main
  canon=$(cd "$busy" && pwd -P)
  printf '%s\tdirty_tree\tfirstmate-skipped:task-x1\t1\tdefault:wG:pQ\n' "$busy" > "$case_dir/data/task-x1/skipped-copies.tsv"
  printf '[{"path": "%s", "lease_holder": "firstmate-skipped:task-x1", "processes": [{"pid": 1}]}]\n' "$canon" > "$case_dir/pool.json"
  cat > "$case_dir/fakebin/treehouse" <<SH
#!/usr/bin/env bash
case "\${1:-}" in status) cat '$case_dir/pool.json' ;; esac
exit 0
SH
  chmod +x "$case_dir/fakebin/treehouse"
  rc=0
  FM_FAKE_HERDR_LOG="$case_dir/herdr.log" FM_FAKE_HERDR_CLOSED="$case_dir/herdr-closed" \
    run_teardown "$case_dir" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "skipped-notice-$world: teardown should complete"$'\n'"$(cat "$case_dir/stderr")"
  grep -Fq "process(es) are running inside it (acquisition pane default:wG:pQ of the spawn stood in it; $note)" "$case_dir/stderr" \
    || fail "skipped-notice-$world: the busy-copy warning did not say '$note'"$'\n'"$(cat "$case_dir/stderr")"
  assert_skipped_notices_claim_nothing "$case_dir" "$world"
  pass "every skipped-copy notice says teardown does not check the acquisition window, in every world and on Herdr"
}
test_malformed_lease_alias_refuses_as_invalid() {
  local case_dir pool slot
  case_dir=$(fm_test_tmproot fm-malformed-lease-alias)
  pool="$case_dir/pool"
  slot="$pool/1/repo"
  mkdir -p "$slot"
  cat > "$pool/treehouse-state.json" <<JSON
{
  "worktrees": [
    {"name": "1", "path": "$slot", "leased": true, "lease_holder": "task-a"},
    {"name": "1-alias", "path": "$slot/.", "leased": "yes", "lease_holder": "task-b"}
  ]
}
JSON
  (
    # shellcheck source=bin/fm-task-copy-lib.sh
    . "$ROOT/bin/fm-task-copy-lib.sh"
    FM_TASK_COPY_POOL_STATE_FILE=
    FM_TASK_COPY_POOL_STATE_ENTRIES=
    if fm_task_copy_pool_slot_held "$slot"; then
      printf 'unexpectedly passed as held (state=%s rows=%s)\n' "$FM_TASK_COPY_SLOT_STATE" "$FM_TASK_COPY_SLOT_ROWS" >&2
      exit 1
    fi
    [ "$FM_TASK_COPY_SLOT_STATE" = invalid ] || {
      printf 'expected invalid, got state=%s reason=%s\n' "$FM_TASK_COPY_SLOT_STATE" "$FM_TASK_COPY_SLOT_REASON" >&2
      exit 1
    }
  ) || fail "a valid lease row paired with a malformed <slot>/. alias row must refuse as invalid, never return held"
  pass "a malformed lease alias spelled <slot>/. refuses as invalid instead of bypassing fm_task_copy_pool_slot_held"
}

teardown_test_cases=(
test_typed_preservation_exit_completes_cleanup
test_the_completing_command_of_a_default_home_close_carries_no_root_override
test_the_completing_command_names_the_absolute_roots_of_a_relative_roots_close
test_a_held_close_refuses_when_an_own_nested_copy_holds_a_bare_repository
test_a_held_close_counts_a_bare_repository_only_when_git_does_not_hold_it_landed
test_skipped_copies_are_released_only_when_clean_and_landed
test_a_skipped_copy_notice_claims_the_window_closed_only_when_it_closed
test_malformed_lease_alias_refuses_as_invalid
)

fm_test_run_cases "${teardown_test_cases[@]}" -- "$@"
