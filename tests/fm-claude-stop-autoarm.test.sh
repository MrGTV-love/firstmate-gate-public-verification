#!/usr/bin/env bash
# Behavior tests for the Claude Stop-owned watcher auto-arm
# (bin/fm-claude-stop-autoarm.sh, docs/watcher-continuity.md).
#
# The hook fires as a Claude asyncRewake Stop hook. These tests run it hermetically
# as a child of a fake harness (a bash symlink named "claude") whose pid is
# written into the fixture home's state/.lock for ordinary owned-lock cases.
# Stale-owner cases instead leave a dead recorded pid for the hook to reclaim
# through the real fm-lock.sh path. The arm wrapper is a per-test fixture, so no
# real watcher, model, or fleet state is touched.
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME expands inside the fake harness child, and grep needles are literal strings
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-stop-autoarm)
fm_git_identity fmtest fmtest@example.invalid

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"
export FAKE_CLAUDE

# Live identity fixtures end on explicit teardown or their suite owner's exit.
# A fixed sleep can expire inside the hook and falsely look like a signal.
live_fixture() {
  exec perl -e 'sleep 1 while getppid() == $ARGV[0]' "$$"
}

# Copy the hook and its sourced dependencies into a fixture checkout.
install_autoarm_scripts() {
  local dir=$1 f
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-claude-hold-release.sh" "$dir/bin/fm-claude-hold-release.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-secondmate-parent-lib.sh" "$dir/bin/fm-secondmate-parent-lib.sh"
  for f in fm-session-lock-lib.sh fm-omp-process-lib.sh fm-claude-fast-lock-lib.sh fm-proc-chain.py fm-proc-info.py; do cp "$ROOT/bin/$f" "$dir/bin/$f"; done
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  cp "$ROOT/bin/fm-dsh-lib.sh" "$dir/bin/fm-dsh-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  cp "$ROOT/bin/fm-afk-contract.sh" "$dir/bin/fm-afk-contract.sh"
  cp "$ROOT/bin/fm-classify-lib.sh" "$dir/bin/fm-classify-lib.sh"
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-hold-release.sh" "$dir/bin/fm-lock.sh" "$dir/bin/fm-afk-contract.sh" "$dir/bin/fm-claude-fast-lock-lib.sh" "$dir/bin/fm-proc-chain.py"
}

# A Claude home runs the supervision host unless config/supervision-host-off
# opts it out, so the fixture home opts out: most cases exercise the plain arm,
# and the supervision-host cases below remove the opt-out.
make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state" "$dir/config"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  : > "$dir/config/supervision-host-off"
  install_autoarm_scripts "$dir"
  printf '%s\n' "$dir"
}

make_secondmate_dir() {
  local dir=$1
  make_primary_dir "$dir" >/dev/null
  printf 'sm-autoarm-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

# A genuine linked git worktree: the shape every crewmate/scout task worktree
# has (git-dir != git-common-dir), which must keep the hook inert.
make_crewmate_worktree_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/autoarm-test-branch
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_autoarm_scripts "$dir"
  printf '%s\n' "$dir"
}

# Run the hook as a child of the fake harness holding the fixture home's
# session lock. $1 = fixture dir. $2 = optional Stop payload, defaulting to a
# bare Claude-shaped payload with no transcript_path. Any extra env
# assignments must be exported before invocation. Captures stdout+stderr;
# exit code on stdout of the caller.
run_autoarm() {
  local dir=$1 payload=${2:-'{"session_id":"sess-autoarm","stop_hook_active":false}'} rc=0
  printf '%s\n' "$payload" \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1 || rc=$?
  printf 'RC=%s\n' "$rc" >&2
  return "$rc"
}

# Arm fixture variants, installed per test as <dir>/bin/fm-watch-arm.sh.
write_arm_fixture() {
  local dir=$1 kind=$2
  # Every fixture records the hook's foreground arms in state/arm-ran. A handling
  # successor (FM_WATCH_PREDECESSOR_ARM_PID set) is recorded apart in
  # state/successor-ran so attempt counts stay about the foreground; it confirms
  # a started watcher and exits, parks while state/successor-park exists, or
  # fails while state/successor-fail exists.
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ -n "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ]; then
  printf 'arm=%s predecessor=%s\n' "$$" "$FM_WATCH_PREDECESSOR_ARM_PID" >> "$FM_HOME/state/successor-ran"
  if [ -e "$FM_HOME/state/successor-fail" ]; then
    printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
    exit 1
  fi
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
  while [ -e "$FM_HOME/state/successor-park" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.05; done  # fixed-wait: pacing - polling stub's leak cap; the test removes the park file first
  exit 0
fi
echo "$$" >> "$FM_HOME/state/arm-ran"
SH
  case "$kind" in
    actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    failed)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    clean)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
exit 0
SH
      ;;
    benign-live)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    actionable-many)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
for i in 1 2 3 4 5 6 7 8 9 10; do printf 'stale: fixture-%s actionable\n' "$i"; done
exit 0
SH
      ;;
    reset-boundary)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
: > "$FM_HOME/state/arm-waiting"
while [ ! -e "$FM_HOME/state/arm-release" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.02; done  # fixed-wait: pacing - polling stub's leak cap; the test writes the release file first
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    slow-actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
while [ ! -e "$FM_HOME/state/arm-release" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.05; done  # fixed-wait: pacing - polling stub's leak cap; the test releases the owner's arm once the rival firing has finished
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: task.status done: slow fixture\n'
exit 0
SH
      ;;
    blocking-actionable)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
[ "$(wc -l < "$FM_HOME/state/arm-ran")" -gt 1 ] || while [ ! -e "$FM_HOME/state/arm-release" ] && [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.05; done  # fixed-wait: pacing - polling stub's leak cap; the test releases the first arm once its rivals have run
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    supersede-then-fail)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'epoch=999 owner_pid=1 outcome=arming updated_at=%s\nfixture-superseder-identity\n' "$(date +%s)" \
  > "$FM_HOME/state/.claude-autoarm-epoch"
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    meta-vanishes)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
rm -f "$FM_HOME/state/task.meta"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: task.status done: fixture\n'
exit 0
SH
      ;;
    source-retires)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
printf '%s\t1\tcheck\tprocevent:lavish-final:1\tcheck: procevent lavish lavish-final 1\n' \
  "$(date +%s)" > "$FM_HOME/state/.wake-queue"
rm -f "$FM_HOME/state/procevent/lavish-final.source"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'check: process-event result captured: procevent:lavish-final:1\n'
exit 0
SH
      ;;
    afk-appears)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
: > "$FM_HOME/state/.afk"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'stale: fixture-win actionable\n'
exit 0
SH
      ;;
    records-grace)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf '%s\n' "${FM_GUARD_GRACE:-unset}" > "$FM_HOME/state/arm-received-grace"
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
exit 0
SH
      ;;
    attached-delivered)
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
printf 'signal: task.status done: fixture peer cycle ended\n'
exit 0
SH
      ;;
    attached-handling)
      # A wake drain (the SessionStart:compact re-emit digest) moved the marker
      # to handling while this hook was still arming.
      cat >> "$dir/bin/fm-watch-arm.sh" <<'SH'
printf 'watcher: attached pid=%s (beacon 2s)\n' "$$"
printf 'pending:handling:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
printf 'signal: task.status done: fixture peer cycle ended\n'
exit 0
SH
      ;;
    *)
      echo "unknown arm fixture: $kind" >&2
      return 2
      ;;
  esac
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

epoch_outcome() {
  sed -n '1s/^.*outcome=\([a-z][a-z-]*\) .*$/\1/p' "$1/state/.claude-autoarm-epoch" 2>/dev/null || true
}

# Run the hook in the background under the fake harness, output captured to a
# file. Sets RUN_AUTOARM_BG_PID (a direct child of the calling shell, so the
# caller can `wait` on it for the hook's exit status).
RUN_AUTOARM_BG_PID=
run_autoarm_bg() {
  local dir=$1 out=$2
  printf '%s\n' '{"session_id":"sess-autoarm","stop_hook_active":false}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' > "$out" 2>&1 &
  RUN_AUTOARM_BG_PID=$!
}

watcher_identity() {
  local dir=$1 pid=$2
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$pid"
}

record_watcher_lock() {
  local dir=$1 pid=$2 identity=$3 root bin_dir
  root=$dir
  bin_dir=$(cd "$dir/bin" && pwd)
  mkdir -p "$dir/state/.watch.lock"
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$root" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$bin_dir/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
}

# --- registration contract ----------------------------------------------------

# --- scope and gates ----------------------------------------------------------

test_inert_in_child_worktree() {
  local base dir out status
  base="$TMP_ROOT/crew-base"
  dir="$TMP_ROOT/crew-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must stay inert in a child task worktree"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed inside a child worktree"
  [ ! -e "$dir/state/.claude-autoarm-epoch" ] || fail "hook wrote an epoch inside a child worktree"
  pass "auto-arm: inert in a linked child worktree even when in-flight"
}

test_inert_without_session_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/no-lock")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # No state/.lock: run the hook directly (no fake harness, no lock file).
  out=$(printf '%s\n' '{"session_id":"s"}' | FM_HOME="$dir" bash "$dir/bin/fm-claude-stop-autoarm.sh" 2>&1); status=$?
  expect_code 0 "$status" "hook must stay inert when no session holds the home lock"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed without a session lock"
  pass "auto-arm: inert with no session lock"
}

test_reclaims_stale_session_lock_before_arming() {
  local dir out status expected_owner actual_owner
  dir=$(make_primary_dir "$TMP_ROOT/stale-lock")
  : > "$dir/state/task.meta"
  printf '9999999\n' > "$dir/state/.lock"
  write_arm_fixture "$dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale"}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/expected-owner"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1); status=$?
  expect_code 2 "$status" "a dead recorded session owner must be reclaimed before the actionable rewake"
  expected_owner=$(cat "$dir/state/expected-owner")
  actual_owner=$(cat "$dir/state/.lock")
  [ "$actual_owner" = "$expected_owner" ] || fail "stale session lock was not claimed by the current harness: expected $expected_owner, got $actual_owner"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm after reclaiming the stale session lock"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "stale-lock recovery must record outcome=rewake"
  pass "auto-arm: a demonstrably dead recorded session owner is reclaimed through fm-lock.sh before arming"
}

test_inert_when_lock_held_by_other_harness() {
  local dir other out status owner_after
  dir=$(make_primary_dir "$TMP_ROOT/other-lock")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # Keep the harness itself alive until teardown or suite exit, without execing
  # its wait into a non-harness process.
  "$FAKE_CLAUDE" -c 'while kill -0 "$PPID" 2>/dev/null; do sleep 1; done; :' &
  other=$!
  printf '%s\n' "$other" > "$dir/state/.lock"
  out=$(printf '%s\n' '{"session_id":"s"}' | FM_HOME="$dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  owner_after=$(cat "$dir/state/.lock")
  kill "$other" 2>/dev/null || true
  wait "$other" 2>/dev/null || true
  expect_code 0 "$status" "hook must stay inert when another live harness holds the session lock"
  [ "$owner_after" = "$other" ] || fail "hook replaced another live harness owner: expected $other, got $owner_after"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed while another session owned the lock"
  [ ! -e "$dir/state/.claude-autoarm-epoch" ] || fail "hook wrote an epoch while another session owned the lock"
  pass "auto-arm: inert without arm, rewake, or lock replacement when another live harness owns the home"
}

test_inert_when_afk() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/afk")
  : > "$dir/state/task.meta"
  : > "$dir/state/.afk"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must never arm or rewake while away mode owns triage"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed while state/.afk existed"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "AFK without positive recovery reset the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "AFK without positive recovery reset the attended alarm"
  pass "auto-arm: inert while AFK owns supervision"
}

test_stale_lock_recovery_preserves_afk_and_need_gates() {
  local afk_dir idle_dir out status
  afk_dir=$(make_primary_dir "$TMP_ROOT/stale-afk")
  : > "$afk_dir/state/task.meta"
  : > "$afk_dir/state/.afk"
  printf '9999999\n' > "$afk_dir/state/.lock"
  write_arm_fixture "$afk_dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale-afk"}' | FM_HOME="$afk_dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  expect_code 0 "$status" "a stale owner must not widen the AFK gate"
  [ "$(cat "$afk_dir/state/.lock")" = 9999999 ] || fail "AFK stale lock was reclaimed despite away ownership"
  [ ! -e "$afk_dir/state/arm-ran" ] || fail "stale AFK home armed"

  idle_dir=$(make_primary_dir "$TMP_ROOT/stale-idle")
  printf '9999999\n' > "$idle_dir/state/.lock"
  write_arm_fixture "$idle_dir" actionable
  out=$(printf '%s\n' '{"session_id":"stale-idle"}' | FM_HOME="$idle_dir" "$FAKE_CLAUDE" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1); status=$?
  expect_code 0 "$status" "a stale owner must not widen the supervision-need gate"
  [ "$(cat "$idle_dir/state/.lock")" = 9999999 ] || fail "idle stale lock was reclaimed without supervision need"
  [ ! -e "$idle_dir/state/arm-ran" ] || fail "stale idle home armed"
  pass "auto-arm: stale-owner recovery leaves the AFK and supervision-need gates unchanged"
}

test_resolves_outermost_claude_pid_in_nested_bgspare_chain() {
  local dir out status inner_pid lock_pid
  dir=$(make_primary_dir "$TMP_ROOT/nested-chain")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  # A genuine multi-level contiguous claude-named ancestry: the hook fires
  # inside an inner fake-claude process (its recorded pid is distinct from its
  # own parent, a second, outer fake-claude process holding the session lock -
  # the bg-spare shape). Only the outer pid may own the lock; a
  # first-match-wins walk would resolve to the inner pid instead and leave the
  # hook inert. The inner process records its own pid before running the hook
  # so bash cannot tail-exec-collapse it into the outer pid, which would
  # collapse the two-hop chain this test depends on down to one hop.
  out=$(printf '%s\n' '{"session_id":"nested"}' \
    | FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FAKE_CLAUDE" -c "
          printf \"%s\n\" \"\$\$\" > \"\$FM_HOME/state/inner-pid\"
          \"\$FM_HOME/bin/fm-claude-stop-autoarm.sh\"
        "
      ' 2>&1); status=$?
  inner_pid=$(cat "$dir/state/inner-pid" 2>/dev/null || true)
  lock_pid=$(cat "$dir/state/.lock" 2>/dev/null || true)
  [ -n "$inner_pid" ] && [ "$inner_pid" != "$lock_pid" ] \
    || fail "test setup did not produce a genuine two-hop claude chain: inner=$inner_pid lock=$lock_pid"
  expect_code 2 "$status" "a nested contiguous claude ancestry must resolve to the outer lock-owning pid and arm"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not resolve past the inner claude-named process to the outer lock owner"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "nested-chain arm must record outcome=rewake"
  pass "auto-arm: resolves the outermost pid of a nested contiguous claude ancestry (bg-spare chain)"
}

test_inert_when_fleet_idle() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/idle")
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must exit 0 in an idle home with no X-mode poll"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed an idle home"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "idle state without positive recovery reset the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "idle state without positive recovery reset the attended alarm"
  pass "auto-arm: inert with nothing in flight and no X-mode need"
}

test_terminal_source_wake_survives_retirement() {
  local dir when out status before
  for when in before-stop during-stop; do
    dir=$(make_primary_dir "$TMP_ROOT/terminal-$when")
    mkdir -p "$dir/state/procevent"
    if [ "$when" = during-stop ]; then
      : > "$dir/state/procevent/lavish-final.source"
    else
      printf '%s\t1\tcheck\tprocevent:lavish-final:1\tcheck: procevent lavish lavish-final 1\n' \
        "$(date +%s)" > "$dir/state/.wake-queue"
    fi
    write_arm_fixture "$dir" source-retires
    out=$(run_autoarm "$dir" 2>/dev/null); status=$?
    expect_code 2 "$status" "the last source's final wake must reach Claude when captured $when"
    assert_contains "$out" 'procevent:lavish-final:1' "the final capture must be the rewake reason"
    grep -F 'procevent:lavish-final:1' "$dir/state/.wake-queue" >/dev/null \
      || fail "the final wake must stay queued until it is acknowledged when captured $when"
    [ "$(epoch_outcome "$dir")" = rewake ] || fail "final feedback must record a rewake, not clean"
    : > "$dir/state/.wake-queue"
    before=$(wc -l < "$dir/state/arm-ran")
    out=$(run_autoarm "$dir" 2>/dev/null); status=$?
    expect_code 0 "$status" "acknowledging the final wake must let the idle primary stop"
    [ -z "$out" ] || fail "acknowledged final feedback caused another notice: $out"
    [ "$(wc -l < "$dir/state/arm-ran")" = "$before" ] || fail "the idle home armed again after the final acknowledgement"
  done

  # Keep one native-shaped session alive through two owned captures and the
  # final idle Stop, rather than replacing the session between hook calls.
  dir=$(make_primary_dir "$TMP_ROOT/terminal-two-cycles")
  mkdir -p "$dir/state/procevent" "$dir/state/procevent-inbox"
  write_arm_fixture "$dir" actionable
  FM_HOME="$dir" FM_PROCEVENT_CLAIM_ROOT="$dir/claims" "$FAKE_CLAUDE" -c '
    set -eu
    root=$1
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    "$root/bin/fm-procevent.sh" register lavish lavish-final -- /usr/bin/printf "unused fixture poll\n" >/dev/null
    for round in 1 2; do
      base="$FM_HOME/state/procevent-inbox/lavish-final.$round"
      printf "session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,owned answer %s\n" "$round" > "$base.result"
      printf "lavish\n" > "$base.adapter"
      printf "%s\t%s\tcheck\tprocevent:lavish-final:%s\tcheck: procevent lavish lavish-final %s\n" \
        "$(date +%s)" "$round" "$round" "$round" > "$FM_HOME/state/.wake-queue"
      printf "%s\n" "$round" > "$FM_HOME/state/.wake-queue.seq"
      if [ "$round" = 2 ]; then "$root/bin/fm-procevent.sh" retire lavish-final >/dev/null; fi
      rc=0
      printf "{\"session_id\":\"sess-two-cycles\",\"stop_hook_active\":false,\"transcript_path\":\"/fixture/.claude/projects/primary/session.jsonl\"}\n" \
        | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/stop-$round.out" 2>&1 || rc=$?
      [ "$rc" = 2 ]
      "$root/bin/fm-wake-drain.sh" > "$FM_HOME/state/drain-$round.out" 2> "$FM_HOME/state/drain-$round.err"
      [ -s "$FM_HOME/state/.wake-queue" ]
      "$root/bin/fm-procevent-lavish.sh" read "$base.result" > "$FM_HOME/state/read-$round.out"
      [ ! -e "$base.handled" ]
      "$root/bin/fm-procevent.sh" handled lavish-final "$round" > "$FM_HOME/state/handled-$round.out"
      cutoff=$(sed -n "s/^WAKE_ACK_REQUIRED:.*--ack-through \([0-9][0-9]*\) --recovery-generation [A-Za-z0-9._-][A-Za-z0-9._-]*$/\1/p" "$FM_HOME/state/drain-$round.err")
      generation=$(sed -n "s/^WAKE_ACK_REQUIRED:.*--ack-through [0-9][0-9]* --recovery-generation \([A-Za-z0-9._-][A-Za-z0-9._-]*\)$/\1/p" "$FM_HOME/state/drain-$round.err")
      [ "$cutoff" = "$round" ]
      [ -n "$generation" ]
      "$root/bin/fm-wake-drain.sh" --ack-through "$cutoff" --recovery-generation "$generation" >/dev/null
      [ ! -s "$FM_HOME/state/.wake-queue" ]
    done
    before=$(wc -l < "$FM_HOME/state/arm-ran")
    printf "{\"session_id\":\"sess-two-cycles\",\"stop_hook_active\":false,\"transcript_path\":\"/fixture/.claude/projects/primary/session.jsonl\"}\n" \
      | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$FM_HOME/state/stop-idle.out" 2>&1
    [ "$(wc -l < "$FM_HOME/state/arm-ran")" = "$before" ]
  ' _ "$ROOT" || fail "same-session owned feedback did not complete two Stop rewakes and an idle finish"
  for status in 1 2; do
    assert_contains "$(cat "$dir/state/stop-$status.out")" 'firstmate watcher wake' "each Stop must deliver feedback"
    assert_contains "$(cat "$dir/state/stop-$status.out")" 'do NOT run bin/fm-watch-arm.sh' "each handling turn must reject model re-arm"
    assert_contains "$(cat "$dir/state/drain-$status.out")" "procevent lavish lavish-final $status" "drain must expose the exact owned capture"
    assert_contains "$(cat "$dir/state/read-$status.out")" "owned answer $status" "each handling turn must read its actual result"
    assert_contains "$(cat "$dir/state/handled-$status.out")" "handled: lavish-final $status" "each capture must receive its exact acknowledgement"
    assert_present "$dir/state/procevent-inbox/lavish-final.$status.handled" "each handled capture must remain durably acknowledged"
  done
  assert_absent "$dir/state/procevent/lavish-final.source" "the final source must remain retired"
  [ ! -s "$dir/state/.wake-queue" ] || fail "idle finish left owned feedback queued"
  [ ! -s "$dir/state/stop-idle.out" ] || fail "idle finish emitted another feedback notice"
  pass "auto-arm: final feedback captured before or during Stop survives source retirement until acknowledged"
}

# --- the armed cycle ----------------------------------------------------------

test_actionable_close_rewakes_with_reason() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/actionable")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an actionable arm close must exit 2 so Claude rewakes"
  assert_contains "$out" "firstmate watcher wake" "rewake must carry the wake banner"
  assert_contains "$out" "stale: fixture-win actionable" "rewake must carry the arm's reason line"
  assert_contains "$out" "bin/fm-wake-drain.sh" "rewake must direct the drain-first protocol"
  assert_contains "$out" "do NOT run bin/fm-watch-arm.sh" "rewake must forbid a duplicate model re-arm"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "epoch must record outcome=rewake, got: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" session_pid)" = "$(cat "$dir/state/.lock")" ] \
    || fail "rewake epoch must bind the lock-owning Claude session"
  [ "$(epoch_field "$dir" recovery_generation)" = fixture-generation ] \
    || fail "rewake epoch must bind the watcher recovery generation"
  [ ! -e "$dir/state/.claude-autoarm.lock" ] || fail "owner lock must be released after the cycle"
  [ -e "$dir/state/arm-ran" ] || fail "hook never foregrounded the arm wrapper"
  pass "auto-arm: actionable close translates to exactly one exit-2 rewake with reason"
}

# pi-code (Pi's Claude-hook compatibility extension) delivers a Claude-shaped
# Stop payload but awaits the hook with no asyncRewake support, so the hook
# must stand down or it wedges Pi's turn for the declared timeout (issue
# #3343). The discriminator is the payload's transcript_path: pi-code stamps
# Pi's own session file under .pi/, which a Claude transcript path never
# contains, so the stand-down must not overmatch a genuine Claude payload or a
# payload with no transcript_path at all.
test_stands_down_only_on_pi_code_transcript_path() {
  local dir out status

  dir=$(make_primary_dir "$TMP_ROOT/picode-pi")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" '{"session_id":"sess-pi","stop_hook_active":false,"transcript_path":"/home/u/.pi/agent/sessions/s.jsonl"}' 2>/dev/null); status=$?
  expect_code 0 "$status" "hook must stand down silently on a pi-code-delivered transcript_path"
  [ -z "$out" ] || fail "pi-code stand-down printed output: $out"
  [ ! -e "$dir/state/arm-ran" ] || fail "hook armed on a pi-code-delivered payload"

  dir=$(make_primary_dir "$TMP_ROOT/picode-claude")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" '{"session_id":"sess-claude","stop_hook_active":false,"transcript_path":"/home/u/.claude/projects/-home-u--pi-proj/s.jsonl"}' 2>/dev/null); status=$?
  expect_code 2 "$status" "a Claude-shaped transcript_path must still arm and rewake"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm with a Claude-shaped transcript_path present"

  dir=$(make_primary_dir "$TMP_ROOT/picode-none")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a payload without transcript_path must still arm"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm without a transcript_path"

  pass "auto-arm: stands down only on a pi-code-delivered transcript_path (/.pi/)"
}

test_actionable_close_with_live_successor_rewakes_once() {
  local dir out out2 status status2 pid identity
  dir=$(make_primary_dir "$TMP_ROOT/actionable-live-successor")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live successor for actionable close"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"

  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  write_arm_fixture "$dir" benign-live
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?

  expect_code 2 "$status" "an actionable close must rewake when a live successor already exists"
  expect_code 0 "$status2" "a repeated non-actionable close with the live successor must stay quiet"
  [ "$(printf '%s\n' "$out" | grep -c '^firstmate watcher wake')" -eq 1 ] \
    || fail "actionable close with a live successor did not emit exactly one wake banner: $out"
  [ "$(printf '%s\n' "$out" | grep -c '^stale: fixture-win actionable')" -eq 1 ] \
    || fail "actionable close with a live successor did not surface its reason exactly once: $out"
  [ -z "$out2" ] || fail "repeated hook duplicated the delivered actionable result: $out2"
  kill -0 "$pid" 2>/dev/null || fail "actionable delivery stopped or replaced the live successor"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "the later benign close must record outcome=clean"

  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "auto-arm: actionable close survives a healthy successor without duplicate delivery"
}

# An arm that attached to a peer cycle returns when that cycle ends with the wake
# the peer delivered. Pi, omp, and OpenCode start the next arm before notifying
# the model; the hook must do the same, naming the closed arm as the successor's
# predecessor, and the successor must outlive the hook's exit-2 rewake.
test_attached_cycle_end_starts_handling_successor() {
  local dir out status foreground predecessor successor i
  dir=$(make_primary_dir "$TMP_ROOT/attached-successor")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" attached-delivered
  : > "$dir/state/successor-park"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an attached cycle's delivered wake must still rewake"
  assert_contains "$out" "signal: task.status done: fixture peer cycle ended" "rewake must carry the delivered reason"
  [ -s "$dir/state/successor-ran" ] \
    || fail "the hook returned from the ended attached cycle without starting a handling successor"
  [ "$(wc -l < "$dir/state/successor-ran" | tr -d ' ')" -eq 1 ] \
    || fail "exactly one handling successor must start per actionable close: $(cat "$dir/state/successor-ran")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 1 ] || fail "the foreground arm must run once"
  foreground=$(cat "$dir/state/arm-ran")
  predecessor=$(sed -n 's/^arm=[0-9]* predecessor=\([0-9]*\)$/\1/p' "$dir/state/successor-ran")
  [ "$predecessor" = "$foreground" ] \
    || fail "the successor must name the closed foreground arm $foreground as its predecessor, got: $(cat "$dir/state/successor-ran")"
  successor=$(sed -n 's/^arm=\([0-9]*\) .*$/\1/p' "$dir/state/successor-ran")
  kill -0 "$successor" 2>/dev/null || fail "the handling successor did not outlive the hook's rewake"
  rm -f "$dir/state/successor-park"
  i=0
  while kill -0 "$successor" 2>/dev/null && [ "$i" -lt 100 ]; do
    sleep 0.05
    i=$((i + 1))
  done
  [ "$(printf '%s\n' "$out" | grep -c '^firstmate watcher wake')" -eq 1 ] \
    || fail "the successor start must not change the single wake banner: $out"
  assert_not_contains "$out" "did not confirm" "a confirmed successor adds nothing to the rewake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "epoch must record outcome=rewake, got: $(epoch_outcome "$dir")"
  pass "auto-arm: an attached cycle's end starts a handling successor named after the closed arm before the rewake"
}

test_unconfirmed_handling_successor_still_rewakes() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/successor-unconfirmed")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" attached-delivered
  : > "$dir/state/successor-fail"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a failed handling successor must never withhold the delivered wake"
  assert_contains "$out" "signal: task.status done: fixture peer cycle ended" "rewake must still carry the delivered reason"
  assert_contains "$out" "did not confirm a live watcher" "the rewake must say this turn runs uncovered"
  assert_contains "$out" "watcher: FAILED - no live watcher with a fresh beacon" "the rewake must carry the successor's own failure line"
  [ "$(wc -l < "$dir/state/successor-ran" | tr -d ' ')" -eq 1 ] || fail "the failed successor must not be retried inside the rewake path"
  pass "auto-arm: an unconfirmed handling successor is reported in the rewake instead of blocking it"
}

# 2026-10-08: a compaction at Stop made the re-emit digest drain the queue, which
# moved the recovery marker to handling. The hook's rewake commit refuses any
# marker that is not downtime, so it dropped the wake with exit 0 and the session
# went blind. The hook cannot recover the wake then, but it must leave a trace.
test_rewake_refused_when_marker_left_downtime_records_refused() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/refused-handling")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" attached-handling
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "a rewake whose marker is already handling must be dropped, not delivered"
  [ "$(epoch_outcome "$dir")" = refused ] \
    || fail "a refused rewake must leave outcome=refused in the ledger, got: $(epoch_outcome "$dir")"
  [ "$(printf '%s\n' "$(ls -A "$dir/state")" | grep -c '^\.claude-autoarm-output\.')" -eq 0 ] \
    || fail "a refused rewake must not leave its output file behind"
  [ ! -e "$dir/state/.claude-autoarm-failure-notified" ] || fail "a refused rewake is not a failure episode"
  pass "auto-arm: a rewake refused for a non-downtime marker exits 0 and records outcome=refused"
}

test_failed_close_rewakes_with_failure_banner() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/failed")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a typed watcher failure must rewake as an alarm"
  assert_contains "$out" "automatic supervision mechanism is broken" "failure rewake must describe the automatic mechanism failure"
  assert_contains "$out" "watcher: FAILED" "failure rewake must carry the arm's typed failure"
  assert_not_contains "$out" "bin/fm-watch-arm.sh" "failure rewake must not create a manual arm loop"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "epoch must record outcome=failed, got: $(epoch_outcome "$dir")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "failure must exhaust exactly two bounded arm attempts"
  pass "auto-arm: bounded failure verification emits one automatic-mechanism alarm"
}

test_failed_cycles_notify_once_and_keep_retrying() {
  local dir out1 out2 status1 status2
  dir=$(make_primary_dir "$TMP_ROOT/failed-dedup")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  out1=$(run_autoarm "$dir" 2>/dev/null); status1=$?
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  expect_code 2 "$status1" "the first exhausted failure must notify"
  expect_code 2 "$status2" "a consecutive exhausted failure must force another Stop-owned retry"
  [ -n "$out1" ] || fail "the first exhausted failure did not notify"
  [ -z "$out2" ] || fail "consecutive exhausted failure repeated an operator notice: $out2"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 4 ] || fail "each cycle must retain bounded automatic retries"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "failure episode marker was not recorded"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "second failure must record failed-suppressed"
  pass "auto-arm: consecutive failures keep Stop-owned retry without repeating notice"
}

test_failure_notice_marker_write_refuses_delivery_and_retries() {
  local dir marker out1 out2 out3 status1 status2 status3 gen1 delivered
  dir=$(make_primary_dir "$TMP_ROOT/failed-marker-refusal")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" failed
  marker="$dir/state/.claude-autoarm-failure-notified"
  ln -s "$dir/state/missing/notice" "$marker"

  out1=$(run_autoarm "$dir" 2>/dev/null); status1=$?
  expect_code 0 "$status1" "an unrecordable failure notice must refuse delivery"
  [ -L "$marker" ] || fail "the failed marker write unexpectedly replaced its dangling symlink"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "the refused generation must leave its terminal ledger outcome"
  gen1=$(epoch_field "$dir" epoch)

  rm -f "$marker"
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  out3=$(run_autoarm "$dir" 2>/dev/null); status3=$?
  expect_code 2 "$status2" "a successor must retry and deliver after the marker path is restored"
  expect_code 2 "$status3" "a later failure must retain the Stop-owned retry"
  [ "$(epoch_field "$dir" epoch)" -gt "$gen1" ] || fail "the successor did not supersede the refused terminal entry"
  assert_present "$marker" "the successful successor did not record the failure notice"
  assert_contains "$out2" "automatic supervision mechanism is broken" "the successful successor did not deliver the failure notice"
  [ -z "$out3" ] || fail "the firing after the successful marker commit repeated the notice: $out3"
  delivered=$(printf '%s\n%s\n' "$out2" "$out3" | grep -c 'automatic supervision mechanism is broken' || true)
  [ "$delivered" -eq 1 ] || fail "the restored episode delivered $delivered failure notices instead of one"
  pass "auto-arm: marker-write refusal defers delivery until one successor commits the notice"
}

test_unverified_clean_close_exhausts_retries() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/clean")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" clean
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a non-actionable close without a healthy watcher must fail closed"
  assert_contains "$out" "automatic supervision mechanism is broken" "unverified close must report automatic failure"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "unverified close must exhaust exactly two bounded attempts"
  [ "$(epoch_outcome "$dir")" = failed ] || fail "epoch must record outcome=failed, got: $(epoch_outcome "$dir")"
  pass "auto-arm: unverified clean close exhausts retries and fails closed"
}

test_post_alarm_actionable_close_is_suppressed() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/post-alarm-actionable")
  : > "$dir/state/task.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an actionable result after attended fail-open must not continue"
  [ -z "$out" ] || fail "post-alarm actionable result produced continuation output: $out"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "post-alarm actionable result cleared the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "post-alarm actionable result cleared the attended alarm"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "post-alarm actionable result must record failed-suppressed"
  pass "auto-arm: post-alarm actionable outcomes cannot continue or reset failure state"
}

test_benign_cycle_end_with_live_watcher_is_silent() {
  local dir out out2 status status2 pid identity
  dir=$(make_primary_dir "$TMP_ROOT/benign-live")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" benign-live
  live_fixture &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live watcher holder for benign close"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  out2=$(run_autoarm "$dir" 2>/dev/null); status2=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a failed-looking cycle with a live fresh watcher must be benign"
  expect_code 0 "$status2" "the next Stop-owned cycle must remain benign with the live watcher"
  [ -z "$out" ] || fail "benign live cycle produced an operator notice: $out"
  [ -z "$out2" ] || fail "next benign live cycle produced an operator notice: $out2"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "benign live cycle must record outcome=clean, got: $(epoch_outcome "$dir")"
  [ "$(wc -l < "$dir/state/arm-ran" | tr -d ' ')" -eq 2 ] || fail "the next Stop-owned cycle must run its own bounded arm"
  [ ! -e "$dir/state/.turnend-claude-blocks" ] || fail "benign live cycle must clear the prior block budget"
  [ ! -e "$dir/state/.claude-autoarm-failure-notified" ] || fail "benign live cycle must not leave a failure-notice marker"
  [ ! -e "$dir/state/.claude-autoarm-failure-alarmed" ] || fail "benign live cycle must not leave an attended-alarm marker"
  pass "auto-arm: benign cycle end with a live watcher and fresh beacon stays silent across the next cycle"
}

test_positive_recovery_budget_contention_preserves_episode() {
  local dir out status pid identity holder
  dir=$(make_primary_dir "$TMP_ROOT/recovery-budget-contention")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" benign-live
  live_fixture &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify live watcher holder for recovery contention"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=sess-autoarm\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  live_fixture &
  holder=$!
  mkdir -p "$dir/state/.turnend-claude-blocks.lock"
  printf '%s\n' "$holder" > "$dir/state/.turnend-claude-blocks.lock/pid"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a healthy auto-arm must continue when the episode reset lock is busy"
  [ -z "$out" ] || fail "recovery contention produced an operator notice: $out"
  [ "$(epoch_outcome "$dir")" = failed-suppressed ] || fail "recovery contention must not record ordinary clean recovery"
  assert_present "$dir/state/.turnend-claude-blocks" "recovery contention partially cleared the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "recovery contention partially cleared the failure notice"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a later healthy auto-arm must complete the episode reset"
  assert_absent "$dir/state/.turnend-claude-blocks" "successful retry left the block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "successful retry left the failure notice"
  pass "auto-arm: budget contention preserves the episode and forces a reset retry"
}

test_owner_mutex_contention_preserves_failure_episode_reset() {
  local dir out hook_pid status watcher watcher_id holder
  dir=$(make_primary_dir "$TMP_ROOT/reset-owner-contention")
  : > "$dir/state/task.meta"
  : > "$dir/state/.turnend-claude-blocks"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  write_arm_fixture "$dir" reset-boundary
  live_fixture &
  watcher=$!
  watcher_id=$(watcher_identity "$dir" "$watcher") || fail "could not identify reset-contention watcher"
  record_watcher_lock "$dir" "$watcher" "$watcher_id"
  touch "$dir/state/.last-watcher-beat"
  out="$dir/state/hook.out"
  run_autoarm_bg "$dir" "$out"
  hook_pid=$RUN_AUTOARM_BG_PID
  fm_test_wait_until --while-alive "$hook_pid" -- test -e "$dir/state/arm-waiting" || fail "healthy owner never reached the reset boundary"
  live_fixture &
  holder=$!
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$holder" > "$dir/state/.claude-autoarm.lock/pid"
  : > "$dir/state/arm-release"
  wait "$hook_pid"; status=$?
  expect_code 0 "$status" "owner-mutex contention at reset must close quietly"
  [ ! -s "$out" ] || fail "owner-mutex contention at reset produced output: $(cat "$out")"
  assert_present "$dir/state/.turnend-claude-blocks" "contended reset deleted the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "contended reset deleted the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "contended reset deleted the attended alarm"
  kill "$holder" "$watcher" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  wait "$watcher" 2>/dev/null || true
  rm -rf "$dir/state/.claude-autoarm.lock"
  pass "auto-arm: owner-mutex contention preserves successor episode state"
}

test_arms_for_x_mode_poll_need_without_inflight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/x-need")
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/state/x-watch.check.sh"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an X-mode relay poll need must keep the auto-arm active with zero tasks in flight"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm for the X-mode poll need"
  pass "auto-arm: X-mode poll need arms the cycle even with no tasks in flight"
}

test_arms_for_registered_custom_check_without_inflight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/check-need")
  printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/state/issue-comments.check.sh"
  chmod 700 "$dir/state/issue-comments.check.sh"
  FM_STATE_OVERRIDE="$dir/state" "$ROOT/bin/fm-check-register.sh" issue-comments >/dev/null \
    || fail "fm-check-register.sh could not register the custom check"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a registered custom check must keep the auto-arm active with zero tasks in flight"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm for the registered custom check"
  pass "auto-arm: a registered custom check arms the cycle even with no tasks in flight"
}

test_single_flight_admits_exactly_one_owner() {
  local dir rc1 rc2 count
  dir=$(make_primary_dir "$TMP_ROOT/single-flight")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" slow-actionable
  FM_HOME="$dir" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$FM_HOME/state/.lock"
    printf "%s\n" "{\"session_id\":\"s\"}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>"$FM_HOME/state/err1" &
    p1=$!
    printf "%s\n" "{\"session_id\":\"s\"}" | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" >/dev/null 2>"$FM_HOME/state/err2" &
    p2=$!
    while kill -0 "$p1" 2>/dev/null && kill -0 "$p2" 2>/dev/null; do sleep 0.05; done; : > "$FM_HOME/state/arm-release"
    wait "$p1"; echo $? > "$FM_HOME/state/rc1"
    wait "$p2"; echo $? > "$FM_HOME/state/rc2"
  '
  rc1=$(cat "$dir/state/rc1")
  rc2=$(cat "$dir/state/rc2")
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "concurrent firings must foreground exactly one arm, saw $count"
  { [ "$rc1" = 2 ] && [ "$rc2" = 0 ]; } || { [ "$rc1" = 0 ] && [ "$rc2" = 2 ]; } \
    || fail "exactly one firing must translate the close (rc 2) and the other must no-op (rc 0), got rc1=$rc1 rc2=$rc2"
  pass "auto-arm: concurrent firings admit one owner and one rewake translation"
}

# Claude terminates the complete async hook process tree when the declared hook
# timeout expires. The hook owner must turn that TERM into the same durable,
# rewake-triggering failure handoff as any other exhausted arm failure; leaving
# the generation at `arming` cannot recover without a later manual turn.
test_term_mid_arm_commits_failure_and_rewakes() {
  local dir out hook_pid status=0
  dir=$(make_primary_dir "$TMP_ROOT/term-mid-arm")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" blocking-actionable
  out="$dir/state/autoarm.out"
  run_autoarm_bg "$dir" "$out"

  term_mid_arm_entered() { [ -n "$(epoch_field "$dir" owner_pid)" ] && [ -e "$dir/state/arm-ran" ]; }
  fm_test_wait_until --while-alive "$RUN_AUTOARM_BG_PID" -- term_mid_arm_entered || :
  hook_pid=$(epoch_field "$dir" owner_pid)
  [ -n "$hook_pid" ] || fail "auto-arm did not publish its generation owner before TERM"
  [ -e "$dir/state/arm-ran" ] || fail "auto-arm did not enter the foreground arm before TERM"

  kill -TERM "$hook_pid" 2>/dev/null || fail "could not TERM the foreground auto-arm owner"
  wait "$RUN_AUTOARM_BG_PID" || status=$?

  expect_code 2 "$status" "TERM mid-arm must preserve Claude's rewake-triggering hook exit"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "TERM mid-arm left no durable failure marker"
  [ "$(epoch_outcome "$dir")" = failed ] \
    || fail "TERM mid-arm left a nonterminal ledger outcome: $(sed -n '1p' "$dir/state/.claude-autoarm-epoch")"
  assert_contains "$(cat "$out")" "firstmate watcher auto-arm INTERRUPTED" \
    "TERM mid-arm omitted the rewake failure banner"
  pass "auto-arm: TERM mid-arm commits a durable failure and exits 2 for rewake"
}

# --- abandoned single-flight claim recovery (legacy shim) ----------------------
# The 2026-08-14 lapse: one cycle armed, beat its beacon, delivered a single
# rewake, and exited, leaving its owner lock behind with a live pid. The single
# flight gate then turned every later firing into exit 0, so with two tasks in
# flight and a beacon 40 minutes cold nothing re-armed and both workers' reports
# sat unread until an operator drained the queue by hand. The lock alone is not
# enough to prove that: the ledger naming that same pid with a finished outcome,
# or a recorded pid-identity the live pid no longer matches, is what distinguishes
# an abandoned claim from one still deciding.
#
# These fixtures fabricate the LOCK-HOLDING claim shape a pre-generation build
# leaves behind, so this section pins the legacy shim: a live legacy owner
# still defers the gate, and an abandoned one is reclaimed once so the home
# re-arms - with an identity-verified live owner retired via TERM first, and
# an identityless one reclaimed without any signalling. The generation-claim
# section below pins the current contract.

# Fabricate a held owner lock: <dir> <pid> <role>. Plain-dir shape on purpose -
# the hook must reclaim whatever a crashed or blocked owner left behind.
record_autoarm_owner() {
  local dir=$1 pid=$2 role=${3:-autoarm}
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$pid" > "$dir/state/.claude-autoarm.lock/pid"
  printf '%s\n' "$role" > "$dir/state/.claude-autoarm.lock/role"
}

# Record the pid-identity a claim leaves inside its own lock: <dir> <pid>. The
# claim writes the identity of the process that took the lock, so passing a pid
# OTHER than the lock's own reproduces pid reuse - the recorded claimant is gone
# and an unrelated live process now answers to its number.
record_autoarm_owner_identity() {
  local dir=$1 pid=$2 identity
  identity=$(fm_test_pid_identity "$pid") || return 1
  [ -n "$identity" ] || return 1
  printf '%s\n' "$identity" > "$dir/state/.claude-autoarm.lock/pid-identity"
}

# <dir> <epoch-seq> <owner-pid> <outcome>, aged well past any freshness window.
record_autoarm_epoch() {
  local dir=$1 seq=$2 owner=$3 outcome=$4
  printf 'epoch=%s owner_pid=%s outcome=%s updated_at=1\n' "$seq" "$owner" "$outcome" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
}

epoch_field() {
  local dir=$1 field=$2
  sed -n "s/^.*[[:space:]]\{0,1\}$field=\([A-Za-z0-9_-]*\).*\$/\1/p" \
    "$dir/state/.claude-autoarm-epoch" 2>/dev/null || true
}

test_abandoned_owner_claim_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/abandoned-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_epoch "$dir" 464 "$pid" rewake
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "an identityless abandoned owner must be reclaimed without being signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose ledger outcome is already terminal must be reclaimed, not deferred to forever"
  [ -e "$dir/state/arm-ran" ] || fail "abandoned claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "reclaimed cycle did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "reclaimed cycle did not record its own outcome: $(epoch_outcome "$dir")"
  [ "$(epoch_field "$dir" owner_pid)" != "$pid" ] || fail "reclaimed ledger still names the abandoned owner"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left its serialization mutex behind"
  pass "auto-arm: an abandoned owner claim is reclaimed so a lapsed cycle re-arms"
}

# An interrupted reclaim leaves the abandoned-claim mutex linked to a dead
# owner. The next reclaim must reap it directly, never by nesting another
# .steal.steal mutex around it.
test_abandoned_claim_reclaim_reaps_dead_steal_without_nesting() {
  local dir out status pid holder lnbin lnlog
  dir=$(make_primary_dir "$TMP_ROOT/abandoned-claim-dead-steal")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_epoch "$dir" 464 "$pid" rewake
  # Kill the holder only after fm_lock_try_create returns: its claim rewrites
  # the published pid, and a kill inside that rewrite leaves an empty pid that
  # correctly reads as a fresh mid-acquire rather than a dead owner.
  FM_STATE_OVERRIDE="$dir/state" bash -c '
    . "$1"
    fm_lock_try_create "$2" || exit 7
    : > "$3"
    exec sleep 30
  ' _ "$dir/bin/fm-wake-lib.sh" "$dir/state/.claude-autoarm.lock.steal" "$dir/holder-ready" >/dev/null 2>&1 &
  holder=$!
  fm_test_wait_until --while-alive "$holder" -- test -e "$dir/holder-ready" || :
  kill -KILL "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  assert_present "$dir/holder-ready" "fixture holder never finished claiming the steal mutex"
  assert_present "$dir/state/.claude-autoarm.lock.steal" "fixture did not leave a dead-owner steal mutex"
  lnbin="$dir/lnbin"
  lnlog="$dir/ln.log"
  mkdir -p "$lnbin"
  cat > "$lnbin/ln" <<'SH'
#!/usr/bin/env bash
last=
for arg do last=$arg; done
printf '%s\n' "$last" >> "$FM_TEST_LN_LOG"
exec /bin/ln "$@"
SH
  chmod +x "$lnbin/ln"
  : > "$lnlog"
  out=$(PATH="$lnbin:$PATH" FM_TEST_LN_LOG="$lnlog" run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a dead-owner steal mutex must not keep an abandoned claim unrecoverable"
  [ -e "$dir/state/arm-ran" ] || fail "dead-owner steal mutex left the home unarmed with work in flight"
  ! grep -q '\.steal\.steal$' "$lnlog" \
    || fail "reclaiming past a dead steal owner created a nested steal marker: $(tr '\n' ' ' < "$lnlog")"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left the dead steal mutex behind"
  pass "auto-arm: an abandoned-claim reclaim reaps a dead steal mutex without nesting"
}

test_arming_claim_with_fresh_beacon_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/arming-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # An owner foregrounds the arm for the whole watcher cycle, so an old "arming"
  # entry is still in progress while its watcher keeps beating the beacon.
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a legacy claim still arming under a fresh beacon must keep the single-flight gate closed"
  [ -z "$out" ] || fail "deferring to an arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an arming claim was stolen and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the arming ledger entry"
  assert_present "$dir/state/.claude-autoarm.lock" "an arming claim lost its owner lock"
  pass "auto-arm: a legacy owner still arming is never reclaimed while its watcher keeps beating"
}

# The other legitimate legacy arming shape: a claim that JUST started arming
# after a real lapse, so the beacon is long stale but the entry is fresh. The
# arm's bounded startup window must never be stolen out from under it.
test_fresh_arming_claim_with_stale_beacon_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/fresh-arming-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=%s\n' "$pid" "$(date +%s)" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a freshly arming legacy claim must keep the single-flight gate closed even after a long lapse"
  [ -z "$out" ] || fail "deferring to a fresh arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a fresh arming claim was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "a fresh arming claim lost its owner lock"
  pass "auto-arm: a fresh legacy arming claim is never reclaimed while its startup window is still open"
}

test_claim_not_named_by_the_ledger_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/unnamed-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # A fresh claimant holds the lock before it writes "arming", so until it does
  # the ledger still names the PREVIOUS owner. Requiring the two pids to match is
  # what keeps that window from being mistaken for abandonment.
  record_autoarm_epoch "$dir" 464 999 rewake
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live claim the ledger does not name is unproven and must be left alone"
  [ -z "$out" ] || fail "deferring to an unnamed claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a claim the ledger does not name was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "an unproven claim lost its owner lock"
  pass "auto-arm: a live claim the ledger does not name is never reclaimed"
}

# The same unrecoverable lapse, reached where the ledger cannot prove it: a session
# teardown kills the claim's whole process group before it records any outcome, so
# the entry still reads "arming" while the recorded pid is later handed to an
# unrelated live process. Only the identity the claim recorded inside its own lock
# separates that from a real arm in progress, so keep the beacon fresh here: this
# case must reclaim on the identity leg alone, not the stuck-arming leg. The
# reclaim must not signal the unrelated live process that inherited the number.
test_pid_reused_arming_claim_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/reused-pid-arming")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$$" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "the unrelated live process inheriting the number must never be signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose recorded identity no longer matches its live pid must be reclaimed, arming entry or not"
  [ -e "$dir/state/arm-ran" ] || fail "a reused-pid claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "reclaimed cycle did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "reclaim left its serialization mutex behind"
  pass "auto-arm: a claim whose pid was reused is reclaimed even while its ledger entry still reads arming"
}

# The other ledger-blind shape: no ledger at all (a fresh or hand-cleared home)
# plus a reused pid. Without the recorded identity nothing proves abandonment, so
# every later firing exits at the lock and the home never re-arms.
test_pid_reused_claim_with_no_ledger_is_reclaimed_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/reused-pid-no-ledger")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$$" || fail "could not record a claim pid-identity"
  assert_absent "$dir/state/.claude-autoarm-epoch" "this case must start with no ledger at all"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a reused-pid claim with no ledger to consult must still be reclaimed"
  [ -e "$dir/state/arm-ran" ] || fail "a reused-pid claim with no ledger left the home unarmed"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "reclaimed cycle did not record its own outcome: $(epoch_outcome "$dir")"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaimed cycle left an owner lock behind"
  pass "auto-arm: a reused-pid claim is reclaimed even with no ledger entry to prove it"
}

# The negative control for the identity leg: a claim whose recorded identity still
# matches the process holding the lock is genuinely in flight, so an arm that has
# legitimately been running for hours - its watcher beating the whole time - must
# keep the single-flight gate closed.
test_identity_matched_arming_claim_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/identity-matched-arming")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "an identity-matched claim still arming must keep the single-flight gate closed"
  [ -z "$out" ] || fail "deferring to an identity-matched arming claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an identity-matched arming claim was stolen and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the arming ledger entry"
  assert_present "$dir/state/.claude-autoarm.lock" "an identity-matched arming claim lost its owner lock"
  pass "auto-arm: an identity-matched owner still arming is never reclaimed"
}

test_terminal_check_claim_is_never_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/terminal-check-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  # The synchronous guard takes the same lock under its own role while it decides
  # the attended fail-open. Reclaiming that would race the guard's own decision.
  record_autoarm_owner "$dir" "$pid" terminal-check
  record_autoarm_epoch "$dir" 464 "$pid" failed-suppressed
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the guard's own terminal-check claim must never be reclaimed by the arm hook"
  [ -z "$out" ] || fail "deferring to a terminal-check claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "a terminal-check claim was stolen and double-armed"
  assert_present "$dir/state/.claude-autoarm.lock" "a terminal-check claim lost its owner lock"
  pass "auto-arm: the guard's terminal-check claim is never reclaimed"
}

# A proven-stuck legacy owner that is still ALIVE and identity-verified is
# retired with TERM before its lock is removed, because old-build code cannot
# re-check generations and would otherwise resume and act after supersession.
test_stuck_live_legacy_owner_is_retired_and_reclaimed() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/legacy-term")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a proven-stuck identity-verified live legacy owner must be retired and reclaimed"
  kill -0 "$pid" 2>/dev/null && fail "the stuck legacy owner was reclaimed without being retired"
  wait "$pid" 2>/dev/null || true
  [ -e "$dir/state/arm-ran" ] || fail "the reclaimed home did not re-arm"
  assert_contains "$out" "firstmate watcher wake" "the reclaimed cycle must still translate its wake"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaim left the legacy owner lock behind"
  pass "auto-arm: a stuck live legacy owner is retired via TERM and its lock reclaimed"
}

# The SIGSTOP counterfactual: a stopped legacy owner survives the bounded
# retirement wait with TERM queued, and the reclaim must proceed anyway - a
# pending TERM on the verified owner is retirement-safe because delivery
# precedes any further user code when the process continues.
test_stopped_legacy_owner_is_reclaimed_with_term_pending() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/legacy-term-stopped")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  record_autoarm_owner_identity "$dir" "$pid" || fail "could not record a claim pid-identity"
  record_autoarm_epoch "$dir" 464 "$pid" arming
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  kill -STOP "$pid" 2>/dev/null || fail "could not stop the legacy owner fixture"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a stopped legacy owner with TERM queued must not block the reclaim forever"
  [ -e "$dir/state/arm-ran" ] || fail "the reclaimed home did not re-arm past the stopped owner"
  assert_absent "$dir/state/.claude-autoarm.lock" "reclaim left the stopped owner's lock behind"
  kill -CONT "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  kill -0 "$pid" 2>/dev/null && fail "the queued TERM did not retire the owner on continue"
  pass "auto-arm: a SIGSTOPped legacy owner is reclaimed with TERM pending and dies on continue"
}

# --- generation claims: optimistic single-flight and supersession --------------
# The current claim is the two-line ledger entry itself (line 1 the classic
# epoch record, line 2 the owner's MANDATORY pid-identity); no lock is held
# across arming or output. A live open claim defers every firing; a stuck,
# dead, identity-mismatched, identityless, or finished claim is superseded by
# taking the next generation; a superseded owner goes completely silent.

# Fabricate a v2 generation claim: <dir> <gen> <owner-pid> <outcome>
# <identity-pid>. The identity of <identity-pid> is recorded as line 2 (the
# claim's own pid for a matched claim, another pid to reproduce pid reuse).
record_autoarm_v2_claim() {
  local dir=$1 gen=$2 owner=$3 outcome=$4 identity_pid=$5 identity
  identity=$(fm_test_pid_identity "$identity_pid") || return 1
  [ -n "$identity" ] || return 1
  printf 'epoch=%s owner_pid=%s outcome=%s updated_at=1\n%s\n' \
    "$gen" "$owner" "$outcome" "$identity" > "$dir/state/.claude-autoarm-epoch"
}

# A live open generation claim needs no lock to keep the gate closed: the
# ledger alone defers a concurrent firing, however old the entry, while the
# watcher keeps beating the beacon.
test_open_generation_claim_defers_without_any_lock() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/v2-open-claim")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_v2_claim "$dir" 464 "$pid" arming "$pid" || fail "could not record a v2 claim"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  assert_absent "$dir/state/.claude-autoarm.lock" "this case must start with no owner lock at all"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live open generation claim must keep the single-flight gate closed with no lock held"
  [ -z "$out" ] || fail "deferring to an open generation claim produced output: $out"
  assert_absent "$dir/state/arm-ran" "an open generation claim was superseded and double-armed"
  [ "$(epoch_field "$dir" epoch)" = 464 ] || fail "deferred firing rewrote the open claim's ledger entry"
  pass "auto-arm: a live open generation claim defers concurrent firings with no lock held"
}

# The 2026-08-26 watcher flap in the generation model: a live, identity-matched
# owner whose ledger entry and watcher beacon are both older than grace is
# stuck, and the next firing supersedes it by taking the next generation.
test_stuck_generation_claim_is_superseded_and_rearms() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/v2-stuck-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  write_arm_fixture "$dir" actionable
  live_fixture &
  pid=$!
  record_autoarm_v2_claim "$dir" 464 "$pid" arming "$pid" || fail "could not record a v2 claim"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live owner stuck arming past grace with a beacon just as stale must be superseded, not deferred to forever"
  [ -e "$dir/state/arm-ran" ] || fail "a stuck generation claim left the home unarmed with work in flight"
  assert_contains "$out" "firstmate watcher wake" "the superseding generation must still translate its wake"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "superseding claim did not advance the frozen ledger: $(epoch_field "$dir" epoch)"
  [ "$(epoch_field "$dir" owner_pid)" != "$pid" ] || fail "superseding claim left the stuck owner on the ledger"
  assert_absent "$dir/state/.claude-autoarm.lock" "the generation claim left a lock held after finishing"
  pass "auto-arm: a hung generation owner with no watcher beat is superseded so re-arming self-heals"
}

# Identity is mandatory at read time: a bare identityless one-line arming
# ledger naming an unrelated live pid is NOT an open claim - it must neither
# defer the hook nor survive as the current entry, whatever the beacon says.
test_identityless_ledger_never_defers() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/v2-identityless-ledger")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" actionable
  sleep 60 &
  pid=$!
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n' "$pid" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  kill -0 "$pid" 2>/dev/null || fail "the unrelated live pid on an identityless ledger must never be signalled"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "an identityless arming ledger must be superseded, never deferred to"
  [ -e "$dir/state/arm-ran" ] || fail "an identityless ledger left the home unarmed"
  [ "$(epoch_field "$dir" epoch)" -gt 464 ] || fail "the identityless entry was not superseded: $(epoch_field "$dir" epoch)"
  pass "auto-arm: an identityless arming ledger never defers the gate (reused-pid loophole closed)"
}

# A superseded owner must not start or attach another watcher: when its claim
# is superseded between arm attempts, the retry boundary goes silent instead
# of invoking the arm again.
test_superseded_owner_never_reinvokes_the_arm() {
  local dir out status count
  dir=$(make_primary_dir "$TMP_ROOT/v2-superseded-arm-boundary")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" supersede-then-fail
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an owner superseded between arm attempts must exit 0 silently"
  [ -z "$out" ] || fail "a superseded owner produced output at the arm boundary: $out"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "a superseded owner re-invoked the arm, saw $count arms"
  [ "$(epoch_field "$dir" epoch)" = 999 ] || fail "a superseded owner rewrote its successor's ledger entry: $(epoch_field "$dir" epoch)"
  pass "auto-arm: a superseded owner never re-invokes the arm and leaves its successor's claim untouched"
}

# End-to-end regression for all three concurrency edge classes at once, with a
# REAL hook process hung mid-arm:
#   1. no mutex across blocking steps - while owner A is mid-arm, a concurrent
#      firing B defers promptly instead of queueing on any lock;
#   2. stuck-owner supersession - once A's claim and the beacon age past grace
#      while A is still alive arming, firing C takes the next generation and
#      translates its own close (exit 2);
#   3. no double-translation - when A's arm finally returns, A finds itself
#      superseded and goes completely silent (exit 0, no banner, no ledger
#      write), so one supersession episode produces exactly one translation.
test_superseded_owner_goes_silent_and_never_double_translates() {
  local dir a_out a_pid b_out b_status c_out c_status a_status count
  dir=$(make_primary_dir "$TMP_ROOT/v2-superseded-silence")
  : > "$dir/state/task1.meta"
  write_arm_fixture "$dir" blocking-actionable
  a_out="$dir/state/a.out"
  run_autoarm_bg "$dir" "$a_out"
  a_pid=$RUN_AUTOARM_BG_PID
  a_arming() { [ "$(epoch_outcome "$dir")" = arming ] && [ -e "$dir/state/arm-ran" ]; }
  fm_test_wait_until --while-alive "$a_pid" -- a_arming || fail "owner A never published its arming claim"
  b_out=$(run_autoarm "$dir" 2>/dev/null); b_status=$?
  expect_code 0 "$b_status" "a firing during a live open claim must defer promptly (no mutex is held across arming)"
  [ -z "$b_out" ] || fail "deferring firing produced output: $b_out"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 1 ] || fail "deferring firing must not arm, saw $count arms"
  # A is still alive mid-arm; make its claim stuck-shaped.
  kill -0 "$a_pid" 2>/dev/null || fail "owner A finished before the supersession could be exercised"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  c_out=$(run_autoarm "$dir" 2>/dev/null); c_status=$?
  expect_code 2 "$c_status" "the superseding generation must translate its own close"
  assert_contains "$c_out" "firstmate watcher wake" "the superseding generation must carry the rewake banner"
  : > "$dir/state/arm-release"
  wait "$a_pid"
  a_status=$?
  expect_code 0 "$a_status" "the superseded owner must exit 0 instead of double-translating"
  [ ! -s "$a_out" ] || fail "the superseded owner emitted output after losing its generation: $(cat "$a_out")"
  [ "$(epoch_field "$dir" epoch)" = 2 ] || fail "the superseded owner advanced the ledger past its successor: $(epoch_field "$dir" epoch)"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "the superseding generation's outcome was overwritten: $(epoch_outcome "$dir")"
  count=$(wc -l < "$dir/state/arm-ran" | tr -d ' ')
  [ "$count" -eq 2 ] || fail "expected exactly the owner and superseder arms, saw $count"
  pass "auto-arm: a superseded owner goes silent - one supersession episode, one translation, no held mutex"
}

test_need_vanished_mid_cycle_closes_quietly() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/vanished")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" meta-vanishes
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "an actionable close after the fleet went idle must not rewake"
  [ -z "$out" ] || fail "vanished-need close produced output: $out"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "epoch must record outcome=clean, got: $(epoch_outcome "$dir")"
  pass "auto-arm: need vanishing mid-cycle closes without a rewake"
}

test_afk_mid_cycle_suppresses_rewake() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/afk-mid")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" afk-appears
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "AFK appearing mid-cycle must suppress the primary rewake"
  [ -z "$out" ] || fail "AFK-suppressed close produced output: $out"
  [ "$(epoch_outcome "$dir")" = afk ] || fail "epoch must record outcome=afk, got: $(epoch_outcome "$dir")"
  pass "auto-arm: mid-cycle AFK hands triage to the daemon with no rewake"
}

test_active_in_marked_secondmate_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/secondmate")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a marked secondmate home must get the same active auto-arm as the main primary"
  [ -e "$dir/state/arm-ran" ] || fail "hook did not arm in a marked secondmate home"
  [ "$(epoch_outcome "$dir")" = rewake ] || fail "secondmate epoch must record outcome=rewake"
  pass "auto-arm: active in a marked secondmate home"
}

test_long_poll_grace_reaches_arm_wrapper() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/long-poll-grace")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" records-grace
  out=$(unset FM_GUARD_GRACE; FM_POLL=900 run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an unverified close without a healthy watcher must still fail closed"
  [ -e "$dir/state/arm-received-grace" ] || fail "arm wrapper never recorded FM_GUARD_GRACE"
  [ "$(cat "$dir/state/arm-received-grace")" = 960 ] || fail "arm wrapper must see the poll-derived grace (900+60), got: $(cat "$dir/state/arm-received-grace")"
  pass "auto-arm: a long FM_POLL with FM_GUARD_GRACE unset reaches fm-watch-arm.sh with the derived grace"
}

# Supervision-host fixture variants, installed per test as
# <dir>/bin/fm-supervision-host.sh. Each run appends its pid to state/host-ran
# and records the environment the hook handed it.
write_host_fixture() {
  local dir=$1 kind=$2
  {
    printf '#!/usr/bin/env bash\n'
    printf 'echo "$$" >> "$FM_HOME/state/host-ran"\n'
    printf 'printf "gen=%%s owner=%%s primary=%%s mode=%%s\\n" "${FM_SUPERVISION_HOST_AUTOARM_GEN:-}" "${FM_SUPERVISION_HOST_OWNER_PID:-}" "${FM_SUPERVISION_HOST_PRIMARY:-}" "${1:-}" > "$FM_HOME/state/host-env"\n'
    case "$kind" in
      boundary|boundary-pending-handling|boundary-announced-handling)
        printf "printf 'pending:downtime:fixture-generation\\n' > \"\$FM_HOME/state/.watcher-down\"\n"
        printf 'touch "$FM_HOME/state/.last-watcher-beat"\n'
        if [ "$kind" = boundary-announced-handling ]; then
          printf "printf 'announced:downtime:fixture-generation\\n' > \"\$FM_HOME/state/.watcher-down\"\n"
        fi
        if [ "$kind" != boundary ]; then
          printf 'FM_SUPERVISION_ACTOR=main bash "$FM_TEST_REAL_BIN/fm-wake-drain.sh" > "$FM_HOME/state/boundary-drain" 2>&1\n'
          printf 'cp "$FM_HOME/state/.watcher-down" "$FM_HOME/state/before-boundary-handback"\n'
        fi
        printf "printf 'supervision-host: cycle boundary - fixture\\n'\n"
        ;;
      handed-back)
        printf "printf 'pending:downtime:fixture-generation\\n' > \"\$FM_HOME/state/.watcher-down\"\n"
        printf 'touch "$FM_HOME/state/.last-watcher-beat"\n'
        printf "printf 'signal: fixture.status\\n'\n"
        printf "printf 'supervision-host: the away session could not take this wake: fixture; this wake is yours\\n'\n"
        ;;
      stood-down)
        printf "printf 'supervision-host stood down: this session no longer owns supervision\\n'\n"
        ;;
      lost-handback|lost-announced-handback)
        local marker=pending
        [ "$kind" = lost-handback ] || marker=announced
        printf "printf '%s:handling:fixture-generation\\\\n' > \"\$FM_HOME/state/.watcher-down\"\\n" "$marker"
        cat <<'SH'
printf '1\t1\tsignal\tfixture.status\tsignal: fixture.status\n' >> "$FM_HOME/state/.wake-queue"
printf 'signal: fixture.status\n'
printf 'supervision-host: branch-outcome: fixture\n'
printf 'supervision-host: watcher downtime could not be restored for the main hand-back\n'
exit 1
SH
        ;;
      handling-lock-lost)
        cat <<'SH'
printf 'pending:handling:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
printf '%s\n' "$FM_TEST_OTHER_SESSION_PID" > "$FM_HOME/state/.lock"
printf 'check: handback after session ownership changed\n'
SH
        ;;
      benign-refusal)
        cat <<'SH'
printf 'acked:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
printf 'signal: fixture.status\n'
printf 'supervision-host: branch-outcome: fixture\n'
SH
        ;;
      handed-back-many)
        cat <<'SH'
printf 'pending:downtime:fixture-generation\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
for i in 1 2 3 4 5 6 7 8 9 10; do printf 'signal: fixture-%s.status\n' "$i"; done
printf 'supervision-host: the away session could not take this wake: fixture; relay its outcomes\n'
for i in 1 2 3 4 5 6 7 8 9 10; do printf 'supervision-host: outcome %s for demo [routine]: fixture %s\n' "$i" "$i"; done
SH
        ;;
      failed-handback|failed-handback-silent)
        printf "printf 'pending:handling:fixture-generation\\n' > \"\$FM_HOME/state/.watcher-down\"\n"
        [ "$kind" = failed-handback-silent ] || printf "printf 'watcher: started pid=123 (beacon fresh)\\n'\n"
        printf 'exit 1\n'
        ;;
      crash)
        printf 'kill -KILL "$$"\n'
        ;;
    esac
    printf 'exit 0\n'
  } > "$dir/bin/fm-supervision-host.sh"
  chmod +x "$dir/bin/fm-supervision-host.sh"
}

test_host_off_flag_keeps_the_arm() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-flag-off")
  : > "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a home opted out by config/supervision-host-off must still rewake from the arm"
  assert_present "$dir/state/arm-ran" "a home opted out by config/supervision-host-off did not run the arm"
  [ ! -e "$dir/state/host-ran" ] || fail "a home opted out by config/supervision-host-off ran the supervision host"
  assert_contains "$out" "stale: fixture-win actionable" "the arm's reason must still reach the rewake"
  assert_not_contains "$out" "supervision-host" "an opted-out home's rewake must carry no host line"
  pass "auto-arm: config/supervision-host-off keeps the hook on the arm exactly as before"
}

test_host_absent_flag_runs_the_host() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-flag-absent")
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a host cycle boundary on a Claude home without the file must rewake main"
  assert_present "$dir/state/host-ran" "a Claude home without config/supervision-host did not run the supervision host"
  [ ! -e "$dir/state/arm-ran" ] || fail "a Claude home without config/supervision-host ran the plain arm instead of the host"
  assert_contains "$out" "supervision-host: cycle boundary - fixture" "the rewake must carry the host's line"
  [ "$(sed -n 's/^.* primary=\([a-z]*\) .*$/\1/p' "$dir/state/host-env")" = claude ] \
    || fail "the host was not told its primary harness: $(cat "$dir/state/host-env")"
  pass "auto-arm: a Claude home without config/supervision-host runs the host by default"
}

test_host_boundary_rewakes_with_the_host_line() {
  local kind phase dir out status
  for kind in boundary boundary-pending-handling boundary-announced-handling; do
    dir=$(make_primary_dir "$TMP_ROOT/host-$kind")
    rm -f "$dir/config/supervision-host-off"
    : > "$dir/state/task.meta"
    write_arm_fixture "$dir" actionable
    write_host_fixture "$dir" "$kind"
    out=$(FM_TEST_REAL_BIN="$ROOT/bin" run_autoarm "$dir" 2>/dev/null); status=$?
    if [ "$kind" != boundary ]; then
      phase=${kind#boundary-}
      assert_contains "$(cat "$dir/state/before-boundary-handback")" "${phase%-handling}:handling:fixture-generation" "the empty main drain must enter handling before the close"
      assert_contains "$(cat "$dir/state/boundary-drain")" '--ack-through 0 --recovery-generation fixture-generation' "the empty handling episode must remain acknowledgeable"
      [ ! -s "$dir/state/.wake-queue" ] || fail "$kind: the boundary fixture unexpectedly queued a row"
      assert_absent "$dir/state/.main-eligible-rows.held" "$kind: an empty drain must not manufacture held rows"
      assert_absent "$dir/state/.watch.lock" "$kind: the fixture must expose delivery without a watcher"
    fi
    expect_code 2 "$status" "$kind: a host cycle boundary must rewake main, including after an empty drain"
    assert_contains "$out" "firstmate watcher wake - one supervision event needs a handling turn now." "$kind: the host close must carry the wake banner"
    assert_contains "$out" "supervision-host: cycle boundary - fixture" "$kind: the rewake must carry the host's line"
    assert_not_contains "$out" 'auto-arm FAILED' "$kind: a boundary close must use the normal rewake"
    [ ! -e "$dir/state/arm-ran" ] || fail "$kind: an opted-in home ran the plain arm instead of the host"
    [ "$(epoch_outcome "$dir")" = rewake ] || fail "$kind: a host boundary must record outcome=rewake, got: $(epoch_outcome "$dir")"
    pass "auto-arm: $kind commits the host boundary normally without needing a queued row or watcher"
  done
}

test_host_handback_under_away_record_is_not_a_return() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-handback")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  : > "$dir/state/.afk-contract"
  write_host_fixture "$dir" handed-back
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a wake the host hands back must rewake main"
  assert_contains "$out" "signal: fixture.status" "the handed-back wake must carry its reason line"
  assert_contains "$out" "supervision-host: the away session could not take this wake" "the handed-back wake must say why"
  assert_contains "$out" "not from the captain: it is not a return" "an away-posture handback must say it is not the captain's return"
  pass "auto-arm: a wake the host hands back under the away record says it is automatic supervision, not a return"
}

# Quiet mode's record is a present captain (bin/fm-afk-contract.sh AWAY OR
# QUIET), so a wake the host hands back beside it carries no away note.
test_host_handback_beside_a_quiet_record_carries_no_away_note() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-handback-quiet")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  FM_HOME="$dir" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'keep routine wakes off my main' >/dev/null 2>&1 \
    || fail "fixture: could not record quiet mode"
  write_host_fixture "$dir" handed-back
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a wake the host hands back must rewake main"
  assert_contains "$out" "signal: fixture.status" "the handed-back wake must carry its reason line"
  assert_not_contains "$out" "not a return" "a present captain's rewake must not call itself away-posture supervision"
  pass "auto-arm: a wake the host hands back beside a quiet record carries no away note"
}

test_plain_arm_banner_keeps_its_wake_line_cap() {
  local dir out expected
  dir=$(make_primary_dir "$TMP_ROOT/plain-banner")
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable-many
  out=$(run_autoarm "$dir" 2>/dev/null)
  expected=$(
    printf 'firstmate watcher wake - one supervision event needs a handling turn now.\n'
    for i in 1 2 3 4 5 6 7 8; do printf 'stale: fixture-%s actionable\n' "$i"; done
    printf 'Run bin/fm-wake-drain.sh first, handle the wake, then run its exact WAKE_ACK_REQUIRED --ack-through command. Until that post-handling acknowledgement, interruption leaves the wake durable for idempotent re-handling. This Stop hook owns watcher continuity: when the handling turn ends, the next needed cycle arms automatically - do NOT run bin/fm-watch-arm.sh after an ordinary wake.\n'
  )
  [ "$out" = "$expected" ] || fail "the plain-arm rewake banner changed:"$'\n'"$out"
  pass "auto-arm: without the host the rewake banner is unchanged, eight wake lines at most"
}

test_host_handback_carries_every_host_line() {
  local dir out status expected
  dir=$(make_primary_dir "$TMP_ROOT/host-many")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" handed-back-many
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "a wake the host hands back must rewake main"
  expected=$(
    printf 'supervision-host: the away session could not take this wake: fixture; relay its outcomes\n'
    for i in 1 2 3 4 5 6 7 8 9 10; do printf 'supervision-host: outcome %s for demo [routine]: fixture %s\n' "$i" "$i"; done
  )
  [ "$(printf '%s\n' "$out" | grep '^supervision-host:')" = "$expected" ] \
    || fail "the rewake must carry every host line in the host's order:"$'\n'"$out"
  [ "$(printf '%s\n' "$out" | grep -c '^signal: ')" -eq 8 ] || fail "the host's wake lines must keep the eight-line cap:"$'\n'"$out"
  assert_contains "$out" "signal: fixture-8.status" "the first eight wake lines must reach the rewake"
  pass "auto-arm: a host handback delivers every host line, while its wake lines keep their cap"
}

# The recovery phase is shared by both actors, not a delivery receipt for the
# host's current close. A branch presentation can enter handling while a newer
# main-only row is still queued. Drive that interleaving with the real queue,
# grant and drain, rather than manufacturing a handling token in the stub.
test_host_handback_during_open_handling_commits_normally() {
  local phase watcher dir out status pid identity drain generation cutoff
  for phase in pending announced downtime; do
    for watcher in absent live; do
      dir=$(make_primary_dir "$TMP_ROOT/host-overlap-$phase-$watcher")
      rm -f "$dir/config/supervision-host-off"
      : > "$dir/state/task.meta"
      cat > "$dir/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
set -eu
if [ ! -e "$FM_HOME/state/host-prepared" ]; then
  . "$FM_TEST_REAL_BIN/fm-wake-lib.sh"
  fm_wake_append signal branch-task.status 'signal: branch-task.status old handling work'
  bash "$FM_TEST_REAL_BIN/fm-wake-grant.sh" activate "$$" overlap
  bash "$FM_TEST_REAL_BIN/fm-wake-grant.sh" publish overlap 1
  fm_wake_append check main-new 'check: newer main-only host handback'
  fm_recovery_marker_snapshot "$STATE/.watcher-down"
  printf '%s\n' "$FM_RECOVERY_MARKER_TOKEN" > "$STATE/after-append"
  if [ "$FM_TEST_OVERLAP_PHASE" = announced ]; then
    fm_recovery_marker_arm_check "$STATE/.watcher-down"
  fi
  if [ "$FM_TEST_OVERLAP_PHASE" != downtime ]; then
    FM_SUPERVISION_ACTOR=branch bash "$FM_TEST_REAL_BIN/fm-wake-drain.sh" > "$STATE/branch-drain" 2>&1
  fi
  fm_recovery_marker_snapshot "$STATE/.watcher-down"
  printf '%s\n' "$FM_RECOVERY_MARKER_TOKEN" > "$STATE/before-handback"
  bash "$FM_TEST_REAL_BIN/fm-wake-grant.sh" deactivate "$$" overlap
  : > "$STATE/host-prepared"
fi
printf 'check: newer main-only host handback\n'
SH
      chmod +x "$dir/bin/fm-supervision-host.sh"
      pid=
      if [ "$watcher" = live ]; then
        live_fixture &
        pid=$!
        identity=$(watcher_identity "$dir" "$pid") || fail "could not identify overlap successor"
        record_watcher_lock "$dir" "$pid" "$identity"
        touch "$dir/state/.last-watcher-beat"
      fi
      out=$(FM_TEST_REAL_BIN="$ROOT/bin" FM_TEST_OVERLAP_PHASE="$phase" run_autoarm "$dir" 2>/dev/null); status=$?
      if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
      fi
      expect_code 2 "$status" "$phase/$watcher: an outstanding main handback must reach main"
      assert_contains "$(cat "$dir/state/after-append")" 'pending:downtime:' "a new queue append itself republishes downtime"
      if [ "$phase" != downtime ]; then
        assert_contains "$(cat "$dir/state/before-handback")" "$phase:handling:" "the real branch drain must expose the handling interleaving"
        assert_contains "$(cat "$dir/state/branch-drain")" 'signal: branch-task.status old handling work' "the branch must present its own row"
        assert_not_contains "$(cat "$dir/state/branch-drain")" 'check: newer main-only host handback' "the branch must not have presented main's newer wake"
      fi
      assert_not_contains "$out" 'auto-arm FAILED' "$phase/$watcher: a valid actionable handback is not an auto-arm failure"
      [ "$(epoch_outcome "$dir")" = rewake ] || fail "$phase/$watcher: handback did not commit normally: $(epoch_outcome "$dir")"
      [ "$(printf '%s\n' "$out" | grep -c '^check: newer main-only host handback$')" -eq 1 ] || fail "handback was not delivered exactly once: $out"
      assert_absent "$dir/state/.claude-autoarm-failure-notified" "normal handling overlap opened a failure episode"
      [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" -eq 2 ] || fail "translation consumed a durable row"
      drain=$(FM_HOME="$dir" bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "main could not drain overlap rows: $drain"
      assert_contains "$drain" 'check: newer main-only host handback' "handed-back work must remain drainable"
      generation=$(printf '%s\n' "$drain" | sed -n 's/^WAKE_ACK_REQUIRED:.* --recovery-generation //p')
      cutoff=$(printf '%s\n' "$drain" | sed -n 's/^WAKE_ACK_REQUIRED:.* --ack-through \([0-9]*\) .*/\1/p')
      FM_HOME="$dir" bash "$ROOT/bin/fm-wake-drain.sh" --ack-through "$cutoff" --recovery-generation "$generation" >/dev/null 2>&1 || fail "overlap acknowledgement failed"
      [ ! -s "$dir/state/.wake-queue" ] || fail "overlap acknowledgement left rows behind"
      FM_TEST_REAL_BIN="$ROOT/bin" FM_TEST_OVERLAP_PHASE="$phase" run_autoarm "$dir" >/dev/null 2>&1; status=$?
      expect_code 0 "$status" "an acknowledged host close must not be delivered again"
      [ "$(epoch_outcome "$dir")" = refused ] || fail "acknowledged handback was not refused"
      # Exit 0 is the harness's discard boundary, including buffered stderr.
      pass "auto-arm: $phase/$watcher host overlap commits once, stays durable, and is silent after acknowledgement"
    done
  done
}

# The same overlap when main's own drain presents the newer row inside the host
# successor window. While the presenting main turn is open, or after it acked
# in-turn, that turn holds the close, so the host's copy is refused in silence.
# Once that turn's Stop fires (deferring to the parked host's open claim)
# without an ack, nothing holds the still-queued row and the close is delivered
# exactly once. A late Stop firing whose start precedes the next turn's drain
# (late-stop: the drain runs while the firing loads its libraries) must leave
# that newer turn's hold in place, so the close is still refused. A turn that
# ends with no Stop - the next prompt after an Escape (interrupted) or an API
# error (api-error) - releases its hold through bin/fm-claude-hold-release.sh,
# so the close is delivered exactly once. Every close leaves a live watcher or
# wakes main: a held close with no healthy watcher beside it (the drain landed
# after the host's downtime publish, and no successor runs) is delivered once,
# because a refusal there could end in a blind stop.
test_host_handback_after_main_presentation() {
  local phase watcher watchers mode dir out status pid identity drain generation cutoff queued lib
  for mode in open acked ended late-stop interrupted api-error; do
    watchers="absent live"
    [ "$mode" != acked ] || watchers=live
    for phase in pending announced; do
      for watcher in $watchers; do
        dir=$(make_primary_dir "$TMP_ROOT/host-main-drain-$mode-$phase-$watcher")
        rm -f "$dir/config/supervision-host-off"
        : > "$dir/state/task.meta"
        if [ "$mode" = late-stop ]; then
          lib=$(cat "$dir/bin/fm-supervision-lib.sh")
          {
            cat <<'SH'
if [ -e "$FM_HOME/state/late-stop-drain" ]; then
  rm -f "$FM_HOME/state/late-stop-drain"
  cp "$FM_HOME/state/.main-eligible-rows.held" "$FM_HOME/state/hold-before-next-turn"
  FM_SUPERVISION_ACTOR=main bash "$FM_TEST_REAL_BIN/fm-wake-drain.sh" > "$FM_HOME/state/next-turn-drain" 2>&1 || true
fi
SH
            printf '%s\n' "$lib"
          } > "$dir/bin/fm-supervision-lib.sh"
        fi
        cat > "$dir/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
set -eu
if [ ! -e "$FM_HOME/state/host-prepared" ]; then
  . "$FM_TEST_REAL_BIN/fm-wake-lib.sh"
  fm_wake_append check main-new 'check: newer main-only host handback'
  if [ "$FM_TEST_OVERLAP_PHASE" = announced ]; then
    fm_recovery_marker_arm_check "$STATE/.watcher-down"
  fi
  FM_SUPERVISION_ACTOR=main bash "$FM_TEST_REAL_BIN/fm-wake-drain.sh" > "$STATE/main-drain" 2>&1
  fm_recovery_marker_snapshot "$STATE/.watcher-down"
  printf '%s\n' "$FM_RECOVERY_MARKER_TOKEN" > "$STATE/before-handback"
  case "$FM_TEST_MAIN_TURN" in
    acked)
      # shellcheck disable=SC2046
      set -- $(sed -n 's|^WAKE_ACK_REQUIRED: after handling completes run bin/fm-wake-drain.sh ||p' "$STATE/main-drain")
      FM_SUPERVISION_ACTOR=main bash "$FM_TEST_REAL_BIN/fm-wake-drain.sh" "$@" > "$STATE/main-ack" 2>&1
      ;;
    interrupted|api-error)
      event=UserPromptSubmit
      [ "$FM_TEST_MAIN_TURN" = interrupted ] || event=StopFailure
      rc=0
      printf '{"hook_event_name":"%s","session_id":"sess-autoarm"}\n' "$event" \
        | "$FM_HOME/bin/fm-claude-hold-release.sh" > "$STATE/turn-release" 2>&1 || rc=$?
      printf '%s\n' "$rc" > "$STATE/turn-release-rc"
      ;;
    ended|late-stop)
      [ "$FM_TEST_MAIN_TURN" = ended ] || : > "$STATE/late-stop-drain"
      rc=0
      printf '%s\n' '{"session_id":"sess-autoarm","stop_hook_active":false}' \
        | "$FM_HOME/bin/fm-claude-stop-autoarm.sh" > "$STATE/turn-stop" 2>&1 || rc=$?
      printf '%s\n' "$rc" > "$STATE/turn-stop-rc"
      ;;
  esac
  : > "$STATE/host-prepared"
fi
printf 'check: newer main-only host handback\n'
SH
        chmod +x "$dir/bin/fm-supervision-host.sh"
        pid=
        if [ "$watcher" = live ]; then
          live_fixture &
          pid=$!
          identity=$(watcher_identity "$dir" "$pid") || fail "could not identify main-drain successor"
          record_watcher_lock "$dir" "$pid" "$identity"
          touch "$dir/state/.last-watcher-beat"
        fi
        out=$(FM_TEST_REAL_BIN="$ROOT/bin" FM_TEST_OVERLAP_PHASE="$phase" FM_TEST_MAIN_TURN="$mode" run_autoarm "$dir" 2>/dev/null); status=$?
        if [ -n "$pid" ]; then
          kill "$pid" 2>/dev/null || true
          wait "$pid" 2>/dev/null || true
        fi
        assert_contains "$(cat "$dir/state/before-handback")" "$phase:handling:" "the real main drain must expose the handling interleaving"
        assert_contains "$(cat "$dir/state/main-drain")" 'check: newer main-only host handback' "main's drain must present the newer row"
        assert_not_contains "$out" 'auto-arm FAILED' "$mode/$phase/$watcher: a main-presented handback is not an auto-arm failure"
        assert_absent "$dir/state/.claude-autoarm-failure-notified" "$mode/$phase/$watcher: a main-presented handback opened a failure episode"
        queued=$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')
        case "$mode/$watcher" in
          open/absent|late-stop/absent)
            expect_code 2 "$status" "$phase: a held close with no healthy watcher must reach main"
            [ "$(epoch_outcome "$dir")" = rewake ] || fail "$mode/$phase: unwatched held handback did not commit: $(epoch_outcome "$dir")"
            [ "$(printf '%s\n' "$out" | grep -c '^check: newer main-only host handback$')" -eq 1 ] || fail "$mode/$phase: unwatched held handback was not delivered exactly once: $out"
            assert_present "$dir/state/.main-eligible-rows.held" "$mode/$phase: the presenting turn's hold is missing"
            [ "$queued" -eq 1 ] || fail "$mode/$phase: translation consumed a durable row"
            ;;
          open/*)
            expect_code 0 "$status" "$phase/$watcher: a close the open main turn holds must not wake main again"
            [ "$(epoch_outcome "$dir")" = refused ] || fail "open/$phase/$watcher: held handback was not refused: $(epoch_outcome "$dir")"
            [ "$queued" -eq 1 ] || fail "open/$phase/$watcher: refusal consumed a durable row"
            ;;
          acked/*)
            expect_code 0 "$status" "$phase/$watcher: a close main acknowledged in-turn must not wake main again"
            [ "$(epoch_outcome "$dir")" = refused ] || fail "acked/$phase/$watcher: acknowledged handback was not refused: $(epoch_outcome "$dir")"
            [ "$queued" -eq 0 ] || fail "acked/$phase/$watcher: the in-turn acknowledgement left rows behind"
            ;;
          ended/*)
            [ "$(cat "$dir/state/turn-stop-rc")" = 0 ] || fail "ended/$phase/$watcher: the turn's Stop firing did not defer to the open claim: $(cat "$dir/state/turn-stop")"
            expect_code 2 "$status" "$phase/$watcher: a close left unacknowledged by an ended main turn must reach main"
            [ "$(epoch_outcome "$dir")" = rewake ] || fail "ended/$phase/$watcher: unheld handback did not commit: $(epoch_outcome "$dir")"
            [ "$(printf '%s\n' "$out" | grep -c '^check: newer main-only host handback$')" -eq 1 ] || fail "ended/$phase/$watcher: handback was not delivered exactly once: $out"
            [ "$queued" -eq 1 ] || fail "ended/$phase/$watcher: translation consumed a durable row"
            ;;
          interrupted/*|api-error/*)
            [ "$(cat "$dir/state/turn-release-rc")" = 0 ] && [ ! -s "$dir/state/turn-release" ] \
              || fail "$mode/$phase/$watcher: the hold release hook was not silent: $(cat "$dir/state/turn-release")"
            assert_absent "$dir/state/.main-eligible-rows.held" "$mode/$phase/$watcher: the ended turn's hold survived"
            expect_code 2 "$status" "$phase/$watcher: a close left unacknowledged by a turn that ended without Stop must reach main"
            [ "$(epoch_outcome "$dir")" = rewake ] || fail "$mode/$phase/$watcher: unheld handback did not commit: $(epoch_outcome "$dir")"
            [ "$(printf '%s\n' "$out" | grep -c '^check: newer main-only host handback$')" -eq 1 ] || fail "$mode/$phase/$watcher: handback was not delivered exactly once: $out"
            [ "$queued" -eq 1 ] || fail "$mode/$phase/$watcher: translation consumed a durable row"
            ;;
          late-stop/*)
            [ "$(cat "$dir/state/turn-stop-rc")" = 0 ] || fail "late-stop/$phase/$watcher: the late Stop firing did not defer to the open claim: $(cat "$dir/state/turn-stop")"
            assert_contains "$(cat "$dir/state/next-turn-drain")" 'check: newer main-only host handback' "the next turn's drain must present the row again"
            assert_present "$dir/state/.main-eligible-rows.held" "late-stop/$phase/$watcher: an older Stop firing cleared the newer turn's hold"
            [ "$(cat "$dir/state/.main-eligible-rows.held")" != "$(cat "$dir/state/hold-before-next-turn")" ] \
              || fail "late-stop/$phase/$watcher: the next turn's drain did not write its own hold"
            expect_code 0 "$status" "$phase/$watcher: a close the newer open main turn holds must not wake main again"
            [ "$(epoch_outcome "$dir")" = refused ] || fail "late-stop/$phase/$watcher: held handback was not refused: $(epoch_outcome "$dir")"
            [ "$queued" -eq 1 ] || fail "late-stop/$phase/$watcher: refusal consumed a durable row"
            ;;
        esac
        if [ "$mode" != acked ]; then
          drain=$(FM_HOME="$dir" bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "main could not drain its presented row again: $drain"
          assert_contains "$drain" 'check: newer main-only host handback' "the unacknowledged row must remain drainable"
          generation=$(printf '%s\n' "$drain" | sed -n 's/^WAKE_ACK_REQUIRED:.* --recovery-generation //p')
          cutoff=$(printf '%s\n' "$drain" | sed -n 's/^WAKE_ACK_REQUIRED:.* --ack-through \([0-9]*\) .*/\1/p')
          FM_HOME="$dir" bash "$ROOT/bin/fm-wake-drain.sh" --ack-through "$cutoff" --recovery-generation "$generation" >/dev/null 2>&1 || fail "main's acknowledgement of its presented row failed"
          [ ! -s "$dir/state/.wake-queue" ] || fail "main's acknowledgement left rows behind"
        fi
        pass "auto-arm: $mode/$phase/$watcher host handback after a main presentation is delivered at most once, and once when unheld"
      done
    done
  done
}

# The refused-first order: the parked host's close for row R is refused while
# the open main turn that presented R still holds it, and that turn then ends
# through Stop without acknowledging R. No arm re-presents a handling episode,
# so that Stop firing must rewake main for R before it parks another host.
test_host_refusal_before_hold_release_rewakes_at_the_next_stop() {
  local phase dir out status pid identity drain generation cutoff turn ack
  for phase in pending announced; do
    dir=$(make_primary_dir "$TMP_ROOT/host-refused-first-$phase")
    rm -f "$dir/config/supervision-host-off"
    : > "$dir/state/task.meta"
    cat > "$dir/bin/fm-supervision-host.sh" <<'SH'
#!/usr/bin/env bash
set -eu
if [ -e "$FM_HOME/state/host-prepared" ]; then
  : > "$FM_HOME/state/host-parked-again"
  exit 0
fi
. "$FM_TEST_REAL_BIN/fm-wake-lib.sh"
fm_wake_append check main-new 'check: newer main-only host handback'
if [ "$FM_TEST_OVERLAP_PHASE" = announced ]; then
  fm_recovery_marker_arm_check "$STATE/.watcher-down"
fi
FM_SUPERVISION_ACTOR=main bash "$FM_TEST_REAL_BIN/fm-wake-drain.sh" > "$STATE/main-drain" 2>&1
: > "$STATE/host-prepared"
printf 'check: newer main-only host handback\n'
SH
    chmod +x "$dir/bin/fm-supervision-host.sh"
    live_fixture &
    pid=$!
    identity=$(watcher_identity "$dir" "$pid") || fail "could not identify refused-first successor"
    record_watcher_lock "$dir" "$pid" "$identity"
    touch "$dir/state/.last-watcher-beat"
    out=$(FM_TEST_REAL_BIN="$ROOT/bin" FM_TEST_OVERLAP_PHASE="$phase" run_autoarm "$dir" 2>/dev/null); status=$?
    expect_code 0 "$status" "$phase: a close the open turn still holds is refused"
    [ "$(epoch_outcome "$dir")" = refused ] || fail "$phase: the held close was not refused: $(epoch_outcome "$dir")"
    assert_present "$dir/state/.main-eligible-rows.held" "fixture: the presenting turn's hold is missing"
    out=$(FM_TEST_REAL_BIN="$ROOT/bin" FM_TEST_OVERLAP_PHASE="$phase" run_autoarm "$dir" 2>/dev/null); status=$?
    expect_code 2 "$status" "$phase: the turn end after a refused held close must rewake main for its row"
    [ "$(epoch_outcome "$dir")" = rewake ] || fail "$phase: the owed row did not commit a rewake: $(epoch_outcome "$dir")"
    assert_contains "$out" 'presented to a turn that ended without acknowledging them' "$phase: the rewake must say why the row is owed"
    assert_contains "$out" 'Run bin/fm-wake-drain.sh first' "$phase: the rewake must tell main to drain"
    assert_not_contains "$out" 'auto-arm FAILED' "$phase: an owed row is not an auto-arm failure"
    assert_absent "$dir/state/host-parked-again" "$phase: the Stop firing parked a host beside rows nothing re-presents"
    assert_absent "$dir/state/.main-eligible-rows.held" "$phase: the ended turn's hold survived its Stop"
    drain=$(FM_HOME="$dir" bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "$phase: main could not drain the owed row: $drain"
    assert_contains "$drain" 'check: newer main-only host handback' "$phase: the rewoken turn must present the row again"
    generation=$(printf '%s\n' "$drain" | sed -n 's/^WAKE_ACK_REQUIRED:.* --recovery-generation //p')
    cutoff=$(printf '%s\n' "$drain" | sed -n 's/^WAKE_ACK_REQUIRED:.* --ack-through \([0-9]*\) .*/\1/p')
    for turn in unacknowledged ack-refused unacknowledged-again; do
      if [ "$turn" = ack-refused ]; then
        printf '{"schema":"fm-open-loops.v1","generated_epoch":%s,"home":"%s","complete":true,"rows":[{"id":"fixture-overdue","category":"coverage","subject":"fixture overdue obligation","owner":"firstmate","next_action":"record action","age_seconds":60,"limit_seconds":0,"overdue":true}]}\n' \
          "$(date +%s)" "$dir" > "$dir/state/open-loops.json"
        drain=$(FM_HOME="$dir" bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "could not present the overdue obligation: $drain"
        ack=$(FM_HOME="$dir" bash "$ROOT/bin/fm-wake-drain.sh" --ack-through "$cutoff" --recovery-generation "$generation" 2>&1); status=$?
        expect_code 1 "$status" "$phase: the real overdue-action gate must refuse acknowledgement"
        assert_contains "$ack" 'fixture-overdue' "the acknowledgement must name the unresolved obligation"
      fi
      out=$(FM_TEST_REAL_BIN="$ROOT/bin" FM_TEST_OVERLAP_PHASE="$phase" run_autoarm "$dir" 2>/dev/null); status=$?
      expect_code 0 "$status" "$phase/$turn: a consumed held-close refusal must not cause repeated rewakes"
      [ -z "$out" ] || fail "$phase/$turn: repeated Stop produced a wake: $out"
      assert_present "$dir/state/host-parked-again" "$phase/$turn: the next cycle did not arm normally"
      [ "$(wc -l < "$dir/state/.wake-queue" | tr -d ' ')" -eq 1 ] || fail "$phase/$turn: silence consumed the durable row"
      drain=$(FM_HOME="$dir" bash "$ROOT/bin/fm-wake-drain.sh" 2>&1) || fail "$phase/$turn: main could not drain the durable row: $drain"
      assert_contains "$drain" 'check: newer main-only host handback' "$phase/$turn: the row must remain available"
    done
    FM_HOME="$dir" bash "$ROOT/bin/fm-open-loops.sh" action fixture-overdue escalated --evidence 'fixture escalation' >/dev/null \
      || fail "$phase: the overdue action could not be recorded"
    FM_HOME="$dir" bash "$ROOT/bin/fm-wake-drain.sh" --ack-through "$cutoff" --recovery-generation "$generation" >/dev/null 2>&1 \
      || fail "$phase: the owed row could not be acknowledged"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    [ ! -s "$dir/state/.wake-queue" ] || fail "$phase: the acknowledgement left the owed row queued"
    pass "auto-arm: $phase held close is redelivered once, never loops after missing or refused ack, and remains acknowledgeable"
  done
}

test_host_stand_down_is_silent() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-stand-down")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" stood-down
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "a host that stood down must not rewake main"
  [ -z "$out" ] || fail "a host stand-down printed to main: $out"
  [ "$(wc -l < "$dir/state/host-ran" | tr -d ' ')" -eq 1 ] || fail "a host stand-down was retried"
  [ "$(epoch_outcome "$dir")" = clean ] || fail "a host stand-down must record outcome=clean, got: $(epoch_outcome "$dir")"
  pass "auto-arm: a host that stood down closes silently without a retry"
}

# Main already drained and acknowledged the wake, so the rewake is refused on a
# marker that is no longer downtime: that refusal stays silent and opens no
# failure episode.
test_host_benign_rewake_refusal_opens_no_failure_episode() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-benign-refusal")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" benign-refusal
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 0 "$status" "a refused rewake on an acknowledged marker must stay silent"
  assert_not_contains "$out" "auto-arm FAILED" "a benign refusal must not deliver a failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "a benign refusal opened a failure episode"
  [ "$(epoch_outcome "$dir")" != failed ] || fail "a benign refusal must not record outcome=failed"
  pass "auto-arm: a host rewake refused on an acknowledged marker opens no failure episode"
}

test_host_handling_handback_lost_session_never_delivers() {
  local dir other out status
  dir=$(make_primary_dir "$TMP_ROOT/host-handling-session-lost")
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" handling-lock-lost
  live_fixture &
  other=$!
  out=$(FM_TEST_OTHER_SESSION_PID="$other" run_autoarm "$dir" 2>/dev/null); status=$?
  kill "$other" 2>/dev/null || true
  wait "$other" 2>/dev/null || true
  expect_code 0 "$status" "a handling handback must not bypass session ownership via the failure path"
  assert_not_contains "$out" 'auto-arm FAILED' "session loss is a refusal, not an auto-arm failure"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "a different session's handback opened a failure episode"
  [ "$(epoch_outcome "$dir")" = refused ] || fail "session loss did not record refusal"
  pass "auto-arm: a handling-phase host handback never delivers after session ownership changes"
}

# An actionable handback remains deliverable even if the host could not restore
# downtime. Preserve its diagnostic, not an invented auto-arm failure episode.
test_host_actionable_failed_restoration_still_commits_normally() {
  local kind dir out status
  for kind in lost-handback lost-announced-handback; do
    dir=$(make_primary_dir "$TMP_ROOT/host-$kind")
    rm -f "$dir/config/supervision-host-off"
    : > "$dir/state/task.meta"
    write_host_fixture "$dir" "$kind"
    out=$(run_autoarm "$dir" 2>/dev/null); status=$?
    expect_code 2 "$status" "an actionable hand-back must reach main"
    assert_contains "$out" 'supervision-host: watcher downtime could not be restored' "the host diagnostic must not be hidden"
    assert_not_contains "$out" 'auto-arm FAILED' "handling phase is not an auto-arm failure"
    assert_absent "$dir/state/.claude-autoarm-failure-notified" "a deliverable hand-back opened a failure episode"
    [ "$(epoch_outcome "$dir")" = rewake ] || fail "an actionable hand-back did not commit normally"
    pass "auto-arm: $kind delivers its host diagnostic through the normal rewake"
  done
}

# An explicit failed hand-back must notify, not park on another host, even if
# the first arm closed before its readiness line was streamed to the owner.
test_host_failed_handback_is_not_retried() {
  local kind successor dir out status pid identity
  for kind in failed-handback failed-handback-silent; do
    for successor in absent live; do
      dir=$(make_primary_dir "$TMP_ROOT/host-$kind-$successor")
      rm -f "$dir/config/supervision-host-off"
      : > "$dir/state/task.meta"
      write_host_fixture "$dir" "$kind"
      pid=
      if [ "$successor" = live ]; then
        sleep 60 &
        pid=$!
        identity=$(watcher_identity "$dir" "$pid") || fail "could not identify the successor watcher"
        record_watcher_lock "$dir" "$pid" "$identity"
        touch "$dir/state/.last-watcher-beat"
      fi
      out=$(run_autoarm "$dir" 2>/dev/null); status=$?
      if [ -n "$pid" ]; then
        kill "$pid" 2>/dev/null || true
        wait "$pid" 2>/dev/null || true
      fi
      expect_code 2 "$status" "$kind/$successor: a failed hand-back must notify main"
      assert_contains "$out" 'auto-arm FAILED' "$kind/$successor: the failure notice is missing"
      assert_present "$dir/state/.claude-autoarm-failure-notified" "$kind/$successor: the failure episode was not recorded"
      [ "$(epoch_outcome "$dir")" = failed ] || fail "$kind/$successor: the hook did not commit the failure"
      [ "$(wc -l < "$dir/state/host-ran" | tr -d ' ')" -eq 1 ] \
        || fail "$kind/$successor: the failed hand-back was retried"
    done
  done
  pass "auto-arm: explicit failed hand-backs notify without retry, with or without output or a live successor"
}

test_host_crash_is_retried_then_reported() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/host-crash")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_host_fixture "$dir" crash
  # A live watcher with a fresh beacon would pass the plain arm's benign-close
  # check; a host that died has no owner for such a cycle, so it must not.
  printf 'pending:downtime:fixture-generation\n' > "$dir/state/.watcher-down"
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "an exhausted host crash must notify"
  [ "$(wc -l < "$dir/state/host-ran" | tr -d ' ')" -eq 2 ] || fail "a crashed host was not retried within the attempt bound"
  assert_contains "$out" "auto-arm FAILED" "an exhausted host crash must deliver the failure notice"
  assert_contains "$out" "The supervision host (docs/supervision-host.md) ran these cycles; its last one exited 137 without a wake." \
    "the failure notice must name the host and its exit"
  pass "auto-arm: a host that died without a close is retried, then reported as a failure"
}

# A model running the hook by hand mid-turn (for example to read its help) is a
# tool process under the lock-owning session with no Stop payload. Any argument
# must print help or refuse before anything is armed, since the host or arm it
# starts would be owned by that short-lived process.
test_arguments_never_arm() {
  local dir arg rc out before after before_contents after_contents status
  dir=$(make_primary_dir "$TMP_ROOT/help-mode")
  mkdir -p "$dir/config"
  rm -f "$dir/config/supervision-host-off"
  : > "$dir/state/task.meta"
  write_arm_fixture "$dir" actionable
  write_host_fixture "$dir" boundary
  # The fake session writes state/.lock itself; everything else must be untouched.
  for arg in --help -h --bogus; do
    before=$(find "$dir/state" -mindepth 1 ! -name .lock | sort)
    before_contents=$(find "$dir/state" -type f ! -name .lock -exec cksum {} + | sort)
    rc=0
    out=$(FM_HOME="$dir" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh" "$1" </dev/null 2>"$FM_HOME/help-stderr"
      ' _ "$arg") || rc=$?
    after=$(find "$dir/state" -mindepth 1 ! -name .lock | sort)
    after_contents=$(find "$dir/state" -type f ! -name .lock -exec cksum {} + | sort)
    case "$arg" in
      --bogus)
        expect_code 2 "$rc" "an unknown argument must be refused"
        assert_contains "$(cat "$dir/help-stderr")" "unknown argument: --bogus" "the refusal must name the argument"
        ;;
      *)
        expect_code 0 "$rc" "$arg must exit 0"
        assert_contains "$out" "Usage: fm-claude-stop-autoarm.sh" "$arg must print usage to stdout"
        ;;
    esac
    [ ! -e "$dir/state/host-ran" ] || fail "$arg started the supervision host"
    [ ! -e "$dir/state/arm-ran" ] || fail "$arg ran the arm"
    [ "$before" = "$after" ] || fail "$arg changed state: before=[$before] after=[$after]"
    [ "$before_contents" = "$after_contents" ] || fail "$arg changed state file contents: before=[$before_contents] after=[$after_contents]"
  done
  out=$(run_autoarm "$dir" 2>/dev/null); status=$?
  expect_code 2 "$status" "the ordinary Stop path must still rewake from the host"
  assert_present "$dir/state/host-ran" "the ordinary Stop path did not run the host in the same home"
  pass "auto-arm: --help, -h, and an unknown argument arm nothing; the Stop path still arms"
}

test_fm_lock_status_still_works_with_shared_lib() {
  local out
  out=$(FM_HOME="$TMP_ROOT/lock-status-home" bash "$ROOT/bin/fm-lock.sh" status 2>&1)
  assert_contains "$out" "lock: free" "fm-lock.sh status must keep working after the session-lock lib extraction"
  pass "fm-lock: shared session-lock lib preserves the status path"
}

test_inert_in_child_worktree
test_inert_without_session_lock
test_reclaims_stale_session_lock_before_arming
test_inert_when_lock_held_by_other_harness
test_inert_when_afk
test_stale_lock_recovery_preserves_afk_and_need_gates
test_resolves_outermost_claude_pid_in_nested_bgspare_chain
test_inert_when_fleet_idle
test_terminal_source_wake_survives_retirement
test_actionable_close_rewakes_with_reason
test_actionable_close_with_live_successor_rewakes_once
test_attached_cycle_end_starts_handling_successor
test_unconfirmed_handling_successor_still_rewakes
test_rewake_refused_when_marker_left_downtime_records_refused
test_failed_close_rewakes_with_failure_banner
test_failed_cycles_notify_once_and_keep_retrying
test_failure_notice_marker_write_refuses_delivery_and_retries
test_unverified_clean_close_exhausts_retries
test_post_alarm_actionable_close_is_suppressed
test_benign_cycle_end_with_live_watcher_is_silent
test_positive_recovery_budget_contention_preserves_episode
test_owner_mutex_contention_preserves_failure_episode_reset
test_arms_for_x_mode_poll_need_without_inflight
test_arms_for_registered_custom_check_without_inflight
test_single_flight_admits_exactly_one_owner
test_term_mid_arm_commits_failure_and_rewakes
test_abandoned_owner_claim_is_reclaimed_and_rearms
test_abandoned_claim_reclaim_reaps_dead_steal_without_nesting
test_arming_claim_with_fresh_beacon_is_never_reclaimed
test_fresh_arming_claim_with_stale_beacon_is_never_reclaimed
test_claim_not_named_by_the_ledger_is_never_reclaimed
test_pid_reused_arming_claim_is_reclaimed_and_rearms
test_pid_reused_claim_with_no_ledger_is_reclaimed_and_rearms
test_identity_matched_arming_claim_is_never_reclaimed
test_terminal_check_claim_is_never_reclaimed
test_stuck_live_legacy_owner_is_retired_and_reclaimed
test_stopped_legacy_owner_is_reclaimed_with_term_pending
test_open_generation_claim_defers_without_any_lock
test_stuck_generation_claim_is_superseded_and_rearms
test_identityless_ledger_never_defers
test_superseded_owner_never_reinvokes_the_arm
test_superseded_owner_goes_silent_and_never_double_translates
test_need_vanished_mid_cycle_closes_quietly
test_afk_mid_cycle_suppresses_rewake
test_active_in_marked_secondmate_home
test_long_poll_grace_reaches_arm_wrapper
test_host_off_flag_keeps_the_arm
test_host_absent_flag_runs_the_host
test_host_boundary_rewakes_with_the_host_line
test_host_handback_under_away_record_is_not_a_return
test_host_handback_beside_a_quiet_record_carries_no_away_note
test_plain_arm_banner_keeps_its_wake_line_cap
test_host_handback_carries_every_host_line
test_host_stand_down_is_silent
test_host_benign_rewake_refusal_opens_no_failure_episode
test_host_handback_during_open_handling_commits_normally
test_host_handback_after_main_presentation
test_host_refusal_before_hold_release_rewakes_at_the_next_stop
test_host_handling_handback_lost_session_never_delivers
test_host_actionable_failed_restoration_still_commits_normally
test_host_failed_handback_is_not_retried
test_host_crash_is_retried_then_reported
test_arguments_never_arm
test_fm_lock_status_still_works_with_shared_lib
test_stands_down_only_on_pi_code_transcript_path

# Mid-turn result delivery uses the same primary and session-owner boundary,
# but it must neither arm supervision nor consume the pending review.
POST_HOME=$(make_primary_dir "$TMP_ROOT/posttool")
for post_script in fm-procevent-posttool-check.sh fm-procevent-lib.sh fm-procevent-lavish.sh \
  fm-pr-lib.sh fm-scratch-lib.sh fm-file-identity-lib.sh fm-status-wake-lib.sh; do
  cp "$ROOT/bin/$post_script" "$POST_HOME/bin/$post_script"
done
write_arm_fixture "$POST_HOME" actionable
posttool() {
  local payload=${1:-'{"session_id":"posttool"}'}
  printf '%s\n' "$payload" \
    | FM_ROOT_OVERRIDE="$POST_HOME" FM_HOME="$POST_HOME" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-procevent-posttool-check.sh"
      '
}
[ -z "$(posttool)" ] || fail "empty PostToolUse emitted a notice"
mkdir -p "$POST_HOME/state/procevent-inbox"
POST_BASE="$POST_HOME/state/procevent-inbox/lavish-review.1"
printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,review answer\n' > "$POST_BASE.result"
printf 'lavish\n' > "$POST_BASE.adapter"
post_notice=$(posttool)
[ "$(printf '%s' "$post_notice" | jq -r '.hookSpecificOutput.hookEventName')" = PostToolUse ] \
  || fail "pending review did not use Claude additional-context output"
assert_contains "$(printf '%s' "$post_notice" | jq -r '.hookSpecificOutput.additionalContext')" \
  "bin/fm-wake-drain.sh" "pending review directs immediate durable handling"
assert_absent "$POST_HOME/state/.wake-queue" "the fixture models capture before publication"
post_context=$(printf '%s' "$post_notice" | jq -r '.hookSpecificOutput.additionalContext')
post_read_command=$(printf '%s' "$post_context" | perl -0777 -ne \
  'm{read it directly with `(.*?)`\. Handle the result,}s and print $1')
[ -n "$post_read_command" ] || fail "unpublished capture has no executable recovery command"
post_read_out=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u FM_ROOT_OVERRIDE bash -c "$post_read_command") \
  || fail "recovery command depends on selector overrides being exported to the tool"
assert_contains "$post_read_out" "review answer" "recovery reads the actual unpublished answer"
assert_contains "$post_context" 'handled lavish-review 1' \
  "the notice identifies the exact durable acknowledgement"
assert_absent "$POST_HOME/state/arm-ran" "PostToolUse launched supervision instead of giving context"
[ ! -e "$POST_BASE.handled" ] || fail "PostToolUse acknowledged a review without handling it"
[ -n "$(posttool)" ] || fail "unhandled review became invisible after its first notice"
printf 'error: No active Lavish Editor session for this file\ncode: NOT_FOUND\n' > "$POST_BASE.result"
post_missing_context=$(posttool | jq -r '.hookSpecificOutput.additionalContext')
assert_contains "$post_missing_context" 'lavish-review 1' "a captured missing-session result still reaches the primary"
assert_not_contains "$post_missing_context" feedback "a captured non-feedback result is not announced as feedback"
printf 'worker-1\n' > "$POST_BASE.owner-task"
[ -z "$(posttool)" ] || fail "worker-owned review leaked to the primary"
rm -f "$POST_BASE.owner-task"
printf 'other\n' > "$POST_BASE.adapter"
[ -z "$(posttool)" ] || fail "non-Lavish capture was described as review feedback"
printf 'lavish\n' > "$POST_BASE.adapter"
mkdir -p "$POST_HOME/state/procevent"
printf 'adapter=lavish\nargc=1\nargv:\n/bin/true\n' > "$POST_HOME/state/procevent/lavish-review.source"
printf '0\n' > "$POST_HOME/state/procevent/.owner-lease"
for post_payload in '{"agent_id":"helper-1"}' '{"agent_id":""}' '{"agent_id":null}'; do
  printf '0\n' > "$POST_HOME/state/procevent/.owner-lease"
  [ -z "$(posttool "$post_payload")" ] || fail "helper PostToolUse received primary review feedback"
  [ "$(cat "$POST_HOME/state/procevent/.owner-lease")" != 0 ] \
    || fail "the primary's helper did not keep the listener leased"
  assert_absent "$POST_BASE.handled" "helper acknowledged a result owned by the primary"
done
printf '0\n' > "$POST_HOME/state/procevent/.owner-lease"
printf '{"agent_id":"helper-1"}\n' \
  | FM_ROOT_OVERRIDE="$POST_HOME" FM_HOME="$POST_HOME" "$ROOT/bin/fm-procevent-posttool-check.sh" >/dev/null
[ "$(cat "$POST_HOME/state/procevent/.owner-lease")" = 0 ] \
  || fail "a helper outside the session-lock owner refreshed the primary lease"
post_notice=$(posttool)
[ "$(printf '%s' "$post_notice" | jq -r '.hookSpecificOutput.hookEventName')" = PostToolUse ] \
  || fail "helper events hid the capture from the subsequent primary event"
[ "$(cat "$POST_HOME/state/procevent/.owner-lease")" != 0 ] \
  || fail "subsequent primary event did not refresh its owner lease"
printf '0\n' > "$POST_HOME/state/procevent/.owner-lease"
for post_payload in '{"cursor_version":"2026.09"}' '{"transcript_path":"/home/test/.pi/sessions/test.jsonl"}'; do
  [ -z "$(posttool "$post_payload")" ] || fail "foreign host received Claude review feedback"
  [ "$(cat "$POST_HOME/state/procevent/.owner-lease")" = 0 ] || fail "foreign host refreshed the primary lease"
done
[ -z "$(FM_PROCEVENT_IN_RUNNER=1 posttool)" ] || fail "source runner certified its own owner"
[ "$(cat "$POST_HOME/state/procevent/.owner-lease")" = 0 ] || fail "source runner refreshed its own owner lease"
: > "$POST_HOME/state/.afk"
[ -z "$(posttool)" ] || fail "away home received attended feedback"
[ "$(cat "$POST_HOME/state/procevent/.owner-lease")" = 0 ] || fail "away hook took ownership from supervision"
rm -f "$POST_HOME/state/.afk"
posttool >/dev/null
[ "$(cat "$POST_HOME/state/procevent/.owner-lease")" != 0 ] \
  || fail "active primary did not keep the listener alive between Stop cycles"
printf '{"session_id":"competing"}\n' \
  | FM_ROOT_OVERRIDE="$POST_HOME" FM_HOME="$POST_HOME" "$ROOT/bin/fm-procevent-posttool-check.sh" \
      > "$TMP_ROOT/posttool-competing.out"
[ ! -s "$TMP_ROOT/posttool-competing.out" ] || fail "non-owner primary received another session's review"
FM_HOME="$POST_HOME" "$ROOT/bin/fm-procevent.sh" handled lavish-review 1 >/dev/null
[ -z "$(posttool)" ] || fail "handled review kept interrupting the primary"
pass "PostToolUse reveals unhandled reviews only to their active primary, keeps listeners leased, and goes silent after handling"

HELPER_TURN_HOME=$(make_primary_dir "$TMP_ROOT/helper-turn")
HELPER_TURN_CLAIMS="$TMP_ROOT/helper-turn-claims"
HELPER_TURN_STUB="$TMP_ROOT/helper-turn-source.sh"
cat > "$HELPER_TURN_STUB" <<'SH'
#!/usr/bin/env bash
# A source that never answers within this test; bounded so it cannot outlive it.
sleep "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}"
exit 75
SH
chmod +x "$HELPER_TURN_STUB"
fm_test_track_procevent_home "$HELPER_TURN_HOME" "$HELPER_TURN_CLAIMS"
helper_turn_pe() {
  FM_HOME="$HELPER_TURN_HOME" FM_PROCEVENT_CLAIM_ROOT="$HELPER_TURN_CLAIMS" \
    FM_PROCEVENT_OWNER_LEASE_SECONDS=5 FM_PROCEVENT_OWNER_CHECK_SECONDS=1 \
    "$ROOT/bin/fm-procevent.sh" "$@"
}
helper_turn_event() {
  printf '{"agent_id":"helper-1"}\n' \
    | FM_ROOT_OVERRIDE="$HELPER_TURN_HOME" FM_HOME="$HELPER_TURN_HOME" "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$1/bin/fm-procevent-posttool-check.sh"
      ' _ "$ROOT"
}
helper_turn_pe register lavish helper-turn-src -- "$HELPER_TURN_STUB" >/dev/null \
  || fail "the helper-turn source did not register"
helper_turn_event >/dev/null
helper_turn_pe reconcile >/dev/null
HELPER_TURN_RUNNER_FILE="$HELPER_TURN_HOME/state/procevent/helper-turn-src.runner"
until [ -s "$HELPER_TURN_RUNNER_FILE" ]; do sleep 0.05; helper_turn_event >/dev/null; done
[ -s "$HELPER_TURN_RUNNER_FILE" ] || fail "the helper-turn listener never recorded its runner"
HELPER_TURN_RUNNER=$(cat "$HELPER_TURN_RUNNER_FILE")
helper_turn_deadline=$((SECONDS + 15))
while [ "$SECONDS" -lt "$helper_turn_deadline" ]; do  # fixed-wait: negative-assertion - the listener must not die across a turn three times the 5s owner lease
  helper_turn_event >/dev/null
  kill -0 "$HELPER_TURN_RUNNER" 2>/dev/null \
    || fail "a helper-only turn longer than the owner lease lost its listener"
done
helper_turn_pe retire helper-turn-src >/dev/null 2>&1 || fail "the helper-turn source did not retire"
pass "a helper-only turn longer than the owner lease keeps the primary's listener alive"

POST_SCRIPTS="$TMP_ROOT/posttool shipped scripts' directory"
POST_ROOT=$(make_primary_dir "$TMP_ROOT/posttool root's directory")
POST_SELECTED_HOME="$TMP_ROOT/posttool home's directory"
POST_STATE="$TMP_ROOT/posttool selected state's directory"
POST_OTHER=$(make_primary_dir "$TMP_ROOT/posttool other cwd's directory")
mkdir -p "$POST_SCRIPTS" "$POST_SELECTED_HOME/state" "$POST_STATE/procevent-inbox" "$POST_OTHER/state/procevent-inbox"
cp -R "$ROOT/bin" "$POST_SCRIPTS/bin"
POST_SELECTED_BASE="$POST_STATE/procevent-inbox/lavish-recovery.1"
POST_OTHER_BASE="$POST_OTHER/state/procevent-inbox/lavish-recovery.1"
printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,selected home answer\n' > "$POST_SELECTED_BASE.result"
printf 'lavish\n' > "$POST_SELECTED_BASE.adapter"
printf 'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,wrong home answer\n' > "$POST_OTHER_BASE.result"
printf 'lavish\n' > "$POST_OTHER_BASE.adapter"
printf '%s\t1\tcheck\tprocevent:lavish-recovery:1\tcheck: wrong home wake\n' "$(date +%s)" \
  > "$POST_OTHER/state/.wake-queue"
post_other_queue=$(cat "$POST_OTHER/state/.wake-queue")
post_recovery_notice=$(printf '{"session_id":"posttool-recovery"}\n' \
  | FM_HOME="posttool home's directory" FM_STATE_OVERRIDE="posttool selected state's directory" \
    FM_ROOT_OVERRIDE="posttool root's directory" "$FAKE_CLAUDE" -c '
      cd "$1" || exit 1
      printf "%s\n" "$$" > "$FM_STATE_OVERRIDE/.lock"
      "$2/bin/fm-procevent-posttool-check.sh"
    ' _ "$TMP_ROOT" "$POST_SCRIPTS")
post_recovery_context=$(printf '%s' "$post_recovery_notice" | jq -r '.hookSpecificOutput.additionalContext')
post_drain_command=$(printf '%s' "$post_recovery_context" | perl -0777 -ne 'm{Run `(.*?)` now\.}s and print $1')
post_read_command=$(printf '%s' "$post_recovery_context" | perl -0777 -ne \
  'm{read it directly with `(.*?)`\. Handle the result,}s and print $1')
post_handled_command=$(printf '%s' "$post_recovery_context" | perl -0777 -ne \
  'm{acknowledge it with `(.*?)` before continuing\.}s and print $1')
[ -n "$post_drain_command" ] && [ -n "$post_read_command" ] && [ -n "$post_handled_command" ] \
  || fail "selected home notice omitted an executable recovery command"
run_post_recovery_command() {
  FM_HOME="$POST_OTHER" FM_STATE_OVERRIDE="$POST_OTHER/state" FM_ROOT_OVERRIDE="$POST_OTHER" \
    bash -c 'cd "$1" && eval "$2"' _ "$POST_OTHER" "$1"
}
post_drain_out=$(run_post_recovery_command "$post_drain_command") || fail "wrong-cwd recovery drain failed"
assert_not_contains "$post_drain_out" "wrong home wake" "recovery drain inspected a different home's queue"
assert_present "$POST_STATE/.wake-queue" "recovery drain did not inspect the selected state override"
[ ! -s "$POST_STATE/.wake-queue" ] || fail "unpublished selected capture unexpectedly gained a wake row"
[ "$(cat "$POST_OTHER/state/.wake-queue")" = "$post_other_queue" ] || fail "recovery drain changed the wrong queue"
assert_absent "$POST_SELECTED_HOME/state/.wake-queue" "recovery drain ignored the selected state override"
assert_absent "$POST_ROOT/state/.wake-queue" "recovery drain used the root's default state"
post_read_out=$(run_post_recovery_command "$post_read_command") || fail "wrong-cwd direct recovery read failed"
assert_contains "$post_read_out" "selected home answer" "wrong-cwd recovery did not read the selected capture"
assert_not_contains "$post_read_out" "wrong home answer" "wrong-cwd recovery read a different home's capture"
assert_absent "$POST_SELECTED_BASE.handled" "drain or read acknowledged before handling"
post_handled_out=$(run_post_recovery_command "$post_handled_command") || fail "wrong-cwd recovery acknowledgement failed"
assert_contains "$post_handled_out" "handled: lavish-recovery 1" "recovery did not acknowledge the captured round"
assert_present "$POST_SELECTED_BASE.handled" "recovery acknowledgement missed the selected state override"
assert_absent "$POST_OTHER_BASE.handled" "recovery acknowledgement changed a different home's capture"
pass "PostToolUse recovery commands retain the inspected home and state from another cwd with conflicting selectors and quoted paths"
