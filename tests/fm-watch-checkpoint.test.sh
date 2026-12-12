#!/usr/bin/env bash
# Tests for bounded foreground watcher checkpoints used by Codex supervision.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

CHECKPOINT="$ROOT/bin/fm-watch-checkpoint.sh"
TMP_ROOT=$(fm_test_tmproot fm-watch-checkpoint)

make_home() {
  local name=$1 home
  home="$TMP_ROOT/$name"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf '%s\n' "$home"
}

checkpoint_lock_held() { [ -s "$1/state/.watch.lock/pid" ] && [ -e "$1/state/.last-watcher-beat" ]; }

wait_for_checkpoint_lock() {
  fm_test_wait_until --progress-file "$1/state/.watch.lock/pid" --progress-file "$1/state/.last-watcher-beat" \
    -- checkpoint_lock_held "$1"
}

# lock_released <watcher-pid> <home>: the watcher is gone and its lock pid removed.
lock_released() { pids_gone "$1" && [ ! -e "$2/state/.watch.lock/pid" ]; }

# pids_gone <pid>...: a wait predicate, true once none of the pids runs.
pids_gone() {
  local pid
  for pid do ! kill -0 "$pid" 2>/dev/null || return 1; done
}

test_quiet_checkpoint_exits_124_cleanly() {
  local home out err status
  home=$(make_home quiet)
  out="$home/out.txt"
  err="$home/err.txt"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 1 >"$out" 2>"$err" || status=$?
  expect_code 124 "$status" "quiet checkpoint exit"
  assert_contains "$(cat "$out")" "checkpoint: no actionable wake within 1s" "quiet checkpoint line missing"
  assert_absent "$home/state/.watch.lock/pid" "watch lock pid survived quiet checkpoint timeout"
  pass "quiet checkpoint exits 124 with a clean checkpoint line and no live lock"
}

test_perl_timeout_fallback_honors_cleanup_bound_before_escalating() {
  local home fallback_bin tool tool_path status watcher_pid
  home=$(make_home perl-fallback)
  fallback_bin="$home/fallback-bin"
  mkdir -p "$home/root/bin" "$fallback_bin"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  for tool in bash dirname mktemp rm perl grep cat; do
    tool_path=$(command -v "$tool") || fail "could not locate $tool for the Perl fallback fixture"
    ln -s "$tool_path" "$fallback_bin/$tool"
  done
  cat > "$home/root/bin/fm-watch.sh" <<'PL'
#!/usr/bin/env perl
use strict;
use warnings;
$SIG{INT} = 'IGNORE';
open my $pid_file, '>', "$ENV{FM_HOME}/watcher.pid" or die "open pid file: $!";
printf {$pid_file} "%s\n", $$;
close $pid_file;
sleep 7;
open my $cleanup_file, '>', "$ENV{FM_HOME}/cleanup-reached" or die "open cleanup marker: $!";
print {$cleanup_file} "reached\n";
close $cleanup_file;
END {
  if (open my $exit_file, '>', "$ENV{FM_HOME}/natural-exit") {
    print {$exit_file} "natural\n";
  }
}
sleep 20;
PL
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-watch.sh"

  status=0
  PATH="$fallback_bin" FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_WATCHER_CLEANUP_LOCK_BOUND=8 \
    "$home/root/bin/fm-watch-checkpoint.sh" --seconds 1 >"$home/out.txt" 2>"$home/err.txt" || status=$?

  expect_code 124 "$status" "Perl fallback checkpoint exit"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 1s" \
    "Perl fallback did not return a quiet checkpoint"
  [ -e "$home/cleanup-reached" ] || fail "the Perl fallback killed the watcher before its 8-second cleanup bound"
  [ ! -e "$home/natural-exit" ] || fail "the INT-ignoring watcher exited naturally instead of being killed"
  [ -s "$home/watcher.pid" ] || fail "the INT-ignoring watcher did not start"
  watcher_pid=$(cat "$home/watcher.pid")
  if kill -0 "$watcher_pid" 2>/dev/null; then
    fail "the INT-ignoring watcher survived the Perl fallback escalation"
  fi
  pass "Perl fallback honors the cleanup bound before escalating an INT-ignoring direct watcher"
}

test_unusable_perl_uses_non_perl_timeout() {
  local home fallback_bin tool tool_path status timeout_path
  home=$(make_home unusable-perl)
  fallback_bin="$home/fallback-bin"
  mkdir -p "$home/root/bin" "$fallback_bin" "$home/perl-lib"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  # The executable works, but its required module cannot load.
  cat > "$home/perl-lib/POSIX.pm" <<'PL'
die "POSIX module unavailable\n";
PL
  ln -s "$(type -P perl)" "$fallback_bin/perl"
  PERL5LIB="$home/perl-lib" "$fallback_bin/perl" -e 'exit 0' \
    || fail "the unusable-module fixture broke Perl itself"
  timeout_path=$(type -P timeout || type -P gtimeout) || fail "no non-Perl timeout installed"
  for tool in bash dirname mktemp rm grep cat; do
    tool_path=$(type -P "$tool") || fail "could not locate $tool for the unusable-Perl fixture"
    ln -s "$tool_path" "$fallback_bin/$tool"
  done
  cat > "$home/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
printf 'signal: unusable-perl.status\n'
SH
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-watch.sh"
  for tool in timeout gtimeout; do
    # Preserve the installed tool's argv[0]; multicall coreutils reject aliases.
    printf '#!/usr/bin/env bash\nexec %q "$@"\n' "$timeout_path" > "$fallback_bin/$tool"
    chmod +x "$fallback_bin/$tool"
    status=0
    PATH="$fallback_bin" PERL5LIB="$home/perl-lib" FM_HOME="$home" "$home/root/bin/fm-watch-checkpoint.sh" --seconds 5 \
      >"$home/out.txt" 2>"$home/err.txt" || status=$?
    expect_code 0 "$status" "unusable Perl with $tool fallback: $(cat "$home/err.txt")"
    assert_contains "$(cat "$home/out.txt")" 'signal: unusable-perl.status' \
      "unusable Perl prevented the watcher from running via $tool"
    rm "$fallback_bin/$tool"
  done
  pass "an unusable Perl falls back to timeout or gtimeout and still runs the watcher"
}

# An async caller may pass SIGINT ignored. The bound must still interrupt the
# watcher and let its cleanup run, not KILL it and strand the watcher lock.
test_checkpoint_resets_an_inherited_ignored_interrupt() {
  local home fallback_bin tool tool_path status
  home=$(make_home ignored-interrupt)
  fallback_bin="$home/fallback-bin"
  mkdir -p "$home/root/bin" "$fallback_bin"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  for tool in bash dirname mktemp rm perl grep cat sleep; do
    tool_path=$(command -v "$tool") || fail "could not locate $tool for the ignored-interrupt fixture"
    ln -s "$tool_path" "$fallback_bin/$tool"
  done
  cat > "$home/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
trap 'printf "interrupted\n" > "$FM_HOME/cleanup-reached"; exit 0' INT
sleep 20
SH
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-watch.sh"
  status=0
  PATH="$fallback_bin" FM_HOME="$home" perl -e '$SIG{INT} = "IGNORE"; exec @ARGV' \
    "$home/root/bin/fm-watch-checkpoint.sh" --seconds 1 >"$home/out.txt" 2>"$home/err.txt" || status=$?
  expect_code 124 "$status" "inherited ignored interrupt checkpoint exit"
  assert_contains "$(cat "$home/cleanup-reached" 2>/dev/null)" "interrupted" \
    "the bound must deliver INT despite its caller ignoring it"
  pass "a checkpoint restores ignored INT before launching its watcher"
}

# A harness stops a foreground checkpoint by killing its process group. The
# bound must outlive that kill and still interrupt its watcher, or the orphaned
# watcher keeps the lock and every later checkpoint reports it as foreign.
test_group_killed_checkpoint_still_stops_its_watcher() {
  local home checkpoint_pid watcher_pid status started now
  home=$(make_home group-killed)
  TMPDIR="$home" FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    perl -e 'setpgrp(0, 0); exec @ARGV' "$CHECKPOINT" --seconds 180 \
    >"$home/killed-out.txt" 2>"$home/killed-err.txt" &
  checkpoint_pid=$!
  wait_for_checkpoint_lock "$home" || {
    kill -KILL -- "-$checkpoint_pid" 2>/dev/null || true
    wait "$checkpoint_pid" 2>/dev/null || true
    fail "group-killed checkpoint did not take the watcher lock"
  }
  watcher_pid=$(cat "$home/state/.watch.lock/pid")
  started=$(monotonic_ms)
  kill -KILL -- "-$checkpoint_pid"
  wait "$checkpoint_pid" 2>/dev/null || true
  # Wait on the lock file rather than --while-alive "$watcher_pid": once the
  # watcher exits and briefly sits as a zombie awaiting Perl's waitpid tick,
  # --while-alive treats the zombie as a dead peer (rc 3) while kill -0 still
  # reports it alive.
  fm_test_wait_until --progress-file "$home/state/.watch.lock/pid" -- pids_gone "$watcher_pid" || {
    kill -KILL "$watcher_pid" 2>/dev/null || true
    fail "the watcher outlived its group-killed checkpoint ($(($(monotonic_ms) - started))ms)"
  }
  now=$(monotonic_ms)
  printf '# group-kill ordinary stop_ms=%s\n' "$((now - started))"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 1 >"$home/out.txt" 2>"$home/err.txt" || status=$?
  assert_not_contains "$(cat "$home/err.txt")" "watcher is already running outside this foreground checkpoint" \
    "the next checkpoint found the group-killed checkpoint's watcher still holding the lock"
  case "$status" in
    0|124) ;;
    *) fail "the next checkpoint did not run its own watcher (exit $status): $(cat "$home/out.txt" "$home/err.txt")" ;;
  esac
  pass "a group-killed checkpoint still stops its watcher and frees the next checkpoint"
}

# Killing a checkpoint's group must stop its watcher and bound. The waits for that
# have no wall-clock limit: a watcher or bound that never stops fails once nothing
# it touches changes for the no-progress interval. stop_ms is printed as evidence.

monotonic_ms() {
  perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'printf "%d\n", clock_gettime(CLOCK_MONOTONIC) * 1000'
}

# A busy host schedules a freshly forked bound child late. SlowPgrp.pm delays
# only that child's own setpgrp(0, 0), by longer than the 5-second cleanup
# grace, and records the child, the bound, and the owner the bound was given.
# Killing the checkpoint's group must stop both,
# or the watcher the child would go on to start runs with no bound at all.
test_group_killed_checkpoint_reaches_a_bound_child_slow_to_start() {
  local home checkpoint_pid child watchdog owner watchdog_parent started now
  home=$(make_home slow-start)
  mkdir -p "$home/root/bin" "$home/perl-lib"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  cat > "$home/perl-lib/SlowPgrp.pm" <<'PM'
package SlowPgrp;
BEGIN {
  no warnings 'once';
  my ($root, $owner, $mark) = ($$, $ARGV[0], $ENV{FM_SLOW_PGRP_MARK});
  *CORE::GLOBAL::setpgrp = sub {
    if (@_ == 2 && $_[0] == 0 && $$ != $root) {
      open my $fh, '>', "$mark.tmp" or die "open mark: $!";
      printf {$fh} "%s %s %s\n", $$, getppid(), $owner;
      close $fh;
      rename "$mark.tmp", $mark or die "rename mark: $!";
      select undef, undef, undef, 8;
    }
    CORE::setpgrp($_[0], $_[1]);
  };
}
1;
PM
  cat > "$home/root/bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
fm_test_record_process "$FM_STUB_PIDFILE" || exit 1
while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 1; done  # fixed-wait: pacing - the stub watcher's leak cap
SH
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-watch.sh"
  fm_test_track_process "$home/watcher.pid" "$home/root/bin/fm-watch.sh"
  TMPDIR="$home" FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    PERL5LIB="$home/perl-lib" PERL5OPT=-MSlowPgrp FM_SLOW_PGRP_MARK="$home/slow-pgrp.mark" \
    FM_STUB_PIDFILE="$home/watcher.pid" \
    perl -e 'setpgrp(0, 0); exec @ARGV' "$home/root/bin/fm-watch-checkpoint.sh" --seconds 180 \
    >"$home/slow-out.txt" 2>"$home/slow-err.txt" &
  checkpoint_pid=$!
  fm_test_wait_until --while-alive "$checkpoint_pid" -- test -s "$home/slow-pgrp.mark" || {
    kill -KILL -- "-$checkpoint_pid" 2>/dev/null || true
    wait "$checkpoint_pid" 2>/dev/null || true
    fail "the bound child never reached its delayed process-group setup"
  }
  read -r child watchdog owner < "$home/slow-pgrp.mark"
  watchdog_parent=$(fm_test_process_read ppid "$watchdog") || {
    kill -KILL -- "-$checkpoint_pid" "-$watchdog" "-$child" 2>/dev/null || true
    kill -KILL "$child" "$watchdog" 2>/dev/null || true
    wait "$checkpoint_pid" 2>/dev/null || true
    fail 'could not observe the bound parent; ownership is unknown'
  }
  watchdog_parent=${watchdog_parent//[[:space:]]/}
  if [ "$owner" != "$checkpoint_pid" ] || [ "$watchdog_parent" != "$checkpoint_pid" ]; then
    kill -KILL -- "-$checkpoint_pid" "-$watchdog" "-$child" 2>/dev/null || true
    kill -KILL "$child" "$watchdog" 2>/dev/null || true
    wait "$checkpoint_pid" 2>/dev/null || true
    fail "the bound was not owned by the checkpoint being killed (owner $owner, bound parent $watchdog_parent, checkpoint $checkpoint_pid)"
  fi
  started=$(monotonic_ms)
  kill -KILL -- "-$checkpoint_pid"
  wait "$checkpoint_pid" 2>/dev/null || true
  fm_test_wait_until --progress-file "$home/slow-err.txt" -- pids_gone "$child" "$watchdog" || {
    kill -KILL -- "-$watchdog" "-$child" 2>/dev/null || true
    kill -KILL "$child" "$watchdog" 2>/dev/null || true
    fail "the bound and its slow-starting child were not both gone after the checkpoint's group-kill ($(($(monotonic_ms) - started))ms)"
  }
  now=$(monotonic_ms)
  # A child that outlived the bound would have gone on to start the stub watcher with no bound at all.
  [ ! -e "$home/watcher.pid" ] || fail "the slow-starting child outlived its bound and started its watcher"
  printf '# group-kill delayed stop_ms=%s\n' "$((now - started))"
  pass "a group-killed checkpoint still stops a bound child that was slow to make its process group"
}

# A code root whose path holds a space must launch its watcher as one path.
test_checkpoint_launches_a_watcher_under_a_spaced_root() {
  local home bin status
  home=$(make_home spaced-root)
  bin="$home/code root/bin"
  mkdir -p "$bin"
  cp "$CHECKPOINT" "$bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$bin/fm-supervision-engine-lib.sh"
  cat > "$bin/fm-watch.sh" <<'SH'
#!/usr/bin/env bash
printf 'signal: spaced-root.status\n'
SH
  chmod +x "$bin/fm-watch-checkpoint.sh" "$bin/fm-watch.sh"
  status=0
  FM_HOME="$home" "$bin/fm-watch-checkpoint.sh" --seconds 5 >"$home/out.txt" 2>"$home/err.txt" || status=$?
  expect_code 0 "$status" "spaced-root checkpoint exit: $(cat "$home/err.txt")"
  assert_contains "$(cat "$home/out.txt")" "signal: spaced-root.status" \
    "the watcher under a spaced code root did not run"
  pass "a checkpoint launches its watcher from a code root whose path holds a space"
}

# A harness cancels a checkpoint by signalling its process group, which does
# not hold the watcher's own group. The cancel must still reach the watcher, so
# its EXIT cleanup releases state/.watch.lock instead of leaving it held.
test_cancelled_checkpoint_lets_its_watcher_release_the_lock() {
  local home checkpoint_pid watcher_pid
  home=$(make_home cancelled)
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    perl -e 'setpgrp(0, 0); exec @ARGV' "$CHECKPOINT" --seconds 30 >"$home/out.txt" 2>"$home/err.txt" &
  checkpoint_pid=$!
  wait_for_checkpoint_lock "$home" || {
    kill -KILL -- "-$checkpoint_pid" 2>/dev/null || true
    wait "$checkpoint_pid" 2>/dev/null || true
    fail "cancelled checkpoint did not take the watcher lock"
  }
  watcher_pid=$(cat "$home/state/.watch.lock/pid")
  kill -TERM -- "-$checkpoint_pid" || fail "could not signal the checkpoint's process group"
  wait "$checkpoint_pid" 2>/dev/null || true
  fm_test_wait_until --progress-file "$home/state/.watch.lock/pid" \
    -- lock_released "$watcher_pid" "$home" || true
  if kill -0 "$watcher_pid" 2>/dev/null; then
    fail "the watcher outlived its cancelled checkpoint"
  fi
  assert_absent "$home/state/.watch.lock/pid" "the cancelled checkpoint's watcher did not release its lock"
  pass "a cancelled checkpoint forwards the cancel so its watcher releases the lock"
}

test_announced_recovery_is_not_reannounced_by_next_checkpoint() {
  local home out err status marker
  home=$(make_home announced-recovery)
  out="$home/out.txt"
  err="$home/err.txt"
  append_wake "$home/state" check buried 'check: unacknowledged durable wake' \
    || fail "could not append the unacknowledged durable wake"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "first recovery checkpoint exit"
  assert_contains "$(cat "$out")" "check: rearm-resurface" \
    "first checkpoint did not announce the pending recovery"
  marker=$(cat "$home/state/.watcher-down")
  case "$marker" in
    announced:downtime:*) ;;
    *) fail "first checkpoint did not leave an announced generation: $marker" ;;
  esac
  [ -s "$home/state/.wake-queue" ] \
    || fail "durable wake did not stay unacknowledged after the announcement"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 1 >"$out" 2>"$err" || status=$?

  expect_code 124 "$status" "announced recovery checkpoint exit"
  assert_contains "$(cat "$out")" "checkpoint: no actionable wake within 1s" \
    "announced recovery checkpoint did not supervise for its bound"
  assert_not_contains "$(cat "$out")" "check: rearm-resurface" \
    "announced recovery was reannounced by the next checkpoint"
  [ "$(cat "$home/state/.watcher-down")" = "$marker" ] \
    || fail "announced recovery checkpoint changed the outstanding generation"
  grep "$(printf '\tcheck\tburied\tcheck: unacknowledged durable wake')" \
    "$home/state/.wake-queue" >/dev/null \
    || fail "unacknowledged durable wake was not retained"
  pass "an announced recovery is not reannounced by the next foreground checkpoint"
}

test_never_announced_recovery_is_announced_once() {
  local home out err status
  home=$(make_home pending-recovery)
  out="$home/out.txt"
  err="$home/err.txt"
  printf 'pending:downtime:unreported.1.aaa\n' > "$home/state/.watcher-down"

  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?

  expect_code 0 "$status" "pending recovery checkpoint exit"
  [ "$(grep -c '^check: rearm-resurface$' "$out" || true)" -eq 1 ] \
    || fail "never-announced recovery did not surface exactly once: $(cat "$out")"
  [ "$(cat "$home/state/.watcher-down")" = 'announced:downtime:unreported.1.aaa' ] \
    || fail "never-announced recovery did not retain its announced generation"
  pass "a never-announced recovery still surfaces once from a foreground checkpoint"
}

test_queue_append_during_checkpoint_still_resurfaces() {
  local home out err status checkpoint_pid
  home=$(make_home queue-append)
  out="$home/out.txt"
  err="$home/err.txt"

  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 \
    "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" &
  checkpoint_pid=$!
  wait_for_checkpoint_lock "$home" || {
    kill "$checkpoint_pid" 2>/dev/null || true
    wait "$checkpoint_pid" 2>/dev/null || true
    fail "queue-append checkpoint did not take the watcher lock"
  }
  append_wake "$home/state" check concurrent 'check: appended during checkpoint' \
    || fail "could not append a durable wake during the checkpoint"
  status=0
  wait "$checkpoint_pid" || status=$?

  expect_code 0 "$status" "queue-append checkpoint exit"
  assert_contains "$(cat "$out")" "check: rearm-resurface" \
    "queue append during checkpoint did not resurface"
  grep "$(printf '\tcheck\tconcurrent\tcheck: appended during checkpoint')" \
    "$home/state/.wake-queue" >/dev/null \
    || fail "queue append was not retained durably after checkpoint recovery"
  pass "a queue append during a foreground checkpoint still resurfaces"
}

test_signal_passes_through_and_exits_zero() {
  local home out err status drained
  home=$(make_home signal)
  out="$home/out.txt"
  err="$home/err.txt"
  (
    sleep 1
    printf 'done: synthetic wake\n' > "$home/state/demo.status"
  ) &
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 "$CHECKPOINT" --seconds 8 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "signal checkpoint exit"
  assert_contains "$(cat "$out")" "signal:" "signal wake was not passed through"
  drained=$(FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh")
  assert_contains "$drained" $'\tsignal\tdemo.status\t' "signal wake was not queued durably"
  pass "checkpoint passes through a real watcher wake and leaves the queue for drain"
}

test_registered_check_uses_preserved_watcher_environment() {
  local home out err status
  home=$(make_home check-env)
  out="$home/out.txt"
  err="$home/err.txt"
  cat > "$home/state/env-check.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'env check fired with FM_CHECK_INTERVAL=%s\n' "${FM_CHECK_INTERVAL:-missing}"
SH
  chmod 0700 "$home/state/env-check.check.sh"
  FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" env-check >/dev/null \
    || fail "could not register checkpoint custom check"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 0 "$status" "check checkpoint exit"
  assert_contains "$(cat "$out")" "check:" "check wake was not passed through"
  assert_contains "$(cat "$out")" "FM_CHECK_INTERVAL=1" "watcher environment was not preserved"
  pass "checkpoint preserves watcher environment for registered custom checks"
}

test_checks_of_one_sweep_share_one_sweep_token_and_the_next_sweep_gets_a_new_one() {
  local home out err status id tokens token
  home=$(make_home check-sweep)
  out="$home/out.txt"
  err="$home/err.txt"
  for id in a-sweep b-sweep; do
    # The watcher runs a trusted snapshot of the check (state/.fm-custom-check.*, bin/fm-check-lib.sh), so $0 is not the check's name:
    # each check writes its own id. Only the first two complete sweeps are recorded (b-sweep runs last in a sweep): the checkpoint's bound can end a
    # later sweep between its two checks, and such a cut sweep is never part of the record.
    cat > "$home/state/$id.check.sh" <<SH
#!/usr/bin/env bash
complete=\$(grep -c '^b-sweep ' "\$FM_HOME/sweeps.log" 2>/dev/null) || complete=0
[ "\$complete" -ge 2 ] && exit 0
printf '%s %s\n' '$id' "\${FM_CHECK_SWEEP:-missing}" >> "\$FM_HOME/sweeps.log"
SH
    chmod 0700 "$home/state/$id.check.sh"
    FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null || fail "could not register $id"
  done
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=1 "$CHECKPOINT" --seconds 8 >"$out" 2>"$err" || status=$?
  expect_code 124 "$status" "a quiet sweep checkpoint: $(cat "$out" "$err")"
  [ -s "$home/sweeps.log" ] || fail "no check ran"
  if grep -q ' missing$' "$home/sweeps.log"; then fail "a check ran with no sweep token"; fi
  tokens=$(awk '{print $2}' "$home/sweeps.log" | sort -u)
  [ "$(printf '%s\n' "$tokens" | wc -l | tr -d ' ')" -ge 2 ] || fail "two sweeps did not get two tokens: $(cat "$home/sweeps.log")"
  for token in $tokens; do
    [ "$(awk -v t="$token" '$2 == t {print $1}' "$home/sweeps.log" | sort | tr '\n' ' ')" = "a-sweep b-sweep " ] \
      || fail "the checks of sweep $token did not share its token: $(cat "$home/sweeps.log")"
  done
  pass "the checks of one sweep share one sweep token and the next sweep gets a new one"
}

# Main 3345 (1): the owner's Slack check (slack) queues a wake in every sweep and the second person's check (slacksecond, which sorts after it) is slow.
# The queued wake is released at once, never after their check; the next watcher run resumes the same sweep at their check, with the same sweep token, and
# runs no earlier check of that sweep again. With <long-turn> set, Firstmate's turn on the released wake outlasts the check interval before the watcher runs
# again: the sweep is still resumed at their check, so an owner wake in every sweep never starves it. The running Firstmate session is this test's shell
# (its pid in state/.lock).
released_wake_setup() {  # <name>: prints the home after the first sweep released the owner's wake before the second person's check
  local name=$1 home out1 err status1 start took drained
  home=$(make_home "$name")
  out1="$home/out1.txt"
  err="$home/err.txt"
  printf '%s\n' "$$" > "$home/state/.lock"
  cat > "$home/state/slack.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'slack %s\n' "${FM_CHECK_SWEEP:-missing}" >> "$FM_HOME/sweeps.log"
printf 'check: slack request 2000.000100 from U0TESTOWNER: owner wake line\n'
SH
  cat > "$home/state/slacksecond.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'slacksecond-start %s\n' "${FM_CHECK_SWEEP:-missing}" >> "$FM_HOME/sweeps.log"
sleep 12
printf 'slacksecond-end %s\n' "${FM_CHECK_SWEEP:-missing}" >> "$FM_HOME/sweeps.log"
printf 'check: slack request 2000.000200 from U0SYNTHSEC1: second wake line\n'
SH
  chmod 0700 "$home/state/slack.check.sh" "$home/state/slacksecond.check.sh"
  FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" slack >/dev/null || fail "could not register slack"
  FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" slacksecond >/dev/null || fail "could not register slacksecond"
  : > "$home/sweeps.log"
  status1=0
  start=$(date +%s)
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=300 "$CHECKPOINT" --seconds 40 >"$out1" 2>"$err" || status1=$?
  took=$(( $(date +%s) - start ))
  expect_code 0 "$status1" "the first checkpoint: $(cat "$out1" "$err")"
  assert_contains "$(cat "$out1")" "owner wake line" "the owner's queued wake was not released: $(cat "$out1")"
  if grep -q '^slacksecond-end ' "$home/sweeps.log"; then
    fail "the owner's wake waited for the second person's check (released after ${took}s): $(cat "$home/sweeps.log")"
  fi
  [ -f "$home/state/.check-sweep-resume" ] || fail "the released sweep left no resume record"
  # Firstmate handles the wake: it drains the queue and acknowledges it, then runs the watcher again.
  drained=$(FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh" 2>"$home/drain.err")
  assert_contains "$drained" "owner wake line" "the owner's wake was not in the durable queue: $drained"
  ack_drain_err "$home/state" "$home/drain.err" >/dev/null || fail "could not acknowledge the drain: $(cat "$home/drain.err")"
  printf '%s\n' "$home"
}

released_wake_resumes_the_sweep_at_the_second_person_check() {  # <name> [long-turn]
  local name=$1 long_turn=${2:-} home out2 out3 err status2 status3 slack_token second_token drained
  home=$(released_wake_setup "$name") || exit 1
  out2="$home/out2.txt"
  out3="$home/out3.txt"
  err="$home/err.txt"
  if [ -n "$long_turn" ]; then
    touch -t 200001010000 "$home/state/.check-sweep-resume"
  fi
  status2=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=300 "$CHECKPOINT" --seconds 40 >"$out2" 2>>"$err" || status2=$?
  expect_code 0 "$status2" "the resumed checkpoint: $(cat "$out2" "$err")"
  assert_contains "$(cat "$out2")" "second wake line" "the resumed sweep did not run the second person's check: $(cat "$out2")"
  case "$(cat "$out2")" in *"owner wake line"*) fail "the owner's wake was released twice: $(cat "$out2")" ;; esac
  [ "$(grep -c '^slack ' "$home/sweeps.log")" -eq 1 ] || fail "the owner's check ran again in the resumed sweep: $(cat "$home/sweeps.log")"
  slack_token=$(awk '$1 == "slack" {print $2}' "$home/sweeps.log")
  second_token=$(awk '$1 == "slacksecond-start" {print $2}' "$home/sweeps.log")
  [ -n "$slack_token" ] && [ "$slack_token" = "$second_token" ] \
    || fail "the second person's check did not resume the owner's sweep token: $(cat "$home/sweeps.log")"
  assert_absent "$home/state/.check-sweep-resume" "the resume record outlived the sweep it resumed"
  # The next sweep is due: it is a new sweep with a new token, and the owner's wake of it is again released before their check.
  drained=$(FM_HOME="$home" "$ROOT/bin/fm-wake-drain.sh" 2>"$home/drain.err")
  assert_contains "$drained" "second wake line" "the second person's wake was not in the durable queue: $drained"
  ack_drain_err "$home/state" "$home/drain.err" >/dev/null || fail "could not acknowledge the drain: $(cat "$home/drain.err")"
  touch -t 200001010000 "$home/state/.last-check"
  status3=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=300 "$CHECKPOINT" --seconds 40 >"$out3" 2>>"$err" || status3=$?
  expect_code 0 "$status3" "the next sweep's checkpoint: $(cat "$out3" "$err")"
  assert_contains "$(cat "$out3")" "owner wake line" "the next sweep did not release the owner's wake: $(cat "$out3")"
  [ "$(grep -c '^slack ' "$home/sweeps.log")" -eq 2 ] || fail "the owner's check did not run once in each sweep: $(cat "$home/sweeps.log")"
  [ "$(grep -c '^slacksecond-start ' "$home/sweeps.log")" -eq 1 ] \
    || fail "the second person's check ran before the next sweep released the owner's wake: $(cat "$home/sweeps.log")"
  [ "$(awk '$1 == "slack" {print $2}' "$home/sweeps.log" | sort -u | wc -l | tr -d ' ')" -eq 2 ] \
    || fail "the next sweep did not get a new token: $(cat "$home/sweeps.log")"
  [ -f "$home/state/.check-sweep-resume" ] || fail "the next released sweep left no resume record"
}

test_a_queued_wake_is_released_before_the_second_person_check_and_the_next_run_resumes_that_sweep_at_it() {
  released_wake_resumes_the_sweep_at_the_second_person_check slack-release
  pass "a queued wake is released before the second person's check, and the next run resumes that sweep at it with the same token"
}

test_an_owner_turn_longer_than_the_check_interval_still_resumes_the_sweep_at_the_second_person_check() {
  released_wake_resumes_the_sweep_at_the_second_person_check slack-release-long-turn long-turn
  pass "an owner turn longer than the check interval still resumes the released sweep at the second person's check"
}

# A confined host refuses setuid ps (exit 126): the session's identity still resolves through the watcher's own fallback (fm_pid_identity), so the same
# session resumes its released sweep.
test_a_released_sweep_resumes_in_the_same_session_when_ps_is_refused() {
  local bin
  bin="$TMP_ROOT/ps-refused-bin"
  mkdir -p "$bin"
  cat > "$bin/ps" <<SH
#!/usr/bin/env bash
printf 'refused\n' >> '$bin/calls'
printf 'fixture ps: Operation not permitted\n' >&2
exit 126
SH
  chmod +x "$bin/ps"
  PATH="$bin:$PATH" released_wake_resumes_the_sweep_at_the_second_person_check slack-release-ps-refused
  if [ ! -r "/proc/$$/stat" ]; then
    [ -s "$bin/calls" ] || fail "the refused ps was never asked, so the fallback was not exercised"
  fi
  pass "with ps refused the same session still resumes its released sweep at the second person's check"
}

# A resume record that no longer names the running session and the registered check is dropped: the next sweep starts from its first check with a new
# token, so the owner's check runs again and its wake is again released before the second person's check, which takes no stale token.
stale_resume_starts_a_new_sweep() {  # <name> <session-replaced|session-ended|check-rearmed|check-changed|check-removed|record-invalid>
  local name=$1 how=$2 home out2 err status2 ended
  home=$(released_wake_setup "$name") || exit 1
  out2="$home/out2.txt"
  err="$home/err.txt"
  case "$how" in
    session-replaced)
      printf '%s\n' "$PPID" > "$home/state/.lock" ;;
    session-ended)
      sh -c 'exit 0' &
      ended=$!
      wait "$ended"
      printf '%s\n' "$ended" > "$home/state/.lock" ;;
    check-rearmed)
      sleep 1
      rm -f -- "$home/state/slacksecond.check-trust"
      FM_HOME="$home" "$ROOT/bin/fm-check-register.sh" slacksecond >/dev/null || fail "could not register slacksecond again" ;;
    check-changed)
      printf '# changed\n' >> "$home/state/slacksecond.check.sh" ;;
    check-removed)
      rm -f -- "$home/state/slacksecond.check.sh" "$home/state/slacksecond.check-trust" ;;
    record-invalid)
      printf 'not a token!\n' > "$home/state/.check-sweep-resume" ;;
  esac
  status2=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=300 "$CHECKPOINT" --seconds 40 >"$out2" 2>>"$err" || status2=$?
  expect_code 0 "$status2" "the checkpoint after a stale record ($how): $(cat "$out2" "$err")"
  assert_contains "$(cat "$out2")" "owner wake line" "a stale record ($how) skipped the owner's check: $(cat "$out2")"
  [ "$(grep -c '^slack ' "$home/sweeps.log")" -eq 2 ] || fail "a stale record ($how) did not run the owner's check again: $(cat "$home/sweeps.log")"
  [ "$(awk '$1 == "slack" {print $2}' "$home/sweeps.log" | sort -u | wc -l | tr -d ' ')" -eq 2 ] \
    || fail "a stale record ($how) kept its token: $(cat "$home/sweeps.log")"
  if grep -q '^slacksecond-start ' "$home/sweeps.log"; then
    fail "a stale record ($how) ran the second person's check before the owner's wake: $(cat "$home/sweeps.log")"
  fi
}

test_a_resume_record_of_another_or_ended_session_or_a_changed_check_starts_a_new_sweep() {
  local how
  for how in session-replaced session-ended check-rearmed check-changed check-removed record-invalid; do
    stale_resume_starts_a_new_sweep "slack-release-stale-$how" "$how"
  done
  pass "a resume record of another or ended session, or of a changed, re-armed or removed check, starts a new sweep"
}

test_due_checks_precede_repeated_unmanaged_recovery() {
  local home bin file status cycle drained notice expected_checks='' expected_recoveries=''
  local sequence generation
  local -a fixture_env
  home=$(make_home recovery-order)
  bin="$home/root/bin"
  mkdir -p "$bin" "$home/tools" "$home/tmp" "$home/runtime"
  chmod 0700 "$home/runtime"
  for file in "$ROOT/bin/"*; do
    [ "${file##*/}" != fm-reboot-recover.sh ] || continue
    ln -s "$file" "$bin/${file##*/}"
  done
  cat > "$bin/fm-reboot-recover.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_HOME/recovery-calls"
printf 'REBOOT_RECOVERY: restored: live launch is unmanaged; no lifecycle action taken\n'
SH
  cat > "$home/tools/herdr" <<'SH'
#!/usr/bin/env bash
case "$*" in
  "status --json"*)
    printf '{"server":{"running":true},"client":{"protocol":16,"version":"0.9.0"}}\n'
    ;;
  "pane get "*)
    printf '{"error":{"code":"pane_not_found"}}\n'
    exit 1
    ;;
  *) exit 1 ;;
esac
SH
  cat > "$home/state/due-check.check.sh" <<'SH'
#!/usr/bin/env bash
printf 'due-check\n' >> "$FM_HOME/check-calls"
printf 'due-check result: ordinary supervision progressed\n'
SH
  chmod 0700 "$bin/fm-reboot-recover.sh" "$home/tools/herdr" "$home/state/due-check.check.sh"
  fixture_env=(env -i "PATH=$home/tools:$PATH" "HOME=$home" "TMPDIR=$home/tmp"
    "XDG_CONFIG_HOME=$home/config" "XDG_DATA_HOME=$home/data" "XDG_STATE_HOME=$home/state"
    "XDG_CACHE_HOME=$home/cache" "XDG_RUNTIME_DIR=$home/runtime"
    "FM_HOME=$home" "FM_ROOT_OVERRIDE=$home/root" "FM_STATE_OVERRIDE=$home/state"
    "FM_CONFIG_OVERRIDE=$home/config" "FM_PROCEVENT_CLAIM_ROOT=$home/procevent-claims"
    FM_GATE_REFUSE_BYPASS=1 FM_TEST_SEAM=1 FM_OPEN_LOOPS_BIN=/usr/bin/true FM_GITHUB_ACCOUNTING=0
    FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999
    FM_HEARTBEAT_MAX=999999 FM_HOME_SUMMARY_INTERVAL=999999)
  fm_write_meta "$home/state/restored.meta" "backend=herdr" "kind=ship" \
    "window=checkpoint-fixture:pane-absent" "worktree=$home"
  : > "$home/check-calls"
  : > "$home/recovery-calls"
  touch "$home/state/home-summary.json" "$home/state/.last-heartbeat"
  "${fixture_env[@]}" "$bin/fm-check-register.sh" due-check >/dev/null \
    || fail "could not register recovery-order custom check"
  notice='REBOOT_RECOVERY: restored: live launch is unmanaged; no lifecycle action taken'
  for cycle in 1 2; do
    touch -t 200001010000 "$home/state/.last-check" "$home/state/.reboot-recovery-tick"
    status=0
    "${fixture_env[@]}" "$bin/fm-watch-checkpoint.sh" --seconds 8 >"$home/out.txt" 2>"$home/err.txt" || status=$?
    expect_code 0 "$status" "due check checkpoint exit, cycle $cycle"
    expected_checks="${expected_checks:+$expected_checks$'\n'}due-check"
    assert_equals "$expected_checks" "$(cat "$home/check-calls")" "due check did not execute, cycle $cycle"
    assert_contains "$(cat "$home/out.txt")" "due-check result: ordinary supervision progressed" \
      "due check result was not surfaced, cycle $cycle"
    assert_not_contains "$(cat "$home/out.txt")" "$notice" "recovery notice preceded due check, cycle $cycle"
    assert_equals "$expected_recoveries" "$(cat "$home/recovery-calls")" \
      "recovery ran before due check, cycle $cycle"
    drained=$("${fixture_env[@]}" "$bin/fm-wake-drain.sh" 2>"$home/drain.err")
    assert_contains "$drained" $'\tcheck\t'"$home/state/due-check.check.sh"$'\t' \
      "due check wake was not queued durably, cycle $cycle"
    assert_contains "$drained" "due-check result: ordinary supervision progressed" \
      "durable due check wake lost its result, cycle $cycle"
    assert_not_contains "$drained" "$notice" "recovery was queued before due check, cycle $cycle"
    sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$home/drain.err")
    generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$home/drain.err")
    [ -n "$sequence" ] && [ -n "$generation" ] || fail "due check drain omitted acknowledgement token, cycle $cycle"
    "${fixture_env[@]}" "$bin/fm-wake-drain.sh" --ack-through "$sequence" --recovery-generation "$generation" \
      >"$home/ack.out" 2>"$home/ack.err" || fail "could not acknowledge due check wake, cycle $cycle"

    touch "$home/state/.last-check"
    touch -t 200001010000 "$home/state/.reboot-recovery-tick"
    status=0
    "${fixture_env[@]}" "$bin/fm-watch-checkpoint.sh" --seconds 8 >"$home/out.txt" 2>"$home/err.txt" || status=$?
    expect_code 0 "$status" "unmanaged recovery checkpoint exit, cycle $cycle"
    expected_recoveries="${expected_recoveries:+$expected_recoveries$'\n'}recover --one"
    assert_equals "$expected_recoveries" "$(cat "$home/recovery-calls")" \
      "recovery did not receive recover --one, cycle $cycle"
    assert_equals "$expected_checks" "$(cat "$home/check-calls")" "quiet check executed again, cycle $cycle"
    assert_contains "$(cat "$home/out.txt")" "check: Herdr reboot launch recovery: $notice" \
      "unmanaged recovery notice was not surfaced, cycle $cycle"
    drained=$("${fixture_env[@]}" "$bin/fm-wake-drain.sh" 2>"$home/drain.err")
    assert_contains "$drained" $'\tcheck\treboot-launch-recovery-' \
      "recovery wake was not queued durably, cycle $cycle"
    assert_contains "$drained" "check: Herdr reboot launch recovery: $notice" \
      "durable recovery wake lost its payload, cycle $cycle"
    sequence=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p' "$home/drain.err")
    generation=$(sed -n 's/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p' "$home/drain.err")
    [ -n "$sequence" ] && [ -n "$generation" ] || fail "recovery drain omitted acknowledgement token, cycle $cycle"
    "${fixture_env[@]}" "$bin/fm-wake-drain.sh" --ack-through "$sequence" --recovery-generation "$generation" \
      >"$home/ack.out" 2>"$home/ack.err" || fail "could not acknowledge recovery wake, cycle $cycle"
  done
  status=0
  "${fixture_env[@]}" "$bin/fm-watch-checkpoint.sh" --seconds 2 >"$home/out.txt" 2>"$home/err.txt" || status=$?
  expect_code 124 "$status" "immediate recovery rearm respects cooldown"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 2s" \
    "recovery cooldown checkpoint was not quiet"
  assert_equals "$expected_recoveries" "$(cat "$home/recovery-calls")" "recovery ran again during cooldown"
  assert_equals "$expected_checks" "$(cat "$home/check-calls")" "quiet check ran during recovery cooldown"
  drained=$("${fixture_env[@]}" "$bin/fm-wake-drain.sh" 2>"$home/drain.err")
  assert_equals "" "$drained" "recovery cooldown published another wake"
  pass "checkpoint: due checks progress before repeated unmanaged recovery, whose durable notice and cooldown survive"
}

test_existing_singleton_watcher_is_not_success() {
  local home out err status
  home=$(make_home singleton)
  out="$home/out.txt"
  err="$home/err.txt"
  mkdir "$home/state/.watch.lock"
  printf '%s\n' "$$" > "$home/state/.watch.lock/pid"
  status=0
  FM_HOME="$home" FM_GUARD_GRACE=300 "$CHECKPOINT" --seconds 5 >"$out" 2>"$err" || status=$?
  expect_code 1 "$status" "singleton checkpoint exit"
  assert_contains "$(cat "$out")" "watcher: already running" "singleton watcher output was not passed through"
  assert_contains "$(cat "$err")" "outside this foreground checkpoint" "singleton watcher failure was not explained"
  pass "checkpoint rejects an existing watcher singleton as unowned"
}

# A home opted into the supervision host whose checkpoint runs a stub host in
# a fixture code root: the stub records the bound it was given, then closes
# the way $FM_HOME/host-kind says.
make_host_home() {  # <name>
  local home
  home=$(make_home "$1")
  mkdir -p "$home/root/bin"
  cp "$CHECKPOINT" "$home/root/bin/fm-watch-checkpoint.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$home/root/bin/fm-supervision-engine-lib.sh"
  cat > "$home/root/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
printf 'args=%s\nprimary=%s\npark=%s\nlimit=%s\n' "$*" "${FM_SUPERVISION_HOST_PRIMARY:-}" \
  "${FM_SUPERVISION_HOST_PARK_SECONDS:-}" "${FM_SUPERVISION_HOST_PARK_LIMIT:-}" > "$FM_HOME/host-env"
case "$(cat "$FM_HOME/host-kind")" in
  boundary) printf 'supervision-host: cycle boundary - fixture\n' ;;
  handback)
    printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
    printf 'signal: demo.status\nsupervision-host: the away session could not take this wake: fixture; this wake is yours\n'
    ;;
  stood-down) printf 'supervision-host stood down: this session no longer owns supervision\n' ;;
  killed) kill -KILL "$$" ;;
esac
SH
  chmod +x "$home/root/bin/fm-watch-checkpoint.sh" "$home/root/bin/fm-supervision-host.sh"
  : > "$home/config/supervision-host"
  printf '%s\n' "$home"
}

run_host_checkpoint() {  # <home> <kind> [checkpoint args...]; sets STATUS
  local home=$1
  printf '%s\n' "$2" > "$home/host-kind"
  shift 2
  STATUS=0
  FM_HOME="$home" "$home/root/bin/fm-watch-checkpoint.sh" "$@" >"$home/out.txt" 2>"$home/err.txt" || STATUS=$?
}

test_host_checkpoint_bounds_the_park_by_posture() {
  local home f
  home=$(make_host_home host-bound)
  run_host_checkpoint "$home" boundary --seconds 5
  expect_code 124 "$STATUS" "a host park that reached its bound is a quiet checkpoint"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 5s" "the boundary must read as the ordinary quiet line"
  assert_contains "$(cat "$home/host-env")" $'args=park\nprimary=codex\npark=5\nlimit=1235' \
    "attended, the host must park for the checkpoint's own bound with the codex pin and a turn limit past it"
  : > "$home/state/.afk-contract"
  run_host_checkpoint "$home" boundary --seconds 5
  expect_code 124 "$STATUS" "an away park that reached its bound is a quiet checkpoint"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 3600s" "away, the bound must be raised"
  assert_contains "$(cat "$home/host-env")" 'park=3600' "away, the host must park for the away bound"
  FM_CODEX_WATCH_CHECKPOINT_AWAY=900 run_host_checkpoint "$home" boundary --seconds 5
  assert_contains "$(cat "$home/host-env")" 'park=900' "the away bound must be configurable"
  FM_CODEX_WATCH_CHECKPOINT_AWAY=900 run_host_checkpoint "$home" boundary --seconds 1000
  assert_contains "$(cat "$home/host-env")" 'park=1000' "the away bound must never shorten a longer checkpoint"
  # Quiet mode's record is a present captain (bin/fm-afk-contract.sh AWAY OR
  # QUIET), so the checkpoint keeps its attended bound beside it.
  for f in fm-afk-contract.sh fm-classify-lib.sh fm-timeout-lib.sh; do cp "$ROOT/bin/$f" "$home/root/bin/$f"; done
  rm -f "$home/state/.afk-contract"
  FM_HOME="$home" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
    || fail "fixture: could not record quiet mode"
  run_host_checkpoint "$home" boundary --seconds 5
  expect_code 124 "$STATUS" "a park beside a quiet record that reached its bound is a quiet checkpoint"
  assert_contains "$(cat "$home/host-env")" 'park=5' "beside a quiet record the host must park for the attended bound"
  pass "checkpoint: an opted-in home runs the host for the checkpoint's bound, raised only while away"
}

test_host_checkpoint_passes_a_handback_and_reports_a_stand_down() {
  local home
  home=$(make_host_home host-handback)
  run_host_checkpoint "$home" handback --seconds 5
  expect_code 0 "$STATUS" "a handed-back wake is an actionable checkpoint"
  assert_contains "$(cat "$home/out.txt")" $'signal: demo.status\nsupervision-host: the away session could not take this wake' \
    "the wake and its host line must pass through"
  assert_not_contains "$(cat "$home/out.txt")" "watcher: started" "the host's cycle status is not part of the wake"
  run_host_checkpoint "$home" stood-down --seconds 5
  expect_code 1 "$STATUS" "a host that stood down is a failed checkpoint"
  assert_contains "$(cat "$home/out.txt")" "supervision-host stood down" "the stand-down must be shown"
  run_host_checkpoint "$home" killed --seconds 5
  expect_code 137 "$STATUS" "a host killed before the bound must preserve its signal status"
  assert_not_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake" \
    "a killed host must not be reported as a quiet checkpoint"
  pass "checkpoint: a handed-back wake passes through, and a host stand-down or signal death is a failure"
}

# The Codex owner stays file-gated: without config/supervision-host, or with
# config/supervision-host-off, the checkpoint never runs the host.
test_host_checkpoint_needs_the_file_and_honors_off() {
  local home line
  home=$(make_host_home host-gate)
  for line in - off; do
    rm -f "$home/config/supervision-host" "$home/config/supervision-host-off" "$home/host-env"
    [ "$line" = - ] || : > "$home/config/supervision-host-off"
    run_host_checkpoint "$home" boundary --seconds 1
    [ ! -e "$home/host-env" ] || fail "a Codex home whose config/supervision-host is ${line/-/absent} ran the supervision host"
  done
  pass "checkpoint: a Codex home without config/supervision-host, or with an off file, never runs the host"
}

# The real host under a fake Codex harness that holds the home's session lock.
# shellcheck disable=SC2016 # the fake harness's script expands in its own shell
test_real_host_checkpoint_ends_quietly_at_its_bound() {
  local home fakebin status
  home=$(make_home host-real)
  : > "$home/config/supervision-host"
  fakebin="$TMP_ROOT/host-real-bin"
  mkdir -p "$fakebin"
  ln -s /bin/bash "$fakebin/codex"
  status=0
  FM_HOME="$home" FM_POLL=1 FM_SIGNAL_GRACE=1 FM_CHECK_INTERVAL=999999 FM_HEARTBEAT=999999 "$fakebin/codex" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    "$0" --seconds 4
  ' "$CHECKPOINT" >"$home/out.txt" 2>"$home/err.txt" || status=$?
  expect_code 124 "$status" "a quiet host checkpoint: $(cat "$home/out.txt" "$home/err.txt")"
  assert_contains "$(cat "$home/out.txt")" "checkpoint: no actionable wake within 4s" "the real host's boundary must read as the quiet line"
  assert_grep '	boundary	' "$home/state/.supervision-host.log" "the host must have ended its own park"
  if [ -e "$home/state/.watch.lock/pid" ] && kill -0 "$(cat "$home/state/.watch.lock/pid")" 2>/dev/null; then
    fail "a host checkpoint left its watcher running"
  fi
  pass "checkpoint: the real host ends its park at the checkpoint bound as a quiet checkpoint"
}

test_quiet_checkpoint_exits_124_cleanly
test_perl_timeout_fallback_honors_cleanup_bound_before_escalating
test_unusable_perl_uses_non_perl_timeout
test_checkpoint_resets_an_inherited_ignored_interrupt
test_checkpoint_launches_a_watcher_under_a_spaced_root
test_cancelled_checkpoint_lets_its_watcher_release_the_lock
test_group_killed_checkpoint_still_stops_its_watcher
test_group_killed_checkpoint_reaches_a_bound_child_slow_to_start
test_announced_recovery_is_not_reannounced_by_next_checkpoint
test_never_announced_recovery_is_announced_once
test_queue_append_during_checkpoint_still_resurfaces
test_signal_passes_through_and_exits_zero
test_registered_check_uses_preserved_watcher_environment
test_checks_of_one_sweep_share_one_sweep_token_and_the_next_sweep_gets_a_new_one
test_a_queued_wake_is_released_before_the_second_person_check_and_the_next_run_resumes_that_sweep_at_it
test_an_owner_turn_longer_than_the_check_interval_still_resumes_the_sweep_at_the_second_person_check
test_a_resume_record_of_another_or_ended_session_or_a_changed_check_starts_a_new_sweep
test_a_released_sweep_resumes_in_the_same_session_when_ps_is_refused
test_due_checks_precede_repeated_unmanaged_recovery
test_existing_singleton_watcher_is_not_success
test_host_checkpoint_bounds_the_park_by_posture
test_host_checkpoint_passes_a_handback_and_reports_a_stand_down
test_host_checkpoint_needs_the_file_and_honors_off
test_real_host_checkpoint_ends_quietly_at_its_bound
