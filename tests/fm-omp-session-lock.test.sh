#!/usr/bin/env bash
# tests/fm-omp-session-lock.test.sh - omp session-lock harness identity
# (bun-installed omp and omp daemon worker exclusion).
# shellcheck disable=SC2016 # single quotes are deliberate: $FM_HOME and $$ expand inside fixture children
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-omp-session-lock)
fm_git_identity fmtest fmtest@example.invalid

LIB="$ROOT/bin/fm-session-lock-lib.sh"

FAKEBIN=$(fm_fakebin "$TMP_ROOT/harness-bin")
ln -s /bin/bash "$FAKEBIN/omp"
NAMED_OMP="$FAKEBIN/omp"

lib_eval() {  # <fakebin> <expression>
  local fakebin=$1 expr=$2
  local -a session_env=()
  [ -z "${FM_TEST_SESSION_ID:-}" ] || session_env+=("CLAUDE_CODE_SESSION_ID=$FM_TEST_SESSION_ID")
  [ -z "${FM_TEST_CLAUDE_PID:-}" ] || session_env+=("CLAUDE_PID=$FM_TEST_CLAUDE_PID")
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID ${session_env[@]+"${session_env[@]}"} \
    PATH="$fakebin:$PATH" bash -c "
    . \"\$0\"
    kill() { return \${FM_TEST_KILL_RC:-0}; }
    $expr
  " "$LIB"
}

test_bun_run_omp_is_identified_on_both_platforms() {
  local comm fakebin
  fakebin=$(fm_fakebin "$TMP_ROOT/bun-omp")
  # macOS reports the executable path in comm, procps on Linux the exec name.
  for comm in bun /Users/u/.bun/bin/bun /opt/homebrew/bin/bun; do
    lib_eval "$fakebin" "fm_harness_process_matches '$comm' 'bun /Users/u/.bun/bin/omp'" \
      || fail "$comm running the omp launcher must be identified"
    if lib_eval "$fakebin" "fm_harness_process_matches '$comm' 'bun /Users/u/.bun/bin/ompd'"; then
      fail "$comm running ompd was identified as a harness"
    fi
  done
  pass "session-lock: a bun-run omp script is identified under both platforms' comm reporting"
}

# omp's daemon broker (`omp __omp_worker_daemon_broker`) runs every bash call
# made with `name`, carries the bare name `omp`, and is shared by every omp in
# one project directory, so it outlives sessions and its parent is whichever
# omp started it. Recording it as the lock owner pinned a home's lock for days
# (omp 18.8.0-18.8.4). The table is: tool shell 900 -> broker 800 -> session 700.
test_omp_daemon_worker_is_never_the_session() {
  local dir fakebin got
  dir="$TMP_ROOT/omp-daemon-worker"
  fakebin=$(fm_fakebin "$dir")
  mkdir -p "$dir/state"
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
field= pid=
while [ "$#" -gt 0 ]; do
  case "$1" in
    -o) field=$2; shift 2 ;;
    -p) pid=$2; shift 2 ;;
    *) shift ;;
  esac
done
case "$pid:$field:${FM_TEST_OMP_SHAPE:-broker}" in
  800:comm=:*) printf '%s\n' /opt/homebrew/Cellar/omp/18.8.4/bin/omp ;;
  800:args=:*) printf '%s\n' '/opt/homebrew/Cellar/omp/18.8.4/bin/omp __omp_worker_daemon_broker' ;;
  800:ppid=:*) printf '%s\n' 700 ;;
  700:comm=:*) printf '%s\n' omp ;;
  700:args=:*) printf '%s\n' 'omp --resume 01a0d36d' ;;
  700:ppid=:*) printf '%s\n' 1 ;;
  *:comm=:*) printf '%s\n' bash ;;
  *:args=:*) printf '%s\n' 'bash /repo/bin/fm-lock.sh' ;;
  *:ppid=:broker) printf '%s\n' 800 ;;
  *:ppid=:direct) printf '%s\n' 700 ;;
esac
SH
  chmod +x "$fakebin/ps"

  # Non-vacuity: an ordinary tool call straight under the session resolves it.
  got=$(FM_TEST_OMP_SHAPE=direct lib_eval "$fakebin" 'fm_harness_ancestry_pid') \
    || fail "an omp session directly above the tool shell was not found"
  [ "$got" = 700 ] || fail "direct ancestry resolved '$got', expected the omp session pid 700"
  if FM_TEST_OMP_SHAPE=direct lib_eval "$fakebin" 'fm_harness_ancestry_under_omp_worker'; then
    fail "a direct tool call was reported as running under an omp daemon worker"
  fi

  # Under the broker the walk must stop with no verdict, not climb to 700: the
  # broker's parent is not necessarily the session that asked for the command.
  if got=$(lib_eval "$fakebin" 'fm_harness_ancestry_pid'); then
    fail "a broker-hosted command resolved harness pid '$got'; the walk must stop at the omp daemon worker"
  fi
  lib_eval "$fakebin" 'fm_harness_ancestry_under_omp_worker' \
    || fail "a broker-hosted command was not reported as running under an omp daemon worker"

  # A lock pinned to the broker is stale, so the next session can reclaim it.
  if lib_eval "$fakebin" 'fm_harness_pid_alive 800'; then
    fail "a live omp daemon broker was recognized as a harness"
  fi
  lib_eval "$fakebin" 'fm_harness_pid_alive 700' \
    || fail "a live omp session was not recognized as a harness"
  printf '800\n' > "$dir/state/.lock"
  got=$(lib_eval "$fakebin" "fm_session_lock_inspect '$dir/state'; printf '%s' \"\$FM_LOCK_INSPECT_STATE\"")
  [ "$got" != held ] || fail "a lock recorded with the omp daemon broker pid read as held"
  pass "session-lock: an omp daemon worker is never the session, and a lock pinned to one is stale"
}

# The same shape through the real bin/fm-lock.sh, in a real process tree. The
# fake worker is invoked exactly as omp starts one - `omp __omp_worker_daemon_broker`
# - by running a script of that name from its own directory. Under it the
# acquisition must fail and say why instead of recording the worker; the session
# acquiring directly must then reclaim a lock that a live worker pid pinned.
test_e2e_fm_lock_under_omp_daemon_worker() {
  local dir session_pid
  dir="$TMP_ROOT/e2e-omp-daemon-worker"
  mkdir -p "$dir/state" "$dir/worker"
  cat > "$dir/worker/__omp_worker_daemon_broker" <<'SH'
case "$WORKER_MODE" in
  lock)
    "$FM_LOCK" > "$FM_HOME/state/worker.out" 2>&1
    printf '%s\n' "$?" > "$FM_HOME/state/worker.rc"
    ;;
  hold) sleep 30 ;;
esac
SH
  cat > "$dir/session.sh" <<'SH'
cd "$FM_HOME/worker" || exit 1
WORKER_MODE=lock "$OMP" __omp_worker_daemon_broker
printf '%s\n' "$$" > "$FM_HOME/state/session-pid"
WORKER_MODE=hold "$OMP" __omp_worker_daemon_broker &
held=$!
printf '%s\n' "$held" > "$FM_HOME/state/.lock"
"$FM_LOCK" > "$FM_HOME/state/session.out" 2>&1
printf '%s\n' "$?" > "$FM_HOME/state/session.rc"
kill "$held" 2>/dev/null
SH
  env -u CLAUDE_CODE_SESSION_ID -u CLAUDE_PID \
    FM_HOME="$dir" FM_LOCK="$ROOT/bin/fm-lock.sh" OMP="$NAMED_OMP" \
    "$NAMED_OMP" "$dir/session.sh"
  expect_code 1 "$(tr -d '[:space:]' < "$dir/state/worker.rc")" \
    "fm-lock.sh under an omp daemon worker must refuse: $(cat "$dir/state/worker.out")"
  grep -q 'omp daemon worker' "$dir/state/worker.out" \
    || fail "the refusal does not name the omp daemon worker: $(cat "$dir/state/worker.out")"
  session_pid=$(tr -d '[:space:]' < "$dir/state/session-pid")
  expect_code 0 "$(tr -d '[:space:]' < "$dir/state/session.rc")" \
    "the session could not reclaim a lock pinned to a live omp daemon worker: $(cat "$dir/state/session.out")"
  [ "$(tr -d '[:space:]' < "$dir/state/.lock")" = "$session_pid" ] \
    || fail "the reclaimed lock names $(cat "$dir/state/.lock"), expected the omp session $session_pid"
  pass "session-lock e2e: fm-lock.sh refuses under an omp daemon worker and the session reclaims a worker-pinned lock"
}

test_bun_run_omp_is_identified_on_both_platforms
test_omp_daemon_worker_is_never_the_session
test_e2e_fm_lock_under_omp_daemon_worker
