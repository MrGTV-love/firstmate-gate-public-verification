#!/usr/bin/env bash
# tests/fm-remote-herdr-guard.test.sh - the fm-remote launch agent's guard.
#
# Drives the real bin/fm-remote-herdr-guard.sh (and the owner library it
# sources) against a fake herdr CLI, a fake lsof that names a real holder
# process as the session-socket owner, and real holder processes whose
# environment and ancestry carry the birth markers the guard reads. It pins
# the decision table: no server -> start; an Aqua-born owner -> leave it; an
# SSH-born or unprovable owner -> stop it, wait for the socket, start; a failed
# status, an unproven stop, or an unreleased socket -> keep waiting with no
# deadline, never a second server. Nothing
# here touches the runner's own herdr servers, launch agents, or login
# session, and no live harness guard applies: the verdict comes from process
# environment and ancestry, which are kernel facts rather than vendor output.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found (the guard parses herdr's JSON)"; exit 0; }
command -v mkfifo >/dev/null 2>&1 || { echo "skip: mkfifo not found (holder processes block on a fifo)"; exit 0; }
command -v python3 >/dev/null 2>&1 || { echo "skip: python3 not found (kernel process environments require Python)"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-remote-herdr-guard)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd -P)
HOLDER_PIDS=()
HOLDER_N=0
cleanup_holders() {
  exec 4>&-
  if [ "${#HOLDER_PIDS[@]}" -gt 0 ]; then
    kill "${HOLDER_PIDS[@]}" 2>/dev/null || true
    wait "${HOLDER_PIDS[@]}" 2>/dev/null || true
  fi
  fm_test_cleanup || true
}
trap cleanup_holders EXIT

GUARD="$ROOT/bin/fm-remote-herdr-guard.sh"
JQ=$(command -v jq)
PYTHON=$(command -v python3)
# A per-run name keeps the real absence proof clear of a host's own fm-remote server.
SESSION=fm-remote-t$$

# The guard must see only the fixture and the system tools it really needs,
# so a case can also present a host with NO lsof.
TOOLS="$TMP_ROOT/tools"
mkdir -p "$TOOLS"
for tool in ps awk sed grep tr dirname basename sleep cat cp rm env bash sh id head python3; do
  real=$(command -v "$tool") || fail "test host lacks $tool"
  ln -sf "$real" "$TOOLS/$tool"
done
ln -sf "$JQ" "$TOOLS/jq"
FAKE="$TMP_ROOT/fake"
mkdir -p "$FAKE"
cat > "$FAKE/lsof" <<'SH'
#!/usr/bin/env bash
# Prints the -F pn shape for every pid listed in the owner file.
[ -f "$FM_FAKE_SOCKET_OWNER" ] || exit 0
while IFS= read -r pid; do
  [ -n "$pid" ] || continue
  printf 'p%s\n' "$pid"
  printf 'n%s\n' "$FM_FAKE_HERDR_SOCKET"
done < "$FM_FAKE_SOCKET_OWNER"
SH
cat > "$FAKE/launchctl" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = print ] || exit 0
domain=${2:-}
scope=${domain%%/*}
label=${domain#*/}
label=${label#*/}
state="$FM_FAKE_STATE/launchctl-$scope-$label"
[ -f "$state" ] || exit 113
cat "$state"
SH
cat > "$FAKE/herdr" <<'SH'
#!/usr/bin/env bash
set -u
printf '%s\n' "$*" >> "$FM_FAKE_HERDR_LOG"
running=$(cat "$FM_FAKE_HERDR_RUNNING" 2>/dev/null || printf 'false')
case "$*" in
  "status --json --session "*)
    if [ -f "$FM_FAKE_STATE/status-fail-count" ]; then
      left=$(cat "$FM_FAKE_STATE/status-fail-count")
      [ "$left" = always ] && exit 1
      if [ "$left" -gt 0 ]; then
        printf '%s\n' "$((left - 1))" > "$FM_FAKE_STATE/status-fail-count"
        exit 1
      fi
    fi
    if [ -f "$FM_FAKE_STATE/comes-back-after" ]; then
      left=$(cat "$FM_FAKE_STATE/comes-back-after")
      if [ "$left" -gt 0 ]; then
        printf '%s\n' "$((left - 1))" > "$FM_FAKE_STATE/comes-back-after"
      else
        rm -f "$FM_FAKE_STATE/comes-back-after"
        printf 'true\n' > "$FM_FAKE_HERDR_RUNNING"
        cp "$FM_FAKE_STATE/comes-back-owner" "$FM_FAKE_SOCKET_OWNER"
        running=true
      fi
    fi
    if [ -f "$FM_FAKE_STATE/release-after" ]; then
      left=$(cat "$FM_FAKE_STATE/release-after")
      if [ "$left" -gt 0 ]; then
        printf '%s\n' "$((left - 1))" > "$FM_FAKE_STATE/release-after"
      else
        rm -f "$FM_FAKE_STATE/release-after"
        printf 'false\n' > "$FM_FAKE_HERDR_RUNNING"
        running=false
      fi
    fi
    printf '{"server":{"running":%s,"socket":"%s","version":"0.9.0"},"client":{"version":"0.9.0"}}\n' \
      "$running" "$FM_FAKE_HERDR_SOCKET"
    ;;
  "server stop --session "*)
    if [ -f "$FM_FAKE_STATE/stop-comes-back-once" ]; then
      cp "$FM_FAKE_STATE/stop-comes-back-once" "$FM_FAKE_STATE/comes-back-after"
      rm "$FM_FAKE_STATE/stop-comes-back-once"
      printf 'false\n' > "$FM_FAKE_HERDR_RUNNING"
    elif [ -f "$FM_FAKE_STATE/stop-replaced-by" ]; then
      cp "$FM_FAKE_STATE/stop-replaced-by" "$FM_FAKE_SOCKET_OWNER"
      rm "$FM_FAKE_STATE/stop-replaced-by"
    elif [ -f "$FM_FAKE_STATE/stop-fails" ]; then
      cp "$FM_FAKE_STATE/stop-fails" "$FM_FAKE_STATE/status-fail-count"
      exit 1
    elif [ -f "$FM_FAKE_STATE/stop-fails-stopped" ]; then
      printf 'false\n' > "$FM_FAKE_HERDR_RUNNING"
      exit 1
    elif [ -f "$FM_FAKE_STATE/stop-ignored" ]; then
      exit 0
    elif [ -f "$FM_FAKE_STATE/stop-releases-after" ]; then
      cp "$FM_FAKE_STATE/stop-releases-after" "$FM_FAKE_STATE/release-after"
    else
      printf 'false\n' > "$FM_FAKE_HERDR_RUNNING"
    fi
    ;;
  "server --session "*)
    printf 'pid=%s session=%s\n' "$$" "${3:-}" > "$FM_FAKE_STATE/started"
    ;;
esac
exit 0
SH
chmod +x "$FAKE/lsof" "$FAKE/launchctl" "$FAKE/herdr"
cp "$FAKE/lsof" "$TMP_ROOT/lsof.fake"

# This code runs only in the final exec environment. Opening the blocking fifo
# read-write keeps the holder alive without inherited fixture descriptors.
# Its flushed pid is the readiness handshake, not a startup-delay guess.
HOLDER_CODE="import os
import signal
import sys
signal.alarm($FM_TEST_STUB_MAX_BLOCK_SECONDS)
with open(sys.argv[1], 'r+b', buffering=0) as fifo:
    print(os.getpid(), flush=True)
    fifo.read()"

holder_ready() { # <ready-fifo> [expected-pid]
  local ready=$1 expected=${2:-} pid
  if ! IFS= read -r -u 4 pid; then
    exec 4>&-
    fail "holder did not signal readiness from its final exec environment"
  fi
  exec 4>&-
  rm -f "$ready"
  case "$pid" in ''|*[!0-9]*) fail "holder reported an invalid readiness pid: $pid" ;; esac
  if [ -n "$expected" ]; then
    [ "$pid" = "$expected" ] || fail "holder readiness came from pid $pid, expected $expected"
  else
    HOLDER_PIDS+=("$pid")
  fi
  HOLDER_PID=$pid
}

# hold <marker-env...> -> HOLDER_PID: a real non-platform process whose kernel
# exec environment is exactly the markers, confirmed before this call returns.
hold() {
  HOLDER_N=$((HOLDER_N + 1))
  local fifo="$TMP_ROOT/holder-$HOLDER_N.fifo" ready="$TMP_ROOT/holder-$HOLDER_N.ready"
  mkfifo "$fifo" "$ready"
  exec 4<>"$ready"
  (
    exec "$PYTHON" - "$fifo" "$HOLDER_CODE" "$@" <<'PY'
import ctypes
import os
import sys

argv = [os.fsencode(sys.executable), b"-c",
        os.fsencode(sys.argv[2]), os.fsencode(sys.argv[1])]
entries = [os.fsencode(entry) for entry in sys.argv[3:]]
args = (ctypes.c_char_p * (len(argv) + 1))(*argv, None)
environment = (ctypes.c_char_p * (len(entries) + 1))(*entries, None)
libc = ctypes.CDLL(None, use_errno=True)
libc.execve(argv[0], args, environment)
raise OSError(ctypes.get_errno(), "execve failed")
PY
  ) 4>&- > "$ready" &
  HOLDER_PID=$!
  HOLDER_PIDS+=("$HOLDER_PID")
  fm_test_record_process "$TMP_ROOT/holder-$HOLDER_N.process" "$HOLDER_PID" \
    && fm_test_track_process "$TMP_ROOT/holder-$HOLDER_N.process" "$fifo"
  holder_ready "$ready" "$HOLDER_PID"
}

# hold_under <argv0> <arg...> -- : a marker-free holder whose PARENT process
# carries the given argv[0] and arguments (the ancestry the guard inspects).
hold_under() {
  HOLDER_N=$((HOLDER_N + 1))
  local argv0=$1 fifo="$TMP_ROOT/holder-$HOLDER_N.fifo" ready="$TMP_ROOT/holder-$HOLDER_N.ready"
  shift
  mkfifo "$fifo" "$ready"
  exec 4<>"$ready"
  ( export FM_HOLDER_PYTHON="$PYTHON" FM_HOLDER_FIFO="$fifo" FM_HOLDER_CODE="$HOLDER_CODE"
    exec -a "$argv0" bash -c '
      env -i FM_HOLDER=1 "$FM_HOLDER_PYTHON" -c "$FM_HOLDER_CODE" "$FM_HOLDER_FIFO" &
      child=$!
      trap "kill $child 2>/dev/null || true; wait $child 2>/dev/null || true" EXIT
      trap "exit 0" HUP INT TERM
      wait "$child"
    ' "$@" ) 4>&- > "$ready" &
  HOLDER_PIDS+=("$!")
  holder_ready "$ready"
  fm_test_record_process "$TMP_ROOT/holder-$HOLDER_N.process" "$HOLDER_PID" \
    && fm_test_track_process "$TMP_ROOT/holder-$HOLDER_N.process" "$fifo"
}

CASE_N=0
new_case() { # [running|stopped]
  CASE_N=$((CASE_N + 1))
  CASE_STATE="$TMP_ROOT/case$CASE_N"
  mkdir -p "$CASE_STATE"
  CASE_LOG="$CASE_STATE/herdr.log"
  : > "$CASE_LOG"
  CASE_RUNNING="$CASE_STATE/running"
  printf '%s\n' "$([ "${1:-running}" = running ] && printf true || printf false)" > "$CASE_RUNNING"
  CASE_OWNER="$CASE_STATE/socket-owner"
  CASE_SOCKET="$CASE_STATE/herdr.sock"
  CASE_PATH="$FAKE:$TOOLS"
}

load_job() { # <gui|user> <label> [pid]
  if [ -n "${3:-}" ]; then
    printf 'pid = %s\n' "$3" > "$CASE_STATE/launchctl-$1-$2"
  else
    printf 'state = running\n' > "$CASE_STATE/launchctl-$1-$2"
  fi
}

guard() { # [extra env assignments...]
  set +e
  GUARD_OUT=$(
    env -i PATH="$CASE_PATH" HOME="$TMP_ROOT" \
      FM_FAKE_STATE="$CASE_STATE" FM_FAKE_HERDR_LOG="$CASE_LOG" FM_FAKE_HERDR_RUNNING="$CASE_RUNNING" \
      FM_FAKE_SOCKET_OWNER="$CASE_OWNER" FM_FAKE_HERDR_SOCKET="$CASE_SOCKET" \
      FM_REMOTE_HERDR_GUARD_STOP_WAIT_TENTHS=8 \
      "$@" "$GUARD" "$FAKE/herdr" "$SESSION" 2>&1
  )
  GUARD_RC=$?
  set -e
}

guard_bg() { # starts the guard in the background -> GUARD_PID, output in $CASE_STATE/guard.out
  env -i PATH="$CASE_PATH" HOME="$TMP_ROOT" \
    FM_FAKE_STATE="$CASE_STATE" FM_FAKE_HERDR_LOG="$CASE_LOG" FM_FAKE_HERDR_RUNNING="$CASE_RUNNING" \
    FM_FAKE_SOCKET_OWNER="$CASE_OWNER" FM_FAKE_HERDR_SOCKET="$CASE_SOCKET" \
    FM_REMOTE_HERDR_GUARD_STOP_WAIT_TENTHS=8 \
    "$GUARD" "$FAKE/herdr" "$SESSION" > "$CASE_STATE/guard.out" 2>&1 &
  GUARD_PID=$!
}

wait_for_output() { # <text>
  fm_test_wait_until --while-alive "$GUARD_PID" --progress-file "$CASE_STATE/guard.out" -- grep -qF -- "$1" "$CASE_STATE/guard.out" \
    || fail "the guard never printed: $1"$'\n'"$(cat "$CASE_STATE/guard.out")"
}

# live_twin -> TWIN_PID: a real process whose argv is `<dir>/herdr server
# --session <session>`, the old server a failed status must not be replaced over.
live_twin() {
  mkdir -p "$TMP_ROOT/twin"
  printf '#!%s\nimport time; time.sleep(%s)\n' "$("$PYTHON" -c 'import sys; print(sys.executable)')" \
    "$FM_TEST_STUB_MAX_BLOCK_SECONDS" > "$TMP_ROOT/twin/herdr"
  chmod +x "$TMP_ROOT/twin/herdr"
  "$TMP_ROOT/twin/herdr" server --session "$SESSION" &
  TWIN_PID=$!
  HOLDER_PIDS+=("$TWIN_PID")
  fm_test_wait_until --while-alive "$TWIN_PID" -- twin_listed || fail "the live twin process never appeared"
}
twin_listed() { ps -p "$TWIN_PID" -o command= 2>/dev/null | grep -F -- "twin/herdr server --session $SESSION" >/dev/null; }

# assert_still_waiting <notice> <msg>: the backgrounded guard printed <notice>
# and is still alive, waiting, with no server started.
assert_still_waiting() {
  wait_for_output "$1"
  /bin/sleep 0.5
  kill -0 "$GUARD_PID" 2>/dev/null || fail "$2: the guard exited instead of waiting"$'\n'"$(cat "$CASE_STATE/guard.out")"
  assert_not_started "$2: a second server started"
}

stop_guard() {
  kill "$GUARD_PID" 2>/dev/null || true
  wait "$GUARD_PID" 2>/dev/null || true
}

UNRELEASED_NOTICE='has not released its socket after 8 tenths of a second; still waiting'

herdr_calls() { cat "$CASE_LOG"; }
assert_started() { # <msg>
  [ -f "$CASE_STATE/started" ] || fail "$1"
  assert_grep "session=$SESSION" "$CASE_STATE/started" "the server was started for the wrong session"
}
assert_not_started() { assert_absent "$CASE_STATE/started" "$1"; }
assert_stop_before_start() {
  local calls stop_line start_line
  calls=$(herdr_calls)
  stop_line=$(printf '%s\n' "$calls" | grep -n "^server stop --session $SESSION$" | head -1 | cut -d: -f1)
  start_line=$(printf '%s\n' "$calls" | grep -n "^server --session $SESSION$" | head -1 | cut -d: -f1)
  [ -n "$stop_line" ] || fail "the guard never asked the foreign server to stop"
  [ -n "$start_line" ] || fail "the guard never started its own server"
  [ "$stop_line" -lt "$start_line" ] || fail "the guard started its server before stopping the foreign one"
}

# Prove the holder construction on this host: the environment of a Python holder
# must be readable, or every marker case would be vacuous.
hold FM_PROBE_MARKER=1
PROBE_PID=$HOLDER_PID
# shellcheck source=bin/fm-remote-herdr-owner-lib.sh
. "$ROOT/bin/fm-remote-herdr-owner-lib.sh"
probe_env=$(fm_remote_herdr_process_env "$PROBE_PID")
case "$probe_env" in
  *FM_PROBE_MARKER=1*) ;;
  *) fail "this host does not expose a holder's environment (Python at $PYTHON must be a non-platform binary): $probe_env" ;;
esac
pass "holder processes expose their environment to the owner library"

hold FM_PROBE_TEXT='literal FM_REMOTE_JOB_ACTIVE=1 SSH_CONNECTION=spoof XPC_SERVICE_NAME=dev.firstmate.herdr.fm-remote'
VALUE_PID=$HOLDER_PID
hold FM_PROBE_TEXT=$'literal\nFM_REMOTE_JOB_ACTIVE=1'
NEWLINE_PID=$HOLDER_PID
hold FM_PROBE_TEXT=$'literal\rXPC_SERVICE_NAME=dev.firstmate.herdr.fm-remote'
CR_PID=$HOLDER_PID
value_env=$(fm_remote_herdr_process_env "$VALUE_PID") || fail "an ordinary space-bearing value was unreadable"
printf '%s\n' "$value_env" | grep -Fx 'FM_PROBE_TEXT=literal FM_REMOTE_JOB_ACTIVE=1 SSH_CONNECTION=spoof XPC_SERVICE_NAME=dev.firstmate.herdr.fm-remote' >/dev/null \
  || fail "environment values were split into false marker entries: $value_env"
if printf '%s\n' "$value_env" | grep -E '^(FM_REMOTE_JOB_ACTIVE|SSH_CONNECTION|XPC_SERVICE_NAME)=' >/dev/null; then
  fail "text inside an environment value escaped its entry boundary"
fi
for unrelated in "$NEWLINE_PID" "$CR_PID"; do
  unrelated_env=$(fm_remote_herdr_process_env "$unrelated") || fail "an unrelated line-breaking value invalidated the environment"
  if printf '%s\n' "$unrelated_env" | grep -E '^(FM_PROBE_TEXT|FM_REMOTE_JOB_ACTIVE|SSH_CONNECTION|XPC_SERVICE_NAME)=' >/dev/null; then
    fail "a line-breaking value leaked ownership evidence"
  fi
done
pass "kernel environment entries retain spaces and omit unrelated line-breaking values"

# --- no server: the guard becomes the server ---------------------------------

new_case stopped
guard
expect_code 0 "$GUARD_RC" "the guard failed when no server owned the session"
assert_started "the guard did not start the server when none owned the session"
assert_not_contains "$(herdr_calls)" 'server stop' "the guard stopped something when no server owned the session"
assert_contains "$GUARD_OUT" "no server owns session $SESSION" "the guard did not report the empty session"
[ "$(grep -c "^server --session $SESSION$" "$CASE_LOG")" = 1 ] || fail "a proven-absent session must start exactly one server"
pass "an empty session is started inside the launch agent"

# --- an Aqua-born owner is left alone ----------------------------------------

hold XPC_SERVICE_NAME=dev.firstmate.herdr.fm-remote
LAUNCHD_PID=$HOLDER_PID
hold XPC_SERVICE_NAME=dev.firstmate.herdr.fm-remote
BACKGROUND_PID=$HOLDER_PID
hold XPC_SERVICE_NAME=0
XPC_ZERO_PID=$HOLDER_PID
hold FM_REMOTE_JOB_ACTIVE=1
WORKER_PID=$HOLDER_PID
hold SSH_CONNECTION='100.102.217.78 51234 100.100.1.2 22' SSH_CLIENT='100.102.217.78 51234 22'
SSH_PID=$HOLDER_PID
hold FM_NOTHING_TO_SEE=1
UNMARKED_PID=$HOLDER_PID
hold_under herdr --session "$SESSION" remote-client-bridge
BRIDGE_CHILD_PID=$HOLDER_PID
hold_under 'sshd-session:' kunchen@notty
SSHD_CHILD_PID=$HOLDER_PID

new_case running
printf '%s\n' "$LAUNCHD_PID" > "$CASE_OWNER"
load_job gui dev.firstmate.herdr.fm-remote "$LAUNCHD_PID"
guard
expect_code 0 "$GUARD_RC" "the guard did not exit 0 for a gui-domain launchd owner"
assert_not_started "the guard started a second server over a gui-domain launchd owner"
assert_not_contains "$(herdr_calls)" 'server stop' "the guard stopped a gui-domain launchd owner"
assert_contains "$GUARD_OUT" "pid $LAUNCHD_PID born in the Aqua login session (launchd)" \
  "the guard did not name the launchd owner"

new_case running
printf '%s\n' "$WORKER_PID" > "$CASE_OWNER"
load_job gui dev.firstmate.remote-job
guard
expect_code 0 "$GUARD_RC" "the guard did not exit 0 for the gui-domain worker owner"
assert_not_started "the guard started a second server over a gui-domain worker owner"
assert_not_contains "$(herdr_calls)" 'server stop' "the guard stopped a gui-domain worker owner"
assert_contains "$GUARD_OUT" "pid $WORKER_PID born in the Aqua login session (worker)" \
  "the guard did not name the worker owner"
pass "launchd and worker markers require gui-domain launchctl proof"

for unrelated_entry in $'MY_NOTE=first\nsecond' $'MY_NOTE=first\rSSH_CONNECTION=spoof' \
  $'BASH_FUNC_note%%=() { :;\n}' 'MY-NOTE=ordinary'; do
  hold XPC_SERVICE_NAME=dev.firstmate.herdr.fm-remote "$unrelated_entry"
  aqua_pid=$HOLDER_PID
  new_case running
  printf '%s\n' "$aqua_pid" > "$CASE_OWNER"
  load_job gui dev.firstmate.herdr.fm-remote "$aqua_pid"
  guard
  expect_code 0 "$GUARD_RC" "an unrelated environment entry invalidated the Aqua owner"
  assert_not_started "the guard replaced an Aqua owner carrying an unrelated environment entry"
  assert_not_contains "$(herdr_calls)" 'server stop' "the guard stopped an Aqua owner carrying an unrelated environment entry"
  assert_contains "$GUARD_OUT" "pid $aqua_pid born in the Aqua login session (launchd)" \
    "valid launchctl ownership was lost because of an unrelated environment entry"
done
pass "unrelated multiline values and non-shell names leave proven Aqua owners untouched"

for marker in SSH_CONNECTION SSH_CLIENT SSH_TTY XPC_SERVICE_NAME FM_REMOTE_JOB_ACTIVE PATH HOME FM_SPAWN_GEN; do
  for value in duplicate newline carriage; do
    case "$value" in
      duplicate) hold "$marker=first" "$marker=second" ;;
      newline) hold "$marker="$'first\nsecond' ;;
      carriage) hold "$marker="$'first\rsecond' ;;
    esac
    if ambiguous_env=$(fm_remote_herdr_process_env "$HOLDER_PID"); then
      fail "an ambiguous $marker marker was accepted as ownership evidence"
    fi
    [ -z "$ambiguous_env" ] || fail "an ambiguous $marker marker leaked partial ownership evidence"
  done
done
pass "duplicate and line-breaking relevant markers refuse all ownership evidence"

for injected in "$VALUE_PID" "$NEWLINE_PID" "$CR_PID"; do
  new_case running
  printf '%s\n' "$injected" > "$CASE_OWNER"
  load_job gui dev.firstmate.herdr.fm-remote "$injected"
  load_job gui dev.firstmate.remote-job
  guard
  expect_code 0 "$GUARD_RC" "the guard failed to take over a value-contaminated owner"
  assert_stop_before_start
  assert_contains "$GUARD_OUT" "pid $injected born outside the Aqua login session (unknown)" \
    "an embedded value marker was trusted as an Aqua birth"
done
pass "embedded worker and launchd values never prove an Aqua birth"

new_case running
printf '%s\n' "$LAUNCHD_PID" > "$CASE_OWNER"
load_job gui dev.firstmate.herdr.fm-remote "$LAUNCHD_PID"
rm "$TOOLS/python3"
guard
ln -sf "$(command -v python3)" "$TOOLS/python3"
expect_code 1 "$GUARD_RC" "the guard did not refuse a missing Python prerequisite"
[ ! -s "$CASE_LOG" ] || fail "a missing Python prerequisite caused server mutation"
assert_contains "$GUARD_OUT" "python3 prerequisite" "the missing ownership reader was not diagnosed"
pass "a missing kernel environment reader refuses server takeover"

new_case stopped
rm "$TOOLS/python3"
guard
ln -sf "$PYTHON" "$TOOLS/python3"
expect_code 1 "$GUARD_RC" "the guard started a server without the Python prerequisite"
assert_not_started "missing Python allowed a new server"
[ ! -s "$CASE_LOG" ] || fail "missing Python reached the server CLI"

for broken in failing no-interpreter; do
  for state in running stopped; do
    new_case "$state"
    printf '%s\n' "$WORKER_PID" > "$CASE_OWNER"
    load_job gui dev.firstmate.remote-job
    rm "$TOOLS/python3"
    case "$broken" in
      failing) printf '#!/bin/sh\necho "xcrun: error: invalid active developer path" >&2\nexit 1\n' > "$TOOLS/python3" ;;
      no-interpreter) printf '#!%s/no-such-python\n' "$TMP_ROOT" > "$TOOLS/python3" ;;
    esac
    chmod +x "$TOOLS/python3"
    guard
    rm "$TOOLS/python3"
    ln -sf "$PYTHON" "$TOOLS/python3"
    expect_code 1 "$GUARD_RC" "the guard did not refuse a $broken python3 with a $state session"
    [ ! -s "$CASE_LOG" ] || fail "a $broken python3 reached the server CLI with a $state session"
    assert_not_started "a $broken python3 allowed a server start with a $state session"
    assert_contains "$GUARD_OUT" "python3 prerequisite" "the $broken python3 was not diagnosed as the reader prerequisite"
  done
done
pass "a python3 that resolves but cannot run refuses takeover of a worker-born server"

# --- a foreign owner is stopped, then the guard becomes the server -----------

new_case running
printf '%s\n' "$BACKGROUND_PID" > "$CASE_OWNER"
load_job gui dev.firstmate.herdr.fm-remote
load_job user dev.firstmate.herdr.fm-remote
guard
expect_code 0 "$GUARD_RC" "the guard failed to take over a label also loaded in the user domain"
assert_stop_before_start
assert_contains "$GUARD_OUT" "pid $BACKGROUND_PID born outside the Aqua login session (unknown)" \
  "a user-domain label was trusted as Aqua"

new_case running
printf '%s\n' "$XPC_ZERO_PID" > "$CASE_OWNER"
guard
expect_code 0 "$GUARD_RC" "the guard failed to take over an XPC_SERVICE_NAME=0 owner"
assert_stop_before_start
assert_contains "$GUARD_OUT" "pid $XPC_ZERO_PID born outside the Aqua login session (unknown)" \
  "XPC_SERVICE_NAME=0 was trusted as Aqua"

for foreign in "ssh $SSH_PID" "ssh $BRIDGE_CHILD_PID" "ssh $SSHD_CHILD_PID" "unknown $UNMARKED_PID"; do
  new_case running
  printf '%s\n' "${foreign#* }" > "$CASE_OWNER"
  guard
  expect_code 0 "$GUARD_RC" "the guard failed to take over from a ${foreign%% *} owner (pid ${foreign#* })"
  assert_stop_before_start
  assert_started "the guard did not start its own server after the ${foreign%% *} owner released the socket"
  assert_contains "$GUARD_OUT" "pid ${foreign#* } born outside the Aqua login session (${foreign%% *})" \
    "the guard did not name the foreign owner and its birth"
done
pass "background, inherited-XPC, SSH-born, SSH-descended, and unprovable owners are taken over"

# --- an owner nobody can prove is treated as foreign -------------------------

new_case running
guard
expect_code 0 "$GUARD_RC" "the guard failed when lsof listed no owner"
assert_contains "$GUARD_OUT" 'no herdr process could be proven to own' "the guard did not report the unprovable owner"
assert_stop_before_start
pass "a running session with no provable owner is taken over rather than trusted"

new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
rm -f "$FAKE/lsof"
guard
cp "$TMP_ROOT/lsof.fake" "$FAKE/lsof"
chmod +x "$FAKE/lsof"
expect_code 0 "$GUARD_RC" "the guard failed when lsof was absent"
assert_contains "$GUARD_OUT" 'lsof does not resolve' "the guard did not report the missing lsof"
assert_stop_before_start
pass "a host without lsof cannot prove an Aqua birth, so the session is taken over"

# --- a foreign owner that keeps the socket leaves the guard waiting -----------

new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
touch "$CASE_STATE/stop-ignored"
guard_bg
assert_still_waiting "$UNRELEASED_NOTICE" "a foreign server kept its socket"
/bin/sleep 10
kill -0 "$GUARD_PID" 2>/dev/null || fail "the guard stopped waiting on a foreign server that kept its socket"
stop_guard
polls=$(grep -c "^status --json --session $SESSION$" "$CASE_LOG")
[ "$polls" -le 12 ] || fail "the takeover re-check did not back off: $polls status reads in about 11 seconds"
assert_contains "$(herdr_calls)" "server stop --session $SESSION" "the guard never asked the foreign server to stop"
[ "$(grep -c "$UNRELEASED_NOTICE" "$CASE_STATE/guard.out")" = 1 ] || fail "the long-wait notice was not logged exactly once"
pass "a foreign server that never releases the socket leaves the guard waiting, with one notice"

# --- a different server during a takeover re-runs the ownership decision -----

# The released session passes the guard's own absence read, then a server comes
# up before the start-lock holder re-reads status: another starter won the lock.
new_case running
printf '%s\n' "$UNMARKED_PID" > "$CASE_OWNER"
load_job gui dev.firstmate.herdr.fm-remote "$LAUNCHD_PID"
printf '1\n' > "$CASE_STATE/stop-comes-back-once"
printf '%s\n' "$LAUNCHD_PID" > "$CASE_STATE/comes-back-owner"
guard
expect_code 0 "$GUARD_RC" "the guard did not settle on an Aqua server that came up under the start lock"
assert_not_started "the guard started a second server beside one that came up under the start lock"
assert_contains "$GUARD_OUT" "came up under the start lock" "the guard did not report the server that won the start lock"
assert_contains "$GUARD_OUT" "pid $LAUNCHD_PID born in the Aqua login session (launchd); nothing to do" \
  "the guard did not re-run the ownership decision for the server that won the start lock"

new_case running
printf '%s\n' "$UNMARKED_PID" > "$CASE_OWNER"
printf '1\n' > "$CASE_STATE/stop-comes-back-once"
printf '%s\n' "$SSH_PID" > "$CASE_STATE/comes-back-owner"
guard
expect_code 0 "$GUARD_RC" "the guard did not take over a foreign server that came up under the start lock"
assert_contains "$GUARD_OUT" "pid $SSH_PID born outside the Aqua login session (ssh)" \
  "the guard did not re-run the ownership decision for the foreign server that won the start lock"
[ "$(grep -c "^server stop --session $SESSION$" "$CASE_LOG")" = 2 ] || fail "the guard did not take the new foreign server over"
[ "$(grep -c "^server --session $SESSION$" "$CASE_LOG")" = 1 ] || fail "the guard did not start exactly one server after the second takeover"
# The same pid keeps the socket, so only the start-lock verdict shows that the
# server running now is not the one this takeover stopped.
new_case running
printf '%s\n' "$UNMARKED_PID" > "$CASE_OWNER"
printf '1\n' > "$CASE_STATE/stop-comes-back-once"
printf '%s\n' "$UNMARKED_PID" > "$CASE_STATE/comes-back-owner"
guard
expect_code 0 "$GUARD_RC" "the guard did not re-judge a server that came up under the start lock with the same socket owner"
assert_contains "$GUARD_OUT" "came up under the start lock" "the guard did not report the server that won the start lock"
assert_contains "$GUARD_OUT" "did not stop; re-running the ownership decision" \
  "the start-lock verdict alone did not send the guard back to the ownership decision"
[ "$(grep -c "^server stop --session $SESSION$" "$CASE_LOG")" = 2 ] || fail "the guard did not take the start-lock winner over"
[ "$(grep -c "^server --session $SESSION$" "$CASE_LOG")" = 1 ] || fail "the guard did not start exactly one server after re-judging"
pass "a server that wins the start lock during a takeover gets a fresh ownership decision"

# A reconnecting SSH attach replaces the stopped server before the re-check.
new_case running
printf '%s\n' "$UNMARKED_PID" > "$CASE_OWNER"
printf '%s\n' "$SSH_PID" > "$CASE_STATE/stop-replaced-by"
guard
expect_code 0 "$GUARD_RC" "the guard did not take over the server that replaced the stopped one"
assert_contains "$GUARD_OUT" "did not stop; re-running the ownership decision" "the guard did not notice the replaced socket owner"
assert_contains "$GUARD_OUT" "pid $SSH_PID born outside the Aqua login session (ssh)" "the guard did not judge the replacing server"
[ "$(grep -c "^server stop --session $SESSION$" "$CASE_LOG")" = 2 ] || fail "the guard did not take the replacing server over"
[ "$(grep -c "^server --session $SESSION$" "$CASE_LOG")" = 1 ] || fail "the guard did not start exactly one server after taking the replacement over"
pass "a foreign server that replaces the stopped one between stop and re-check is taken over"

# --- the release wait is polled, not assumed ---------------------------------

new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
printf '3\n' > "$CASE_STATE/stop-releases-after"
guard
expect_code 0 "$GUARD_RC" "the guard gave up on a server that released its socket after a few polls"
assert_started "the guard did not start after the delayed release"
assert_contains "$GUARD_OUT" 'released its socket after' "the guard did not report the observed release"
[ "$(grep -c "^status --json --session $SESSION$" "$CASE_LOG")" -ge 4 ] \
  || fail "the guard did not keep polling the session status until the socket was released"
pass "the guard starts as soon as the foreign server releases the socket"

# --- a failed status or an unproven stop never starts a second server --------

new_case running
printf '%s\n' "$LAUNCHD_PID" > "$CASE_OWNER"
load_job gui dev.firstmate.herdr.fm-remote "$LAUNCHD_PID"
printf '2\n' > "$CASE_STATE/status-fail-count"
guard
expect_code 0 "$GUARD_RC" "the guard did not settle on the live owner once status answered"
assert_not_started "a failed status started a second server beside the live one"
assert_contains "$GUARD_OUT" "herdr status failed; waiting and re-checking" "the guard did not say why it waited"
[ "$(grep -c 'herdr status failed' <<<"$GUARD_OUT")" = 1 ] || fail "the guard repeated an unchanged wait reason"
pass "a failed status while the old server is alive waits and starts nothing"

live_twin
new_case stopped
guard_bg
wait_for_output "server process and socket absence is unproven; waiting"
assert_not_started "a stopped status started a second server beside a live server process"
kill "$TWIN_PID" 2>/dev/null || true
wait "$TWIN_PID" 2>/dev/null || true
set +e
wait "$GUARD_PID"
rc=$?
set -e
expect_code 0 "$rc" "the guard failed after the old server process exited"
assert_started "the guard did not start once the old server process was gone"
[ "$(grep -c "^server --session $SESSION$" "$CASE_LOG")" = 1 ] || fail "the guard started more than one server"
pass "a stopped status starts only after the old server process is proven gone"

new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
printf 'always\n' > "$CASE_STATE/stop-fails"
guard_bg
assert_still_waiting "$UNRELEASED_NOTICE" "a failed server stop with failing status"
stop_guard
assert_contains "$(cat "$CASE_STATE/guard.out")" "herdr status failed; waiting and re-checking" "the takeover did not say why it waited"
pass "a failed takeover stop with failing status keeps waiting and starts no second server"

live_twin
new_case running
printf '%s\n' "$SSH_PID" > "$CASE_OWNER"
touch "$CASE_STATE/stop-fails-stopped"
guard_bg
assert_still_waiting "$UNRELEASED_NOTICE" "a failed takeover stop beside the live server process"
assert_contains "$(cat "$CASE_STATE/guard.out")" "server process and socket absence is unproven" "the takeover did not report the unproven stop"
kill "$TWIN_PID" 2>/dev/null || true
wait "$TWIN_PID" 2>/dev/null || true
set +e
wait "$GUARD_PID"
rc=$?
set -e
expect_code 0 "$rc" "the guard failed after the old server process exited"
[ "$(grep -c "^server --session $SESSION$" "$CASE_LOG")" = 1 ] || fail "the takeover did not start exactly one server once the old process was gone"
pass "a failed takeover stop whose status says stopped waits for the old process, then starts one server"

# --- usage errors never touch a server ---------------------------------------

new_case running
set +e
env -i PATH="$CASE_PATH" "$GUARD" "$FAKE/herdr" >/dev/null 2>&1
rc=$?
set -e
expect_code 2 "$rc" "a missing session argument was not a usage error"
set +e
env -i PATH="$CASE_PATH" "$GUARD" "$TMP_ROOT/no-such-herdr" "$SESSION" >/dev/null 2>&1
rc=$?
set -e
expect_code 1 "$rc" "a non-executable herdr path was not refused"
[ ! -s "$CASE_LOG" ] || fail "a refused invocation still called herdr"
pass "argument errors are refused before any herdr call"
