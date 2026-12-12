#!/usr/bin/env bash
# Behavioral coverage for bin/fm-copy-sweep.sh: the proof matrix, the report-only
# default, the one-wake byte budget, the load guard and du limits, the lane-home
# view, the release of a creation-locked copy whose launcher is gone through
# Vernant's own closeout driver, and the refusal to force anything.
# Every world is a throwaway directory under a temp root with
# real `git worktree add` copies; no real pool, home, state file or backlog is
# read or written. FM_COPY_SWEEP_BIN points the suite at a mutant of the script
# to prove each assertion can fail.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-copy-sweep)
SWEEP=${FM_COPY_SWEEP_BIN:-$ROOT/bin/fm-copy-sweep.sh}
ORIGINAL_PATH=$PATH
REAL_GIT=$(command -v git)
REAL_RM=$(command -v rm)
GIB=1048576
fm_git_identity

# Sets W, HOMED, TH, SLOT, FAKEBIN for a fresh world: a Firstmate home, a
# Treehouse root with one pool slot whose clone has a local bare origin, and the
# fake tools every case runs against.
# shellcheck source=tests/fm-copy-sweep-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-copy-sweep-helpers.sh"


HELD_NAMES=(dirty unpushed unpushed2 live orphan locked proc)

test_report_lists_every_copy_and_changes_nothing() {
  local first second
  make_matrix report
  take_snapshots before reap "${HELD_NAMES[@]}"
  git -C "$SLOT" worktree list --porcelain > "$W/list-before"
  FAKE_LSOF_CWD="$(copy_path proc)/sub" run_sweep
  [ "$RC" = 0 ] || fail "report failed ($RC): $OUT"
  first=$OUT
  assert_class reap REAPABLE-PROVEN
  assert_class dirty HELD-DIRTY
  assert_class unpushed HELD-UNPUSHED
  assert_class unpushed2 HELD-UNPUSHED
  assert_class live HELD-LIVE-TASK
  assert_class orphan ORPHAN-NO-RECORD
  assert_class locked HELD-LOCKED
  assert_class proc HELD-LIVE-TASK
  assert_contains "$OUT" "task live-task's active record names it as its worktree" "report did not name the live record"
  assert_contains "$OUT" "process 4242 is running inside it" "report did not name the process"
  assert_contains "$OUT" "launcher 999999 is gone" "report did not explain the Vernant lock"
  assert_contains "$OUT" "untracked.txt" "report did not name the untracked file"
  assert_contains "$OUT" "summary: REAPABLE-PROVEN=1" "report summary missing"
  take_snapshots after reap "${HELD_NAMES[@]}"
  assert_untouched reap "${HELD_NAMES[@]}"
  git -C "$SLOT" worktree list --porcelain > "$W/list-after"
  cmp -s "$W/list-before" "$W/list-after" || fail "report changed the worktree registrations"
  assert_absent "$HOMED/data/copy-sweep.log" "report wrote a removal log"
  assert_absent "$HOMED/state/copy-sweep.record" "report wrote a budget record"
  assert_absent "$HOMED/state/copy-sweep.sizes" "report wrote a size cache"
  assert_absent "$HOMED/state/.wake-queue" "report raised a wake"
  FAKE_LSOF_CWD="$(copy_path proc)/sub" run_sweep
  second=$OUT
  [ "$first" = "$second" ] || fail "a second report differs from the first: $(diff <(printf '%s\n' "$first") <(printf '%s\n' "$second") | head -5)"
  pass "report mode lists every copy with class and reason, changes nothing, and repeats exactly"
}

test_live_nested_copies_are_named_once_with_age_and_left_untouched() {
  local lock before_lock before_list report_line first
  make_world live-nested
  add_copy locked-live
  add_copy unlocked-live
  fm_write_meta "$HOMED/state/outer-task.meta" "worktree=$SLOT" "kind=ship"
  git -C "$SLOT" worktree lock --reason 'vernant-session-active owner=launcher:999999' "$(copy_path locked-live)"
  lock="$(git -C "$(copy_path locked-live)" rev-parse --absolute-git-dir)/locked"
  TZ=UTC touch -t 202912312300 "$lock"
  TZ=UTC touch -t 202912310000 "$(copy_path unlocked-live)"
  before_lock=$(shasum -a 256 "$lock")
  take_snapshots before locked-live unlocked-live
  printf 'default-pool off\ndefault-container off\ninterval 0\n' > "$HOMED/config/copy-budget"
  FM_COPY_SWEEP_NOW=1893456000 run_sweep
  [ "$RC" = 0 ] || fail "live nested report failed: $OUT"
  report_line=$(printf '%s\n' "$OUT" | grep '^copy-sweep: HELD-LIVE-TASK nested copies=')
  [ "$(printf '%s\n' "$report_line" | wc -l | tr -d ' ')" = 1 ] || fail "live facts were not aggregated: $OUT"
  assert_contains "$report_line" 'nested copies=2:' 'report did not count both live copies'
  assert_contains "$report_line" "$(copy_path locked-live) (task=outer-task age=3600s source=lock)" 'lock age or absolute path missing'
  assert_contains "$report_line" "$(copy_path unlocked-live) (task=outer-task age=86400s source=directory)" 'directory age or absolute path missing'
  assert_absent "$HOMED/state/.wake-queue" 'report raised a wake'
  first=$OUT
  FM_COPY_SWEEP_NOW=1893456000 run_sweep
  assert_equals "$first" "$OUT" 'a second report with the clock pinned differs from the first'
  FM_COPY_SWEEP_NOW=1893456000 run_sweep check
  [ "$RC" = 0 ] || fail "live nested check failed: $OUT"
  [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "check emitted more than one notification: $OUT"
  assert_contains "$OUT" 'nested copies=2, 2 shown' 'check must count both live copies even with budgets off'
  assert_contains "$OUT" "$(copy_path locked-live) (task=outer-task age=3600s source=lock)" 'check did not name the locked live copy'
  assert_contains "$OUT" "$(copy_path unlocked-live) (task=outer-task age=86400s source=directory)" 'check did not name the unlocked live copy'
  assert_contains "$(cat "$HOMED/state/copy-sweep.record")" "$(copy_path locked-live)" 'record did not keep the notified live copy'
  FM_COPY_SWEEP_NOW=1893456001 run_sweep check
  [ "$RC" = 0 ] && [ -z "$OUT" ] || fail "the same live set woke again: $OUT"
  add_copy added-live
  before_list=$(git -C "$SLOT" worktree list --porcelain)
  printf 'default-pool 0\ndefault-container 0\ninterval 0\n' > "$HOMED/config/copy-budget"
  FM_COPY_SWEEP_NOW=1893456002 run_sweep check
  [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "budget and live facts emitted separate notifications: $OUT"
  assert_contains "$OUT" 'over its budget' 'budget facts were lost'
  assert_contains "$OUT" 'nested copies=3, 3 shown' 'the new live copy did not raise one aggregated fact'
  assert_contains "$OUT" "$(copy_path added-live)" 'the new live copy was not named'
  take_snapshots after locked-live unlocked-live
  assert_untouched locked-live unlocked-live
  assert_equals "$before_lock" "$(shasum -a 256 "$lock")" 'check changed the creation lock'
  assert_equals "$before_list" "$(git -C "$SLOT" worktree list --porcelain)" 'check changed registrations'
  assert_absent "$HOMED/data/copy-sweep.log" 'live check wrote a removal log'
  pass 'live nested copies are named once with lock/directory ages, below budget, without changing copies or locks'
}

test_a_lock_probe_cut_by_the_time_bound_reads_unknown_never_directory() {
  make_world live-probe-cut
  add_copy locked-live
  fm_write_meta "$HOMED/state/outer-task.meta" "worktree=$SLOT" "kind=ship"
  git -C "$SLOT" worktree lock --reason 'vernant-session-active owner=launcher:999999' "$(copy_path locked-live)"
  printf 'default-pool off\ndefault-container off\ninterval 0\n' > "$HOMED/config/copy-budget"
  FAKE_GIT_SLEEP_ABSDIR=6 FM_CHECK_TIMEOUT=7 run_sweep check
  [ "$RC" = 0 ] || fail "check with a cut lock probe failed: $OUT"
  assert_contains "$OUT" "$(copy_path locked-live) (task=outer-task age=unknown source=unknown)" 'a copy whose lock probe was cut was not named with an unknown source'
  assert_not_contains "$OUT" 'source=directory' 'a copy whose lock probe was cut was labeled by its directory'
  pass 'a lock probe cut by the time bound names the copy with an unknown source and age, never its directory age'
}

test_a_registered_copy_whose_directory_is_gone_is_not_named_live() {
  make_world live-gone
  add_copy present
  add_copy vanished
  rm -rf "$(copy_path vanished)"
  fm_write_meta "$HOMED/state/outer-task.meta" "worktree=$SLOT" "kind=ship"
  printf 'default-pool off\ndefault-container off\ninterval 0\n' > "$HOMED/config/copy-budget"
  run_sweep check
  assert_contains "$OUT" 'nested copies=1, 1 shown' 'the count included a copy that is not on disk'
  assert_contains "$OUT" "$(copy_path present) (task=outer-task" 'the copy on disk was not named'
  assert_not_contains "$OUT" "$(copy_path vanished)" 'a copy that is not on disk was named as live'
  assert_not_contains "$(cat "$HOMED/state/copy-sweep.record")" "$(copy_path vanished)" 'the record kept a copy that is not on disk'
  pass 'a registered copy whose directory is gone is not named as a live nested copy'
}

test_the_wake_names_the_oldest_five_live_copies_and_points_at_the_report() {
  local i report_line wake_line
  make_world live-bound
  for i in 1 2 3 4 5 6 7; do
    add_copy "n$i"
    TZ=UTC touch -t "$(printf '20291231%02d00' $((i - 1)))" "$(copy_path "n$i")"
  done
  fm_write_meta "$HOMED/state/outer-task.meta" "worktree=$SLOT" "kind=ship"
  printf 'default-pool off\ndefault-container off\ninterval 0\n' > "$HOMED/config/copy-budget"
  FM_COPY_SWEEP_NOW=1893456000 run_sweep
  report_line=$(printf '%s\n' "$OUT" | grep '^copy-sweep: HELD-LIVE-TASK nested copies=')
  assert_contains "$report_line" 'nested copies=7:' 'the report did not count every live copy'
  for i in 1 2 3 4 5 6 7; do
    assert_contains "$report_line" "$(copy_path "n$i") (task=outer-task" "the report left out copy n$i"
  done
  FM_COPY_SWEEP_NOW=1893456000 run_sweep check
  [ "$RC" = 0 ] || fail "check failed: $OUT"
  wake_line=$OUT
  [ "$(printf '%s\n' "$wake_line" | wc -l | tr -d ' ')" = 1 ] || fail "the live copies were not one aggregated line: $wake_line"
  assert_contains "$wake_line" 'nested copies=7, 5 shown (new first, then oldest):' 'the wake did not carry the count and the bound'
  for i in 1 2 3 4 5; do
    assert_contains "$wake_line" "$(copy_path "n$i") (task=outer-task age=" "the wake left out oldest copy n$i"
  done
  assert_not_contains "$wake_line" "$(copy_path n6)" 'the wake named a copy beyond the oldest five'
  assert_not_contains "$wake_line" "$(copy_path n7)" 'the wake named a copy beyond the oldest five'
  assert_contains "$wake_line" 'run bin/fm-copy-sweep.sh with no flag for the full HELD-LIVE-TASK line' 'the wake did not point at the no-flag report'
  pass 'the wake carries the count, the oldest five live copies and a pointer to the report, as one line'
}

test_a_new_youngest_copy_is_named_first_and_the_wake_stays_bounded() {
  local i
  make_world live-new-first
  for i in 1 2 3 4 5 6; do
    add_copy "n$i"
    TZ=UTC touch -t "$(printf '20291231%02d00' $((i - 1)))" "$(copy_path "n$i")"
  done
  fm_write_meta "$HOMED/state/outer-task.meta" "worktree=$SLOT" "kind=ship"
  printf 'default-pool off\ndefault-container off\ninterval 0\n' > "$HOMED/config/copy-budget"
  FM_COPY_SWEEP_NOW=1893456000 run_sweep check
  assert_contains "$OUT" 'nested copies=6, 5 shown (new first, then oldest):' 'the first run did not wake on the backlog'
  add_copy fresh
  TZ=UTC touch -t 202912312359 "$(copy_path fresh)"
  FM_COPY_SWEEP_NOW=1893456000 run_sweep check
  [ "$RC" = 0 ] || fail "check failed: $OUT"
  [ "$(printf '%s\n' "$OUT" | wc -l | tr -d ' ')" = 1 ] || fail "the new copy was not one aggregated line: $OUT"
  assert_contains "$OUT" 'nested copies=7, 5 shown (new first, then oldest):' 'the wake did not carry the count and the bound'
  assert_contains "$OUT" "$(copy_path fresh) (task=outer-task age=60s source=directory)" 'the new youngest copy that caused the wake was not named'
  assert_equals 5 "$(printf '%s' "$OUT" | grep -o '(task=outer-task' | wc -l | tr -d ' ')" 'the wake named more or fewer than five copies'
  for i in 1 2 3 4; do
    assert_contains "$OUT" "$(copy_path "n$i") (task=outer-task age=" "the wake left out oldest copy n$i after the new one"
  done
  assert_not_contains "$OUT" "$(copy_path n5)" 'the wake named a copy beyond the new one and the oldest four'
  assert_not_contains "$OUT" "$(copy_path n6)" 'the wake named a copy beyond the new one and the oldest four'
  FM_COPY_SWEEP_NOW=1893456000 run_sweep check
  [ "$RC" = 0 ] && [ -z "$OUT" ] || fail "a second sweep with no new copy repeated the fact: $OUT"
  pass 'a new youngest copy is named first, the wake names five copies in all, and an unchanged set stays silent'
}

test_closed_task_and_secondmate_home_do_not_raise_live_nested_fact() {
  local proj copy
  make_world closed-nested
  proj="$HOMED/projects/proj"
  fm_git_init_commit "$proj"
  copy="$proj/.claude/worktrees/nested"
  git -C "$proj" worktree add -q -b fm/nested "$copy"
  fm_write_meta "$HOMED/state/owner.meta" "worktree=$proj" 'kind=scout'
  printf 'default-pool off\ndefault-container off\ninterval 0\n' > "$HOMED/config/copy-budget"
  run_sweep check
  assert_contains "$OUT" "$copy (task=owner age=" 'live home-project copy was not named'
  rm "$HOMED/state/owner.meta"
  run_sweep
  assert_not_contains "$OUT" 'HELD-LIVE-TASK nested copies=' 'a closed owner still named a live copy'
  fm_write_meta "$HOMED/state/mate.meta" "worktree=$proj" "home=$HOMED" 'kind=secondmate'
  run_sweep
  assert_not_contains "$OUT" 'HELD-LIVE-TASK nested copies=' 'a secondmate record naming the project was taken for a live task'
  run_sweep check
  [ "$RC" = 0 ] && [ -z "$OUT" ] || fail "closed owner or secondmate home raised a live fact: $OUT"
  [ -d "$copy" ] || fail 'closed copy was removed by the live check'
  git -C "$proj" worktree list --porcelain | grep -qxF "worktree $copy" || fail 'closed copy was unregistered'
  pass 'home-project nested copies are reported while their task is live, but not after closure or for a secondmate home'
}

test_unreadable_registration_is_reported_without_walking_for_copies() {
  make_world unreadable-registration
  add_copy nested
  fm_write_meta "$HOMED/state/owner.meta" "worktree=$SLOT" 'kind=ship'
  FAKE_GIT_FAIL_LIST=1 run_sweep
  assert_contains "$OUT" "clone $SLOT was not read: its worktree registration list could not be read" 'enumeration failure was silently treated as no copies'
  assert_not_contains "$OUT" 'HELD-LIVE-TASK nested copies=' 'failed enumeration invented a live copy'
  [ "$(du_calls)" = 0 ] || fail 'failed enumeration walked the directory and measured a copy'
  registered nested || fail 'unreadable enumeration changed a registration'
  pass 'unreadable registered-worktree enumeration reports the gap without a directory-walk fallback'
}

# git leaves out a registration it cannot read and still exits 0, so a clone whose registration is a
# link to nothing lists one copy fewer and looks complete. The sweep does not take that list for the
# clone's registrations: it reads nothing from the clone, removes no copy of it, and names the
# registration it could not read. With the registration readable the same sweep reaps the clean copy.
test_a_registration_held_by_a_link_to_nothing_keeps_every_copy_of_its_clone() {
  local store list rc=0
  make_world link-held-registration
  add_copy reap
  add_copy hidden
  store=$SLOT/.git/worktrees
  mv "$store/hidden/gitdir" "$W/hidden-gitdir.saved"
  ln -s "$W/no-such-target" "$store/hidden/gitdir"
  [ -L "$store/hidden/gitdir" ] && [ ! -e "$store/hidden/gitdir" ] || fail 'the fixture did not make the registration a link to nothing'
  list=$(git -C "$SLOT" worktree list --porcelain 2>/dev/null) || rc=$?
  [ "$rc" = 0 ] || fail "the fixture does not bite: git exited $rc"
  printf '%s\n' "$list" | grep -qxF "worktree $(copy_path reap)" || fail 'the fixture does not bite: git lost the readable registration too'
  printf '%s\n' "$list" | grep -qxF "worktree $(copy_path hidden)" && fail 'the fixture does not bite: git still lists the hidden registration'
  run_sweep --apply
  [ "$RC" = 0 ] || fail "link-held registration: apply failed ($RC): $OUT"
  assert_contains "$OUT" "clone $SLOT was not read: its worktree registration list could not be read (registration " 'a clone with an unreadable registration was read'
  assert_contains "$OUT" '.git/worktrees/hidden/gitdir cannot be read)' 'the sweep did not name the registration it could not read'
  assert_not_contains "$OUT" "REMOVED"$'\t' 'a copy of a clone with an unreadable registration was removed'
  [ -e "$(copy_path reap)" ] || fail 'the clean copy of a clone with an unreadable registration was removed'
  registered reap || fail 'the clean copy of a clone with an unreadable registration was unregistered'
  mv -f "$W/hidden-gitdir.saved" "$store/hidden/gitdir"
  run_sweep --apply
  [ "$RC" = 0 ] || fail "readable registration: apply failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path reap)" 'with the registration readable the clean copy was not reaped'
  pass 'a registration held by a link to nothing keeps every copy of its clone and is named, and a readable one lets the clean copy go'
}

# A registration whose name begins with a dot is read like any other: held by a link to nothing, it keeps every
# copy of its clone and the sweep names it.
test_a_dot_named_registration_held_by_a_link_to_nothing_keeps_every_copy_of_its_clone() {
  local store name list rc
  for name in .ghost ..ghost; do
    make_world "dot-registration-$name"
    add_copy reap
    store=$SLOT/.git/worktrees
    mkdir -p "$store/$name"
    ln -s "$W/no-such-target" "$store/$name/gitdir"
    [ -L "$store/$name/gitdir" ] && [ ! -e "$store/$name/gitdir" ] || fail "$name: the fixture did not make the registration a link to nothing"
    rc=0
    list=$(git -C "$SLOT" worktree list --porcelain 2>/dev/null) || rc=$?
    [ "$rc" = 0 ] || fail "$name: the fixture does not bite: git exited $rc"
    printf '%s\n' "$list" | grep -qxF "worktree $(copy_path reap)" || fail "$name: the fixture does not bite: git lost the readable registration"
    run_sweep --apply
    [ "$RC" = 0 ] || fail "$name: apply failed ($RC): $OUT"
    assert_contains "$OUT" "clone $SLOT was not read: its worktree registration list could not be read (registration " "$name: a clone with an unreadable registration was read"
    assert_contains "$OUT" ".git/worktrees/$name/gitdir cannot be read)" "$name: the sweep did not name the registration it could not read"
    assert_not_contains "$OUT" "REMOVED"$'\t' "$name: a copy of a clone with an unreadable registration was removed"
    [ -e "$(copy_path reap)" ] || fail "$name: the clean copy of such a clone was removed"
    registered reap || fail "$name: the clean copy of such a clone was unregistered"
  done
  pass 'a dot-named registration held by a link to nothing keeps every copy of its clone and is named'
}

# A git whose `worktree list` prints one nested path and then fails, with every registration readable, is a
# list that could not be read: the sweep reads nothing from the clone and names no registration.
test_a_listing_that_fails_after_partial_output_names_no_registration() {
  make_world partial-listing
  add_copy reap
  printf '%s\n' "$(copy_path reap)" > "$W/partial-list"
  FAKE_GIT_PARTIAL_LIST_FILE="$W/partial-list" run_sweep --apply
  [ "$RC" = 0 ] || fail "partial listing: apply failed ($RC): $OUT"
  assert_present "$W/partial-list.log" 'the git stand-in did not print its partial listing'
  assert_contains "$OUT" "clone $SLOT was not read: its worktree registration list could not be read" 'a listing that failed was read'
  assert_not_contains "$OUT" '(registration ' 'the sweep named a registration the scan found readable'
  assert_not_contains "$OUT" "REMOVED"$'\t' 'a copy of a clone whose listing failed was removed'
  registered reap || fail 'the copy of a clone whose listing failed was unregistered'
  pass 'a listing that fails after partial output keeps every copy and names no registration'
}

test_apply_removes_only_the_reapable_copy() {
  make_matrix apply
  take_snapshots before "${HELD_NAMES[@]}"
  FAKE_LSOF_CWD="$(copy_path proc)/sub" run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path reap)" "apply did not report the removal"
  assert_class dirty HELD-DIRTY
  assert_class live HELD-LIVE-TASK
  assert_contains "$OUT" "summary: REAPABLE-PROVEN=0" "the post-removal report still counts the removed copy"
  assert_contains "$OUT" "summary: HELD-LIVE-TASK=2" "the post-removal report lost the held copies"
  [ ! -e "$(copy_path reap)" ] || fail "the REAPABLE-PROVEN copy is still on disk"
  ! registered reap || fail "the removed copy is still registered"
  take_snapshots after "${HELD_NAMES[@]}"
  assert_untouched "${HELD_NAMES[@]}"
  [ -f "$HOMED/data/copy-sweep.log" ] || fail "no removal log was written"
  [ "$(wc -l < "$HOMED/data/copy-sweep.log" | tr -d ' ')" = 1 ] || fail "the log should hold exactly one line: $(cat "$HOMED/data/copy-sweep.log")"
  assert_contains "$(cat "$HOMED/data/copy-sweep.log")" "$(copy_path reap)" "the log line does not name the copy"
  assert_contains "$(cat "$HOMED/data/copy-sweep.log")" "branch=fm/reap" "the log line does not name the branch"
  git -C "$SLOT" rev-parse --verify --quiet refs/heads/fm/reap >/dev/null || fail "the removed copy's branch ref was lost"
  FAKE_LSOF_CWD="$(copy_path proc)/sub" run_sweep --apply
  [ "$RC" = 0 ] || fail "second apply failed ($RC): $OUT"
  assert_no_grep "REMOVED" <(printf '%s\n' "$OUT") "a second apply removed something again"
  [ "$(wc -l < "$HOMED/data/copy-sweep.log" | tr -d ' ')" = 1 ] || fail "a second apply appended to the log"
  take_snapshots after "${HELD_NAMES[@]}"
  assert_untouched "${HELD_NAMES[@]}"
  pass "apply removes only the REAPABLE-PROVEN copy; dirty, unpushed, live, orphan, locked and in-use copies stay byte-identical; a rerun is idempotent"
}

# Vernant's closeout driver and its interpreter, stubbed inside the slot. The
# driver stands where the real one lives and is kept out of the slot's status by
# info/exclude. Without --execute-cleanup it only plans: it says allowed true, or
# allowed false with exit 3 while <log-dir>/refuse-plan exists, or answers with
# whatever <log-dir>/plan-<mode> asks (an empty, malformed, verdictless, false,
# garbage or bare-literal answer, a re-lock of the copy by someone else, or a
# hang that leaves a child running). It
# records its own pid, and a hung plan's child, in <log-dir>/driver.pids. With it, it
# unlocks and plainly removes the copy it is given, or prints two lines and
# exits 3 while <log-dir>/refuse-execute exists. The interpreter runs it as a
# shell script. With <log-dir>/execute-output it prints that file and exits with
# <log-dir>/execute-exit (3 by default), first unlocking the copy while
# <log-dir>/execute-unlock-first exists. Both log what they were asked to do.
install_driver() {  # <slot> <log-dir>
  local slot=$1 log=$2 exclude
  exclude=$(git -C "$slot" rev-parse --path-format=absolute --git-path info/exclude)
  printf '%s\n' scripts/ .venv/ >> "$exclude"
  mkdir -p "$slot/scripts/git-stability"
  cat > "$slot/scripts/git-stability/closeout_pr.py" <<SH
export FAKE_DRIVER=1
printf '%s|%s\n' "\$PWD" "\$*" >> "$log/closeout.log"
printf '%s\n' "\$\$" >> "$log/driver.pids"
if [ "\${3:-}" != --execute-cleanup ]; then
  [ ! -f "$log/plan-stderr" ] || cat "$log/plan-stderr" >&2
  if [ -e "$log/plan-output" ]; then
    cat "$log/plan-output"
    exit "\$(cat "$log/plan-exit" 2>/dev/null || printf 0)"
  fi
  if [ -e "$log/plan-hook" ]; then
    bash "$log/plan-hook" "\$2" || exit 4
  fi
  if [ -e "$log/refuse-plan" ]; then
    echo '{"allowed": false, "reason": "pull_request_not_merged"}'
    exit 3
  fi
  if [ -e "$log/plan-empty" ]; then
    exit 0
  fi
  if [ -e "$log/plan-malformed" ]; then
    printf '{"allowed": tr'
    exit 0
  fi
  if [ -e "$log/plan-missing" ]; then
    printf '{"reason": "no verdict"}'
    exit 0
  fi
  if [ -e "$log/plan-false-with-text" ]; then
    printf '{"allowed": false, "reason": "set allowed=true to override"}'
    exit 0
  fi
  if [ -e "$log/plan-garbage-literal" ]; then
    echo 'garbage allowed=true'
    exit 0
  fi
  if [ -e "$log/plan-retain" ]; then
    echo '{"allowed": true, "ignored_payload_disposition": "archive_then_retain_tree", "unique_ignored_paths": ["unique.dat"]}'
    exit 0
  fi
  if [ -e "$log/plan-relock" ]; then
    git worktree unlock "\$2" || exit 4
    git worktree lock --reason 'hand-held by an operator' "\$2" || exit 4
    echo '{"allowed": true}'
    exit 0
  fi
  if [ -e "$log/plan-hang" ]; then
    sleep 30 &
    printf '%s\n' "\$!" >> "$log/driver.pids"
    wait
    exit 0
  fi
  echo '{"allowed": true}'
  exit 0
fi
[ ! -f "$log/execute-stderr" ] || cat "$log/execute-stderr" >&2
[ ! -f "$log/execute-hook" ] || bash "$log/execute-hook" "\$2" || exit 4
if [ -e "$log/execute-output-\${2##*/}" ]; then
  cat "$log/execute-output-\${2##*/}"
  exit 3
fi
if [ -e "$log/execute-output" ]; then
  if [ -e "$log/execute-unlock-first" ]; then
    git worktree unlock "\$2" || exit 4
  fi
  cat "$log/execute-output"
  exit "\$(cat "$log/execute-exit" 2>/dev/null || printf 3)"
fi
if [ -e "$log/retain-ignored" ]; then
  echo '{"reason":"cleanup_ignored_payload_archived_tree_retained"}'
  exit 3
fi
if [ -e "$log/execute-unlock-only" ]; then
  git worktree unlock "\$2" || exit 4
  exit 0
fi
if [ -e "$log/fail-after-unlock" ]; then
  git worktree unlock "\$2" || exit 4
  echo 'injected removal failure after driver released the lock'
  exit 4
fi
if [ -e "$log/refuse-execute" ]; then
  echo 'refused: pull request is not merged'
  echo 'next: wait for the merge'
  exit 3
fi
git worktree unlock "\$2" || exit 4
git worktree remove "\$2"
SH
  printf '#!/usr/bin/env bash\nexec bash "$@"\n' > "$log/vernant-python"
  chmod +x "$log/vernant-python"
  DRIVER_PY="$log/vernant-python"
}

# make_locked_copy_case <name> <lock-mode>: a world with one clean, pushed copy
# locked the way <lock-mode> says. dead = Vernant's format naming a finished pid;
# uuid and ppid = the same with that owner form; recycled = a pid that started long after the lock file was written; live = a
# pid that is still running; foreign = any other lock reason.
LIVE_PID=

make_locked_copy_case() {
  local name=$1 mode=$2 pid='' admin=''
  LIVE_PID=
  make_world "$name"
  add_copy locked
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  case "$mode" in
    dead|uuid|ppid)
      sleep 0.1 & pid=$!
      wait "$pid" 2>/dev/null || true
      if [ "$mode" = uuid ]; then
        git -C "$SLOT" worktree lock --reason "vernant-session-active owner=01234567-89ab-cdef-0123-456789abcdef launcher=$pid" "$(copy_path locked)"
      elif [ "$mode" = ppid ]; then
        git -C "$SLOT" worktree lock --reason "vernant-session-active owner=ppid:$pid launcher=$pid" "$(copy_path locked)"
      else
        git -C "$SLOT" worktree lock --reason "vernant-session-active owner=launcher:$pid launcher=$pid" "$(copy_path locked)"
      fi
      ;;
    recycled|live)
      # Keep the live process in the fixture root so fixture cleanup owns it,
      # even when a regression exits before the case's explicit cleanup.
      (cd "$W" && exec sleep 600) & pid=$!
      disown "$pid" 2>/dev/null || true
      LIVE_PID=$pid
      git -C "$SLOT" worktree lock --reason "vernant-session-active owner=launcher:$pid launcher=$pid" \
        "$(copy_path locked)"
      [ "$mode" != recycled ] || backdate "$admin/locked"
      ;;
    foreign)
      git -C "$SLOT" worktree lock --reason 'hand-held by an operator' "$(copy_path locked)"
      ;;
  esac
}

# Moves a file's mtime ten seconds into the past, portable between GNU and BSD
# date, so a later-started pid reads as recycled against an older lock file.
backdate() {  # <file>
  local stamp
  if stamp=$(date -v-10S +%Y%m%d%H%M.%S 2>/dev/null); then
    touch -t "$stamp" "$1"
  else
    touch -t "$(date -d '-10 seconds' +%Y%m%d%H%M.%S)" "$1"
  fi
}

# A locked copy with a gone launcher is planned, preserved, released and removed
# by the driver in one --apply run, and the run reports the GiB it freed net of
# the bytes it preserved.
assert_driver_release() {  # <name> <lock-mode>
  local admin preserved sums hash branch head plan execute
  make_locked_copy_case "$1" "$2"
  install_driver "$SLOT" "$W"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'durable state\n' > "$(copy_path locked)/unique.dat"
  printf '%s\t%s\n' "$(copy_path locked)" $((2 * GIB)) >> "$W/du-table"
  branch=$(git -C "$(copy_path locked)" symbolic-ref --short HEAD)
  head=$(git -C "$(copy_path locked)" rev-parse HEAD)
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep
  [ "$RC" = 0 ] || fail "report failed ($RC): $OUT"
  assert_class locked PENDING-DRIVER
  assert_contains "$OUT" "not yet proven removable" "report overstated an unplanned driver candidate"
  assert_contains "$OUT" "launcher" "the report did not explain the dead launcher"
  [ -e "$(copy_path locked)" ] || fail "report mode removed the copy"
  assert_absent "$W/closeout.log" "report mode ran the closeout driver"
  FAKE_DU_PRESERVED_KIB=$((GIB / 2)) FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "apply did not report the driver removal"
  assert_contains "$OUT" "copy 2.00 GiB, preserved 0.50 GiB, net freed 1.50 GiB" \
    "the removal line did not report the copy, preserved and net GiB"
  assert_equals "copies=1 GiB=2.00 reaped=1 freed=1.50" "$(printf '%s\n' "$OUT" | tail -n 1)" \
    "the run did not end with the GiB it freed"
  [ ! -e "$(copy_path locked)" ] || fail "the driver did not remove the copy"
  ! registered locked || fail "the released copy is still registered"
  assert_equals "$head" "$(git -C "$SLOT" rev-parse "refs/heads/$branch")" \
    "the released copy's branch no longer preserves its exact commit"
  assert_equals "$head" "$(git -C "$W/origin.git" rev-parse "refs/heads/$branch")" \
    "the released copy's remote commit changed"
  [ -f "$W/closeout.log" ] || fail "the closeout driver was never run"
  plan="$SLOT|--cleanup-worktree $(copy_path locked)"
  execute="$plan --execute-cleanup"
  assert_equals "$plan"$'\n'"$execute" "$(cat "$W/closeout.log")" \
    "the driver was not asked to plan and then to release the exact copy from the slot"
  preserved=$(find "$HOMED/data/copy-sweep" -path '*/nested-copy-preserved/*' -name unique.dat -type f 2>/dev/null | head -n 1)
  [ -n "$preserved" ] || fail "the copy's ignored state was not preserved before release"
  assert_contains "$preserved" "$head" "the preserve directory is not keyed by the copy's HEAD"
  assert_equals 'durable state' "$(cat "$preserved")" 'the preserved ignored file changed'
  sums="$(dirname "$(dirname "$preserved")")/meta/SHA256SUMS"
  assert_present "$sums" "no SHA-256 manifest was written for the preserved state"
  hash=$(shasum -a 256 "$preserved" | awk '{print $1}')
  assert_contains "$(cat "$sums")" "$hash  unique.dat" "the manifest does not record the preserved content"
  [ -f "$HOMED/data/copy-sweep.log" ] || fail "the driver removal was not logged"
  assert_contains "$(cat "$HOMED/data/copy-sweep.log")" "proof=clean, no process, no record" \
    "the log line does not carry the proof"
  assert_contains "$(cat "$HOMED/data/copy-sweep.log")" "preserved_kib=$((GIB / 2))" \
    "the log line does not carry the preserved bytes"
  [ ! -e "$admin" ] || fail "the released copy's admin directory is still there"
  if grep -Eq 'worktree (unlock|lock)|(--force|-ff?)( |$)|treehouse destroy' "$W/git.log"; then
    fail "the sweep itself issued a forbidden release operation"
  fi
  if [ -f "$W/rm.log" ]; then
    assert_no_grep "$admin/locked" "$W/rm.log" "the sweep deleted a lock file"
  fi
  assert_absent "$W/treehouse.log" "the sweep called Treehouse"
  if [ -n "$LIVE_PID" ]; then
    kill "$LIVE_PID" 2>/dev/null || true
    wait "$LIVE_PID" 2>/dev/null || true
    LIVE_PID=
  fi
}

test_recycled_launcher_lock_is_held() {
  local admin before
  make_locked_copy_case driver-recycled recycled
  install_driver "$SLOT" "$W"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  before=$(shasum -a 256 "$admin/locked")
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  kill -0 "$LIVE_PID" 2>/dev/null || fail "the recycled-launcher fixture ended before its verdict"
  kill "$LIVE_PID" 2>/dev/null || true
  wait "$LIVE_PID" 2>/dev/null || true
  [ "$RC" = 0 ] || fail "recycled launcher apply failed: $OUT"
  assert_class locked HELD-LOCKED
  assert_contains "$OUT" "launcher $LIVE_PID is alive" "a live recycled pid was not named"
  assert_contains "$OUT" "start age=" "the launcher's age was not reported"
  assert_contains "$OUT" "lock mtime=" "the lock's mtime was not reported"
  assert_absent "$W/closeout.log" "the driver ran for a live recycled pid"
  registered locked || fail "the recycled-pid copy was unregistered"
  assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "the recycled lock changed"
  pass "a live recycled launcher pid holds its copy and unchanged lock, with age and lock mtime reported"
}

test_dead_launcher_dirty_copy_is_held() {
  local admin before
  make_locked_copy_case locked-dirty dead
  install_driver "$SLOT" "$W"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  before=$(shasum -a 256 "$admin/locked")
  printf 'untracked work\n' > "$(copy_path locked)/untracked.txt"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "dirty locked copy: apply failed ($RC): $OUT"
  assert_class locked HELD-DIRTY
  registered locked || fail "the dirty locked copy was unregistered"
  assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "the dirty copy's lock changed"
  assert_equals 'untracked work' "$(cat "$(copy_path locked)/untracked.txt")" "the untracked work changed"
  assert_absent "$W/closeout.log" "the driver ran on a dirty locked copy"
  assert_equals '' "$(find "$HOMED/data/copy-sweep" -mindepth 1 -print 2>/dev/null)" \
    "a dirty locked copy wrote preservation or receipt data"
  pass "a dead-launcher locked copy with untracked work stays registered and locked, without a driver call or sweep data"
}

test_dead_launcher_process_inside_copy_is_held() {
  local admin before
  make_locked_copy_case locked-process dead
  install_driver "$SLOT" "$W"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  before=$(shasum -a 256 "$admin/locked")
  FAKE_LSOF_CWD="$(copy_path locked)" FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "locked copy with process: apply failed ($RC): $OUT"
  assert_class locked HELD-LIVE-TASK
  registered locked || fail "the locked copy with a process inside was unregistered"
  assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "the process-owned copy's lock changed"
  assert_absent "$W/closeout.log" "the driver ran on a locked copy with a process inside"
  assert_equals '' "$(find "$HOMED/data/copy-sweep" -mindepth 1 -print 2>/dev/null)" \
    "a locked copy with a process inside wrote preservation or receipt data"
  pass "a dead-launcher locked copy with a process inside stays registered and locked, without a driver call or sweep data"
}

test_dead_launcher_lock_is_released_by_the_driver() {
  assert_driver_release driver-dead dead
  pass "a locked copy whose launcher pid has finished is planned, preserved, released by the driver and removed, one run, with the net GiB freed reported"
}

driver_env_warning() {
  printf 'env_loading: no .env found for %s/scripts/git-stability/reap_core.py; tried in order: %s/.env. Create .env at the clone root (the primary checkout) or in this worktree.\n' "$SLOT" "$SLOT"
}

test_plan_stderr_warning_does_not_block_allowed_stdout() {
  local n
  make_locked_copy_case plan-stderr-warning dead
  install_driver "$SLOT" "$W"
  for n in 2 3; do
    add_copy "locked$n"
    git -C "$SLOT" worktree lock --reason 'vernant-session-active owner=launcher:999999 launcher=999999' "$(copy_path "locked$n")"
  done
  driver_env_warning > "$W/plan-stderr"
  FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=2 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "stderr warning blocked an allowed plan: $OUT"
  assert_equals 2 "$(printf '%s\n' "$OUT" | grep -c $'^REMOVED\t')" "allowed stdout with stderr warning was not released under the cap"
  assert_equals 1 "$(printf '%s\n' "$OUT" | grep -c $'^DEFERRED\t')" "stderr warning changed cap deferral"
  assert_equals 2 "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" "stderr warning changed the execute count"
  pass "an exact env_loading missing-.env warning on stderr does not veto an allowed stdout plan, and the cap still limits executes"
}

test_execute_stderr_warning_keeps_temporary_refusal_retryable() {
  local reason admin before
  for reason in cleanup_lease_conflict cleanup_skipped_live_or_unknown; do
    make_locked_copy_case "execute-warning-$reason" dead
    install_driver "$SLOT" "$W"
    driver_env_warning > "$W/execute-stderr"
    printf '{"allowed": false, "reason": "%s"}\n' "$reason" > "$W/execute-output"
    admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
    before=$(shasum -a 256 "$admin/locked")
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 1 ] || fail "$reason: execute refusal should fail this run: $OUT"
    assert_contains "$OUT" "env_loading: no .env found" "$reason: stderr warning was not retained as display text"
    assert_contains "$OUT" "$reason" "$reason: stdout refusal reason was lost"
    assert_contains "$OUT" "next sweep run plans it again" "$reason: stderr made a temporary refusal permanent"
    registered locked || fail "$reason: temporary refusal unregistered the copy"
    assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "$reason: temporary refusal changed the lock"
    assert_equals '' "$(find "$HOMED/data/copy-sweep/retained" -type f -print 2>/dev/null)" "$reason: temporary refusal left a permanent receipt"
    rm -f "$W/execute-output"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$reason: next run did not retry and release: $OUT"
    assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "$reason: retried copy was not removed"
    assert_equals 2 "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" "$reason: next run did not execute again"
  done
  pass "missing-.env stderr warnings remain visible but do not turn either temporary stdout refusal into a permanent receipt"
}

test_failed_nested_registration_proof_holds_copy() {
  local admin before
  make_locked_copy_case unreadable-inner-proof dead
  install_driver "$SLOT" "$W"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  before=$(shasum -a 256 "$admin/locked")
  FAKE_GIT_FAIL_LIST_AFTER=1 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep
  assert_class locked HELD-DIRTY
  assert_contains "$OUT" "its clone's worktree registration list could not be read, so no inner copy is ruled out" "unreadable inner-copy proof was not named"
  rm -f "$W/git.log.list-count"
  FAKE_GIT_FAIL_LIST_AFTER=1 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  assert_not_contains "$OUT" "REMOVED"$'\t' "failed inner-copy proof was reported removed"
  registered locked || fail "failed inner-copy enumeration unregistered the copy"
  assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "failed inner-copy enumeration changed the lock"
  assert_absent "$W/closeout.log" "driver ran without a readable inner-copy proof"
  pass "a failed nested-registration enumeration holds a clean locked copy before any driver call"
}

test_failed_post_removal_registration_keeps_receipt_unproved() {
  make_locked_copy_case unreadable-post-removal dead
  install_driver "$SLOT" "$W"
  cat > "$W/vernant-python" <<SH
#!/usr/bin/env bash
rc=0
bash "\$@" || rc=\$?
if [ "\${4:-}" = --execute-cleanup ]; then
  : > "$W/post-execute-list-fails"
fi
exit "\$rc"
SH
  chmod +x "$W/vernant-python"
  FAKE_GIT_FAIL_LIST_FILE="$W/post-execute-list-fails" FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "unproved post-removal registration should fail: $OUT"
  assert_contains "$OUT" "registration after removal could not be proved" "failed post-removal proof was not reported"
  assert_contains "$OUT" "registration after removal could not be proved: its clone's worktree registration list could not be read; no retention receipt was cleared" \
    "the failed post-removal proof did not say the registration list could not be read"
  assert_not_contains "$OUT" "REMOVED"$'\t' "unknown registration was reported removed"
  assert_absent "$HOMED/data/copy-sweep.log" "unknown registration was logged as removed"
  assert_equals 1 "$(find "$HOMED/data/copy-sweep/retained" -type f | wc -l | tr -d ' ')" "unknown registration cleared the retention receipt"
  [ ! -e "$(copy_path locked)" ] || fail "fixture driver did not remove the directory"
  ! registered locked || fail "fixture driver did not unregister the copy"
  assert_equals 1 "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" "unknown registration retried execute"
  pass "a failed post-removal registration proof reports unproved, keeps the receipt, and never reports or logs REMOVED"
}

test_locked_release_cap_defers_copies_until_the_next_run() {
  local setting limit total n name admin reason before survivors
  for setting in default 2; do
    if [ "$setting" = default ]; then
      unset FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT
      limit=5
    else
      export FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=$setting
      limit=$setting
    fi
    total=$((limit + 2))
    make_locked_copy_case "driver-cap-$setting" dead
    install_driver "$SLOT" "$W"
    admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
    reason=$(cat "$admin/locked")
    before=$(shasum -a 256 "$admin/locked" | awk '{ print $1 }')
    for ((n = 2; n <= total; n++)); do
      add_copy "locked$n"
      git -C "$SLOT" worktree lock --reason "$reason" "$(copy_path "locked$n")"
    done
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$setting cap: first apply failed ($RC): $OUT"
    assert_equals "$limit" "$(printf '%s\n' "$OUT" | grep -c $'^REMOVED\t')" \
      "$setting cap: wrong number of locked copies released"
    assert_equals 2 "$(printf '%s\n' "$OUT" | grep -c $'^DEFERRED\t')" \
      "$setting cap: excess copies were not deferred"
    assert_contains "$OUT" "per-run cap: $limit locked release slots used; eligible next run" \
      "$setting cap: deferral did not explain its limit and next-run eligibility"
    assert_contains "$OUT" 'summary: HELD-LOCKED=0' "$setting cap: deferred copies were held"
    assert_equals "$((2 * limit))" "$(wc -l < "$W/closeout.log" | tr -d ' ')" \
      "$setting cap: deferred copies reached the driver"
    survivors=0
    for ((n = 1; n <= total; n++)); do
      name=locked
      [ "$n" = 1 ] || name="locked$n"
      if registered "$name"; then
        survivors=$((survivors + 1))
        assert_class "$name" DEFERRED
        admin=$(git -C "$(copy_path "$name")" rev-parse --absolute-git-dir)
        assert_equals "$before" "$(shasum -a 256 "$admin/locked" | awk '{ print $1 }')" \
          "$setting cap: a deferred copy's lock changed"
        if grep -Fxq "$SLOT|--cleanup-worktree $(copy_path "$name")" "$W/closeout.log"; then
          fail "$setting cap: a deferred copy reached the driver's plan"
        fi
        assert_no_grep "$(copy_path "$name") " "$W/closeout.log" \
          "$setting cap: a deferred copy reached the driver's execute"
      fi
    done
    assert_equals 2 "$survivors" "$setting cap: wrong number of copies stayed registered"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$setting cap: second apply failed ($RC): $OUT"
    assert_equals 2 "$(printf '%s\n' "$OUT" | grep -c $'^REMOVED\t')" \
      "$setting cap: next run did not release both deferred copies"
    assert_contains "$OUT" 'summary: DEFERRED=0' "$setting cap: deferral persisted into the next run"
    for ((n = 1; n <= total; n++)); do
      name=locked
      [ "$n" = 1 ] || name="locked$n"
      ! registered "$name" || fail "$setting cap: $name stayed registered after the next run"
    done
  done
  unset FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT
  pass "the default cap releases five of seven locked copies and defers two unchanged until the next run; an explicit cap of two behaves the same way"
}

test_refusals_use_no_release_slot_and_cannot_starve_later_copies() {
  local reason name admin run n line real_cp z3admin
  reason='vernant-session-active owner=launcher:999999 launcher=999999'
  make_world driver-cap-refusals
  install_driver "$SLOT" "$W"
  printf 'unpreservable.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  for name in z1 z2 z3 z4 z5 c1 c2 c3 c4 c5 c6 c7; do
    add_copy "$name"
    git -C "$SLOT" worktree lock --reason "$reason" "$(copy_path "$name")"
  done
  printf 'cannot be copied\n' > "$(copy_path z1)/unpreservable.dat"
  real_cp=$(command -v cp)
  printf '#!/usr/bin/env bash\ncase "$*" in *unpreservable.dat*) exit 1 ;; esac\nexec %q "$@"\n' "$real_cp" > "$FAKEBIN/cp"
  chmod +x "$FAKEBIN/cp"
  printf '{"allowed": false, "reason": "cleanup_skipped_live_or_unknown"}\n' > "$W/execute-output-z2"
  printf '{"allowed": false, "reason": "cleanup_lease_conflict"}\n' > "$W/execute-output-z4"
  z3admin=$(git -C "$(copy_path z3)" rev-parse --absolute-git-dir)
  cat > "$W/plan-hook" <<SH
case "\$1" in
  */z3)
    if grep -q 'owner=launcher:' "$z3admin/locked"; then
      printf 'vernant-session-active owner=01234567-89ab-cdef-0123-456789abcdef launcher=999999\n' > "$z3admin/locked"
    else
      printf '%s\n' '$reason' > "$z3admin/locked"
    fi
    ;;
  */z5) exit 1 ;;
esac
SH
  for run in 1 2; do
    FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=5 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 1 ] || fail "run $run: the refused copies should fail the run, got $RC: $OUT"
    for name in z1 z2 z3 z4 z5; do
      registered "$name" || fail "run $run: refused copy $name was removed"
      assert_equals "$run" "$(grep -cFx "$SLOT|--cleanup-worktree $(copy_path "$name")" "$W/closeout.log")" \
        "run $run: refused copy $name was not planned again"
    done
    for name in z1 z2 z4; do
      admin=$(git -C "$(copy_path "$name")" rev-parse --absolute-git-dir)
      assert_equals "$reason" "$(cat "$admin/locked")" "run $run: refused copy $name lost its lock"
    done
    for name in z1 z3 z5; do
      line=$(printf '%s\n' "$OUT" | grep -F "$(copy_path "$name")") || fail "run $run: refused copy $name was not reported: $OUT"
      assert_not_contains "$line" "DEFERRED" "run $run: refused copy $name was deferred"
    done
    line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path z1)") || fail "run $run: the failed preservation was not reported: $OUT"
    assert_contains "$line" "could not be preserved" "run $run: z1 did not fail its preservation"
    line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path z2)") || fail "run $run: the liveness refusal was not reported: $OUT"
    assert_contains "$line" "cleanup_skipped_live_or_unknown" "run $run: z2 did not get the driver's liveness refusal"
    line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path z3)") || fail "run $run: the failed reproof was not reported: $OUT"
    assert_contains "$line" "changed HEAD or creation-lock bytes" "run $run: z3 did not fail its reproof"
    line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path z4)") || fail "run $run: the lease refusal was not reported: $OUT"
    assert_contains "$line" "cleanup_lease_conflict" "run $run: z4 did not get the driver's lease refusal"
    assert_class z5 HELD-LOCKED
    for name in z1 z3 z5; do
      assert_no_grep "$(copy_path "$name") --execute-cleanup" "$W/closeout.log" "run $run: $name reached the driver's execute"
    done
    for name in z2 z4; do
      assert_equals "$run" "$(grep -cFx "$SLOT|--cleanup-worktree $(copy_path "$name") --execute-cleanup" "$W/closeout.log")" \
        "run $run: $name did not reach the driver's execute"
    done
    if [ "$run" = 1 ]; then
      assert_equals 5 "$(printf '%s\n' "$OUT" | grep -c $'^REMOVED\t')" "run 1: refusals used release slots"
      for name in c3 c4 c5 c6 c7; do
        assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path "$name")" "run 1: clean copy $name was not released"
        ! registered "$name" || fail "run 1: released copy $name is still registered"
      done
      for name in c1 c2; do
        assert_class "$name" DEFERRED
        registered "$name" || fail "run 1: deferred copy $name was removed"
        assert_no_grep "$(copy_path "$name")" "$W/closeout.log" "run 1: deferred copy $name reached the driver"
      done
      assert_contains "$OUT" "per-run cap: 5 locked release slots used; eligible next run" \
        "run 1: deferral did not explain its limit"
      assert_contains "$OUT" 'summary: DEFERRED=2' "run 1: wrong number of deferred copies"
    else
      assert_equals 2 "$(printf '%s\n' "$OUT" | grep -c $'^REMOVED\t')" "run 2: wrong number of copies released"
      assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path c1)" "run 2: deferred copy c1 was not released"
      assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path c2)" "run 2: deferred copy c2 was not released"
      assert_contains "$OUT" 'summary: DEFERRED=0' "run 2: a copy was deferred again"
      for ((n = 1; n <= 7; n++)); do
        ! registered "c$n" || fail "run 2: clean copy c$n is still registered"
      done
    fi
  done
  pass "a refused plan, a failed preservation, a failed reproof and temporary driver refusals use no release slot, so five copies that refuse on every run cannot starve the clean copies behind them: one run releases five clean copies and defers two, and the next run releases those two"
}

test_failed_post_execute_enumeration_uses_release_slot() {
  local n name admin before executed=0 deferred=0
  make_world driver-cap-partial-enumeration
  install_driver "$SLOT" "$W"
  for ((n = 1; n <= 7; n++)); do
    add_copy "p$n"
    git -C "$SLOT" worktree lock --reason 'vernant-session-active owner=launcher:999999 launcher=999999' "$(copy_path "p$n")"
  done
  printf '{"allowed": false, "reason": "cleanup_lease_conflict"}\n' > "$W/execute-output"
  # Each refused execute leaves the copy untouched but makes the next worktree
  # enumeration print that copy and then fail. No earlier proof is affected.
  cat > "$W/vernant-python" <<SH
#!/usr/bin/env bash
rc=0
bash "\$@" || rc=\$?
if [ "\${4:-}" = --execute-cleanup ]; then
  printf '%s\n' "\$3" > "$W/partial-list"
fi
exit "\$rc"
SH
  chmod +x "$W/vernant-python"
  admin=$(git -C "$(copy_path p1)" rev-parse --absolute-git-dir)
  before=$(shasum -a 256 "$admin/locked" | awk '{ print $1 }')
  FAKE_GIT_PARTIAL_LIST_FILE="$W/partial-list" FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=5 \
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "unknown enumeration should leave execute refusals failed, got $RC: $OUT"
  assert_equals 5 "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" \
    "an enumeration that prints the candidate and then fails did not use a release slot"
  assert_equals 5 "$(wc -l < "$W/partial-list.log" | tr -d ' ')" \
    "the partial-output enumerator was not exercised after every execute"
  assert_equals 0 "$(printf '%s\n' "$OUT" | grep -c $'^REMOVED\t')" "an unknown enumeration was reported removed"
  for ((n = 1; n <= 7; n++)); do
    name="p$n"
    registered "$name" || fail "unknown enumeration: $name was unregistered"
    admin=$(git -C "$(copy_path "$name")" rev-parse --absolute-git-dir)
    assert_equals "$before" "$(shasum -a 256 "$admin/locked" | awk '{ print $1 }')" \
      "unknown enumeration: $name lost its creation lock"
    if grep -qFx "$SLOT|--cleanup-worktree $(copy_path "$name") --execute-cleanup" "$W/closeout.log"; then
      executed=$((executed + 1))
      assert_contains "$OUT" "FAILED"$'\t'"$(copy_path "$name")" "unknown enumeration: execute refusal was not reported"
    else
      deferred=$((deferred + 1))
      assert_class "$name" DEFERRED
      assert_no_grep "$(copy_path "$name")" "$W/closeout.log" "unknown enumeration: deferred copy reached the driver"
    fi
  done
  assert_equals 5 "$executed" "unknown enumeration: wrong number of executed copies"
  assert_equals 2 "$deferred" "unknown enumeration: wrong number of deferred copies"
  assert_contains "$OUT" "per-run cap: 5 locked release slots used; eligible next run" \
    "unknown enumeration: deferral did not explain its limit"
  pass "a post-execute enumeration that prints the candidate and then fails is unknown, uses a release slot, and limits seven untouched driver refusals to five executes with two deferred"
}

test_partial_releases_use_release_slots() {
  local mode name n executed deferred
  for mode in execute-unlock-only fail-after-unlock; do
    make_world "driver-cap-$mode"
    install_driver "$SLOT" "$W"
    for ((n = 1; n <= 7; n++)); do
      add_copy "p$n"
      git -C "$SLOT" worktree lock --reason 'vernant-session-active owner=launcher:999999 launcher=999999' "$(copy_path "p$n")"
    done
    : > "$W/$mode"
    FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=5 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 1 ] || fail "$mode: partial releases should fail the run, got $RC: $OUT"
    assert_equals 5 "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" \
      "$mode: partial releases did not use release slots"
    assert_equals 0 "$(printf '%s\n' "$OUT" | grep -c $'^REMOVED\t')" "$mode: a partial release was reported removed"
    executed=0
    deferred=0
    for ((n = 1; n <= 7; n++)); do
      name="p$n"
      registered "$name" || fail "$mode: $name was unregistered"
      if grep -qFx "$SLOT|--cleanup-worktree $(copy_path "$name") --execute-cleanup" "$W/closeout.log"; then
        executed=$((executed + 1))
        printf '%s\n' "$OUT" | grep -qF "FAILED"$'\t'"$(copy_path "$name")" \
          || fail "$mode: partial release of $name was not reported FAILED: $OUT"
      else
        deferred=$((deferred + 1))
        assert_class "$name" DEFERRED
        assert_no_grep "$(copy_path "$name")" "$W/closeout.log" "$mode: deferred copy $name reached the driver"
      fi
    done
    assert_equals 5 "$executed" "$mode: wrong number of copies executed"
    assert_equals 2 "$deferred" "$mode: wrong number of copies deferred"
    assert_contains "$OUT" 'summary: DEFERRED=2' "$mode: the summary did not count the deferred copies"
    assert_contains "$OUT" "per-run cap: 5 locked release slots used; eligible next run" \
      "$mode: deferral did not explain its limit"
  done
  pass "a driver execute that reports success but leaves the copy registered, or fails after releasing its lock, uses a release slot, so a systematic partial release reaches at most five copies per run and defers the rest"
}

test_uuid_owner_lock_is_released_by_the_driver() {
  assert_driver_release driver-uuid uuid
  pass "a dead-launcher UUID-owner creation lock uses the same supported driver release"
}

test_ppid_owner_lock_is_released_by_the_driver() {
  assert_driver_release driver-ppid ppid
  pass "a dead-launcher creation lock with an owner=ppid:<pid> owner uses the same driver release, because only its launcher pid and the other proofs decide"
}

test_a_plan_that_reports_the_retain_rule_holds_the_copy_and_copies_nothing() {
  local admin before
  make_locked_copy_case planretain dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'durable state\n' > "$(copy_path locked)/unique.dat"
  : > "$W/plan-retain"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  before=$(shasum -a 256 "$admin/locked")
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "a plan that reports the retain rule must not fail the run, got $RC: $OUT"
  assert_class locked HELD-LOCKED
  assert_contains "$OUT" "archive_then_retain_tree" "the driver's retain rule is missing from the report"
  assert_contains "$OUT" "never removes it automatically" "the report did not say the driver keeps the tree"
  assert_contains "$OUT" "summary: HELD-LOCKED=1" "the held copy is not counted as held"
  assert_not_contains "$OUT" "FAILED" "a retain-rule plan was reported as a failure"
  assert_not_contains "$OUT" "KEPT" "a retain-rule plan was reported as an execution result"
  assert_absent "$HOMED/data/copy-sweep" "a retain-rule plan copied ignored entries or wrote a receipt"
  assert_equals "$SLOT|--cleanup-worktree $(copy_path locked)" "$(cat "$W/closeout.log")" \
    "the driver was asked for more than its plan"
  [ -e "$(copy_path locked)" ] || fail "a retain-rule copy was removed"
  registered locked || fail "a retain-rule copy is no longer registered"
  assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "the retain-rule copy's lock changed"
  assert_equals 'durable state' "$(cat "$(copy_path locked)/unique.dat")" "the retain-rule copy's ignored file changed"
  [ ! -e "$HOMED/data/copy-sweep.log" ] || fail "a retain-rule copy was logged as removed"
  pass "a plan that reports the driver's retain rule holds the copy with the driver's words, copies nothing, never executes, and exits 0"
}

test_a_refused_plan_holds_the_copy_copies_nothing_and_exits_zero() {
  local admin
  make_locked_copy_case planrefused dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'durable state\n' > "$(copy_path locked)/unique.dat"
  : > "$W/refuse-plan"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "a refused plan must not fail the run, got $RC: $OUT"
  assert_class locked HELD-LOCKED
  assert_contains "$OUT" "pull_request_not_merged" "the driver's own reason is missing from the report"
  assert_contains "$OUT" "(exit 3)" "the driver's exit code is missing from the report"
  assert_contains "$OUT" "summary: REAPABLE-DRIVER=0" "a refused copy is still counted as reapable"
  assert_contains "$OUT" "summary: HELD-LOCKED=1" "a refused copy is not counted as held"
  assert_not_contains "$OUT" "FAILED" "a refused plan was reported as a failure"
  assert_absent "$HOMED/data/copy-sweep" "a refused plan copied ignored entries into data"
  assert_equals "$SLOT|--cleanup-worktree $(copy_path locked)" "$(cat "$W/closeout.log")" \
    "the driver was asked for more than its plan"
  [ -e "$(copy_path locked)" ] || fail "a refused copy was removed"
  registered locked || fail "a refused copy is no longer registered"
  [ -f "$admin/locked" ] || fail "a refused copy lost its lock"
  assert_equals 'durable state' "$(cat "$(copy_path locked)/unique.dat")" "the refused copy's ignored file changed"
  [ ! -e "$HOMED/data/copy-sweep.log" ] || fail "a refused copy was logged as removed"
  assert_equals "copies=1 GiB=0.00 reaped=0 freed=0.00" "$(printf '%s\n' "$OUT" | tail -n 1)" \
    "the run did not end with its total"
  rm -f "$W/refuse-plan" "$W/closeout.log"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the allowed plan failed the run ($RC): $OUT"
  [ ! -e "$(copy_path locked)" ] || fail "a copy whose plan became allowed was not released"
  pass "a copy whose plan the driver refuses is held with the driver's reason, nothing is copied, the run exits 0, and the next run releases it once the plan allows it"
}

test_a_failure_after_an_allowed_plan_leaves_the_copy_and_records_the_drivers_refusal() {
  local admin line
  make_locked_copy_case executerefused dead
  install_driver "$SLOT" "$W"
  : > "$W/refuse-execute"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "a failure after an allowed plan should exit 1, got $RC: $OUT"
  line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path locked)") \
    || fail "the refusal was not reported as FAILED: $OUT"
  assert_contains "$line" "(exit 3)" "the driver's exit code was lost"
  assert_contains "$line" "refused: pull request is not merged" "the first line of the driver's refusal was lost"
  assert_contains "$line" "next: wait for the merge" "the last line of the driver's refusal was lost"
  assert_not_contains "$OUT" "REMOVED" "a refused copy was reported removed"
  [ -e "$(copy_path locked)" ] || fail "a refused copy was removed"
  registered locked || fail "a refused copy is no longer registered"
  [ -f "$admin/locked" ] || fail "a refused copy lost its lock"
  [ ! -e "$HOMED/data/copy-sweep.log" ] || fail "a refused copy was logged as removed"
  assert_equals "$SLOT|--cleanup-worktree $(copy_path locked)"$'\n'"$SLOT|--cleanup-worktree $(copy_path locked) --execute-cleanup" \
    "$(cat "$W/closeout.log")" "the driver did not run once to plan and once to release"
  pass "a failure after an allowed plan leaves the copy locked and registered, the run exits 1, and the FAILED line carries the driver's refusal lines and exit code"
}

# Prints every preserved copy of unique.dat under this world's sweep data, one
# per line, so a test can count the preserves a run left.
preserved_unique() {
  find "$HOMED/data/copy-sweep" -path '*/nested-copy-preserved/*' -name unique.dat -type f 2>/dev/null
}

test_a_temporary_execute_refusal_is_planned_and_released_by_the_next_run() {
  local reason admin before line retained run kept real_cp
  for reason in cleanup_lease_conflict cleanup_skipped_live_or_unknown; do
    make_locked_copy_case "temporary-$reason" dead
    install_driver "$SLOT" "$W"
    printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
    printf 'durable state\n' > "$(copy_path locked)/unique.dat"
    admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
    before=$(shasum -a 256 "$admin/locked")
    retained="$HOMED/data/copy-sweep/retained"
    printf '{"allowed": false, "reason": "%s"}\n' "$reason" > "$W/execute-output"
    for run in 1 2; do
      FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
      [ "$RC" = 1 ] || fail "$reason run $run: a refused execute should exit 1, got $RC: $OUT"
      line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path locked)") \
        || fail "$reason run $run: the refusal was not reported as FAILED: $OUT"
      assert_contains "$line" "(exit 3): $reason: {\"allowed\": false" "$reason run $run: the driver's reason was lost"
      assert_contains "$line" "next sweep run plans it again" "$reason run $run: the report did not say the copy is retried"
      [ -e "$(copy_path locked)" ] || fail "$reason run $run: a refused copy was removed"
      registered locked || fail "$reason run $run: a refused copy is no longer registered"
      assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "$reason run $run: the refused copy's lock changed"
      assert_equals 'durable state' "$(cat "$(copy_path locked)/unique.dat")" "$reason run $run: the copy's original ignored file changed"
      [ -z "$(ls -A "$retained" 2>/dev/null)" ] || fail "$reason run $run: a temporary refusal left a retention receipt"
      assert_equals '' "$(preserved_unique)" "$reason run $run: a temporary refusal left this run's preserve behind"
    done
    assert_equals 4 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "$reason: the second run did not plan and execute again"
    rm -f "$W/execute-output"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$reason: the retry failed ($RC): $OUT"
    assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "$reason: the next run did not release the copy"
    [ ! -e "$(copy_path locked)" ] || fail "$reason: the copy is still on disk after the retry"
    ! registered locked || fail "$reason: the copy is still registered after the retry"
    assert_equals 6 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "$reason: the next run did not plan and execute again"
    assert_equals "$SLOT|--cleanup-worktree $(copy_path locked)" "$(sed -n 5p "$W/closeout.log")" \
      "$reason: the retry did not ask the driver for a new plan first"
    kept=$(preserved_unique)
    assert_equals 1 "$(printf '%s\n' "$kept" | grep -c .)" "$reason: the release did not leave exactly one preserve"
    assert_equals 'durable state' "$(cat "$kept")" "$reason: the released copy's preserved ignored file changed"
  done
  make_locked_copy_case temporary-after-unlock dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'durable state\n' > "$(copy_path locked)/unique.dat"
  printf '{"allowed": false, "reason": "cleanup_lease_conflict"}\n' > "$W/execute-output"
  : > "$W/execute-unlock-first"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "a temporary refusal after unlock should exit 1, got $RC: $OUT"
  assert_not_contains "$OUT" "plans it again" "a partial release was reported as retryable"
  assert_equals 'durable state' "$(cat "$(preserved_unique)")" "a partial release lost its preserve"
  rm -f "$W/execute-output" "$W/execute-unlock-first"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the held partial release failed on rerun ($RC): $OUT"
  assert_class locked HELD-LOCKED
  registered locked || fail "a partially released copy was removed on the next run"
  assert_equals 2 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "a partial release was retried"
  assert_equals 1 "$(preserved_unique | grep -c .)" "a held partial release was preserved again"
  make_locked_copy_case temporary-after-overwrite dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'durable state\n' > "$(copy_path locked)/unique.dat"
  real_cp=$(command -v cp)
  cat > "$FAKEBIN/cp" <<SH
#!/usr/bin/env bash
"$real_cp" "\$@" || exit
printf 'new owner state\\n' > "$(copy_path locked)/unique.dat"
SH
  chmod +x "$FAKEBIN/cp"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "an overwrite during preservation should exit 1, got $RC: $OUT"
  assert_contains "$OUT" "changed after it was preserved" "an overwrite during preservation was not named"
  assert_contains "$OUT" "plans it again" "an overwrite during preservation was not reported retryable"
  assert_equals 0 "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" "the driver executed after an original changed during preservation"
  assert_contains "$OUT" "this run's preserve stays" "the report did not say the old content was kept"
  assert_equals 'new owner state' "$(cat "$(copy_path locked)/unique.dat")" "the copy's changed ignored file was touched"
  assert_equals 'durable state' "$(cat "$(preserved_unique)")" "the refusal discarded the only saved original"
  [ -z "$(ls -A "$HOMED/data/copy-sweep/retained" 2>/dev/null)" ] || fail "an overwrite during preservation left a retention receipt"
  registered locked || fail "a copy whose original changed after preservation was removed"
  rm -f "$FAKEBIN/cp"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the retry after an overwrite failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "the next run did not retry and release the overwritten copy"
  ! registered locked || fail "the overwritten copy is still registered after the retry"
  assert_equals 3 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "the retry did not plan and execute again"
  assert_equals 2 "$(preserved_unique | grep -c .)" "the retry did not add exactly one preserve for the changed content"
  assert_equals "durable state"$'\n'"new owner state" "$(preserved_unique | while IFS= read -r kept; do cat "$kept"; done | sort)" \
    "the preserved old content or the new content is missing"
  make_locked_copy_case temporary-after-execute-write dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'durable state\n' > "$(copy_path locked)/unique.dat"
  printf '{"allowed": false, "reason": "cleanup_lease_conflict"}\n' > "$W/execute-output"
  cat > "$W/execute-hook" <<'SH'
printf 'new owner state\n' > "$1/unique.dat"
SH
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "a temporary refusal after an execute-time write should exit 1, got $RC: $OUT"
  line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path locked)") \
    || fail "the temporary refusal after an execute-time write was not reported as FAILED: $OUT"
  assert_contains "$line" "cleanup_lease_conflict" "the driver's temporary refusal was not reported"
  assert_contains "$line" "plans it again" "a temporary refusal after an execute-time write was not reported retryable"
  assert_contains "$line" "this run's preserve stays" "the report did not say the old content was kept"
  assert_equals 1 "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" "the driver's execute was not reached"
  assert_equals 'new owner state' "$(cat "$(copy_path locked)/unique.dat")" "the copy's changed ignored file was touched"
  assert_equals 'durable state' "$(cat "$(preserved_unique)")" "a temporary refusal discarded the only saved original"
  [ -z "$(ls -A "$HOMED/data/copy-sweep/retained" 2>/dev/null)" ] || fail "a temporary refusal after an execute-time write left a retention receipt"
  registered locked || fail "a copy whose original changed during execute was removed"
  rm -f "$W/execute-hook" "$W/execute-output"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the retry after an execute-time write failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "the next quiet run did not release the copy"
  ! registered locked || fail "the copy is still registered after the retry"
  assert_equals 4 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "the retry did not plan and execute again"
  assert_equals "durable state"$'\n'"new owner state" "$(preserved_unique | while IFS= read -r kept; do cat "$kept"; done | sort)" \
    "the preserved old content or the new content is missing"
  pass "an execute refusal the driver names temporary (lease conflict, live or unknown tenant) that released nothing leaves no receipt and discards its own run's preserve, so repeated refusals add no preserve while the copy keeps its originals, and the next allowed run preserves once and releases the copy; an original that changed in the copy during preservation stops the release before execute, keeps the preserve of the old content and the next run still retries the copy; an original that changed during execute before the same temporary refusal keeps that preserve with no receipt and the next quiet run releases the copy; the same refusal after an unlock stays held with its preserve"
}

test_content_that_keeps_changing_waits_and_the_first_quiet_run_preserves_once_and_releases() {
  local run real_cp kept line
  make_locked_copy_case waiting-content dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'v0\n' > "$(copy_path locked)/unique.dat"
  real_cp=$(command -v cp)
  cat > "$FAKEBIN/cp" <<SH
#!/usr/bin/env bash
"$real_cp" "\$@" || exit
printf 'v1\\n' > "$(copy_path locked)/unique.dat"
SH
  chmod +x "$FAKEBIN/cp"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "a write during preservation should exit 1, got $RC: $OUT"
  assert_contains "$OUT" "this run's preserve stays" "the first run did not keep its preserve of the old content"
  assert_equals 0 "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" "the driver executed after a write during preservation"
  rm -f "$FAKEBIN/cp"
  for run in 2 3 4; do
    printf 'v%s\n' "$run" > "$(copy_path locked)/unique.dat"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "run $run: a copy whose content still changes must not fail the run, got $RC: $OUT"
    assert_class locked WAITING
    assert_contains "$OUT" "content changing" "run $run: the WAITING reason is missing"
    assert_contains "$OUT" "summary: WAITING=1" "run $run: the changing copy is not counted as waiting"
    assert_contains "$OUT" "summary: HELD-LOCKED=0" "run $run: a copy whose content still changes was held"
    assert_equals 1 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "run $run: the driver was called for a copy whose content still changes"
    assert_equals 1 "$(preserved_unique | grep -c .)" "run $run: a copy whose content still changes was preserved again"
    assert_equals 'v0' "$(cat "$(preserved_unique)")" "run $run: the preserve of the old content changed"
    registered locked || fail "run $run: a copy whose content still changes was removed"
  done
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the first quiet run failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "the first quiet run did not release the copy"
  ! registered locked || fail "the copy is still registered after the quiet run"
  assert_equals 3 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "the quiet run did not plan and execute exactly once"
  assert_equals 2 "$(preserved_unique | grep -c .)" "the quiet run did not preserve exactly once"
  assert_equals "v0"$'\n'"v4" "$(preserved_unique | while IFS= read -r kept; do cat "$kept"; done | sort)" \
    "the preserve of the old content or of the quiet content is missing"
  [ -z "$(ls -A "$HOMED/data/copy-sweep/waiting" 2>/dev/null)" ] || fail "the release left its waiting record"
  make_locked_copy_case waiting-revert dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'v0\n' > "$(copy_path locked)/unique.dat"
  real_cp=$(command -v cp)
  cat > "$FAKEBIN/cp" <<SH
#!/usr/bin/env bash
"$real_cp" "\$@" || exit
printf 'v1\\n' > "$(copy_path locked)/unique.dat"
SH
  chmod +x "$FAKEBIN/cp"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "revert: a write during preservation should exit 1, got $RC: $OUT"
  rm -f "$FAKEBIN/cp"
  printf 'v0\n' > "$(copy_path locked)/unique.dat"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "revert: the run that saw the content change back failed ($RC): $OUT"
  assert_class locked WAITING
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "revert: the quiet run failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "revert: the quiet run did not release the copy"
  line=$(printf '%s\n' "$OUT" | grep -F "REMOVED"$'\t'"$(copy_path locked)")
  assert_contains "$line" "preserved - GiB (preserved in an earlier run), net freed - GiB, unmeasured" \
    "revert: the release counted the bytes its earlier preserve still holds as freed"
  assert_contains "$OUT" "sizes: 0 scanned copies unmeasured, 1 removed copies unmeasured" \
    "revert: the release was not disclosed as unmeasured"
  assert_contains "$(printf '%s\n' "$OUT" | tail -n 1)" "reaped=1 freed=0.00" "revert: the final total counted unmeasured bytes as freed"
  assert_contains "$(tail -n 1 "$HOMED/data/copy-sweep.log")" $'\tpreserved_kib=-\t' "revert: the removal log claimed a measured preserve of the release"
  assert_equals 3 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "revert: the quiet run did not plan and execute exactly once"
  assert_equals 1 "$(preserved_unique | grep -c .)" "revert: content that changed back to its preserved bytes was preserved again"
  assert_equals 'v0' "$(cat "$(preserved_unique)")" "revert: the preserve of the original content changed"
  pass "a copy whose preserved content changed after its preservation reports WAITING, never HELD, with no new preserve and no driver call while its content keeps changing across runs; the first run that sees it unchanged preserves once and releases it through the driver, and no preserve is lost; content that changes back to its latest preserve is released without a duplicate preserve"
}

# The third HEAD read of a locked copy in one --apply run is its second proof's,
# after preservation or its reuse and just before the driver's execute: the hook
# appends to the copy's ignored file there, the way a process outside the copy
# would.
test_ignored_content_changed_after_the_last_proof_is_not_released() {
  local reason line kept name
  reason='vernant-session-active owner=launcher:999999 launcher=999999'
  make_world grow-after-proof
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  for name in zgrow c1 c2; do
    add_copy "$name"
    git -C "$SLOT" worktree lock --reason "$reason" "$(copy_path "$name")"
  done
  printf 'v0\n' > "$(copy_path zgrow)/unique.dat"
  cat > "$W/head-hook" <<SH
[ "\$2" = "$(copy_path zgrow)" ] || exit 0
n=\$(( \$(cat "$W/head-count" 2>/dev/null || printf 0) + 1 ))
printf '%s\\n' "\$n" > "$W/head-count"
[ "\$n" = 3 ] || exit 0
printf 'appended\\n' >> "$(copy_path zgrow)/unique.dat"
: > "$W/head-hook-ran"
SH
  FAKE_GIT_HEAD_HOOK="$W/head-hook" FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=1 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ -e "$W/head-hook-ran" ] || fail "built: the hook never ran after the second proof"
  [ "$RC" = 1 ] || fail "built: content changed after preservation should exit 1, got $RC: $OUT"
  line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path zgrow)") \
    || fail "built: the changed content was not reported as FAILED: $OUT"
  assert_contains "$line" "changed after it was preserved" "built: the FAILED line did not name the content change"
  assert_contains "$line" "this run's preserve stays" "built: the report did not say the preserve of the old content was kept"
  assert_no_grep "$(copy_path zgrow) --execute-cleanup" "$W/closeout.log" "built: the driver executed after the content changed"
  registered zgrow || fail "built: the changed copy was removed"
  assert_equals "v0"$'\n'"appended" "$(cat "$(copy_path zgrow)/unique.dat")" "built: the copy's changed ignored file was touched"
  assert_equals 'v0' "$(cat "$(preserved_unique)")" "built: the preserve of the old content was lost"
  [ -z "$(ls -A "$HOMED/data/copy-sweep/retained" 2>/dev/null)" ] || fail "built: a retention receipt was written for an execute that never ran"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path c2)" "built: the refusal used the only release slot"
  assert_class c1 DEFERRED
  rm -f "$W/head-count" "$W/head-hook-ran"
  printf 'v0\n' > "$(copy_path zgrow)/unique.dat"
  FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=1 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the run that saw the content change back failed ($RC): $OUT"
  assert_class zgrow WAITING
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path c1)" "the deferred clean copy was not released"
  add_copy c3
  git -C "$SLOT" worktree lock --reason "$reason" "$(copy_path c3)"
  FAKE_GIT_HEAD_HOOK="$W/head-hook" FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=1 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ -e "$W/head-hook-ran" ] || fail "reused: the hook never ran after the second proof"
  [ "$RC" = 1 ] || fail "reused: content changed after the last proof should exit 1, got $RC: $OUT"
  line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path zgrow)") \
    || fail "reused: the changed content was not reported as FAILED: $OUT"
  assert_contains "$line" "changed after it was preserved" "reused: the FAILED line did not name the content change"
  assert_no_grep "$(copy_path zgrow) --execute-cleanup" "$W/closeout.log" "reused: the driver executed after the content changed"
  registered zgrow || fail "reused: the changed copy was removed"
  assert_equals 1 "$(preserved_unique | grep -c .)" "reused: a run that reused its earlier preserve preserved again"
  assert_equals 'v0' "$(cat "$(preserved_unique)")" "reused: the earlier preserve changed"
  [ -z "$(ls -A "$HOMED/data/copy-sweep/retained" 2>/dev/null)" ] || fail "reused: a retention receipt was written for an execute that never ran"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path c3)" "reused: the refusal used the only release slot"
  FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=1 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the quiet run failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path zgrow)" "the quiet run did not release the copy"
  ! registered zgrow || fail "the released copy is still registered"
  assert_equals 2 "$(preserved_unique | grep -c .)" "the quiet run did not preserve the new content exactly once"
  assert_equals "v0"$'\n'"v0,appended" "$(preserved_unique | while IFS= read -r kept; do paste -sd, - < "$kept"; done | sort)" \
    "the preserve of the old content or of the appended content is missing"
  pass "ignored content that changes after the last proof, after a preserve was built or an earlier preserve was reused, stops the release before the driver's execute, uses no release slot and keeps every preserved byte, and a later quiet run preserves the new content once and releases the copy"
}

# A writer outside the copy adds a new ignored file after preservation, at the
# copy's third HEAD read of the run (its second proof's), when the copy had a
# preservable file (existing) or none (empty).
test_a_new_ignored_file_after_preservation_waits_then_releases_once() {
  local shape reason line kept
  reason='vernant-session-active owner=launcher:999999 launcher=999999'
  for shape in existing empty; do
    make_world "add-after-proof-$shape"
    install_driver "$SLOT" "$W"
    printf 'outbox/\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
    add_copy zadd
    git -C "$SLOT" worktree lock --reason "$reason" "$(copy_path zadd)"
    add_copy c1
    git -C "$SLOT" worktree lock --reason "$reason" "$(copy_path c1)"
    if [ "$shape" = existing ]; then
      mkdir -p "$(copy_path zadd)/outbox"
      printf 'a\n' > "$(copy_path zadd)/outbox/a.msg"
    fi
    cat > "$W/head-hook" <<SH
[ "\$2" = "$(copy_path zadd)" ] || exit 0
n=\$(( \$(cat "$W/head-count" 2>/dev/null || printf 0) + 1 ))
printf '%s\\n' "\$n" > "$W/head-count"
[ "\$n" = 3 ] || exit 0
mkdir -p "$(copy_path zadd)/outbox"
printf 'b\\n' > "$(copy_path zadd)/outbox/b.msg"
: > "$W/head-hook-ran"
SH
    FAKE_GIT_HEAD_HOOK="$W/head-hook" FM_COPY_SWEEP_DRIVER_RELEASE_LIMIT=1 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ -e "$W/head-hook-ran" ] || fail "$shape: the hook never ran after the second proof"
    [ "$RC" = 1 ] || fail "$shape: a file added after preservation should exit 1, got $RC: $OUT"
    line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path zadd)") \
      || fail "$shape: the added file was not reported as FAILED: $OUT"
    assert_contains "$line" "changed after it was preserved" "$shape: the FAILED line did not name the content change"
    assert_not_contains "$line" "could not be recorded" "$shape: the content fingerprint was not recorded"
    assert_no_grep "$(copy_path zadd) --execute-cleanup" "$W/closeout.log" "$shape: the driver executed after a file was added"
    assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path c1)" "$shape: the refusal used the only release slot"
    registered zadd || fail "$shape: the copy was removed"
    [ -z "$(ls -A "$HOMED/data/copy-sweep/retained" 2>/dev/null)" ] || fail "$shape: a retention receipt was written for an execute that never ran"
    assert_equals 0 "$(find "$HOMED/data/copy-sweep" -path '*/nested-copy-preserved/*' -type f -name '*.msg' 2>/dev/null | wc -l | tr -d ' ')" \
      "$shape: the run kept a preserve although every original is still in the copy"
    assert_equals 'b' "$(cat "$(copy_path zadd)/outbox/b.msg")" "$shape: the added file was touched"
    printf 'c\n' > "$(copy_path zadd)/outbox/c.msg"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$shape: a copy whose content still changes must not fail the run, got $RC: $OUT"
    assert_class zadd WAITING
    assert_contains "$OUT" "content changing" "$shape: the WAITING reason is missing"
    assert_equals 0 "$(find "$HOMED/data/copy-sweep" -path '*/nested-copy-preserved/*' -type f -name '*.msg' 2>/dev/null | wc -l | tr -d ' ')" \
      "$shape: a copy whose content still changes was preserved"
    assert_equals 1 "$(grep -cFx "$SLOT|--cleanup-worktree $(copy_path zadd)" "$W/closeout.log")" \
      "$shape: the driver was called for a copy whose content still changes"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$shape: the quiet run failed ($RC): $OUT"
    assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path zadd)" "$shape: the quiet run did not release the copy"
    ! registered zadd || fail "$shape: the released copy is still registered"
    assert_equals 1 "$(grep -c -- "$(copy_path zadd) --execute-cleanup" "$W/closeout.log")" "$shape: the quiet run did not execute exactly once"
    kept=$(find "$HOMED/data/copy-sweep" -path '*/nested-copy-preserved/*' -type f -name '*.msg' 2>/dev/null | LC_ALL=C sort)
    if [ "$shape" = existing ]; then
      assert_equals "a b c" "$(printf '%s\n' "$kept" | while IFS= read -r f; do cat "$f"; done | tr '\n' ' ' | sed 's/ $//')" \
        "$shape: the quiet run did not preserve every file exactly once"
    else
      assert_equals "b c" "$(printf '%s\n' "$kept" | while IFS= read -r f; do cat "$f"; done | tr '\n' ' ' | sed 's/ $//')" \
        "$shape: the quiet run did not preserve every file exactly once"
    fi
    [ -z "$(ls -A "$HOMED/data/copy-sweep/waiting" 2>/dev/null)" ] || fail "$shape: the release left its waiting record"
  done
  pass "a new ignored file that appears after preservation, with or without an earlier preservable file, stops the release before execute with no release slot and no lost bytes, records the copy's content, so the next run that still sees it changing reports WAITING with no preserve and no driver call, and the first quiet run preserves once and releases the copy"
}

test_a_fifo_and_a_stale_socket_neither_block_release_nor_accumulate_preserves() {
  local run kept
  make_locked_copy_case special-entries dead
  install_driver "$SLOT" "$W"
  printf 'outbox/\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  mkdir -p "$(copy_path locked)/outbox"
  printf 'log line\n' > "$(copy_path locked)/outbox/channel.log"
  mkfifo "$(copy_path locked)/outbox/pipe"
  (cd "$(copy_path locked)/outbox" && python3 -c 'import socket; socket.socket(socket.AF_UNIX).bind("stale.sock")')
  [ -S "$(copy_path locked)/outbox/stale.sock" ] || fail "the fixture socket was not created"
  printf '{"allowed": false, "reason": "cleanup_lease_conflict"}\n' > "$W/execute-output"
  for run in 1 2; do
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 1 ] || fail "run $run: a temporary refusal should exit 1, got $RC: $OUT"
    assert_not_contains "$OUT" "could not be compared" "run $run: a FIFO or a socket made the content uncomparable"
    assert_equals "$run" "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" "run $run: the driver's execute was not reached"
    assert_contains "$OUT" "no preserve from this run is kept" "run $run: the run's preserve was not discarded"
    assert_equals 0 "$(find "$HOMED/data/copy-sweep" -path '*/nested-copy-preserved/*' -name channel.log 2>/dev/null | wc -l | tr -d ' ')" \
      "run $run: a quiet copy accumulated a preserve"
    [ -z "$(ls -A "$HOMED/data/copy-sweep/waiting" 2>/dev/null)" ] || fail "run $run: a quiet copy got a waiting record"
    registered locked || fail "run $run: a refused copy was removed"
  done
  rm -f "$W/execute-output"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the allowed run failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "the allowed run did not release the copy"
  ! registered locked || fail "the released copy is still registered"
  kept=$(find "$HOMED/data/copy-sweep" -path '*/nested-copy-preserved/*' -name channel.log -type f 2>/dev/null)
  assert_equals 1 "$(printf '%s\n' "$kept" | grep -c .)" "the release did not leave exactly one preserve"
  assert_equals 'log line' "$(cat "$kept")" "the preserved log changed"
  [ -p "${kept%/*}/pipe" ] || fail "the preserve does not hold the FIFO"
  pass "a preservable ignored directory holding a FIFO and a stale socket is compared as preservation copies it: temporary refusals discard each run's preserve with no waiting record, so preserves never accumulate, and the allowed run preserves once and releases the copy"
}

test_a_receipt_that_cannot_be_written_keeps_no_preserve_and_retries() {
  local run line
  make_locked_copy_case receipt-unwritable dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'durable state\n' > "$(copy_path locked)/unique.dat"
  mkdir -p "$HOMED/data/copy-sweep"
  : > "$HOMED/data/copy-sweep/retained"
  for run in 1 2; do
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 1 ] || fail "run $run: a receipt that cannot be written should exit 1, got $RC: $OUT"
    line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path locked)") \
      || fail "run $run: the refusal was not reported as FAILED: $OUT"
    assert_contains "$line" "cannot record the driver release" "run $run: the receipt failure was not named"
    assert_contains "$line" "no preserve from this run is kept" "run $run: the report did not say this run's preserve was discarded"
    assert_contains "$line" "next sweep run plans it again" "run $run: the report did not say the copy is retried"
    assert_equals '' "$(preserved_unique)" "run $run: a refusal before execute left this run's preserve behind"
    assert_equals 0 "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" "run $run: the driver executed without a receipt"
    assert_equals 'durable state' "$(cat "$(copy_path locked)/unique.dat")" "run $run: the copy's original ignored file changed"
    registered locked || fail "run $run: the copy is no longer registered"
  done
  rm -f "$HOMED/data/copy-sweep/retained"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the run with a writable receipt failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "the run with a writable receipt did not release the copy"
  assert_equals 1 "$(preserved_unique | grep -c .)" "the release did not leave exactly one preserve"
  assert_equals 'durable state' "$(cat "$(preserved_unique)")" "the released copy's preserve changed"
  pass "a driver-retention receipt that cannot be written before execute stops the release, discards that run's preserve while the copy still holds its lock and originals, so repeated refusals add no preserve, and the next run that can write it preserves once and releases the copy"
}

# complete_retained_fields <copy>: the key lines bin/fm-teardown.sh writes into a complete
# retained record for <copy> as the copy is now: its HEAD, status and ignored-payload
# fingerprints (read through the nested library's own snapshot, as the record writer does)
# and the identity of its creation-lock file. A complete record is valid only while these
# still describe the copy, so a fixture of a matching record carries the real values.
complete_retained_fields() {  # <copy>
  local copy=$1
  (
    # shellcheck source=/dev/null
    . "$ROOT/bin/fm-teardown-nested-lib.sh"
    teardown_retained_snapshot "$copy" || exit 1
    printf 'head=%s\nstatus-sha256=%s\npayload-sha256=%s\n' "$TEARDOWN_RET_HEAD" "$TEARDOWN_RET_STATUS" "$TEARDOWN_RET_PAYLOAD"
  ) || return 1
}

# The record bin/fm-teardown.sh writes when it closes a task around an own copy
# the driver kept is this sweep's receipt in its complete form: the same first
# four lines plus key=value lines. The sweep neither executes, preserves nor
# removes that copy while the record matches, and clears the record once the copy
# is gone.
test_a_teardown_retained_record_protects_the_copy_and_is_cleared_with_it() {
  local copy admin hash record identity lock before line calls
  make_locked_copy_case teardown-record dead
  install_driver "$SLOT" "$W"
  copy=$(copy_path locked)
  admin=$(git -C "$copy" rev-parse --absolute-git-dir)
  lock=$(shasum -a 256 "$admin/locked" | awk '{print $1}')
  if [ "$(uname)" = Darwin ]; then identity=$(/usr/bin/stat -f %i:%B "$copy/.git"); else identity=$(stat -c %i:%W "$copy/.git"); fi
  hash=$(printf '%s' "$copy" | shasum -a 256 | awk '{print $1}')
  record="$HOMED/data/copy-sweep/retained/$hash"
  mkdir -p "${record%/*}"
  {
    printf 'lock-sha256=%s\ncopy=%s\nidentity=%s\n' "$lock" "$copy" "$identity"
    printf 'the closeout driver kept this copy (exit 3, cleanup_ignored_payload_archived_tree_retained) for task t\n'
    printf 'task=t\nslot=%s\nreason=cleanup_ignored_payload_archived_tree_retained\nrecorded-at=2026-11-03T00:00:00Z\n' "$SLOT"
    complete_retained_fields "$copy" || fail "the fixture record's fields could not be read"
  } > "$record"
  before=$(shasum -a 256 "$record")
  snap "$copy" > "$W/copy.before"
  for mode in report apply apply; do
    if [ "$mode" = report ]; then run_sweep; else FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply; fi
    [ "$RC" = 0 ] || fail "$mode: the run failed ($RC): $OUT"
    assert_class locked HELD-LOCKED
    line=$(printf '%s\n' "$OUT" | grep -F "$copy" | head -n 1)
    assert_contains "$line" "driver retained this copy: the closeout driver kept this copy (exit 3, cleanup_ignored_payload_archived_tree_retained)" "$mode: the held reason did not show the record's sentence"
    assert_not_contains "$line" "payload-sha256" "$mode: the held reason leaked the record's key lines"
    calls=0
    [ ! -e "$W/closeout.log" ] || calls=$(wc -l < "$W/closeout.log" | tr -d ' ')
    assert_equals 0 "$calls" "$mode: the sweep asked the driver about a copy the record keeps"
    assert_equals "$before" "$(shasum -a 256 "$record")" "$mode: the sweep rewrote the teardown record"
    snap "$copy" | cmp -s - "$W/copy.before" || fail "$mode: the sweep changed the kept copy"
    registered locked || fail "$mode: the kept copy is no longer registered"
  done
  git -C "$SLOT" worktree unlock "$copy"
  git -C "$SLOT" worktree remove --force "$copy"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the run after the copy was removed failed ($RC): $OUT"
  assert_contains "$OUT" "RECEIPT-CLEARED" "a record for a copy that is gone was not cleared"
  [ ! -e "$record" ] || fail "a record for a copy that is gone survived"
  pass "a teardown-written retained record keeps the sweep from executing, preserving or removing the copy, shows one line as the hold reason, and is cleared with the copy"
}

# F7 (round 4): a complete retained record holds the copy only while it still describes
# it: its HEAD, its status, its ignored payload and its creation lock are part of the
# answer. After a changed ignored payload, after a new pushed commit, and after the creation
# lock is replaced by a new file with the same bytes (F5), the report form no longer shows
# the record's hold and writes nothing, and the --apply form assesses the copy afresh (the
# payload and lock cases reach the driver). Controls: the unchanged copy is held by
# both forms with no driver call; a record that cannot be read, and a payload that cannot
# be read, still hold the copy and the driver is not asked.
test_a_teardown_retained_record_keeps_holding_a_changed_copy_until_its_lock_or_copy_changes() {
  local copy hash record calls kind line before admin
  for kind in payload head lock-file unreadable-record unreadable-payload lock-bytes; do
    make_locked_copy_case "teardown-record-changed-$kind" dead
    install_driver "$SLOT" "$W"
    copy=$(copy_path locked)
    printf 'unique.dat\n' >> "$(git -C "$copy" rev-parse --path-format=absolute --git-path info/exclude)"
    printf 'first payload\n' > "$copy/unique.dat"
    hash=$(printf '%s' "$copy" | shasum -a 256 | awk '{print $1}')
    record="$HOMED/data/copy-sweep/retained/$hash"
    mkdir -p "${record%/*}"
    {
      printf 'lock-sha256=%s\ncopy=%s\nidentity=%s\n' "$(shasum -a 256 "$(git -C "$copy" rev-parse --absolute-git-dir)/locked" | awk '{print $1}')" "$copy" \
        "$(if [ "$(uname)" = Darwin ]; then /usr/bin/stat -f %i:%B "$copy/.git"; else stat -c %i:%W "$copy/.git"; fi)"
      printf 'the closeout driver kept this copy (exit 3, cleanup_ignored_payload_archived_tree_retained) for task t\n'
      printf 'task=t\nslot=%s\nreason=cleanup_ignored_payload_archived_tree_retained\nrecorded-at=2026-11-03T00:00:00Z\n' "$SLOT"
      complete_retained_fields "$copy" || fail "$kind: the fixture record's fields could not be read"
    } > "$record"
    for mode in report apply; do
      if [ "$mode" = report ]; then run_sweep; else FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply; fi
      assert_class locked HELD-LOCKED
      assert_contains "$(printf '%s\n' "$OUT" | grep -F "$copy" | head -n 1)" "driver retained this copy" "$kind unchanged $mode: the matching record did not hold the copy"
    done
    case "$kind" in
      payload) printf 'second payload\n' > "$copy/unique.dat" ;;
      head)
        git -C "$copy" -c user.email=t@t -c user.name=t commit -q --allow-empty -m next
        git -C "$copy" push -q origin "fm/locked"
        ;;
      lock-file)
        # The creation lock replaced by a new file with the same bytes: the same lock bytes.
        admin=$(git -C "$copy" rev-parse --absolute-git-dir)
        cp -p "$admin/locked" "$admin/locked.new"
        mv -f "$admin/locked.new" "$admin/locked"
        ;;
      unreadable-record) chmod 000 "$record" ;;
      unreadable-payload) chmod 000 "$copy/unique.dat" ;;
      lock-bytes)
        # The control: a different creation lock makes the record stale.
        admin=$(git -C "$copy" rev-parse --absolute-git-dir)
        printf '%s 1\n' "$(cat "$admin/locked")" > "$admin/locked"
        ;;
    esac
    before=$(perl -e 'printf "%o", (lstat $ARGV[0])[2]' "$record")$(cat "$record" 2>/dev/null | shasum -a 256)
    run_sweep
    line=$(printf '%s\n' "$OUT" | grep -F "$copy" | head -n 1)
    assert_equals "$before" "$(perl -e 'printf "%o", (lstat $ARGV[0])[2]' "$record")$(cat "$record" 2>/dev/null | shasum -a 256)" "$kind changed report: the report form wrote or cleared the record"
    case "$kind" in
      lock-bytes)
        assert_not_contains "$line" "driver retained this copy" "$kind changed report: a record of another lock still held the copy: $line"
        FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
        assert_contains "$OUT" "RECEIPT-CLEARED" "$kind changed apply: the stale record was not cleared"
        ;;
      *)
        assert_class locked HELD-LOCKED
        assert_contains "$line" "driver retained this copy" "$kind changed report: the record stopped holding a copy whose lock and identity it still describes: $line"
        FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
        assert_class locked HELD-LOCKED
        [ -e "$record" ] || fail "$kind changed apply: --apply cleared the record of a copy that is still kept"
        calls=0
        [ ! -e "$W/closeout.log" ] || calls=$(wc -l < "$W/closeout.log" | tr -d ' ')
        assert_equals 0 "$calls" "$kind changed: the sweep asked the driver about a copy its record still holds"
        chmod 644 "$record" "$copy/unique.dat" 2>/dev/null || true
        ;;
    esac
  done
  pass "a teardown-written retained record keeps holding its copy after its payload, HEAD or lock file changes and while it or the payload cannot be read (no driver call, never cleared by --apply), and goes stale only once the copy's creation lock bytes differ"
}

# A lane home wrote the retained record (it closed its task around the kept copy in
# the shared pool); a sweep run from another home must not ask the driver for the
# copy again, must not write, clear or claim the lane's record, and holds the copy
# when the lane's records cannot be read.
xhome_record() {  # <copy> <record-path>
  local copy=$1 record=$2 admin lock identity
  admin=$(git -C "$copy" rev-parse --absolute-git-dir)
  lock=$(shasum -a 256 "$admin/locked" | awk '{print $1}')
  if [ "$(uname)" = Darwin ]; then identity=$(/usr/bin/stat -f %i:%B "$copy/.git"); else identity=$(stat -c %i:%W "$copy/.git"); fi
  mkdir -p "${record%/*}"
  {
    printf 'lock-sha256=%s\ncopy=%s\nidentity=%s\n' "$lock" "$copy" "$identity"
    printf 'the closeout driver kept this copy (exit 3, cleanup_ignored_payload_archived_tree_retained) for task t\n'
    printf 'task=t\nslot=%s\nreason=cleanup_ignored_payload_archived_tree_retained\nrecorded-at=2026-11-03T00:00:00Z\n' "$SLOT"
    complete_retained_fields "$copy" || fail "the fixture record's fields could not be read"
  } > "$record"
}

test_a_sweep_from_another_home_does_not_ask_the_driver_for_a_copy_a_lane_record_holds() {
  local copy hash record before mode line calls
  make_locked_copy_case xhome-record dead
  install_driver "$SLOT" "$W"
  make_lane l1
  copy=$(copy_path locked)
  hash=$(printf '%s' "$copy" | shasum -a 256 | awk '{print $1}')
  # Control: with no record anywhere the copy goes to the driver as before.
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep
  [ "$RC" = 0 ] || fail "control report failed ($RC): $OUT"
  assert_class locked PENDING-DRIVER
  record="$W/lane-l1/data/copy-sweep/retained/$hash"
  xhome_record "$copy" "$record"
  before=$(shasum -a 256 "$record")
  snap "$copy" > "$W/copy.before"
  for mode in report apply apply; do
    if [ "$mode" = report ]; then FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep; else FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply; fi
    [ "$RC" = 0 ] || fail "$mode: the run failed ($RC): $OUT"
    assert_class locked HELD-LOCKED
    line=$(printf '%s\n' "$OUT" | grep -F "$copy" | head -n 1)
    assert_contains "$line" "recorded by another local home" "$mode: the hold reason did not name the other home's record"
    calls=0
    [ ! -e "$W/closeout.log" ] || calls=$(wc -l < "$W/closeout.log" | tr -d ' ')
    assert_equals 0 "$calls" "$mode: the sweep asked the driver about a copy another home's record keeps"
    assert_equals "$before" "$(shasum -a 256 "$record")" "$mode: the sweep rewrote the lane's record"
    [ ! -e "$HOMED/data/copy-sweep/retained/$hash" ] || fail "$mode: the sweep wrote a competing record of its own"
    snap "$copy" | cmp -s - "$W/copy.before" || fail "$mode: the sweep changed the kept copy"
  done
  # The lane's record holds by the receipt rules: a new pushed commit does not end the hold
  # (the copy and its lock are the same), and the sweep still never writes, clears or claims
  # the lane's record.
  git -C "$copy" -c user.email=t@t -c user.name=t commit -q --allow-empty -m next
  git -C "$copy" push -q origin "fm/locked"
  for mode in report apply; do
    if [ "$mode" = report ]; then FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep; else FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply; fi
    line=$(printf '%s\n' "$OUT" | grep -F "$copy" | head -n 1)
    assert_contains "$line" "recorded by another local home" "changed $mode: the lane's record stopped holding a copy it still describes: $line"
    calls=0
    [ ! -e "$W/closeout.log" ] || calls=$(wc -l < "$W/closeout.log" | tr -d ' ')
    assert_equals 0 "$calls" "changed $mode: the sweep asked the driver about a copy another home's record keeps"
    assert_equals "$before" "$(shasum -a 256 "$record")" "changed $mode: the sweep wrote or cleared the lane's record"
  done
  pass "a sweep run from another home holds a copy a lane's retained record keeps, also after the copy's HEAD moved: no driver call, no write to the lane's record, no competing record"
}

test_a_sweep_holds_a_copy_when_another_homes_records_cannot_be_read() {
  local copy mode calls
  for mode in unreadable-folder unsearchable-data skipped-home searchable-unreadable-retained searchable-unreadable-folder searchable-unreadable-data; do
    make_locked_copy_case "xhome-$mode" dead
    install_driver "$SLOT" "$W"
    make_lane l1
    copy=$(copy_path locked)
    case "$mode" in
      unreadable-folder) mkdir -p "$W/lane-l1/data/copy-sweep/retained"; chmod 000 "$W/lane-l1/data/copy-sweep/retained" ;;
      unsearchable-data) mkdir -p "$W/lane-l1/data/copy-sweep/retained"; chmod 000 "$W/lane-l1/data" ;;
      skipped-home) rm -rf "$W/lane-l1" ;;
      # Searchable but not readable: the directory lists as empty, so its records are unknown.
      searchable-unreadable-retained) mkdir -p "$W/lane-l1/data/copy-sweep/retained"; chmod 111 "$W/lane-l1/data/copy-sweep/retained" ;;
      searchable-unreadable-folder) mkdir -p "$W/lane-l1/data/copy-sweep/retained"; chmod 111 "$W/lane-l1/data/copy-sweep" ;;
      searchable-unreadable-data) mkdir -p "$W/lane-l1/data/copy-sweep/retained"; chmod 111 "$W/lane-l1/data" ;;
    esac
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    chmod 755 "$W/lane-l1/data" 2>/dev/null || true
    chmod 755 "$W/lane-l1/data/copy-sweep" 2>/dev/null || true
    chmod 755 "$W/lane-l1/data/copy-sweep/retained" 2>/dev/null || true
    [ "$RC" = 0 ] || fail "$mode: the run failed ($RC): $OUT"
    assert_class locked HELD-LOCKED
    calls=0
    [ ! -e "$W/closeout.log" ] || calls=$(wc -l < "$W/closeout.log" | tr -d ' ')
    assert_equals 0 "$calls" "$mode: the sweep asked the driver when another home's records were unknown"
    registered locked || fail "$mode: the copy is no longer registered"
  done
  pass "a sweep holds a locked copy and asks the driver nothing when another home's retained records, or the home itself, cannot be read"
}

# A receipt is cleared only when its copy is positively gone (the kernel says it does not
# exist). A copy that cannot be looked up because a directory above it cannot be searched is
# unknown, not gone: its receipt stays, and is still there when the access is restored.
test_a_receipt_survives_while_its_copy_cannot_be_looked_up_and_is_cleared_only_when_it_is_gone() {
  local copy hash record parent
  [ "$(id -u)" != 0 ] || { pass "skipped as root: a directory permission does not stop root"; return 0; }
  make_locked_copy_case receipt-unobservable dead
  install_driver "$SLOT" "$W"
  copy=$(copy_path locked)
  hash=$(printf '%s' "$copy" | shasum -a 256 | awk '{print $1}')
  record="$HOMED/data/copy-sweep/retained/$hash"
  xhome_record "$copy" "$record"
  parent=$(dirname "$copy")
  chmod 000 "$parent"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  chmod 755 "$parent"
  assert_not_contains "$OUT" "RECEIPT-CLEARED" "a receipt was cleared while its copy could not be looked up"
  [ -e "$record" ] || fail "the receipt of a copy that could not be looked up was removed"
  [ -e "$copy" ] || fail "the copy is gone after the access was restored"
  # Control: once the copy really is gone the apply clears the receipt.
  git -C "$SLOT" worktree unlock "$copy"
  git -C "$SLOT" worktree remove --force "$copy"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  assert_contains "$OUT" "RECEIPT-CLEARED" "the receipt of a copy that is gone was not cleared"
  [ ! -e "$record" ] || fail "the receipt of a copy that is gone survived"
  pass "a retained receipt survives while its copy cannot be looked up and is cleared only once the copy is positively gone"
}

test_a_long_sorted_key_refusal_still_shows_the_drivers_reason() {
  local shape reason long line retained
  for shape in kept failed; do
    if [ "$shape" = kept ]; then reason=cleanup_ignored_payload_archived_tree_retained; else reason=cleanup_policy_not_allowed; fi
    make_locked_copy_case "long-reason-$shape" dead
    install_driver "$SLOT" "$W"
    retained="$HOMED/data/copy-sweep/retained"
    long=$(head -c 700 /dev/zero | tr '\0' x)
    printf '{"allowed": false, "cleanup_command": ["%s", "TAIL-MARKER-NOT-SHOWN"], "reason": "%s"}\n' "$long" "$reason" > "$W/plan-output"
    printf '3\n' > "$W/plan-exit"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$shape: a refused long plan failed the run ($RC): $OUT"
    assert_class locked HELD-LOCKED
    assert_contains "$OUT" "$reason: {\"allowed\": false" "$shape: the plan's reason did not come first"
    assert_not_contains "$OUT" "TAIL-MARKER-NOT-SHOWN" "$shape: the plan's text was not capped"
    rm -f "$W/plan-output" "$W/plan-exit"
    printf '{"allowed": false, "cleanup_command": ["%s", "TAIL-MARKER-NOT-SHOWN"], "reason": "%s"}\n' "$long" "$reason" > "$W/execute-output"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    if [ "$shape" = kept ]; then
      [ "$RC" = 0 ] || fail "$shape: a retained refusal failed the run ($RC): $OUT"
      line=$(printf '%s\n' "$OUT" | grep -F "KEPT"$'\t'"$(copy_path locked)") || fail "$shape: the retention was not reported as KEPT: $OUT"
    else
      [ "$RC" = 1 ] || fail "$shape: a refused execute should exit 1, got $RC: $OUT"
      line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path locked)") || fail "$shape: the refusal was not reported as FAILED: $OUT"
    fi
    assert_contains "$line" "(exit 3): $reason: {\"allowed\": false" "$shape: the execute reason did not come first"
    assert_not_contains "$line" "TAIL-MARKER-NOT-SHOWN" "$shape: the execute text was not capped"
    grep -rqF "exit 3: $reason: {\"allowed\": false" "$retained" || fail "$shape: the retention receipt lost the driver's reason"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$shape: the held rerun failed ($RC): $OUT"
    assert_class locked HELD-LOCKED
    assert_contains "$OUT" "driver retained this copy: exit 3: $reason: {" "$shape: the held reason lost the driver's reason"
    registered locked || fail "$shape: the refused copy is no longer registered"
  done
  pass "a driver answer whose sorted keys put its reason past 600 characters still shows that reason first in the plan hold, the KEPT or FAILED line, the receipt and the later held reason"
}

test_a_failed_preservation_is_the_sweeps_own_human_only_refusal() {
  local admin line
  make_locked_copy_case preservefailed dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'durable state\n' > "$(copy_path locked)/unique.dat"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$FAKEBIN/cp"
  chmod +x "$FAKEBIN/cp"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "a failed preservation should exit 1, got $RC: $OUT"
  line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path locked)") \
    || fail "the failed preservation was not reported as FAILED: $OUT"
  assert_contains "$line" "could not be preserved" "the FAILED line did not say what failed"
  assert_contains "$line" "human-only-exit: " "the failed preservation did not end in a human-only question"
  assert_contains "$line" "The next sweep run tries again" "the FAILED line did not say what happens next"
  assert_not_contains "$OUT" "completing-command:" "a sweep refusal printed a command"
  assert_not_contains "$OUT" "fm-teardown.sh" "a sweep refusal named a teardown command built from its release id"
  assert_not_contains "$OUT" "FM_FRICTION_OPERATION_ID" "a sweep refusal printed a friction-correlated route"
  assert_not_contains "$OUT" "REMOVED" "a copy whose preservation failed was reported removed"
  assert_absent "$HOMED/state/friction.jsonl" "a sweep refusal wrote a friction event under its synthetic release id"
  [ -e "$(copy_path locked)" ] || fail "a copy whose preservation failed was removed"
  registered locked || fail "a copy whose preservation failed is no longer registered"
  [ -f "$admin/locked" ] || fail "a copy whose preservation failed lost its lock"
  assert_equals 'durable state' "$(cat "$(copy_path locked)/unique.dat")" "the ignored file changed"
  [ ! -e "$HOMED/data/copy-sweep.log" ] || fail "a copy whose preservation failed was logged as removed"
  assert_equals "$SLOT|--cleanup-worktree $(copy_path locked)" "$(cat "$W/closeout.log")" \
    "the driver was asked for more than its plan"
  pass "a copy whose ignored files cannot be preserved stays locked and registered, the sweep's own FAILED line ends in a human-only question with no command and no friction event, and the run exits 1"
}

test_a_failed_preservation_leaves_no_staging_directory() {
  local admin n real_cp
  make_locked_copy_case stagefailed dead
  install_driver "$SLOT" "$W"
  printf 'good.dat\nunreadable.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'copied before the failure\n' > "$(copy_path locked)/good.dat"
  printf 'cannot be copied\n' > "$(copy_path locked)/unreadable.dat"
  real_cp=$(command -v cp)
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> %q\ncase "$*" in *unreadable.dat*) exit 1 ;; esac\nexec %q "$@"\n' "$W/cp.log" "$real_cp" > "$FAKEBIN/cp"
  chmod +x "$FAKEBIN/cp"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  for n in 1 2; do
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 1 ] || fail "failed preservation $n should exit 1, got $RC: $OUT"
    assert_contains "$OUT" "could not be preserved" "run $n did not report the failed preservation"
    assert_equals "$n" "$(grep -c 'good.dat' "$W/cp.log")" "run $n did not copy the readable file before it failed"
    assert_equals "$n" "$(grep -c 'unreadable.dat' "$W/cp.log")" "run $n did not reach the unreadable file"
    assert_equals 0 "$(find "$HOMED/data/copy-sweep" -name '.staging-*' 2>/dev/null | wc -l | tr -d ' ')" \
      "failed preservation $n left a staging directory behind"
  done
  [ -e "$(copy_path locked)" ] || fail "a copy whose preservation failed was removed"
  registered locked || fail "a copy whose preservation failed is no longer registered"
  [ -f "$admin/locked" ] || fail "a copy whose preservation failed lost its lock"
  assert_equals 'copied before the failure' "$(cat "$(copy_path locked)/good.dat")" "the readable ignored file changed"
  assert_equals 'cannot be copied' "$(cat "$(copy_path locked)/unreadable.dat")" "the unreadable ignored file changed"
  assert_not_contains "$(cat "$W/closeout.log")" "--execute-cleanup" "the driver executed after a failed preservation"
  pass "a failed preservation removes the staging directory it built, so repeated failed sweeps leave no staging bytes behind"
}

test_a_lock_that_stops_being_vernants_after_the_plan_is_not_released() {
  local admin line
  make_locked_copy_case relocked dead
  install_driver "$SLOT" "$W"
  : > "$W/plan-relock"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "a lock that changed after its plan should exit 1, got $RC: $OUT"
  line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path locked)") \
    || fail "the changed lock was not reported as FAILED: $OUT"
  assert_contains "$line" "not the supported Vernant creation-lock format" "the FAILED line did not name the changed lock"
  assert_not_contains "$OUT" "completing-command:" "a sweep refusal printed a command"
  assert_not_contains "$OUT" "REMOVED" "a copy whose lock changed was reported removed"
  [ -e "$(copy_path locked)" ] || fail "a copy whose lock changed was removed"
  registered locked || fail "a copy whose lock changed is no longer registered"
  assert_equals 'hand-held by an operator' "$(cat "$admin/locked")" "the sweep touched the lock someone else took"
  assert_equals "$SLOT|--cleanup-worktree $(copy_path locked)" "$(cat "$W/closeout.log")" \
    "the driver was asked to release a copy whose lock was no longer Vernant's"
  pass "a copy whose creation lock became someone else's after its plan stays locked, is not released by the driver, and is reported as the sweep's own refusal"
}

test_ownership_or_lock_change_during_preservation_prevents_release() {
  local shape admin before real_cp line
  real_cp=$(command -v cp)
  for shape in owner owner-delete owner-overwrite lock; do
    make_locked_copy_case "preserve-change-$shape" dead
    install_driver "$SLOT" "$W"
    printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
    printf 'durable state\n' > "$(copy_path locked)/unique.dat"
    admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
    if [ "$shape" = lock ]; then
      printf 'printf "vernant-session-active owner=01234567-89ab-cdef-0123-456789abcdef launcher=999999\\n" > %q\n' "$admin/locked" > "$W/cp-hook"
    else
      printf 'printf "worktree=%%s\\nkind=ship\\n" %q > %q\n' "$(copy_path locked)" "$HOMED/state/late-owner.meta" > "$W/cp-hook"
    fi
    case "$shape" in
      owner-delete) printf 'rm -f %q\n' "$(copy_path locked)/unique.dat" >> "$W/cp-hook" ;;
      owner-overwrite) printf 'printf "new owner state\\n" > %q\n' "$(copy_path locked)/unique.dat" >> "$W/cp-hook" ;;
    esac
    cat > "$FAKEBIN/cp" <<SH
#!/usr/bin/env bash
"$real_cp" "\$@" || exit
if [ ! -e "$W/cp-hook-ran" ]; then
  : > "$W/cp-hook-ran"
  bash "$W/cp-hook"
fi
SH
    chmod +x "$FAKEBIN/cp"
    before=$(shasum -a 256 "$admin/locked")
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ -e "$W/cp-hook-ran" ] || fail "$shape: preservation never copied, so the proof after it was not exercised"
    [ "$RC" = 1 ] || fail "$shape: a change during preservation should exit 1, got $RC: $OUT"
    line=$(printf '%s\n' "$OUT" | grep -F "FAILED"$'\t'"$(copy_path locked)") \
      || fail "$shape: the change during preservation was not reported as FAILED: $OUT"
    assert_contains "$line" "the copy was left" "$shape: the FAILED line did not say the copy was left"
    if [ "$shape" != lock ]; then
      assert_contains "$line" "late-owner's active record" "the task record that appeared during preservation was not named"
      assert_contains "$line" "no longer proven" "the FAILED line did not say the copy is no longer proven"
      assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "the sweep changed the lock of a copy a task claimed"
    else
      assert_contains "$line" "changed HEAD or creation-lock bytes" "the lock that replaced the original during preservation was not detected"
      assert_equals 'vernant-session-active owner=01234567-89ab-cdef-0123-456789abcdef launcher=999999' "$(cat "$admin/locked")" \
        "the sweep changed the lock that replaced the original"
    fi
    assert_not_contains "$OUT" "REMOVED" "$shape: a copy that changed during preservation was reported removed"
    registered locked || fail "$shape: a copy that changed during preservation is no longer registered"
    [ -f "$admin/locked" ] || fail "$shape: a copy that changed during preservation lost its lock"
    case "$shape" in
      owner-delete) [ ! -e "$(copy_path locked)/unique.dat" ] || fail "owner-delete: the owner's deletion was undone" ;;
      owner-overwrite) assert_equals 'new owner state' "$(cat "$(copy_path locked)/unique.dat")" "owner-overwrite: the owner's write was undone" ;;
      *) assert_equals 'durable state' "$(cat "$(copy_path locked)/unique.dat")" "$shape: the ignored file changed" ;;
    esac
    assert_equals "$SLOT|--cleanup-worktree $(copy_path locked)" "$(cat "$W/closeout.log")" \
      "$shape: the driver was asked for more than its plan"
    assert_equals 0 "$(find "$HOMED/data/copy-sweep/retained" -type f 2>/dev/null | wc -l | tr -d ' ')" \
      "$shape: a retention receipt was written for a release that never ran"
    case "$shape" in
      owner) assert_equals '' "$(preserved_unique)" "owner: a proof that failed while the copy kept its lock and originals left this run's preserve behind" ;;
      lock) assert_equals 'durable state' "$(cat "$(preserved_unique)")" "lock: the preserve of a copy whose lock changed was discarded" ;;
      *) assert_equals 'durable state' "$(cat "$(preserved_unique)")" "$shape: the preserve was discarded although the copy no longer holds the original" ;;
    esac
    [ ! -e "$HOMED/data/copy-sweep.log" ] || fail "$shape: a copy that changed during preservation was logged as removed"
    if [ "$shape" = lock ]; then
      assert_contains "$line" "because the copy's identity or creation-lock bytes changed" "lock: the kept preserve did not name the changed lock as its cause"
      FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
      [ "$RC" = 0 ] || fail "lock: the later quiet run failed ($RC): $OUT"
      assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "lock: the later quiet run did not release the copy"
      assert_equals 1 "$(preserved_unique | grep -c .)" "lock: the later quiet run preserved the bytes its latest preserve already holds"
      assert_equals 1 "$(grep -c -- '--execute-cleanup' "$W/closeout.log")" "lock: the later quiet run did not call the driver's release exactly once"
    fi
  done
  pass "a task record or a different valid lock appearing during preservation stops the release after the copy, with no execute and no receipt; this run's preserve is discarded only while the copy keeps the plan's lock and every preserved original unchanged, and a later quiet run whose content equals that kept preserve releases the copy through the driver without preserving it again"
}

test_retained_ignored_payload_is_kept_once_without_growth() {
  local admin before first n
  make_locked_copy_case retained-ignored dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'unique retained bytes\n' > "$(copy_path locked)/unique.dat"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  before=$(shasum -a 256 "$admin/locked")
  : > "$W/retain-ignored"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "a driver-retained ignored payload must not fail the sweep: $OUT"
  assert_contains "$OUT" "KEPT"$'\t'"$(copy_path locked)" "retention was not reported as KEPT"
  assert_contains "$OUT" "cleanup_ignored_payload_archived_tree_retained" "the driver's retention reason was lost"
  first=$(snap "$HOMED/data/copy-sweep")
  for n in 2 3; do
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "retained rerun $n failed: $OUT"
    assert_class locked HELD-LOCKED
    assert_equals "$first" "$(snap "$HOMED/data/copy-sweep")" "rerun $n changed or grew preservation"
    assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "retention changed the lock"
    registered locked || fail "retained copy was unregistered"
  done
  assert_equals 2 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "retained copy was driven again"
  assert_equals 'unique retained bytes' "$(cat "$(copy_path locked)/unique.dat")" "retention lost source bytes"
  pass "exit-3 ignored-payload retention is KEPT, keeps its lock and source, and repeated sweeps neither preserve nor execute again"
}

test_task_record_appearing_during_plan_prevents_release() {
  local admin before
  make_locked_copy_case plan-new-owner dead
  install_driver "$SLOT" "$W"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  before=$(shasum -a 256 "$admin/locked")
  printf "printf \"worktree=%%s\\\\nkind=ship\\\\n\" \"\$1\" > %q\n" "$HOMED/state/new-owner.meta" > "$W/plan-hook"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "a changed proof was not reported: $OUT"
  assert_contains "$OUT" "new-owner's active record" "post-plan owner was not named"
  registered locked || fail "copy newly claimed during planning was removed"
  assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "new owner's lock changed"
  assert_equals 1 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "execute ran after ownership changed"
  assert_absent "$HOMED/data/copy-sweep" "changed ownership was checked only after preservation"
  pass "a task record appearing during the driver plan prevents preservation and release"
}

test_valid_lock_replacement_during_plan_prevents_release() {
  local admin
  make_locked_copy_case plan-new-lock dead
  install_driver "$SLOT" "$W"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  printf 'printf "vernant-session-active owner=01234567-89ab-cdef-0123-456789abcdef launcher=999999\\n" > %q\n' "$admin/locked" > "$W/plan-hook"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "a replaced creation lock was not reported: $OUT"
  assert_contains "$OUT" "changed HEAD or creation-lock bytes" "valid replacement was not detected"
  assert_equals 'vernant-session-active owner=01234567-89ab-cdef-0123-456789abcdef launcher=999999' "$(cat "$admin/locked")" "replacement lock was changed by sweep"
  registered locked || fail "a different valid lock was released"
  assert_equals 1 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "execute ran on a different lock"
  pass "a different but valid Vernant lock appearing during the plan is never released"
}

test_extra_lock_lines_are_held_byte_identical() {
  local reason admin before n=0
  for reason in $'vernant-session-active owner=launcher:999999 launcher=999999\noperator hold' \
      $'vernant-session-active owner=launcher:999999 launcher=999999\n'; do
    n=$((n + 1))
    make_world "malformed-lock-$n"
    add_copy locked
    install_driver "$SLOT" "$W"
    git -C "$SLOT" worktree lock --reason "$reason" "$(copy_path locked)"
    admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
    if [[ $reason == *$'\n' ]]; then
      # Git may normalize the reason's terminal newline. Construct an actual
      # extra lock line rather than assuming argv preserved that byte.
      printf '\n' >> "$admin/locked"
      [ "$(wc -l < "$admin/locked")" -ge 2 ] || fail "the multiline-lock fixture has only one line"
    fi
    before=$(shasum -a 256 "$admin/locked")
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "unknown lock failed the run: $OUT"
    assert_class locked HELD-LOCKED
    assert_contains "$OUT" "not the supported Vernant creation-lock format" "unsupported lock format was not explained"
    assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "unsupported lock bytes changed"
    registered locked || fail "an unsupported lock's copy was removed"
    assert_absent "$W/closeout.log" "unsupported lock reached the driver"
  done
  pass "extra lock lines stay byte-identical and never reach the driver"
}

test_binary_creation_lock_is_held_byte_identical() {
  local admin before
  make_world binary-lock
  add_copy locked
  install_driver "$SLOT" "$W"
  git -C "$SLOT" worktree lock --reason \
    'vernant-session-active owner=launcher:999999 launcher=999999' "$(copy_path locked)"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  printf 'vernant-session-active owner=launcher:999999 launcher=999999\000\n' > "$admin/locked"
  before=$(shasum -a 256 "$admin/locked")
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "binary lock failed the run: $OUT"
  assert_class locked HELD-LOCKED
  assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "binary lock bytes changed"
  registered locked || fail "a binary lock's copy was removed"
  assert_absent "$W/closeout.log" "binary lock reached the driver"
  pass "NUL bytes cannot normalize an unsupported lock into an allowed creation lock"
}

test_failed_driver_removal_cannot_be_retried_as_unlocked() {
  local before
  make_locked_copy_case partial-release dead
  install_driver "$SLOT" "$W"
  : > "$W/fail-after-unlock"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 1 ] || fail "partial driver release did not fail the first run: $OUT"
  assert_contains "$OUT" "injected removal failure after driver released the lock" "driver failure text was lost"
  before=$(snap "$(copy_path locked)")
  rm -f "$W/fail-after-unlock"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "retained partial release failed on rerun: $OUT"
  assert_class locked HELD-LOCKED
  registered locked || fail "partially released copy was removed on the next sweep"
  assert_equals "$before" "$(snap "$(copy_path locked)")" "retained partial copy changed"
  assert_equals 2 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "partial release retried the driver"
  assert_no_grep 'worktree remove' "$W/git.log" "partial release was retried by plain removal"
  pass "a driver that releases its lock but fails removal leaves a durable protection against later plain removal"
}

test_a_stale_retention_receipt_does_not_hold_a_new_copy_at_the_same_path() {
  local shape second head pid retained
  for shape in gone replaced unlocked; do
    make_locked_copy_case "stale-receipt-$shape" dead
    install_driver "$SLOT" "$W"
    printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
    printf 'old bytes\n' > "$(copy_path locked)/unique.dat"
    head=$(git -C "$(copy_path locked)" rev-parse HEAD)
    retained="$HOMED/data/copy-sweep/retained"
    : > "$W/retain-ignored"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$shape: the retained first run failed ($RC): $OUT"
    assert_contains "$OUT" "KEPT"$'\t'"$(copy_path locked)" "$shape: the driver's retention was not reported"
    assert_equals 1 "$(find "$retained" -type f | wc -l | tr -d ' ')" "$shape: the retained copy has no single receipt"
    rm -f "$W/retain-ignored"
    ln "$(copy_path locked)/.git" "$W/old-dot-git" || fail "$shape: fixture could not keep the old copy's .git inode"
    git -C "$SLOT" worktree unlock "$(copy_path locked)" || fail "$shape: fixture could not unlock the old copy"
    git -C "$SLOT" worktree remove "$(copy_path locked)" || fail "$shape: fixture could not remove the old copy"
    if [ "$shape" != gone ]; then
      second=$(copy_path locked)
      git -C "$SLOT" worktree add -q -b fm/locked-again "$second" "$head"
      if [ "$shape" = replaced ]; then
        sleep 0.1 & pid=$!
        wait "$pid" 2>/dev/null || true
        git -C "$SLOT" worktree lock --reason "vernant-session-active owner=01234567-89ab-cdef-0123-456789abcdef launcher=$pid" "$second"
      fi
      FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep
      [ "$RC" = 0 ] || fail "$shape: the report failed ($RC): $OUT"
      if [ "$shape" = replaced ]; then assert_class locked PENDING-DRIVER; else assert_class locked REAPABLE-PROVEN; fi
      assert_not_contains "$OUT" "driver retained this copy" "$shape: the old receipt still held the new copy"
    else
      FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep
      [ "$RC" = 0 ] || fail "$shape: the report failed ($RC): $OUT"
    fi
    assert_equals 1 "$(find "$retained" -type f | wc -l | tr -d ' ')" "$shape: report mode changed the receipts"
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$shape: the apply failed ($RC): $OUT"
    assert_contains "$OUT" "RECEIPT-CLEARED"$'\t'"$(copy_path locked)" "$shape: the stale receipt removal was not listed"
    assert_equals 0 "$(find "$retained" -type f | wc -l | tr -d ' ')" "$shape: a stale receipt was left behind"
    if [ "$shape" != gone ]; then
      assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "$shape: the new copy was not judged on its own proofs and removed"
      [ ! -e "$(copy_path locked)" ] || fail "$shape: the new copy is still on disk"
    fi
  done
  pass "a retention receipt whose copy is gone or whose path now holds a different copy, locked or not, is ignored by classification, left by report, and removed and listed by apply, so a new copy at that path is judged on its own proofs"
}

test_report_does_not_claim_unplanned_locks_are_reapable() {
  make_locked_copy_case report-unplanned dead
  install_driver "$SLOT" "$W"
  : > "$W/refuse-plan"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep
  [ "$RC" = 0 ] || fail "report failed: $OUT"
  assert_class locked PENDING-DRIVER
  assert_contains "$OUT" 'summary: REAPABLE-DRIVER=0' "report counted an unplanned copy as reapable"
  assert_contains "$OUT" 'not yet proven removable' "report overstated its local-only proof"
  assert_absent "$W/closeout.log" "report called the driver"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  assert_class locked HELD-LOCKED
  registered locked || fail "refused plan removed the reported candidate"
  pass "report distinguishes a local-proof candidate from a driver-approved removal without executing the driver"
}

test_driver_verdict_types_and_exit_status_are_not_permission() {
  local verdict n=0
  for verdict in '{"allowed":"true"}' '{"allowed":1}' '[{"allowed":true}]' \
      '{"allowed":true} {"allowed":true}' 'allowed=true trailing text'; do
    n=$((n + 1))
    make_locked_copy_case "typed-plan-$n" dead
    install_driver "$SLOT" "$W"
    printf '%s\n' "$verdict" > "$W/plan-output"
    take_snapshots before locked
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "invalid verdict failed the run: $OUT"
    assert_class locked HELD-LOCKED
    take_snapshots after locked
    assert_untouched locked
    assert_equals 1 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "an invalid verdict reached execute"
  done
  make_locked_copy_case nonzero-positive-plan dead
  install_driver "$SLOT" "$W"
  printf '{"allowed":true}\n' > "$W/plan-output"
  printf '3\n' > "$W/plan-exit"
  take_snapshots before locked
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "nonzero positive plan failed the sweep: $OUT"
  assert_class locked HELD-LOCKED
  take_snapshots after locked
  assert_untouched locked
  assert_equals 1 "$(wc -l < "$W/closeout.log" | tr -d ' ')" "nonzero positive verdict reached execute"
  pass "only a boolean positive verdict with exit zero is permission; invalid types, documents, suffixes and nonzero exit keep lock bytes unchanged"
}

driver_pid_count() { [ -f "$W/driver.pids" ] && wc -l < "$W/driver.pids" | tr -d ' ' || printf '0\n'; }
driver_pids_are() { [ "$(driver_pid_count)" = "$1" ]; }

# Fails when any pid the fake driver recorded is still running.
assert_driver_pids_gone() {  # <message>
  local pid tries
  [ -s "$W/driver.pids" ] || fail "$1: the driver recorded no pid"
  while IFS= read -r pid; do
    tries=0
    while kill -0 "$pid" 2>/dev/null && [ "$tries" -lt 30 ]; do
      sleep 0.1
      tries=$((tries + 1))
    done
    ! kill -0 "$pid" 2>/dev/null || { kill -s KILL "$pid" 2>/dev/null; fail "$1: driver process $pid is still running"; }
  done < "$W/driver.pids"
}

test_unproved_plan_verdicts_hold_the_copy() {
  local mode admin
  for mode in empty malformed missing false-with-text garbage-literal hang; do
    make_locked_copy_case "plan-$mode" dead
    install_driver "$SLOT" "$W"
    printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
    printf 'durable state\n' > "$(copy_path locked)/unique.dat"
    : > "$W/plan-$mode"
    admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
    FM_COPY_SWEEP_PLAN_TIMEOUT=1 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "an unproved plan ($mode) must not fail the run, got $RC: $OUT"
    assert_class locked HELD-LOCKED
    assert_contains "$OUT" "summary: HELD-LOCKED=1" "an unproved plan ($mode) is not counted as held"
    assert_not_contains "$OUT" "FAILED" "an unproved plan ($mode) was reported as a failure"
    assert_absent "$HOMED/data/copy-sweep" "an unproved plan ($mode) copied ignored entries"
    [ -e "$(copy_path locked)" ] || fail "an unproved plan ($mode) removed the copy"
    registered locked || fail "an unproved plan ($mode) left the copy unregistered"
    [ -f "$admin/locked" ] || fail "an unproved plan ($mode) lost the lock"
    [ ! -e "$HOMED/data/copy-sweep.log" ] || fail "an unproved plan ($mode) logged a removal"
    assert_equals "$SLOT|--cleanup-worktree $(copy_path locked)" "$(cat "$W/closeout.log")" \
      "an unproved plan ($mode) asked the driver for more than its plan"
    if [ "$mode" = hang ]; then
      assert_contains "$OUT" "did not answer within 1s" "a plan that never answers did not say so"
      [ "$(driver_pid_count)" -ge 2 ] || fail "the hung plan did not leave a child running"
    fi
    assert_driver_pids_gone "a finished plan ($mode)"
  done
  pass "an empty, malformed, missing, false-with-text or garbage-literal plan verdict and a plan that never answers all hold the copy locked, copy nothing, run the driver only in plan mode, leave no driver process running, and exit 0"
}

test_a_bare_allowed_literal_plan_does_not_release_the_copy() {
  local admin before
  make_locked_copy_case planbare dead
  install_driver "$SLOT" "$W"
  printf 'allowed=true\n' > "$W/plan-output"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  before=$(shasum -a 256 "$admin/locked")
  take_snapshots before locked
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "a bare allowed=true plan failed the run ($RC): $OUT"
  assert_class locked HELD-LOCKED
  assert_not_contains "$OUT" "REMOVED" "a bare allowed=true plan released the copy"
  take_snapshots after locked
  assert_untouched locked
  assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "a bare allowed=true plan changed the lock"
  assert_equals "$SLOT|--cleanup-worktree $(copy_path locked)" "$(cat "$W/closeout.log")" \
    "a bare allowed=true plan reached execute"
  assert_absent "$HOMED/data/copy-sweep" "a bare allowed=true plan copied ignored entries or wrote a receipt"
  pass "a plan whose whole answer is the bare text allowed=true holds the copy and never executes the driver"
}

test_a_zero_padded_plan_timeout_is_read_as_decimal() {
  local padded
  make_locked_copy_case planpadhang dead
  install_driver "$SLOT" "$W"
  : > "$W/plan-hang"
  FM_COPY_SWEEP_PLAN_TIMEOUT=08 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "a zero-padded plan bound failed the run ($RC): $OUT"
  assert_class locked HELD-LOCKED
  assert_contains "$OUT" "did not answer within 8s" "a hung plan under a bound of 08 did not say 8s"
  assert_not_contains "$OUT" "value too great" "a zero-padded plan bound was read as octal"
  assert_driver_pids_gone "a hung plan under a bound of 08"
  for padded in 08 09; do
    make_locked_copy_case "planpadallow$padded" dead
    install_driver "$SLOT" "$W"
    FM_COPY_SWEEP_PLAN_TIMEOUT=$padded FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "an allowed plan under a bound of $padded failed the run ($RC): $OUT"
    assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "an allowed plan under a bound of $padded did not release the copy"
    assert_not_contains "$OUT" "value too great" "a bound of $padded was read as octal"
    [ ! -e "$(copy_path locked)" ] || fail "an allowed plan under a bound of $padded left the copy on disk"
  done
  pass "a zero-padded plan bound is decimal: 08 holds a hung plan at 8s and 08 or 09 releases a copy whose plan allows it"
}

test_a_sweep_stopped_during_a_plan_stops_the_hung_driver() {
  local sweep
  make_locked_copy_case planstopped dead
  install_driver "$SLOT" "$W"
  : > "$W/plan-hang"
  (
    export FM_COPY_SWEEP_PLAN_TIMEOUT=120 FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY"
    sweep_cmd --apply > "$W/stopped.out" 2>&1
  ) &
  sweep=$!
  fm_test_wait_until --while-alive "$sweep" -- driver_pids_are 2 || true
  [ "$(driver_pid_count)" = 2 ] || { kill "$sweep" 2>/dev/null; fail "the hung plan never started"; }
  kill -s TERM "$sweep"
  wait "$sweep" 2>/dev/null || true
  assert_driver_pids_gone "a sweep stopped during its plan"
  [ -e "$(copy_path locked)" ] || fail "a sweep stopped during its plan removed the copy"
  pass "a sweep stopped while its plan hangs stops the driver and its child too"
}

test_two_sweeps_of_one_path_keep_both_preserved_directories() {
  local second pid kept head
  make_locked_copy_case reusedpath dead
  install_driver "$SLOT" "$W"
  printf 'unique.dat\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  printf 'first copy\n' > "$(copy_path locked)/unique.dat"
  head=$(git -C "$(copy_path locked)" rev-parse HEAD)
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the first apply failed ($RC): $OUT"
  [ ! -e "$(copy_path locked)" ] || fail "the first copy was not released"
  second=$(copy_path locked)
  git -C "$SLOT" worktree add -q -b fm/locked-again "$second" "$head"
  sleep 0.1 & pid=$!
  wait "$pid" 2>/dev/null || true
  git -C "$SLOT" worktree lock --reason "vernant-session-active owner=launcher:$pid launcher=$pid" "$second"
  printf 'second copy\n' > "$second/unique.dat"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "the second apply failed ($RC): $OUT"
  [ ! -e "$second" ] || fail "the second copy was not released"
  kept=$(find "$HOMED/data/copy-sweep" -path '*/nested-copy-preserved/*' -name unique.dat -type f -exec cat {} + | LC_ALL=C sort | tr '\n' '|')
  assert_equals "first copy|second copy|" "$kept" "the second sweep of the same path replaced the first preserved copy"
  pass "new copies at the same path and HEAD retain both versions of their preserved ignored bytes"
}

test_a_removal_with_no_measured_size_says_so() {
  make_world unmeasured
  add_copy reap
  FAKE_LOAD=95 run_sweep --apply
  [ "$RC" = 0 ] || fail "apply above the load limit should finish, got $RC: $OUT"
  [ ! -e "$(copy_path reap)" ] || fail "apply should still remove a proven copy while sizing is skipped"
  assert_contains "$OUT" "copy - GiB, preserved 0.00 GiB, net freed - GiB, unmeasured" \
    "the removal line did not say its size was not measured"
  assert_contains "$OUT" "sizes: 1 scanned copies unmeasured, 1 removed copies unmeasured" \
    "the run did not disclose its unmeasured copy"
  assert_equals "copies=1 GiB=0.00 reaped=1 freed=0.00" "$(printf '%s\n' "$OUT" | tail -n 1)" \
    "the run did not report its measured lower-bound totals"
  pass "a removal whose size was not measured shows - and unmeasured, and the closing total counts it"
}

test_a_locked_copy_whose_commit_only_a_remote_branch_holds_is_held() {
  make_locked_copy_case locked-remote-only dead
  install_driver "$SLOT" "$W"
  printf 'pushed, never merged\n' > "$(copy_path locked)/feat.txt"
  git -C "$(copy_path locked)" add feat.txt
  git -C "$(copy_path locked)" commit -qm 'unmerged follow-up'
  git -C "$(copy_path locked)" push -q origin fm/locked
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  assert_class locked HELD-UNPUSHED
  assert_contains "$OUT" "its content is not proved in the default branch" \
    "the report did not say why the locked copy is held"
  [ -e "$(copy_path locked)" ] || fail "a locked copy with an unmerged commit was removed"
  assert_absent "$W/closeout.log" "the driver ran on a locked copy with an unmerged commit"
  [ ! -e "$HOMED/data/copy-sweep.log" ] || fail "a held locked copy was logged as removed"
  kill "$LIVE_PID" 2>/dev/null || true
  wait "$LIVE_PID" 2>/dev/null || true
  pass "a locked copy whose newest commit only a remote branch holds is held, and the driver never runs"
}

test_live_foreign_or_unreleasable_locks_are_kept() {
  local mode admin before
  for mode in live foreign; do
    make_locked_copy_case "lock-$mode" "$mode"
    install_driver "$SLOT" "$W"
    admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
    before=$(shasum -a 256 "$admin/locked")
    FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
    [ "$RC" = 0 ] || fail "$mode: apply failed ($RC): $OUT"
    assert_class locked HELD-LOCKED
    assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "$mode: held lock bytes were written"
    assert_no_grep "REMOVED" <(printf '%s\n' "$OUT") "$mode: a kept copy was removed"
    [ -e "$(copy_path locked)" ] || fail "$mode: the locked copy was removed"
    assert_absent "$W/closeout.log" "$mode: the driver ran on a copy it must not release"
    [ ! -e "$HOMED/data/copy-sweep.log" ] || fail "$mode: a removal was logged"
    if [ "$mode" = live ]; then
      kill "$LIVE_PID" 2>/dev/null || true
      wait "$LIVE_PID" 2>/dev/null || true
    fi
  done
  make_locked_copy_case unreleasable dead
  run_sweep
  [ "$RC" = 0 ] || fail "unreleasable: report failed ($RC): $OUT"
  assert_class locked HELD-LOCKED
  assert_contains "$OUT" "closeout driver or interpreter unavailable" \
    "the report did not say why the copy cannot be released"
  pass "a live launcher, a lock that is not Vernant's, and a missing driver all keep their copy untouched"
}

# A ps in this world that answers for <pid> the way <shape> says (refused: the
# sandbox refuses it with 126; absent: no such process) and passes every other
# call to the real ps.
sweep_fake_launcher_ps() {  # <pid> <refused|absent>
  local real_ps
  real_ps=$(command -v ps)
  cat > "$FAKEBIN/ps" <<SH
#!/usr/bin/env bash
if [ "\$*" = "-p $1 -o pid=" ]; then
  case "$2" in
    refused) echo 'ps: Operation not permitted' >&2; exit 126 ;;
    absent) exit 1 ;;
  esac
fi
exec "$real_ps" "\$@"
SH
  chmod +x "$FAKEBIN/ps"
}

# A python3 in this world whose `fm-proc-info.py table pid` answer is a process table built here, never
# read from the real one (which reads only Darwin's sysctl, so on Linux it is empty): the test shell's own
# pid and pid 1, which leaves the live launcher out. It is the partial table a confined reader sees when
# the sandbox that refused ps also hides processes from it. Every other call goes to the real python3.
sweep_serve_partial_table() {
  local real_python
  real_python=$(command -v python3)
  cat > "$FAKEBIN/python3" <<SH
#!/usr/bin/env bash
for last; do :; done
if [ "\$#" -ge 3 ] && [ "\${@: -2:1}" = table ] && [ "\$last" = pid ]; then
  printf '%s\n' $$ 1
  exit 0
fi
exec "$real_python" "\$@"
SH
  chmod +x "$FAKEBIN/python3"
}

# On every platform: the table the code under test is served is nonempty, lists only pids, lists at
# least one other live pid, and leaves the live launcher out, while the launcher itself is alive.
sweep_assert_partial_table() {  # <launcher-pid>
  local table listed other_live=
  table=$(PATH="$FAKEBIN:$ORIGINAL_PATH" python3 "$ROOT/bin/fm-proc-info.py" table pid) || fail "the served process table could not be read"
  [ -n "$table" ] || fail "the served process table is empty"
  if printf '%s\n' "$table" | grep -qv '^[0-9][0-9]*$'; then fail "the served process table holds a line that is not a pid"; fi
  if printf '%s\n' "$table" | grep -qx -- "$1"; then fail "the served process table lists the live launcher"; fi
  for listed in $table; do
    [ "$listed" = "$1" ] || ! kill -0 "$listed" 2>/dev/null || other_live=$listed
  done
  [ -n "$other_live" ] || fail "the served process table lists no other live pid"
  kill -0 "$1" 2>/dev/null || fail "the launcher is not alive"
}

# A refused ps is no proof that a Vernant launcher is gone, even when a
# table read made under the same restriction leaves it out: the copy is
# held and the driver is never asked. A readable ps that shows the launcher gone
# still sends the same kind of copy to the driver.
test_a_refused_ps_holds_a_locked_copy_the_confined_table_cannot_see() {
  local admin before rc pid
  make_locked_copy_case refused-ps-hidden live
  install_driver "$SLOT" "$W"
  pid=$LIVE_PID
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  before=$(shasum -a 256 "$admin/locked")
  sweep_fake_launcher_ps "$pid" refused
  sweep_serve_partial_table
  rc=0
  PATH="$FAKEBIN:$ORIGINAL_PATH" ps -p "$pid" -o pid= >/dev/null 2>&1 || rc=$?
  assert_equals 126 "$rc" "the fake ps does not refuse the launcher"
  sweep_assert_partial_table "$pid"
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  kill -0 "$pid" 2>/dev/null || fail "the live launcher ended before the verdict"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  LIVE_PID=
  [ "$RC" = 0 ] || fail "refused ps: apply failed ($RC): $OUT"
  assert_class locked HELD-LOCKED
  assert_contains "$OUT" "launcher $pid cannot be observed; absence is not proved" \
    "a refused ps was not reported as unobservable"
  assert_absent "$W/closeout.log" "the closeout driver ran for a launcher ps could not observe"
  [ -e "$(copy_path locked)" ] || fail "the copy of an unobservable launcher was removed"
  registered locked || fail "the copy of an unobservable launcher was unregistered"
  assert_equals "$before" "$(shasum -a 256 "$admin/locked")" "the unobservable launcher's lock changed"

  make_locked_copy_case refused-ps-control dead
  install_driver "$SLOT" "$W"
  admin=$(git -C "$(copy_path locked)" rev-parse --absolute-git-dir)
  pid=$(sed -n 's/.*launcher=\([0-9][0-9]*\).*/\1/p' "$admin/locked")
  [ -n "$pid" ] || fail "the control lock names no launcher pid"
  sweep_fake_launcher_ps "$pid" absent
  FM_TEARDOWN_VERNANT_PYTHON="$DRIVER_PY" run_sweep --apply
  [ "$RC" = 0 ] || fail "readable ps: apply failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path locked)" "a launcher ps showed gone did not reach the driver"
  assert_contains "$(cat "$W/closeout.log" 2>/dev/null)" "--cleanup-worktree $(copy_path locked) --execute-cleanup" \
    "the driver was not asked to release the copy"
  [ ! -e "$(copy_path locked)" ] || fail "the driver did not remove the copy"
  pass "a refused ps holds a Vernant-locked copy even when the confined table cannot see its launcher, and a readable ps that shows the launcher gone still reaches the driver"
}

test_copy_with_one_untracked_file_and_unpushed_tip_are_kept() {
  local bundle digest tips
  make_world edges
  add_copy one
  printf 'u\n' > "$(copy_path one)/just-one-untracked-file"
  add_copy two
  printf 'tip\n' > "$(copy_path two)/tip.txt"
  git -C "$(copy_path two)" add tip.txt
  git -C "$(copy_path two)" commit -qm unpushed
  bundle="$W/bundles/two.bundle"
  mkdir -p "${bundle%/*}" "$HOMED/data/two"
  git -C "$(copy_path two)" bundle create "$bundle" --all 2>/dev/null || fail 'cannot bundle the unpushed tip'
  git -C "$(copy_path two)" bundle verify "$bundle" >/dev/null 2>&1 || fail 'bundle must verify'
  digest=$(shasum -a 256 "$bundle" | awk '{print $1}')
  tips=$(git bundle list-heads "$bundle" | awk '{print $1}' | LC_ALL=C sort -u | paste -sd ' ' -)
  printf '%s\t%s\t%s\n' "$bundle" "$digest" "$tips" > "$HOMED/data/two/preservation-bundles.tsv"
  take_snapshots before one two
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  assert_class one HELD-DIRTY
  assert_class two HELD-UNPUSHED
  take_snapshots after one two
  assert_untouched one two
  assert_present "$bundle" 'sweep deleted the external preservation bundle'
  pass "a dirty copy and an unpushed copy with a verified recorded bundle are both kept"
}

test_landed_content_without_a_pushed_tip_is_reaped_by_apply() {
  make_world landed
  git -C "$SLOT" worktree add -q -b fm/landed "$SLOT/.claude/worktrees/landed"
  printf 'same\n' > "$(copy_path landed)/landed.txt"
  git -C "$(copy_path landed)" add landed.txt
  git -C "$(copy_path landed)" commit -qm "copy side"
  printf 'same\n' > "$SLOT/landed.txt"
  git -C "$SLOT" add landed.txt
  git -C "$SLOT" commit -qm "main side"
  git -C "$SLOT" push -q origin main
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  assert_contains "$OUT" "content already in the default branch" "the landed proof was not named"
  [ ! -e "$(copy_path landed)" ] || fail "a copy whose content is already in the default branch was not removed"
  pass "a copy whose tip is on no remote but whose content already landed is removed by the teardown landed rule"
}

test_lane_home_project_clone_is_swept() {
  local proj copy
  make_world lanehome
  proj="$HOMED/projects/proj"
  fm_git_init_commit "$proj"
  fm_git_add_origin "$proj" "$W/proj-origin.git"
  git -C "$proj" fetch -q origin
  copy="$proj/.claude/worktrees/stale"
  git -C "$proj" worktree add -q -b fm/stale "$copy"
  git -C "$copy" push -q origin fm/stale
  run_sweep
  [ "$RC" = 0 ] || fail "report failed ($RC): $OUT"
  assert_contains "$OUT" "REAPABLE-PROVEN"$'\t'"0.00 GiB"$'\t'"$copy" "the lane home's nested copy was not found"
  assert_contains "$OUT" "budget container $HOMED:" "the home was not budgeted as a container"
  run_sweep --apply
  [ ! -e "$copy" ] || fail "apply did not remove the lane home's stale copy"
  pass "a project clone under a Firstmate home is enumerated, budgeted as a container, and swept"
}

test_failing_remove_leaves_the_copy_and_is_never_forced() {
  make_world failing
  add_copy reap
  take_snapshots before reap
  FAKE_GIT_FAIL_REMOVE=1 run_sweep --apply
  [ "$RC" = 1 ] || fail "a failed removal should exit 1, got $RC: $OUT"
  assert_contains "$OUT" "FAILED"$'\t'"$(copy_path reap)" "the failure was not reported"
  assert_contains "$OUT" "injected failure" "the git refusal was not reported"
  take_snapshots after reap
  assert_untouched reap
  [ "$(grep -c 'worktree remove' "$W/git.log")" = 1 ] || fail "the removal was retried: $(grep 'worktree remove' "$W/git.log")"
  [ ! -f "$HOMED/data/copy-sweep.log" ] || fail "a failed removal was logged as a removal"
  pass "a failing git worktree remove leaves the copy, is reported, exits 1, and is attempted once"
}

test_nothing_is_forced_deleted_cleaned_or_returned() {
  make_matrix noforce
  FAKE_LSOF_CWD="$(copy_path proc)/sub" run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  grep -q 'worktree remove' "$W/git.log" || fail "no worktree remove was recorded, so this test saw nothing"
  grep -E 'worktree remove' "$W/git.log" | grep -qE ' (--force|-f|-ff)( |$)' && fail "a worktree remove was forced"
  grep -E '(^| )(clean|stash|checkout|reset|rm|gc|prune)( |$)' "$W/git.log" && fail "git was asked to clean, stash, reset or prune"
  grep -qE ' (--force|-f|-ff)( |$)' "$W/git.log" && fail "a forced git command was recorded"
  grep -q 'worktree unlock' "$W/git.log" && fail "a lock was released"
  if [ -f "$W/rm.log" ]; then
    grep -qF "$TH" "$W/rm.log" && fail "rm touched a path under the pool: $(grep -F "$TH" "$W/rm.log")"
    grep -qE '(^| )-[a-zA-Z]*[rR]' "$W/rm.log" && fail "rm was run recursively: $(cat "$W/rm.log")"
  fi
  [ ! -f "$W/treehouse.log" ] || fail "treehouse was called: $(cat "$W/treehouse.log")"
  pass "apply never forces, cleans, unlocks, recursively deletes or calls treehouse"
}

test_load_guard_skips_only_the_sizing_and_says_so() {
  make_world load
  add_copy reap
  add_copy keep
  printf 'x\n' > "$(copy_path keep)/untracked.txt"
  printf 'load-limit 40\ninterval 0\n' > "$HOMED/config/copy-budget"
  FAKE_LOAD=40.01 run_sweep
  [ "$RC" = 0 ] || fail "a report above the load limit should still finish, got $RC: $OUT"
  assert_contains "$OUT" "scan skipped: load 40.01 above limit 40" "the skipped sizing was not said"
  assert_class reap REAPABLE-PROVEN
  assert_class keep HELD-DIRTY
  assert_contains "$OUT" "? GiB" "an unsized copy should read ? GiB"
  [ ! -f "$W/du.log" ] || fail "du ran while the load guard held"
  FAKE_UPTIME_STYLE=linux FAKE_LOAD=40.01 run_sweep
  assert_contains "$OUT" "scan skipped: load 40.01 above limit 40" "a Linux-style load line was not read"
  FAKE_LOAD=40.00 run_sweep
  [ "$RC" = 0 ] || fail "a load equal to the limit should scan, got $RC: $OUT"
  assert_not_contains "$OUT" "scan skipped" "a load equal to the limit was skipped"
  [ "$(du_calls)" = 2 ] || fail "a load equal to the limit should size both copies, got $(du_calls) du calls"
  : > "$W/du.log"
  FAKE_LOAD=95 run_sweep --apply
  [ "$RC" = 0 ] || fail "apply above the load limit should finish, got $RC: $OUT"
  assert_contains "$OUT" "scan skipped: load 95 above limit 40" "apply did not say the sizing was skipped"
  [ ! -s "$W/du.log" ] || fail "apply ran du while the load guard held"
  [ ! -e "$(copy_path reap)" ] || fail "apply should still remove a proven copy while sizing is skipped"
  [ -d "$(copy_path keep)" ] || fail "apply removed a held copy"
  assert_present "$HOMED/state/copy-sweep.record" "apply did not record the skipped scan"
  assert_contains "$(cat "$HOMED/state/copy-sweep.record")" "scan skipped: load 95 above limit 40" "the record does not hold the skip line"
  FAKE_LOAD=95 run_sweep check
  [ "$RC" = 0 ] && [ -z "$OUT" ] || fail "check must not wake on its first skipped run: $RC $OUT"
  if command -v uptime >/dev/null 2>&1; then
    mkdir -p "$W/fakebin-real-uptime"
    cp "$FAKEBIN/lsof" "$FAKEBIN/nice" "$FAKEBIN/du" "$FAKEBIN/git" "$FAKEBIN/rm" "$W/fakebin-real-uptime/"
    printf 'load-limit 100000\n' > "$HOMED/config/copy-budget"
    FAKEBIN="$W/fakebin-real-uptime" run_sweep
    [ "$RC" = 0 ] || fail "report with the host's own uptime failed ($RC): $OUT"
    assert_not_contains "$OUT" "scan skipped" "the host's own uptime output was not understood"
  fi
  pass "a load above the limit skips only the sizing, says so in the report and the record, and listing, classes and apply still run"
}

test_six_skipped_runs_in_a_row_wake_once() {
  local n
  make_world skipwake
  add_copy a
  printf 'load-limit 40\ninterval 0\n' > "$HOMED/config/copy-budget"
  FAKE_LOAD=99 run_sweep check
  [ -z "$OUT" ] || fail "the first skipped run woke: $OUT"
  assert_contains "$(cat "$HOMED/state/copy-sweep.record")" "scan skipped: load 99 above limit 40" "the record does not hold the skip line"
  for n in 2 3 4 5; do
    FAKE_LOAD=99 run_sweep check
    [ -z "$OUT" ] || fail "skipped run $n of a streak woke: $OUT"
  done
  FAKE_LOAD=99 run_sweep check
  [ "$(printf '%s\n' "$OUT" | grep -c '^copy-sweep:')" = 1 ] || fail "6 skipped runs in a row should raise exactly one wake: $OUT"
  assert_contains "$OUT" "scan skipped: load 99 above limit 40 on 6 runs in a row" "the wake did not name the skip and its length"
  FAKE_LOAD=99 run_sweep check
  [ -z "$OUT" ] || fail "the same streak woke twice: $OUT"
  FAKE_LOAD=1 run_sweep check
  [ -z "$OUT" ] || fail "a run that sized again should not wake: $OUT"
  assert_no_grep "skip" "$HOMED/state/copy-sweep.record" "a sized run left the skip streak in the record"
  for n in 1 2 3 4 5; do
    FAKE_LOAD=99 run_sweep check
    [ -z "$OUT" ] || fail "skipped run $n of a new streak woke: $OUT"
  done
  FAKE_LOAD=99 run_sweep check
  assert_contains "$OUT" "on 6 runs in a row" "a new streak of 6 skipped runs did not wake again"
  pass "6 skipped runs in a row raise one wake, none while the streak stands, and again after a sized run breaks it"
}

test_one_du_at_a_time_under_nice() {
  local max mode
  make_world du
  add_copy a
  add_copy b
  add_copy c
  add_copy d
  # A direct run measures without a deadline; check measures under one. Neither
  # path may run du in parallel or without nice -n 20.
  for mode in direct check; do
    : > "$W/du.log"
    : > "$W/nice.log"
    rm -f "$W/du.log.conc"
    if [ "$mode" = direct ]; then run_sweep; else run_sweep check; fi
    [ "$RC" = 0 ] || fail "$mode run failed ($RC): $OUT"
    [ "$(du_calls)" = 4 ] || fail "$mode run: expected one du per copy, got $(du_calls)"
    max=$(sort -n "$W/du.log.conc" | tail -1)
    [ "$max" = 1 ] || fail "$mode run: du ran concurrently, at most $max at once"
    [ "$(wc -l < "$W/nice.log" | tr -d ' ')" = 4 ] || fail "$mode run: every du should run under nice: $(cat "$W/nice.log")"
    [ "$(sed 's/ -- .*//' "$W/nice.log" | sort -u)" = "-n 20 du -sk" ] || fail "$mode run: du did not run as nice -n 20 du -sk: $(sort -u "$W/nice.log")"
  done
  pass "du runs one at a time as nice -n 20 du -sk, with and without a deadline"
}

test_sizes_are_cached_by_path_and_mtime() {
  make_world cache
  add_copy a
  add_copy b
  printf 'interval 0\n' > "$HOMED/config/copy-budget"
  FM_COPY_SWEEP_NOW=1000 run_sweep check
  [ "$(du_calls)" = 2 ] || fail "first scan should measure both copies, got $(du_calls)"
  FM_COPY_SWEEP_NOW=1100 run_sweep check
  [ "$(du_calls)" = 2 ] || fail "an unchanged copy was measured again, got $(du_calls)"
  touch -t 203001010000 "$(copy_path a)"
  FM_COPY_SWEEP_NOW=1200 run_sweep check
  [ "$(du_calls)" = 3 ] || fail "only the copy with a new mtime should be measured again, got $(du_calls)"
  [ "$(tail -1 "$W/du.log")" = "$(copy_path a)" ] || fail "the wrong copy was measured again: $(tail -1 "$W/du.log")"
  FM_COPY_SWEEP_NOW=200000 run_sweep check
  [ "$(du_calls)" = 5 ] || fail "entries older than cache-max-age should be measured again, got $(du_calls)"
  assert_present "$HOMED/state/copy-sweep.sizes" "no size cache was written"
  pass "sizes are cached by copy path and mtime and expire with cache-max-age"
}

test_nested_copy_bytes_are_not_counted_twice() {
  make_world nest
  add_copy outer
  git -C "$(copy_path outer)" worktree add -q -b fm/inner "$(copy_path outer)/inner"
  printf '%s\t%s\n%s\t%s\n' "$(copy_path outer)" $((3 * GIB)) "$(copy_path outer)/inner" $((1 * GIB)) > "$W/du-table"
  run_sweep
  printf '%s\n' "$OUT" | awk -F '\t' -v p="$(copy_path outer)" '$3 == p { print $2 }' | grep -qx '2.00 GiB' \
    || fail "the enclosing copy should show its own 2.00 GiB: $OUT"
  assert_contains "$OUT" "budget container $SLOT: 3.00 GiB" "the container total double-counted the nested copy: $OUT"
  pass "a copy nested in another copy is subtracted from the enclosing one"
}

# Six dirty copies of the stated sizes, so apply leaves them in place.
make_budget_world() {  # <name> <gib-each...>
  local name=$1 i=0 gib
  shift
  make_world "$name"
  : > "$W/du-table"
  for gib in "$@"; do
    i=$((i + 1))
    add_copy "c$i"
    printf 'dirty\n' > "$(copy_path "c$i")/untracked.txt"
    printf '%s\t%s\n' "$(copy_path "c$i")" $((gib * GIB)) >> "$W/du-table"
  done
}

set_sizes() {  # <gib-each...>
  local i=0 gib
  : > "$W/du-table"
  for gib in "$@"; do
    i=$((i + 1))
    printf '%s\t%s\n' "$(copy_path "c$i")" $((gib * GIB)) >> "$W/du-table"
  done
}

test_budget_wake_names_budget_total_and_five_largest_and_fires_once() {
  local lines
  make_budget_world budget 1 2 3 4 5 6 7
  printf 'default-pool off\ncontainer %s 10\ninterval 0\ncache-max-age 0\n' "$SLOT" > "$HOMED/config/copy-budget"
  FM_CHECK_TIMEOUT=300 run_sweep check
  [ "$RC" = 0 ] || fail "check failed ($RC): $OUT"
  lines=$(printf '%s\n' "$OUT" | grep -c '^copy-sweep:')
  [ "$lines" = 1 ] || fail "expected exactly one wake line, got $lines: $OUT"
  assert_contains "$OUT" "container $SLOT is over its budget: 28.00 GiB against 10 GiB" "the wake did not name the budget and total"
  assert_contains "$OUT" "largest copies: $(copy_path c7) 7.00 GiB HELD-DIRTY, $(copy_path c6) 6.00 GiB HELD-DIRTY, $(copy_path c5) 5.00 GiB HELD-DIRTY, $(copy_path c4) 4.00 GiB HELD-DIRTY, $(copy_path c3) 3.00 GiB HELD-DIRTY" "the wake did not name the five largest copies with their class"
  assert_not_contains "$OUT" "$(copy_path c2) " "the wake named a sixth copy"
  WAKE_TEXT=$OUT
  run_sweep check
  [ "$RC" = 0 ] && [ -z "$OUT" ] || fail "the same standing condition woke again: $OUT"
  run_sweep check
  [ -z "$OUT" ] || fail "the same standing condition woke a third time: $OUT"
  set_sizes 1 1 1 1 1 1 1
  run_sweep check
  [ -z "$OUT" ] || fail "dropping under the budget should not wake: $OUT"
  assert_no_grep "over" "$HOMED/state/copy-sweep.record" "the record kept a budget that is back under"
  set_sizes 2 2 2 2 2 2 2
  run_sweep check
  assert_contains "$OUT" "container $SLOT is over its budget: 14.00 GiB against 10 GiB" "exceeding again did not wake again: $OUT"
  printf 'budget wake text: %s\n' "$WAKE_TEXT" > "$W/wake-text"
  pass "the budget wake names budget, total and the five largest copies with class, fires once, and fires again after a drop and a new overrun"
}

test_pool_budget_and_two_budgets_share_one_wake() {
  make_budget_world poolbudget 5 5 5
  printf 'pool pool1 8\ncontainer %s 8\ninterval 0\ncache-max-age 0\n' "$SLOT" > "$HOMED/config/copy-budget"
  run_sweep check
  [ "$(printf '%s\n' "$OUT" | grep -c '^copy-sweep:')" = 1 ] || fail "two budgets must share one wake line: $OUT"
  assert_contains "$OUT" "pool $TH/pool1 is over its budget: 15.00 GiB against 8 GiB" "the pool budget was not named"
  assert_contains "$OUT" "container $SLOT is over its budget: 15.00 GiB against 8 GiB" "the container budget was not named"
  run_sweep check
  [ -z "$OUT" ] || fail "two standing budgets woke again: $OUT"
  pass "a pool budget and a container budget that go over together raise one wake"
}

test_apply_raises_the_wake_through_the_queue_once() {
  local rows
  make_budget_world queue 4 4 4
  printf 'default-pool off\ncontainer %s 5\ncache-max-age 0\n' "$SLOT" > "$HOMED/config/copy-budget"
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  rows=$(grep -c . "$HOMED/state/.wake-queue")
  [ "$rows" = 1 ] || fail "expected one queued wake, got $rows"
  awk -F '\t' '$3 == "check" && $5 ~ /copy-sweep: container .* is over its budget: 12.00 GiB against 5 GiB/' "$HOMED/state/.wake-queue" | grep -q . \
    || fail "the queued wake is not the budget wake: $(cat "$HOMED/state/.wake-queue")"
  run_sweep --apply
  [ "$(grep -c . "$HOMED/state/.wake-queue")" = 1 ] || fail "a second apply queued another wake"
  pass "apply raises the budget wake once through the wake queue"
}

test_a_cut_scan_wakes_on_what_it_measured_and_never_invents_one() {
  local measured
  make_budget_world cut 10 10 10
  printf 'default-pool off\ncontainer %s 5\ninterval 0\ncache-max-age 0\n' "$SLOT" > "$HOMED/config/copy-budget"
  # The first du finishes at once; the second hangs past the bound at every
  # sub-second phase of its whole-second deadline; the third never starts.
  FAKE_DU_HANG_AFTER=1 FM_CHECK_TIMEOUT=8 run_sweep check
  [ "$RC" = 0 ] || fail "check failed ($RC): $OUT"
  measured=$(du_calls)
  { [ "$measured" -ge 1 ] && [ "$measured" -le 2 ]; } || fail "a du that could not finish inside the bound was counted, or none finished: $measured completed"
  assert_contains "$OUT" "container $SLOT is over its budget: " "a lower bound already over the budget should wake"
  assert_contains "$OUT" "against 5 GiB" "the wake did not name the container budget"
  assert_no_grep "last_scan" "$HOMED/state/copy-sweep.record" "a cut scan was recorded as complete"
  make_budget_world cutquiet 1 1 1
  printf 'default-pool off\ncontainer %s 5\ninterval 0\ncache-max-age 0\n' "$SLOT" > "$HOMED/config/copy-budget"
  FAKE_DU_HANG_AFTER=1 FM_CHECK_TIMEOUT=8 run_sweep check
  [ -z "$OUT" ] || fail "a cut scan that proved nothing over still woke: $OUT"
  pass "a scan cut at its time bound wakes only on bytes it measured and records no completed scan"
}

test_a_registered_copy_whose_directory_is_gone_does_not_latch_the_record() {
  make_budget_world gone 4 4 4
  add_copy vanished
  rm -rf "$(copy_path vanished)"
  printf 'default-pool off\ncontainer %s 5\ninterval 0\ncache-max-age 0\n' "$SLOT" > "$HOMED/config/copy-budget"
  run_sweep
  assert_class vanished ORPHAN-NO-RECORD
  assert_contains "$OUT" "ORPHAN-NO-RECORD"$'\t'"0.00 GiB"$'\t'"$(copy_path vanished)" "a copy whose directory is gone should read 0.00 GiB"
  assert_not_contains "$OUT" "unmeasured" "a copy whose directory is gone was reported as unmeasured"
  run_sweep check
  assert_contains "$OUT" "container $SLOT is over its budget: 12.00 GiB against 5 GiB" "the first overrun did not wake"
  assert_not_contains "$OUT" "unmeasured" "the wake called a gone copy unmeasured"
  set_sizes 1 1 1
  run_sweep check
  [ -z "$OUT" ] || fail "dropping under the budget should not wake: $OUT"
  assert_no_grep "over" "$HOMED/state/copy-sweep.record" "a gone copy kept a budget that is back under in the record"
  set_sizes 2 2 2
  run_sweep check
  assert_contains "$OUT" "container $SLOT is over its budget: 6.00 GiB against 5 GiB" "exceeding again with a gone copy registered did not wake again"
  pass "a registered copy whose directory is gone counts as 0 KiB, so it never latches a budget record"
}

test_a_slow_classification_cannot_starve_the_wake() {
  local started elapsed
  make_budget_world slowgit 10 10 10
  printf 'default-pool off\ncontainer %s 5\ninterval 0\ncache-max-age 0\n' "$SLOT" > "$HOMED/config/copy-budget"
  started=$(date +%s)
  FAKE_GIT_SLEEP_STATUS=90 FM_CHECK_TIMEOUT=20 run_sweep check
  elapsed=$(( $(date +%s) - started ))
  [ "$RC" = 0 ] || fail "check failed ($RC): $OUT"
  [ "$elapsed" -lt 20 ] || fail "check outlived its FM_CHECK_TIMEOUT of 20 seconds: $elapsed"  # fixed-wait: product-timeout - FM_CHECK_TIMEOUT must cut the 90 s fake git call
  assert_contains "$OUT" "container $SLOT is over its budget: 30.00 GiB against 5 GiB" "the wake was lost to a slow classification"
  assert_contains "$OUT" "$(copy_path c1) 10.00 GiB UNCLASSIFIED" "a copy whose classification was cut should read UNCLASSIFIED"
  assert_not_contains "$OUT" "HELD-" "a cut classification still named a class"
  make_budget_world slowlsof 10 10 10
  printf 'default-pool off\ncontainer %s 5\ninterval 0\ncache-max-age 0\n' "$SLOT" > "$HOMED/config/copy-budget"
  started=$(date +%s)
  FAKE_LSOF_SLEEP=90 FM_CHECK_TIMEOUT=20 run_sweep check
  elapsed=$(( $(date +%s) - started ))
  [ "$elapsed" -lt 20 ] || fail "check outlived its FM_CHECK_TIMEOUT behind a slow lsof: $elapsed"  # fixed-wait: product-timeout - FM_CHECK_TIMEOUT must cut the 90 s fake lsof call
  assert_contains "$OUT" "container $SLOT is over its budget: 30.00 GiB against 5 GiB" "the wake was lost to a slow process scan"
  assert_not_contains "$OUT" "HELD-" "a cut process scan still named a class"
  pass "a git or lsof call that cannot finish inside check's time leaves the copy UNCLASSIFIED and the wake is still printed in time"
}

# A registered local secondmate home under the world's root home: its parent
# marker, its registry entry, the root home's own secondmate record for it, and
# one project clone with a local bare origin.
make_lane() {  # <id>
  local id=$1 lane="$W/lane-$1" proj="$W/lane-$1/projects/p"
  mkdir -p "$lane/state" "$lane/data" "$lane/config"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$HOMED" > "$lane/.fm-secondmate-parent"
  printf -- '- %s - %s (home: %s; scope: fixture; projects: p; added 2026-10-18)\n' "$id" "$id" "$lane" >> "$HOMED/data/secondmates.md"
  fm_write_meta "$HOMED/state/$id.meta" "kind=secondmate" "home=$lane"
  fm_git_init_commit "$proj"
  fm_git_add_origin "$proj" "$W/$id-origin.git"
  git -C "$proj" fetch -q origin
}

# lane_copy <id> <name>: a clean copy of the lane's project, pushed to its origin and landed.
lane_copy() {
  local proj="$W/lane-$1/projects/p" copy="$W/lane-$1/projects/p/.claude/worktrees/$2"
  git -C "$proj" worktree add -q -b "fm/$2" "$copy"
  printf '%s\n' "$2" > "$copy/$2.txt"
  git -C "$copy" add "$2.txt"
  git -C "$copy" commit -qm "$2"
  git -C "$copy" push -q origin "fm/$2"
  land_content "$copy"
}

lane_class() {  # <id> <name> -> class in $OUT
  printf '%s\n' "$OUT" | awk -F '\t' -v p="$W/lane-$1/projects/p/.claude/worktrees/$2" '$3 == p { print $1 }'
}

assert_lane_class() {  # <id> <name> <class>
  local got
  got=$(lane_class "$1" "$2")
  [ "$got" = "$3" ] || fail "lane $1 copy $2 should be $3, got '${got:-none}': $OUT"
}

test_a_lane_home_is_judged_as_that_home_would_judge_it() {
  local lane
  make_world lanes
  make_lane open
  lane_copy open clean
  lane_copy open held
  fm_write_meta "$W/lane-open/state/lane-task.meta" "worktree=$W/lane-open/projects/p/.claude/worktrees/held" "kind=ship"
  make_lane badmarker
  lane_copy badmarker only
  printf 'garbage\n' > "$W/lane-badmarker/.fm-secondmate-parent"
  make_lane nostate
  lane_copy nostate only
  rm -rf "$W/lane-nostate/state"
  run_sweep
  [ "$RC" = 0 ] || fail "report failed ($RC): $OUT"
  assert_lane_class open clean REAPABLE-PROVEN
  assert_lane_class open held HELD-LIVE-TASK
  assert_contains "$OUT" "task lane-task's active record names it as its worktree" "the lane's own record was not named"
  assert_lane_class badmarker only HELD-LIVE-TASK
  assert_contains "$OUT" "the active task records of $W/lane-badmarker cannot be read" "an unreadable lane was not named in the report"
  assert_lane_class nostate only HELD-LIVE-TASK
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  [ ! -e "$W/lane-open/projects/p/.claude/worktrees/clean" ] || fail "the lane's proven copy was not removed from the root home"
  for lane in "open/held" "badmarker/only" "nostate/only"; do
    [ -d "$W/lane-${lane%%/*}/projects/p/.claude/worktrees/${lane##*/}" ] || fail "apply removed lane copy $lane, which must be held"
  done
  pass "run from the root home, a lane's proven copy is reaped, its own live record holds a copy, and an unreadable lane holds every copy"
}

# The clone ignores .claude/worktrees/, so git status in an outer copy cannot see
# a copy registered inside it and a plain git worktree remove would delete both.
ignore_worktrees_dir() {
  printf '.claude/worktrees/\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
}

add_inner_copy() {  # <outer-name> <inner-name>: a registered copy inside <outer-name>
  git -C "$(copy_path "$1")" worktree add -q -b "fm/$2" "$(copy_path "$1")/.claude/worktrees/$2"
}

inner_path() { printf '%s/.claude/worktrees/%s\n' "$(copy_path "$1")" "$2"; }

test_an_outer_copy_holding_a_dirty_inner_copy_is_kept() {
  local inner
  make_world innerdirty
  ignore_worktrees_dir
  add_copy outer
  add_inner_copy outer inner
  inner=$(inner_path outer inner)
  printf 'unsaved\n' > "$inner/work.txt"
  [ -z "$(git -C "$(copy_path outer)" status --porcelain --untracked-files=all)" ] \
    || fail "the fixture is wrong: git status in the outer copy should not see the inner copy"
  take_snapshots before outer
  run_sweep
  [ "$RC" = 0 ] || fail "report failed ($RC): $OUT"
  assert_class outer HELD-DIRTY
  assert_contains "$OUT" "another registered copy is inside it: $inner" "the report did not name the inner copy"
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  [ -f "$inner/work.txt" ] || fail "apply deleted the inner copy's unsaved file"
  take_snapshots after outer
  assert_untouched outer
  git -C "$SLOT" worktree list --porcelain | grep -qxF "worktree $inner" || fail "the inner copy is no longer registered"
  assert_absent "$HOMED/data/copy-sweep.log" "apply logged a removal it should not have made"
  pass "an outer copy that holds a dirty inner copy is held and apply keeps both, even when git status cannot see the inner copy"
}

test_an_outer_copy_is_reaped_after_its_inner_copy_is_gone() {
  local inner
  make_world innerclean
  ignore_worktrees_dir
  add_copy outer
  add_inner_copy outer inner
  inner=$(inner_path outer inner)
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$inner" "the proven inner copy was not removed first"
  [ -d "$(copy_path outer)" ] || fail "the outer copy was removed in the same run as the inner copy it held"
  run_sweep --apply
  [ "$RC" = 0 ] || fail "second apply failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path outer)" "the outer copy was not removed once its inner copy was gone"
  [ ! -e "$(copy_path outer)" ] || fail "the outer copy is still on disk"
  make_world innergone
  ignore_worktrees_dir
  add_copy outer
  add_inner_copy outer inner
  rm -rf "$(inner_path outer inner)"
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  assert_contains "$OUT" "REMOVED"$'\t'"$(copy_path outer)" "a registration whose directory is gone held its outer copy"
  pass "an outer copy is held while an inner copy exists, reaped by the next run once it is removed, and not held by a registration whose directory is gone"
}

test_a_zero_padded_or_odd_check_timeout_is_normalized() {
  local value
  make_budget_world padded 4 4 4
  printf 'default-pool off\ncontainer %s 5\ninterval 0\ncache-max-age 0\n' "$SLOT" > "$HOMED/config/copy-budget"
  for value in 090 abc; do
    rm -f "$HOMED/state/copy-sweep.record"
    FM_CHECK_TIMEOUT=$value run_sweep check
    [ "$RC" = 0 ] || fail "check with FM_CHECK_TIMEOUT=$value failed ($RC): $OUT"
    assert_contains "$OUT" "container $SLOT is over its budget: 12.00 GiB against 5 GiB" "check with FM_CHECK_TIMEOUT=$value did not scan"
    assert_contains "$(cat "$HOMED/state/copy-sweep.record")" "last_scan" "check with FM_CHECK_TIMEOUT=$value recorded no scan"
  done
  pass "a zero-padded or non-numeric FM_CHECK_TIMEOUT no longer aborts the check"
}

# Ignored entries the teardown library does not call regenerable machinery must
# hold a copy; a listing that fails must hold it too, never read as "none".
test_ignored_files_that_exist_nowhere_else_hold_a_copy() {
  make_world ignored
  printf '.env\nlocal-data/\nnode_modules/\n' >> "$(git -C "$SLOT" rev-parse --path-format=absolute --git-path info/exclude)"
  add_copy keepenv
  printf 'SECRET=1\n' > "$(copy_path keepenv)/.env"
  add_copy keepdir
  mkdir -p "$(copy_path keepdir)/local-data"
  printf 'rows\n' > "$(copy_path keepdir)/local-data/rows.csv"
  add_copy reapnm
  mkdir -p "$(copy_path reapnm)/node_modules/pkg"
  printf 'x\n' > "$(copy_path reapnm)/node_modules/pkg/index.js"
  run_sweep
  [ "$RC" = 0 ] || fail "report failed ($RC): $OUT"
  assert_class keepenv HELD-DIRTY
  assert_class keepdir HELD-DIRTY
  assert_class reapnm REAPABLE-PROVEN
  assert_contains "$OUT" "it holds ignored files that exist nowhere else: .env" "the report did not name the ignored file"
  assert_not_contains "$OUT" "command not found" "a helper the sweep calls is undefined"
  take_snapshots before keepenv keepdir
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  assert_not_contains "$OUT" "command not found" "a helper the sweep calls is undefined"
  [ -f "$(copy_path keepenv)/.env" ] || fail "apply deleted an ignored file that exists nowhere else"
  [ -f "$(copy_path keepdir)/local-data/rows.csv" ] || fail "apply deleted an ignored directory that exists nowhere else"
  take_snapshots after keepenv keepdir
  assert_untouched keepenv keepdir
  [ ! -e "$(copy_path reapnm)" ] || fail "a copy holding only regenerable ignored machinery was not reaped"
  add_copy again
  FAKE_GIT_FAIL_LSFILES=1 run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  assert_class again ORPHAN-NO-RECORD
  assert_contains "$OUT" "its ignored files cannot be listed" "the report did not say the listing failed"
  [ -d "$(copy_path again)" ] || fail "a copy whose ignored files could not be listed was removed"
  pass "a copy holding an ignored file that exists nowhere else is kept, regenerable machinery is reaped, and a failed listing holds the copy"
}

# graft's generated output (tests/lib.sh fm_test_graft_output) alone holds no
# copy; a custom .ignore or a clone below graft/ beside it still does
# (data/fm-merge-prune-graft-scratch/report.md).
test_graft_output_alone_holds_no_copy() {
  make_world graft
  add_copy graftonly
  fm_test_graft_output "$(copy_path graftonly)"
  add_copy graftignore
  fm_test_graft_output "$(copy_path graftignore)"
  printf 'project-private/\n' >> "$(copy_path graftignore)/.ignore"
  add_copy graftclone
  fm_test_graft_output "$(copy_path graftclone)"
  git init -q "$(copy_path graftclone)/graft/n1"
  run_sweep
  [ "$RC" = 0 ] || fail "report failed ($RC): $OUT"
  assert_class graftonly REAPABLE-PROVEN
  assert_class graftignore HELD-DIRTY
  assert_class graftclone HELD-DIRTY
  assert_contains "$OUT" "it holds ignored files that exist nowhere else: .ignore" "a custom .ignore beside graft output did not hold its copy"
  assert_contains "$OUT" "it holds ignored files that exist nowhere else: graft" "a clone below graft/ did not hold its copy"
  take_snapshots before graftignore graftclone
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  [ ! -e "$(copy_path graftonly)" ] || fail "a copy holding only graft output was not reaped"
  take_snapshots after graftignore graftclone
  assert_untouched graftignore graftclone
  pass "graft output alone is reaped, and a custom .ignore or a clone below graft/ still holds the copy"
}

add_big_dirty_copy() {  # <name>: a dirty 10 GiB copy in the current $SLOT
  add_copy "$1"
  printf 'dirty\n' > "$(copy_path "$1")/untracked.txt"
  printf '%s\t%s\n' "$(copy_path "$1")" $((10 * GIB)) >> "$W/du-table"
}

add_pool_slot() {  # <n>: pool<n> with one slot whose clone holds a dirty 10 GiB copy c<n>
  local saved=$SLOT
  SLOT="$TH/pool$1/1/repo"
  mkdir -p "$TH/pool$1/1"
  fm_git_init_commit "$SLOT"
  fm_git_add_origin "$SLOT" "$W/origin$1.git"
  git -C "$SLOT" fetch -q origin
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$SLOT" > "$TH/pool$1/treehouse-state.json"
  add_big_dirty_copy "c$1"
  SLOT=$saved
}

slot_of() { printf '%s/pool%s/1/repo\n' "$TH" "$1"; }

test_a_slow_enumeration_still_prints_the_wake_for_the_clones_it_reached() {
  local n examined
  make_world slowenum
  printf 'default-pool off\ndefault-container 5\ninterval 0\ncache-max-age 0\n' > "$HOMED/config/copy-budget"
  add_big_dirty_copy c1
  for n in 2 3 4 5 6 7 8; do add_pool_slot "$n"; done
  FAKE_GIT_SLEEP_ENUM=2 FM_CHECK_TIMEOUT=16 run_sweep check
  [ "$RC" = 0 ] || fail "check failed ($RC): $OUT"
  assert_contains "$OUT" "container $(slot_of 1) is over its budget: 10.00 GiB against 5 GiB" "the wake did not name the first clone it reached"
  assert_not_contains "$OUT" "container $(slot_of 8) is over" "the wake named a clone the cut run never reached"
  assert_no_grep "last_scan" "$HOMED/state/copy-sweep.record" "a run cut during enumeration was recorded as complete"
  examined=$(grep -c 'rev-parse --git-dir' "$W/git.log")
  [ "$examined" -ge 1 ] && [ "$examined" -lt 8 ] || fail "a check cut during enumeration should examine some but not all 8 clones, examined $examined"
  pass "a check whose enumeration is slow stops looking for clones at its time bound and still prints the wake for the clones it reached"
}

test_a_slow_home_project_enumeration_is_cut_at_the_time_bound() {
  local n examined
  make_world slowhome
  for n in 1 2 3 4 5 6; do fm_git_init_commit "$HOMED/projects/p$n"; done
  FAKE_GIT_SLEEP_HOME=2 FM_CHECK_TIMEOUT=11 run_sweep check
  [ "$RC" = 0 ] || fail "check failed ($RC): $OUT"
  examined=$(grep -c 'rev-parse --show-toplevel' "$W/git.log")
  [ "$examined" -ge 1 ] && [ "$examined" -lt 6 ] || fail "a check cut during the home project scan should examine some but not all 6 clones, examined $examined"
  assert_no_grep "last_scan" "$HOMED/state/copy-sweep.record" "a run cut during enumeration was recorded as complete"
  pass "a check stops looking at a home's project clones at its time bound"
}

test_a_cut_check_keeps_the_standing_budgets_it_did_not_reach() {
  local n rows record
  make_world cutrecord
  printf 'default-pool off\ndefault-container 5\ninterval 0\ncache-max-age 0\nload-limit 40\n' > "$HOMED/config/copy-budget"
  add_big_dirty_copy c1
  for n in 2 3 4 5 6; do add_pool_slot "$n"; done
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply failed ($RC): $OUT"
  [ "$(grep -c . "$HOMED/state/.wake-queue")" = 1 ] || fail "apply should queue one wake for the six budgets"
  FAKE_GIT_SLEEP_ENUM=2 FM_CHECK_TIMEOUT=11 run_sweep check
  [ "$RC" = 0 ] && [ -z "$OUT" ] || fail "a cut check woke for a standing condition: $RC $OUT"
  record=$(cat "$HOMED/state/copy-sweep.record")
  assert_contains "$record" "over"$'\t'"container:$(slot_of 6)" "a cut check forgot a standing budget it did not reach"
  run_sweep --apply
  [ "$(grep -c . "$HOMED/state/.wake-queue")" = 1 ] || fail "a cut check made the next apply wake again for a standing budget"
  FAKE_LOAD=99 FAKE_GIT_SLEEP_ENUM=2 FM_CHECK_TIMEOUT=11 run_sweep check
  FAKE_LOAD=99 FAKE_GIT_SLEEP_ENUM=2 FM_CHECK_TIMEOUT=11 run_sweep check
  rows=$(grep -c "^skip"$'\t' "$HOMED/state/copy-sweep.record")
  [ "$rows" = 1 ] || fail "the record should hold one skip line: $(cat "$HOMED/state/copy-sweep.record")"
  [ "$(skip_count)" = 2 ] || fail "with an interval of 0 every cut skipped run is an interval apart and counts: $(cat "$HOMED/state/copy-sweep.record")"
  assert_contains "$(cat "$HOMED/state/copy-sweep.record")" "scan skipped: load 99 above limit 40" "the record does not hold the skip line"
  FAKE_LOAD=99 FM_CHECK_TIMEOUT=90 run_sweep check
  [ "$(skip_count)" = 3 ] || fail "a complete skipped run did not count: $(cat "$HOMED/state/copy-sweep.record")"
  pass "a cut check keeps the standing budgets it did not reach and counts toward the streak of skipped runs"
}

skip_count() { awk -F '\t' '$1 == "skip" { print $2 }' "$HOMED/state/copy-sweep.record"; }

# Every poll is cut during enumeration (the second clone is never reached) and
# skipped for load, and the clock is driven by FM_COPY_SWEEP_NOW.
cut_skipped_poll() {  # <now>
  FAKE_LOAD=99 FAKE_GIT_SLEEP_ENUM=4 FM_CHECK_TIMEOUT=8 FM_COPY_SWEEP_NOW=$1 run_sweep check
  [ "$RC" = 0 ] || fail "check at $1 failed ($RC): $OUT"
}

test_a_check_cut_and_skipped_on_every_poll_still_reaches_the_wake() {
  local t0=100000 step
  make_world cutskip
  add_pool_slot 2
  printf 'load-limit 40\ninterval 3600\n' > "$HOMED/config/copy-budget"
  cut_skipped_poll "$t0"
  [ -z "$OUT" ] || fail "the first cut skipped poll woke: $OUT"
  [ "$(skip_count)" = 1 ] || fail "the first cut skipped poll should count once: $(cat "$HOMED/state/copy-sweep.record")"
  assert_contains "$(cat "$HOMED/state/copy-sweep.record")" "skip"$'\t'"1"$'\t'"$t0"$'\t'"scan skipped: load 99 above limit 40" "the record does not keep the time the count last advanced"
  cut_skipped_poll $((t0 + 10))
  [ -z "$OUT" ] || fail "a poll inside one interval woke: $OUT"
  [ "$(skip_count)" = 1 ] || fail "a cut skipped poll inside one interval must not add to the count: $(cat "$HOMED/state/copy-sweep.record")"
  cut_skipped_poll $((t0 + 3599))
  [ "$(skip_count)" = 1 ] || fail "a cut skipped poll one second short of an interval must not add to the count: $(cat "$HOMED/state/copy-sweep.record")"
  for step in 2 3 4 5; do
    cut_skipped_poll $((t0 + (step - 1) * 3600))
    [ -z "$OUT" ] || fail "counted run $step woke early: $OUT"
    [ "$(skip_count)" = "$step" ] || fail "counted run $step should make the count $step: $(cat "$HOMED/state/copy-sweep.record")"
  done
  cut_skipped_poll $((t0 + 5 * 3600))
  [ "$(printf '%s\n' "$OUT" | grep -c '^copy-sweep:')" = 1 ] || fail "the 6th counted run should raise exactly one wake: $OUT"
  assert_contains "$OUT" "scan skipped: load 99 above limit 40 on 6 runs in a row" "the wake did not name the skip and its length"
  cut_skipped_poll $((t0 + 6 * 3600))
  [ -z "$OUT" ] || fail "the same streak woke twice: $OUT"
  assert_no_grep "last_scan" "$HOMED/state/copy-sweep.record" "a poll that was cut was recorded as a complete scan"
  pass "a check that is cut and skipped on every poll counts once per interval and raises exactly one wake on the 6th counted run"
}

# Two slots of one pool: the second slot is never reached, so the pool's partial
# total is under its budget although the pool stays over. The first run warms the
# size cache, so the cut run still knows the first slot's size after the time
# bound has passed and no copy is left unmeasured.
test_a_cut_check_keeps_a_pool_budget_it_reached_only_in_part() {
  local slot2
  make_world poolcut
  printf 'pool pool1 15\ndefault-container off\ninterval 0\n' > "$HOMED/config/copy-budget"
  add_big_dirty_copy c1
  slot2="$TH/pool1/2/repo"
  mkdir -p "$TH/pool1/2"
  fm_git_init_commit "$slot2"
  fm_git_add_origin "$slot2" "$W/origin-slot2.git"
  git -C "$slot2" fetch -q origin
  printf '{"worktrees":[{"name":"1","path":"%s"},{"name":"2","path":"%s"}]}\n' "$SLOT" "$slot2" > "$TH/pool1/treehouse-state.json"
  git -C "$slot2" worktree add -q -b fm/c2 "$slot2/.claude/worktrees/c2"
  printf 'dirty\n' > "$slot2/.claude/worktrees/c2/untracked.txt"
  printf '%s\t%s\n' "$slot2/.claude/worktrees/c2" $((10 * GIB)) >> "$W/du-table"
  FM_COPY_SWEEP_NOW=1000 FM_CHECK_TIMEOUT=300 run_sweep check
  assert_contains "$OUT" "pool $TH/pool1 is over its budget: 20.00 GiB against 15 GiB" "the complete run did not wake for the pool"
  FM_COPY_SWEEP_NOW=1100 FAKE_GIT_SLEEP_ENUM=5 FM_CHECK_TIMEOUT=9 run_sweep check
  [ "$RC" = 0 ] && [ -z "$OUT" ] || fail "a cut check woke for a standing pool budget: $RC $OUT"
  assert_contains "$(cat "$HOMED/state/copy-sweep.record")" "over"$'\t'"pool:$TH/pool1" "a cut check forgot a pool budget it reached only in part"
  FM_COPY_SWEEP_NOW=1200 FM_CHECK_TIMEOUT=300 run_sweep check
  [ -z "$OUT" ] || fail "the next complete run woke again for a pool that never stopped being over: $OUT"
  printf '%s\t%s\n%s\t%s\n' "$(copy_path c1)" "$GIB" "$slot2/.claude/worktrees/c2" "$GIB" > "$W/du-table"
  FM_COPY_SWEEP_NOW=100000 FM_CHECK_TIMEOUT=300 run_sweep check
  [ -z "$OUT" ] || fail "dropping under the budget should not wake: $OUT"
  assert_no_grep "pool:" "$HOMED/state/copy-sweep.record" "a complete run did not clear a pool that is back under"
  printf '%s\t%s\n%s\t%s\n' "$(copy_path c1)" $((10 * GIB)) "$slot2/.claude/worktrees/c2" $((10 * GIB)) > "$W/du-table"
  FM_COPY_SWEEP_NOW=200000 FM_CHECK_TIMEOUT=300 run_sweep check
  assert_contains "$OUT" "pool $TH/pool1 is over its budget: 20.00 GiB against 15 GiB" "going over again after a complete run did not wake"
  pass "a cut check keeps a pool budget it reached only in part, and only a complete run clears it"
}

cache_has() { grep -qF "$1"$'\t' "$HOMED/state/copy-sweep.sizes"; }

test_a_cut_check_keeps_the_fresh_cached_sizes_it_did_not_reach() {
  local n
  make_world cachekeep
  printf 'default-pool off\ndefault-container 5\ninterval 0\n' > "$HOMED/config/copy-budget"
  add_big_dirty_copy c1
  for n in 2 3 4 5; do add_pool_slot "$n"; done
  FM_COPY_SWEEP_NOW=1000 FM_CHECK_TIMEOUT=300 run_sweep check
  for n in 1 2 3 4 5; do cache_has "$(slot_of "$n")/.claude/worktrees/c$n" || fail "the complete run did not cache c$n"; done
  FM_COPY_SWEEP_NOW=2000 FAKE_GIT_SLEEP_ENUM=2 FM_CHECK_TIMEOUT=9 run_sweep check
  for n in 1 2 3 4 5; do cache_has "$(slot_of "$n")/.claude/worktrees/c$n" || fail "a cut run threw away the fresh cached size of c$n"; done
  rm -rf "$(slot_of 5)/.claude/worktrees/c5"
  git -C "$(slot_of 5)" worktree prune
  FM_COPY_SWEEP_NOW=3000 FM_CHECK_TIMEOUT=300 run_sweep check
  ! cache_has "$(slot_of 5)/.claude/worktrees/c5" || fail "a complete run kept the cached size of a copy it did not find"
  for n in 1 2 3 4; do cache_has "$(slot_of "$n")/.claude/worktrees/c$n" || fail "the complete run lost the cached size of c$n"; done
  FM_COPY_SWEEP_NOW=100000 FAKE_GIT_SLEEP_ENUM=2 FM_CHECK_TIMEOUT=9 run_sweep check
  ! cache_has "$(slot_of 4)/.claude/worktrees/c4" || fail "a cut run kept a cached size older than cache-max-age"
  pass "a cut check keeps the cached sizes of the copies it did not reach while they are fresh, and a complete run rewrites the cache"
}

test_check_classifies_only_the_copies_it_names() {
  make_budget_world lazy 9 8 1 1 1 1 1
  printf 'default-pool off\ncontainer %s 5\ninterval 0\ncache-max-age 0\n' "$SLOT" > "$HOMED/config/copy-budget"
  FM_CHECK_TIMEOUT=300 run_sweep check
  assert_contains "$OUT" "$(copy_path c1) 9.00 GiB HELD-DIRTY" "the named copy was not classified"
  assert_no_grep "UNCLASSIFIED" <(printf '%s\n' "$OUT") "a named copy was left unclassified with time to spare"
  [ "$(grep -c 'status' "$W/git.log")" = 5 ] || fail "check should classify exactly the five copies it names, ran git status $(grep -c 'status' "$W/git.log") times"
  pass "check classifies exactly the copies its wake names"
}

test_check_respects_its_interval() {
  make_world interval
  add_copy a
  printf 'interval 3600\n' > "$HOMED/config/copy-budget"
  FM_COPY_SWEEP_NOW=1000 run_sweep check
  [ "$(du_calls)" = 1 ] || fail "the first check should scan, du ran $(du_calls) times"
  FM_COPY_SWEEP_NOW=1100 run_sweep check
  [ "$(du_calls)" = 1 ] || fail "a poll inside the interval scanned again"
  grep -q 'worktree list' "$W/git.log" || fail "the first check never enumerated"
  : > "$W/git.log"
  FM_COPY_SWEEP_NOW=1200 run_sweep check
  [ ! -s "$W/git.log" ] || fail "a poll inside the interval ran git: $(cat "$W/git.log")"
  FM_COPY_SWEEP_NOW=5000 run_sweep check
  [ -s "$W/git.log" ] || fail "a due check did not scan"
  pass "check scans at most once per interval and polls inside it do nothing"
}

test_check_never_removes() {
  make_world checkonly
  add_copy reap
  run_sweep check
  [ -d "$(copy_path reap)" ] || fail "check removed a copy"
  pass "check is report-only"
}

test_bad_config_is_refused() {
  make_world badconfig
  add_copy a
  printf 'container relative/path 5\n' > "$HOMED/config/copy-budget"
  run_sweep --apply
  [ "$RC" = 2 ] || fail "a bad config should exit 2, got $RC: $OUT"
  assert_contains "$OUT" "config/copy-budget line 1: container wants an absolute path" "the bad line was not named"
  [ -d "$(copy_path a)" ] || fail "a bad config still changed a copy"
  printf 'pool pool1 lots\n' > "$HOMED/config/copy-budget"
  run_sweep
  [ "$RC" = 2 ] || fail "a non-numeric budget should exit 2, got $RC"
  printf 'default-pool 1\nbogus 3\n' > "$HOMED/config/copy-budget"
  run_sweep check
  assert_contains "$OUT" "unknown key 'bogus'" "check did not report a bad config"
  run_sweep check
  [ -z "$OUT" ] || fail "check repeated the same config error: $OUT"
  pass "a malformed config/copy-budget is refused with its line named and reported once by check"
}

test_real_lsof_sees_a_process_inside_a_copy() {
  local pid
  command -v lsof >/dev/null 2>&1 || { pass "real lsof absent on this host; skipped"; return 0; }
  make_world reallsof
  add_copy busy
  (cd "$(copy_path busy)" && exec sleep 60) &
  pid=$!
  sleep 1
  # The same fakes without the lsof stand-in, so the host's own lsof answers.
  mkdir -p "$W/fakebin-real-lsof"
  cp "$FAKEBIN/uptime" "$FAKEBIN/nice" "$FAKEBIN/du" "$FAKEBIN/git" "$FAKEBIN/rm" "$W/fakebin-real-lsof/"
  FAKEBIN="$W/fakebin-real-lsof" run_sweep
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ "$RC" = 0 ] || fail "report failed ($RC): $OUT"
  assert_class busy HELD-LIVE-TASK
  assert_contains "$OUT" "process $pid is running inside it" "the real lsof did not find the process"
  pass "the host's own lsof finds a process whose working directory is inside a copy"
}

# Under a C locale lsof prints a backslash as \\ and every non-ASCII byte as \xNN; the
# copy's path holds both, so the process is found only once the name is decoded.
test_real_lsof_sees_a_process_inside_a_copy_with_an_escaped_name() {
  local pid copy got
  command -v lsof >/dev/null 2>&1 || { pass "real lsof absent on this host; skipped"; return 0; }
  make_world reallsof-escaped
  add_copy busy
  copy="$SLOT/.claude/worktrees/Jos$(printf '\303\251') a\\b"
  git -C "$SLOT" worktree move "$(copy_path busy)" "$copy"
  (cd "$copy" && exec sleep 60) &
  pid=$!
  sleep 1
  mkdir -p "$W/fakebin-real-lsof"
  cp "$FAKEBIN/uptime" "$FAKEBIN/nice" "$FAKEBIN/du" "$FAKEBIN/git" "$FAKEBIN/rm" "$W/fakebin-real-lsof/"
  LC_ALL=C LANG=C FAKEBIN="$W/fakebin-real-lsof" run_sweep
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ "$RC" = 0 ] || fail "report failed ($RC): $OUT"
  got=$(printf '%s\n' "$OUT" | while IFS=$'\t' read -r class _ path _; do [ "$path" != "$copy" ] || printf '%s\n' "$class"; done)
  [ "$got" = HELD-LIVE-TASK ] || fail "the copy with an escaped name should be HELD-LIVE-TASK, got '${got:-none}': $OUT"
  assert_contains "$OUT" "process $pid is running inside it" "the real lsof did not find the process under a C locale"
  pass "the host's own lsof finds a process inside a copy whose name lsof escapes"
}

# Decoded tabs and newlines in lsof names must not truncate paths or split process-table rows.
test_lsof_control_chars_preserve_process_table_boundaries() {
  local copy got_tab got_nl
  make_world lsof-ctrl
  add_copy busy
  copy=$(copy_path busy)
  cat > "$FAKEBIN/lsof" <<EOF
#!/usr/bin/env bash
printf '%s\n' 'p11111' "n/tmp/other\\n\\t$copy" 'p22222' "n$copy"
EOF
  chmod +x "$FAKEBIN/lsof"
  run_sweep --apply
  [ "$RC" = 0 ] || fail "apply with newline-escaped lsof row failed ($RC): $OUT"
  assert_class busy HELD-LIVE-TASK
  assert_contains "$OUT" "process 22222 is running inside it" "newline-escaped row masked genuine holder"
  assert_present "$copy" "apply removed a copy held by process 22222"
  got_tab=$(bash -eu -c '
    eval "$(sed -n "/^fm_lsof_name_to()/,/^}/p" "$1")"
    eval "$(sed -n "/^PROC_PIDS=/,/^}/p" "$2")"
    eval "$(sed -n "/^process_inside()/,/^}/p" "$2")"
    lsof() { printf "%s\n" p11111 "n/tmp/other\n\t/tmp/work\tcopy" p33333 "n/tmp/work\tcopy/sub" p44444 "n/tmp/line\ncopy/sub"; }
    scan_processes
    printf "%s:%s\n" "$(process_inside $'\''/tmp/work\tcopy'\'')" "$(process_inside $'\''/tmp/line\ncopy'\'')"
  ' _ "$ROOT/bin/fm-teardown-nested-lib.sh" "$SWEEP")
  got_nl=${got_tab#*:}
  got_tab=${got_tab%%:*}
  assert_equals "33333" "$got_tab" "tab in decoded lsof path was truncated"
  assert_equals "44444" "$got_nl" "newline in decoded lsof path split the record"
  pass "decoded tabs and newlines in lsof paths preserve process-table record boundaries"
}

test_arm_and_disarm_bind_the_check() {
  local out
  make_world arm
  add_copy a
  out=$(env FM_HOME="$HOMED" "$SWEEP" arm 2>&1) || fail "arm failed: $out"
  assert_contains "$out" "armed: state/copy-sweep.check.sh" "arm did not report"
  assert_present "$HOMED/state/copy-sweep.check.sh" "arm did not write the shim"
  assert_present "$HOMED/state/copy-sweep.check-trust" "arm did not write the trust binding"
  [ -x "$HOMED/state/copy-sweep.check.sh" ] || fail "the shim is not executable"
  assert_contains "$(cat "$HOMED/state/copy-sweep.check.sh")" "fm-proc-budget.sh" "the shim does not run under the process budget"
  assert_contains "$(cat "$HOMED/state/copy-sweep.check.sh")" "fm-copy-sweep.sh" "the shim does not run the sweep"
  out=$(env -u FM_HOME PATH="$FAKEBIN:$ORIGINAL_PATH" FAKE_REAL_GIT="$REAL_GIT" FAKE_REAL_RM="$REAL_RM" FAKE_DU_TABLE="$W/du-table" \
    FAKE_DU_LOG="$W/du.log" FAKE_DU_ACTIVE="$W/du-active" FAKE_NICE_LOG="$W/nice.log" \
    FM_COPY_SWEEP_TREEHOUSE_ROOT="$TH" "$HOMED/state/copy-sweep.check.sh" 2>&1) || fail "the registered shim failed: $out"
  assert_present "$HOMED/state/copy-sweep.record" "the shim did not run the check in its pinned home"
  out=$(env FM_HOME="$HOMED" "$SWEEP" disarm 2>&1) || fail "disarm failed: $out"
  assert_absent "$HOMED/state/copy-sweep.check.sh" "disarm left the shim"
  assert_absent "$HOMED/state/copy-sweep.check-trust" "disarm left the trust binding"
  assert_absent "$HOMED/state/copy-sweep.record" "disarm left the record"
  pass "arm binds the check to the existing watcher cadence and disarm removes it"
}

test_help_and_bad_calls() {
  local out
  out=$("$SWEEP" --help 2>&1) || fail "--help failed"
  assert_contains "$out" "bin/fm-proc-budget.sh -- bin/fm-copy-sweep.sh --apply" "--help does not carry the hourly command"
  "$SWEEP" --bogus >/dev/null 2>&1 && fail "an unknown option was accepted"
  "$SWEEP" --apply extra >/dev/null 2>&1 && fail "an extra argument was accepted"
  pass "help carries the hourly command and bad calls are refused"
}

# FM_TEST_ONLY=<function> runs one case, which keeps a mutation proof quick.
fm_test_only

test_report_lists_every_copy_and_changes_nothing
test_live_nested_copies_are_named_once_with_age_and_left_untouched
test_a_lock_probe_cut_by_the_time_bound_reads_unknown_never_directory
test_a_registered_copy_whose_directory_is_gone_is_not_named_live
test_the_wake_names_the_oldest_five_live_copies_and_points_at_the_report
test_a_new_youngest_copy_is_named_first_and_the_wake_stays_bounded
test_closed_task_and_secondmate_home_do_not_raise_live_nested_fact
test_unreadable_registration_is_reported_without_walking_for_copies
test_a_registration_held_by_a_link_to_nothing_keeps_every_copy_of_its_clone
test_a_dot_named_registration_held_by_a_link_to_nothing_keeps_every_copy_of_its_clone
test_a_listing_that_fails_after_partial_output_names_no_registration
test_apply_removes_only_the_reapable_copy
test_recycled_launcher_lock_is_held
test_dead_launcher_dirty_copy_is_held
test_dead_launcher_process_inside_copy_is_held
test_dead_launcher_lock_is_released_by_the_driver
test_plan_stderr_warning_does_not_block_allowed_stdout
test_execute_stderr_warning_keeps_temporary_refusal_retryable
test_failed_nested_registration_proof_holds_copy
test_failed_post_removal_registration_keeps_receipt_unproved
test_locked_release_cap_defers_copies_until_the_next_run
test_refusals_use_no_release_slot_and_cannot_starve_later_copies
test_failed_post_execute_enumeration_uses_release_slot
test_partial_releases_use_release_slots
test_uuid_owner_lock_is_released_by_the_driver
test_ppid_owner_lock_is_released_by_the_driver
test_retained_ignored_payload_is_kept_once_without_growth
test_task_record_appearing_during_plan_prevents_release
test_valid_lock_replacement_during_plan_prevents_release
test_extra_lock_lines_are_held_byte_identical
test_binary_creation_lock_is_held_byte_identical
test_failed_driver_removal_cannot_be_retried_as_unlocked
test_a_stale_retention_receipt_does_not_hold_a_new_copy_at_the_same_path
test_report_does_not_claim_unplanned_locks_are_reapable
test_driver_verdict_types_and_exit_status_are_not_permission
test_a_refused_plan_holds_the_copy_copies_nothing_and_exits_zero
test_a_plan_that_reports_the_retain_rule_holds_the_copy_and_copies_nothing
test_a_failure_after_an_allowed_plan_leaves_the_copy_and_records_the_drivers_refusal
test_a_temporary_execute_refusal_is_planned_and_released_by_the_next_run
test_content_that_keeps_changing_waits_and_the_first_quiet_run_preserves_once_and_releases
test_ignored_content_changed_after_the_last_proof_is_not_released
test_a_new_ignored_file_after_preservation_waits_then_releases_once
test_a_fifo_and_a_stale_socket_neither_block_release_nor_accumulate_preserves
test_a_receipt_that_cannot_be_written_keeps_no_preserve_and_retries
test_a_long_sorted_key_refusal_still_shows_the_drivers_reason
test_a_teardown_retained_record_protects_the_copy_and_is_cleared_with_it
test_a_teardown_retained_record_keeps_holding_a_changed_copy_until_its_lock_or_copy_changes
test_a_sweep_from_another_home_does_not_ask_the_driver_for_a_copy_a_lane_record_holds
test_a_sweep_holds_a_copy_when_another_homes_records_cannot_be_read
test_a_receipt_survives_while_its_copy_cannot_be_looked_up_and_is_cleared_only_when_it_is_gone
test_a_failed_preservation_is_the_sweeps_own_human_only_refusal
test_a_failed_preservation_leaves_no_staging_directory
test_a_lock_that_stops_being_vernants_after_the_plan_is_not_released
test_ownership_or_lock_change_during_preservation_prevents_release
test_unproved_plan_verdicts_hold_the_copy
test_a_bare_allowed_literal_plan_does_not_release_the_copy
test_a_zero_padded_plan_timeout_is_read_as_decimal
test_a_sweep_stopped_during_a_plan_stops_the_hung_driver
test_two_sweeps_of_one_path_keep_both_preserved_directories
test_a_removal_with_no_measured_size_says_so
test_a_locked_copy_whose_commit_only_a_remote_branch_holds_is_held
test_live_foreign_or_unreleasable_locks_are_kept
test_a_refused_ps_holds_a_locked_copy_the_confined_table_cannot_see
test_copy_with_one_untracked_file_and_unpushed_tip_are_kept
test_landed_content_without_a_pushed_tip_is_reaped_by_apply
test_lane_home_project_clone_is_swept
test_failing_remove_leaves_the_copy_and_is_never_forced
test_nothing_is_forced_deleted_cleaned_or_returned
test_load_guard_skips_only_the_sizing_and_says_so
test_six_skipped_runs_in_a_row_wake_once
test_one_du_at_a_time_under_nice
test_sizes_are_cached_by_path_and_mtime
test_nested_copy_bytes_are_not_counted_twice
test_budget_wake_names_budget_total_and_five_largest_and_fires_once
test_pool_budget_and_two_budgets_share_one_wake
test_apply_raises_the_wake_through_the_queue_once
test_a_cut_scan_wakes_on_what_it_measured_and_never_invents_one
test_a_registered_copy_whose_directory_is_gone_does_not_latch_the_record
test_a_slow_classification_cannot_starve_the_wake
test_a_lane_home_is_judged_as_that_home_would_judge_it
test_an_outer_copy_holding_a_dirty_inner_copy_is_kept
test_an_outer_copy_is_reaped_after_its_inner_copy_is_gone
test_a_zero_padded_or_odd_check_timeout_is_normalized
test_ignored_files_that_exist_nowhere_else_hold_a_copy
test_graft_output_alone_holds_no_copy
test_a_slow_enumeration_still_prints_the_wake_for_the_clones_it_reached
test_a_slow_home_project_enumeration_is_cut_at_the_time_bound
test_a_cut_check_keeps_the_standing_budgets_it_did_not_reach
test_a_check_cut_and_skipped_on_every_poll_still_reaches_the_wake
test_a_cut_check_keeps_a_pool_budget_it_reached_only_in_part
test_a_cut_check_keeps_the_fresh_cached_sizes_it_did_not_reach
test_check_classifies_only_the_copies_it_names
test_check_respects_its_interval
test_check_never_removes
test_bad_config_is_refused
test_real_lsof_sees_a_process_inside_a_copy
test_real_lsof_sees_a_process_inside_a_copy_with_an_escaped_name
test_lsof_control_chars_preserve_process_table_boundaries
test_arm_and_disarm_bind_the_check
test_help_and_bad_calls
pass "fm-copy-sweep"
