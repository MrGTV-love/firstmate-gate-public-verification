#!/usr/bin/env bash
# Process-ownership fixtures shared by the teardown reaper suites split from
# tests/fm-teardown-cleanup.test.sh: tests/fm-teardown-reaper-ownership.test.sh
# and tests/fm-teardown-reaper-refusals.test.sh. Source it after
# tests/fm-teardown-helpers.sh, whose fixtures these build on.
# Values assigned here are consumed by the suites that source this module,
# so their use is not visible in this file.
# shellcheck disable=SC2034
set -u

# Every ownership fixture process carries this argument; it stands for a
# credential on a command line and must never reach teardown's output or audit.
OWN_CANARY="fm-secret-canary-$$-ownership"
export OWN_CANARY

# Fix 2 ownership fixtures. A fake pane is the process the case's tmux stub
# reports as the task pane's shell; its own cwd is the case directory, never a
# scan root. ownership_pane <case-dir> [<leak-cwd> [ignore-term]] starts it,
# points the case's pane-pid file at it and sets OWN_PANE_PID; with a leak cwd
# it also starts a child of the pane there (ignoring TERM when asked) and sets
# OWN_LEAK_PID.
ownership_pane() {
  local case_dir=$1 leak_cwd=${2:-} ignore=${3:-} i
  rm -f "$case_dir/leak.pid"
  # shellcheck disable=SC2016 # perl, not the shell, expands these variables.
  teardown_fixture_start "$case_dir" KILL perl -e '
    my ($cwd, $out, $ignore) = @ARGV;
    $SIG{CHLD} = "IGNORE";
    if ($cwd ne "") {
      my $child = fork();
      die "fork" unless defined $child;
      if (!$child) { $SIG{TERM} = "IGNORE" if $ignore; chdir $cwd or die "chdir"; exec "perl", "-e", "sleep 300", "--", $ENV{OWN_CANARY}; }
      open my $fh, ">", "$out.tmp" or die "open"; print {$fh} $child; close $fh; rename "$out.tmp", $out or die "rename";
    }
    sleep 300 while 1;' "$leak_cwd" "$case_dir/leak.pid" "$ignore"
  OWN_PANE_PID=$TEARDOWN_FIXTURE_PID
  printf '%s\n' "$OWN_PANE_PID" > "$case_dir/pane-pid"
  OWN_LEAK_PID=
  [ -n "$leak_cwd" ] || return 0
  fm_test_wait_until --while-alive "$OWN_PANE_PID" --progress-file "$case_dir/leak.pid" -- test -s "$case_dir/leak.pid" \
    || fail "ownership fixture: the pane's leak did not start"
  OWN_LEAK_PID=$(cat "$case_dir/leak.pid" 2>/dev/null) || fail "ownership fixture: the pane's leak did not start"
  teardown_fixture_track "$OWN_LEAK_PID" KILL
  fm_test_wait_until --while-alive "$OWN_LEAK_PID" -- ownership_cwd_is "$OWN_LEAK_PID" "$leak_cwd" \
    || fail "ownership fixture: the pane's leak never entered $leak_cwd"
}

# Succeeds when lsof reports <pid>'s cwd as <dir>.
ownership_cwd_is() {  # <pid> <dir>
  [ "$(cd "$2" && pwd -P)" = "$("$REAL_LSOF_FOR_TEST" -a -d cwd -p "$1" -Fn 2>/dev/null | sed -n 's/^n//p')" ]
}

# ownership_detached <cwd> [setsid]: a double-forked process whose cwd is <cwd>,
# reparented to init and so descended from no pane; with setsid it also leaves
# its session, as a daemon such as the shared no-mistakes daemon does when it
# auto-starts inside a task copy. Sets OWN_DETACHED_PID.
ownership_detached() {
  local cwd=$1 setsid=${2:-} out i
  out=$(mktemp "$TMP_ROOT/detached.XXXXXX")
  rm -f "$out"
  # shellcheck disable=SC2016 # perl, not the shell, expands these variables.
  perl -MPOSIX -e '
    my ($cwd, $out, $setsid) = @ARGV;
    my $first = fork(); die "fork" unless defined $first;
    if ($first) { waitpid($first, 0); exit 0; }
    POSIX::setsid() if $setsid;
    my $second = fork(); die "fork" unless defined $second;
    POSIX::_exit(0) if $second;
    chdir $cwd or die "chdir";
    open STDIN, "<", "/dev/null"; open STDOUT, ">", "/dev/null"; open STDERR, ">", "/dev/null";
    open my $fh, ">", "$out.tmp" or die "open"; print {$fh} $$; close $fh; rename "$out.tmp", $out or die "rename";
    exec "perl", "-e", "sleep 300", "--", $ENV{OWN_CANARY};' "$cwd" "$out" "$setsid"
  fm_test_wait_until --progress-file "$out" -- test -s "$out" || fail "ownership fixture: the detached process did not start"
  OWN_DETACHED_PID=$(cat "$out" 2>/dev/null) || fail "ownership fixture: the detached process did not start"
  teardown_fixture_track "$OWN_DETACHED_PID" KILL
  fm_test_wait_until --while-alive "$OWN_DETACHED_PID" -- ownership_cwd_is "$OWN_DETACHED_PID" "$cwd" \
    || fail "ownership fixture: the detached process never entered $cwd"
}

# Succeeds when <pid> descends from <ancestor> by its live parent chain.
ownership_descends_from() {  # <pid> <ancestor>
  local p=$1 n=0
  while [ -n "$p" ] && [ "$p" -gt 1 ] && [ "$n" -lt 64 ]; do
    [ "$p" != "$2" ] || return 0
    p=$("$REAL_PS_FOR_TEST" -o ppid= -p "$p" 2>/dev/null | tr -d '[:space:]')
    n=$((n + 1))
  done
  return 1
}

ownership_alive() {  # <pid>
  local signal birth
  IFS=$'\t' read -r signal birth < "$TEARDOWN_FIXTURE_PROCESSES/$1" || return 1
  teardown_fixture_live "$1" "$birth"
}

ownership_dead() {  # <pid>
  ! ownership_alive "$1"
}

ownership_wait_dead() {  # <pid>
  fm_test_wait_until --while-alive "$1" -- ownership_dead "$1"
}

ownership_assert_unsignalled() {  # <case-dir> <pid> <label>
  [ ! -f "$1/state/task-x1.teardown-processes" ] \
    || assert_no_grep $'\t'"$2"$'\t' "$1/state/task-x1.teardown-processes" "$3: teardown audited a signal for process $2"
}

# ownership_fault_bin <case-dir>: the case runs a copy of bin/ in which the
# ownership proof is replaced by the old cwd-only verdict (every process at a
# root is the task's). Only the case's own copy changes; the shipped bin/ is
# untouched. Sets OWN_FAULT_TEARDOWN.
ownership_fault_bin() {
  local case_dir=$1
  rm "$case_dir/code-root/bin"
  cp -R "$ROOT/bin" "$case_dir/code-root/bin"
  python3 -I - "$case_dir/code-root/bin/fm-teardown.sh" <<'PY' || fail "ownership fault: the proof could not be replaced in the case's copy"
import pathlib, sys
path = pathlib.Path(sys.argv[1])
text = path.read_text()
head = "task_pid_proved_own() {  # <pid> <identity>\n"
assert text.count(head) == 1
fault = head + "  TASK_OWNED+=(\"$1\"$'\\t'\"$2\"); return 0  # injected fault: the old cwd-only verdict\n"
path.write_text(text.replace(head, fault))
PY
  OWN_FAULT_TEARDOWN=$case_dir/code-root/bin/fm-teardown.sh
}
