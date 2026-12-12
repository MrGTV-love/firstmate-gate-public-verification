#!/usr/bin/env bash
# Tests for bin/fm-landing-loop.py (step runs the ready-PR reconcile under the stall rule, skips while locked, status reports the last pass) and bin/fm-landing-loop-install.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

LOOP="$ROOT/bin/fm-landing-loop.py"
INSTALL="$ROOT/bin/fm-landing-loop-install.sh"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-landing-loop-tests)

write_marking_reconcile() {  # <script> <marker> [exit status]
  cat > "$1" <<SH
#!/usr/bin/env bash
printf '%s %s\n' "\$FM_HOME" "\$FM_PR_READY_RECONCILE_TIMEOUT" > "$2"
exit ${3:-0}
SH
  chmod +x "$1"
}

test_step_runs_reconcile_under_stall_rule() {
  local dir="$TMP_ROOT/reconcile" home="$TMP_ROOT/reconcile/home"
  mkdir -p "$home/state" "$home/config" "$home/data" "$dir"
  write_marking_reconcile "$dir/reconcile.sh" "$dir/ran"
  FM_LANDING_LOOP_RECONCILE_BIN="$dir/reconcile.sh" FM_HOME="$home" python3 "$LOOP" step || fail "step must exit 0"
  assert_equals "$home 120" "$(cat "$dir/ran" 2>/dev/null)" "step must run the reconcile helper for this home with the watcher's stall interval"
  "$JQ_BIN" -e '.last_reconcile.rc == 0' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "step must record the reconcile exit status"
  # A silent pass is stopped by the stall rule and its whole process tree dies.
  cat > "$dir/reconcile.sh" <<SH
#!/usr/bin/env bash
sleep 60 &
printf '%s\n' "\$!" > "$dir/child.pid"
wait
SH
  FM_PR_READY_RECONCILE_TIMEOUT=1 FM_LANDING_LOOP_RECONCILE_BIN="$dir/reconcile.sh" FM_HOME="$home" python3 "$LOOP" step \
    || fail "step with a silent reconcile must exit 0"
  "$JQ_BIN" -e '.last_reconcile.rc == 124' "$home/state/.landing-loop/state.json" >/dev/null \
    || fail "a silent reconcile must be recorded as stopped for inactivity: $(cat "$home/state/.landing-loop/state.json")"
  local cpid
  cpid=$(cat "$dir/child.pid" 2>/dev/null || true)
  [ -n "$cpid" ] || fail "silent reconcile must have started its child"
  if kill -0 "$cpid" 2>/dev/null; then
    kill -9 "$cpid" 2>/dev/null || true
    fail "reconcile child $cpid survived the stall stop"
  fi
  pass "step runs the reconcile helper under the stall rule, records its status, and stops a silent pass with its tree"
}

test_step_skips_while_another_step_holds_the_lock() {
  local dir="$TMP_ROOT/locked" home="$TMP_ROOT/locked/home"
  mkdir -p "$home/state/.landing-loop" "$dir"
  write_marking_reconcile "$dir/reconcile.sh" "$dir/ran"
  # The holder keeps the lock for exactly as long as the step it runs.
  local rc=0
  FM_LANDING_LOOP_RECONCILE_BIN="$dir/reconcile.sh" FM_HOME="$home" \
    python3 - "$home/state/.landing-loop/lock" python3 "$LOOP" step <<'PY' || rc=$?
import fcntl, subprocess, sys
with open(sys.argv[1], "a+") as held:
    fcntl.flock(held, fcntl.LOCK_EX)
    sys.exit(subprocess.run(sys.argv[2:]).returncode)
PY
  [ "$rc" -eq 0 ] || fail "a step that finds the lock held must exit 0, got $rc"
  [ ! -e "$dir/ran" ] || fail "a step must not run the reconcile helper while another step holds the lock"
  [ ! -e "$home/state/.landing-loop/state.json" ] || fail "a skipped step must record no pass"
  FM_LANDING_LOOP_RECONCILE_BIN="$dir/reconcile.sh" FM_HOME="$home" python3 "$LOOP" step || fail "step must exit 0 once the lock is free"
  [ -e "$dir/ran" ] || fail "a step must run the reconcile helper once the lock is free"
  pass "a step skips without running the reconcile helper while another step holds the lock"
}

test_status_reports_the_last_pass() {
  local dir="$TMP_ROOT/status" home="$TMP_ROOT/status/home" out
  mkdir -p "$home/state" "$dir"
  out=$(FM_HOME="$home" python3 "$LOOP" status) || fail "status with no pass must exit 0"
  assert_contains "$out" "idle" "status with no pass must report idle"
  out=$(FM_HOME="$home" python3 "$LOOP" status --json) || fail "status --json with no pass must exit 0"
  "$JQ_BIN" -e '.last_reconcile == null' <<<"$out" >/dev/null || fail "status --json with no pass must record none: $out"
  write_marking_reconcile "$dir/reconcile.sh" "$dir/ran" 3
  FM_LANDING_LOOP_RECONCILE_BIN="$dir/reconcile.sh" FM_HOME="$home" python3 "$LOOP" step \
    || fail "a failed reconcile must be recorded, not returned from step"
  out=$(FM_HOME="$home" python3 "$LOOP" status --json) || fail "status --json must exit 0"
  "$JQ_BIN" -e '.last_reconcile.rc == 3 and (.last_reconcile.at | type) == "number"' <<<"$out" >/dev/null \
    || fail "status --json must report the last pass's exit status and finish time: $out"
  out=$(FM_HOME="$home" python3 "$LOOP" status) || fail "status must exit 0"
  assert_contains "$out" "rc=3" "status must report the last pass's exit status"
  pass "status reports idle before any pass and the last pass's exit status after one"
}

test_launchd_installer_renders_installs_and_uninstalls() {
  local dir="$TMP_ROOT/install" home="$TMP_ROOT/install/home" agents="$TMP_ROOT/install/agents"
  mkdir -p "$home/state" "$agents"
  local fake_lc="$dir/launchctl" loaded_flag="$dir/loaded" pending="$dir/unload-pending" stuck="$dir/bootout-stuck"
  # Like launchd, bootout returns before the service is gone (two more print calls), and
  # bootstrap refuses while the old instance is still loaded.
  cat > "$fake_lc" <<SH
#!/usr/bin/env bash
case "\$1" in
  print)
    [ -f "$loaded_flag" ] || exit 1
    if [ -f "$pending" ]; then
      n=\$(cat "$pending")
      if [ "\$n" -le 0 ]; then rm -f "$loaded_flag" "$pending"; exit 1; fi
      printf '%s\n' \$((n - 1)) > "$pending"
    fi
    exit 0 ;;
  bootstrap) [ ! -f "$loaded_flag" ] || exit 5; touch "$loaded_flag" ;;
  bootout) [ -f "$stuck" ] || printf '2\n' > "$pending" ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$fake_lc"
  seam_install() {
    FM_TEST_SEAM=1 FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
      FM_LANDING_LOOP_AGENT_DIR="$agents" FM_LANDING_LOOP_LAUNCHCTL="$fake_lc" "$INSTALL" "$@"
  }
  plist_meaning() {  # <plist file or -> <interval>
    python3 -c '
import plistlib, sys
src, interval, root, home = sys.argv[1:]
data = plistlib.loads(sys.stdin.buffer.read() if src == "-" else open(src, "rb").read())
ok = (
    data.get("StartInterval") == int(interval)
    and data.get("ProgramArguments", [])[-2:] == [root + "/bin/fm-landing-loop.py", "step"]
    and data.get("EnvironmentVariables", {}).get("FM_HOME") == home
)
sys.exit(0 if ok else 1)
' "$1" "$2" "$ROOT" "$home"
  }
  FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" "$INSTALL" install --interval 90 --print | plist_meaning - 90 \
    || fail "--print must render a plist running <root>/bin/fm-landing-loop.py step every 90s for this home"
  seam_install install --interval 60 >/dev/null || fail "install failed"
  local plist
  plist=$(printf '%s\n' "$agents"/*.plist)
  plist_meaning "$plist" 60 || fail "installed plist must run step every 60s for this home"
  seam_install install --interval 75 >/dev/null || fail "reinstall must wait for the asynchronous bootout before bootstrap"
  plist_meaning "$plist" 75 || fail "reinstall must replace the agent plist"
  local st
  st=$(seam_install status)
  case "$st" in *"plist=present launchd=loaded") ;; *) fail "expected installed status, got: $st" ;; esac
  touch "$stuck"
  if seam_install install --interval 45 >/dev/null 2>&1; then
    fail "reinstall must refuse when the old agent stays loaded after bootout"
  fi
  plist_meaning "$plist" 75 || fail "a refused reinstall must leave the existing plist in place"
  local leftover
  for leftover in "$agents"/*.tmp.*; do
    [ ! -e "$leftover" ] || fail "a refused reinstall must remove its rendered temporary plist: $leftover"
  done
  rm -f "$stuck"
  seam_install uninstall >/dev/null || fail "uninstall must wait for the asynchronous bootout"
  st=$(seam_install status)
  case "$st" in *"plist=absent launchd=not-loaded") ;; *) fail "expected uninstalled status, got: $st" ;; esac
  # FM_TEST_SEAM=1 without explicit overrides must fail closed and never touch ~/Library/LaunchAgents.
  if FM_TEST_SEAM=1 FM_HOME="$home" FM_ROOT_OVERRIDE="$ROOT" \
    FM_LANDING_LOOP_AGENT_DIR="" FM_LANDING_LOOP_LAUNCHCTL="" \
    "$INSTALL" status >/dev/null 2>&1; then
    fail "FM_TEST_SEAM=1 without agent-dir and launchctl overrides must refuse"
  fi
  pass "launchd installer renders the agent, waits out asynchronous bootout on reinstall and uninstall, refuses a stuck reinstall without touching the plist, and enforces test-seam overrides"
}

fm_test_run_cases \
  test_step_runs_reconcile_under_stall_rule \
  test_step_skips_while_another_step_holds_the_lock \
  test_status_reports_the_last_pass \
  test_launchd_installer_renders_installs_and_uninstalls -- "$@"
