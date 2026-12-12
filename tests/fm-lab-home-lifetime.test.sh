#!/usr/bin/env bash
# Behavior tests for the process lifetime of a lab home minted by
# bin/fm-lab-home.sh env: its teardown, and the abandonment of the process
# that minted it, must stop the lab's tmux servers and owned processes and
# nothing else.
#
# Contract (bin/fm-lab-home.sh header, "Process lifetime"):
#   Invariant: after the printed teardown line, or after the process that ran
#     the recipe's shell ends without teardown, the lab's tmux server, its pane
#     processes (including a dsh-style tree that ignores SIGHUP in its own
#     process group) and its keeper are gone; a process that is not the lab's
#     survives, even when its command line names the lab path or it runs its own
#     tmux server, and so does a Herdr lab server provisioned from outside the
#     lab root, even with the lab as FM_HOME.
#   Authority: the lab-home header and bin/fm-test-reap-orphans.sh's ownership
#     proof, which the lab's sweep must not loosen.
#   Boundary: the real entry points (env, the printed teardown line,
#     bin/fm-herdr-lab.sh provision) observed through the process table by pid
#     and birth identity.
# A stateful fake Herdr stands in for herdr: its server stays up, owns a pane
# process, and exits with it on session stop, as herdr 0.9.5 does.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

for tool in tmux python3 jq; do
  command -v "$tool" >/dev/null 2>&1 || { echo "skip: $tool not found"; exit 0; }
done

TMP_ROOT=$(fm_test_tmproot fm-lab-lifetime)
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
export FM_FAKE_HERDR_STATE="$TMP_ROOT/herdr-state"
export FM_HERDR_LAB_STATE_DIR="$TMP_ROOT/herdr-lab"
export FM_LAB_HOME_POLL_SECONDS=1
export PATH="$FAKEBIN:$PATH"
mkdir -p "$FM_FAKE_HERDR_STATE" "$FM_HERDR_LAB_STATE_DIR"
LABHOME="$ROOT/bin/fm-lab-home.sh"
HERDR_LAB="$ROOT/bin/fm-herdr-lab.sh"

cat > "$FAKEBIN/herdr" <<'SH'
#!/usr/bin/env bash
set -u
state=$FM_FAKE_HERDR_STATE
last=
previous=
for arg in "$@"; do
  [ "$arg" != -- ] || break
  previous=$last
  last=$arg
done
[ "$previous" = --session ] || { echo "fake herdr: missing --session" >&2; exit 90; }
session=$last
lab=absent
[ ! -f "$state/$session" ] || lab=$(cat "$state/$session")
default='{"default":true,"name":"default","running":true,"socket_path":"/fake/herdr.sock"}'
case "$1 ${2:-}" in
  "session list")
    case "$lab" in
      absent|deleted) printf '{"sessions":[%s]}\n' "$default" ;;
      running) printf '{"sessions":[%s,{"default":false,"name":"%s","running":true}]}\n' "$default" "$session" ;;
      *) printf '{"sessions":[%s,{"default":false,"name":"%s","running":false}]}\n' "$default" "$session" ;;
    esac
    ;;
  "server --session")
    printf 'running\n' > "$state/$session"
    sleep 3600 &
    pane=$!
    printf '%s %s\n' "$$" "$pane" > "$state/$session.pids"
    while [ "$(cat "$state/$session" 2>/dev/null)" = running ]; do sleep 0.1; done
    kill "$pane" 2>/dev/null
    ;;
  "status --json")
    if [ "$lab" = running ]; then echo '{"server":{"running":true}}'; else echo '{"server":{"running":false}}'; fi
    ;;
  "session stop") [ "$lab" = absent ] || printf 'stopped\n' > "$state/$session"; echo '{}' ;;
  "session delete") printf 'deleted\n' > "$state/$session"; echo '{}' ;;
  *) echo '{}' ;;
esac
SH
# A dsh-style worker: a launcher that leaves a long-lived child behind.
cat > "$FAKEBIN/dsh-tui" <<'SH'
#!/usr/bin/env bash
sleep 3600 &
printf '%s %s\n' "$$" "$!" > "$FM_LIFETIME_PIDS/dsh"
wait
SH
chmod +x "$FAKEBIN/herdr" "$FAKEBIN/dsh-tui"

# What a gate agent runs in its tool shell: mint the lab, start the primary's
# tmux server on the lab socket with the default socket name, launch a dsh-style
# worker that ignores SIGHUP in its own process group from a pane whose working
# directory is inside the lab, and provision a Herdr lab with the lab as FM_HOME.
cat > "$TMP_ROOT/scenario.sh" <<'SH'
set -u
out=$1
eval "$("$LABHOME" env 2>"$out/env.err")" || exit 1
printf '%s\n' "$FM_HOME" > "$out/lab"
printf '%s\n' "$TMUX_TMPDIR" > "$out/socket-dir"
mkdir -p "$FM_HOME/ophome/demo" "$FM_HOME/state/s1.dsh"
FM_LIFETIME_PIDS=$out tmux -f /dev/null new-session -d -s firstmate -c "$FM_HOME/ophome/demo" \
  -e FM_LIFETIME_PIDS="$out" \
  "python3 -I -c 'import os, signal, sys; signal.signal(signal.SIGHUP, signal.SIG_IGN); os.setpgid(0, 0); os.execvp(sys.argv[1], sys.argv[1:])' dsh-tui --patch \"\$PWD/../../state/s1.dsh/launch.yml\" & exec sleep 3600" \
  || exit 1
session=$("$HERDR_LAB" name lifetime) || exit 1
"$HERDR_LAB" provision "$session" || exit 1
printf '%s\n' "$session" > "$out/herdr-session"
: > "$out/ready"
SH

AGENTS=()
CONTROL_SOCKETS=()
READERS=()
cleanup_lifetime() {
  local pid socket session record label identity
  for pid in ${AGENTS[@]+"${AGENTS[@]}"}; do kill "$pid" 2>/dev/null || true; done
  for pid in ${READERS[@]+"${READERS[@]}"}; do
    pkill -P "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
  done
  for socket in ${CONTROL_SOCKETS[@]+"${CONTROL_SOCKETS[@]}"}; do tmux -S "$socket" kill-server >/dev/null 2>&1 || true; done
  for record in "$TMP_ROOT"/*/lab-pids "$TMP_ROOT"/*/control-pids; do
    [ -f "$record" ] || continue
    while IFS='|' read -r label pid identity; do
      ! same_process "$pid" "$identity" || kill -KILL "$pid" 2>/dev/null || true
    done < "$record"
  done
  for record in "$TMP_ROOT"/*/herdr-session; do
    [ -f "$record" ] || continue
    session=$(cat "$record")
    "$HERDR_LAB" teardown "$session" >/dev/null 2>&1 || true
  done
  for record in "$TMP_ROOT"/*/socket-dir; do
    [ -f "$record" ] || continue
    for socket in "$(cat "$record")"/tmux-*/*; do
      [ -S "$socket" ] && tmux -S "$socket" kill-server >/dev/null 2>&1 || true
    done
  done
  fm_test_cleanup
}
trap cleanup_lifetime EXIT

# Tracked processes: "<label>|<pid>|<identity>" lines in one file per scenario.
track() { # <file> <label> <pid>
  local identity
  identity=$(fm_test_pid_identity "$3") || fail "cannot read the identity of $2 (pid $3)"
  printf '%s|%s|%s\n' "$2" "$3" "$identity" >> "$1"
}
same_process() { # <pid> <identity>
  local current
  kill -0 "$1" 2>/dev/null || return 1
  current=$(fm_test_pid_identity "$1" 2>/dev/null) || return 1
  [ "$current" = "$2" ]
}
assert_all_alive() { # <file> <context>
  local label pid identity
  while IFS='|' read -r label pid identity; do
    same_process "$pid" "$identity" || fail "$2: $label (pid $pid) is not running"
  done < "$1"
}
assert_all_gone() { # <file> <context>
  local label pid identity waited=0 left
  while :; do
    left=
    while IFS='|' read -r label pid identity; do
      ! same_process "$pid" "$identity" || left+=" $label(pid $pid)"
    done < "$1"
    [ -n "$left" ] || return 0
    [ "$waited" -lt 150 ] || fail "$2: still running:$left"
    sleep 0.2
    waited=$((waited + 1))
  done
}
wait_file() { # <path>
  local waited=0
  while [ ! -e "$1" ] && [ "$waited" -lt 150 ]; do sleep 0.2; waited=$((waited + 1)); done
  [ -e "$1" ]
}

# start_lab <name>: run the scenario under a stand-in agent process and track
# every process it leaves; echoes the scenario directory.
start_lab() {
  local out="$TMP_ROOT/$1" agent socket_dir sock lab session line
  mkdir -p "$out"
  LABHOME=$LABHOME HERDR_LAB=$HERDR_LAB TMPDIR="$out/tmp" \
    python3 -I -c 'import subprocess, sys, time; subprocess.run(["bash"] + sys.argv[1:]); time.sleep(3600)' \
    "$TMP_ROOT/scenario.sh" "$out" >/dev/null 2>"$out/agent.err" &
  agent=$!
  printf '%s\n' "$agent" > "$out/agent"
  mkdir -p "$out/tmp"
  wait_file "$out/ready" || fail "$1: the lab scenario did not finish: $(cat "$out/env.err" "$out/agent.err" 2>/dev/null)"
  wait_file "$out/dsh" || fail "$1: the dsh-style worker did not start"
  lab=$(cat "$out/lab")
  socket_dir=$(cat "$out/socket-dir")
  session=$(cat "$out/herdr-session")
  # The keeper exists only with the lifetime fix; the other four exist either way.
  [ ! -f "$lab/state/.fm-lab-keeper" ] || track "$out/lab-pids" keeper "$(sed -n 's/^keeper_pid=//p' "$lab/state/.fm-lab-keeper")"
  for sock in "$socket_dir"/tmux-*/*; do
    track "$out/lab-pids" tmux-server "$(tmux -S "$sock" display-message -p '#{pid}')"
    track "$out/lab-pids" tmux-pane "$(tmux -S "$sock" list-panes -a -F '#{pane_pid}' | head -n 1)"
  done
  read -r line < "$out/dsh"
  track "$out/lab-pids" dsh-worker "${line%% *}"
  track "$out/lab-pids" dsh-child "${line##* }"
  wait_file "$FM_FAKE_HERDR_STATE/$session.pids" || fail "$1: the Herdr lab server did not start"
  read -r line < "$FM_FAKE_HERDR_STATE/$session.pids"
  track "$out/herdr-pids" herdr-server "${line%% *}"
  track "$out/herdr-pids" herdr-pane "${line##* }"
  [ "$(wc -l < "$out/lab-pids")" -ge 4 ] || fail "$1: expected at least 4 lab processes, tracked: $(cat "$out/lab-pids")"
  printf '%s\n' "$out"
}

# start_controls <dir> <lab>: processes that are not the lab's.
start_controls() {
  local out=$1 lab=$2 pid
  # A reader whose command line names the lab, under a live parent.
  bash -c 'sleep 3600; :' reader "$lab/.fm-lab-home" 2>/dev/null &
  READERS+=("$!")
  track "$out/control-pids" lab-path-reader "$!"
  # A detached process with no tie to the lab.
  mkdir -p "$out/elsewhere"
  pid=$(cd "$out/elsewhere" && python3 -I -c 'import os, sys
if os.fork():
    sys.exit(0)
os.setsid()
print(os.getpid(), flush=True)
os.close(1)
os.execvp("sleep", ["sleep", "3600"])')
  track "$out/control-pids" detached-unrelated "$pid"
  # Another tmux server, on a socket outside the lab's private directory.
  tmux -S "$out/control.sock" -f /dev/null new-session -d -s control 'sleep 3600' || fail "control tmux did not start"
  CONTROL_SOCKETS+=("$out/control.sock")
  track "$out/control-pids" other-tmux-server "$(tmux -S "$out/control.sock" display-message -p '#{pid}')"
}

test_teardown_stops_the_lab() {
  local out lab socket_dir teardown
  out=$(start_lab teardown) || exit 1
  AGENTS+=("$(cat "$out/agent")")
  lab=$(cat "$out/lab")
  socket_dir=$(cat "$out/socket-dir")
  start_controls "$out" "$lab"
  teardown=$(sed -n 's/^fm-lab-home: teardown: //p' "$out/env.err")
  [ -n "$teardown" ] || fail "teardown: env printed no teardown line"
  (cd / && eval "$teardown") || fail "teardown: the printed teardown line failed: $teardown"
  assert_all_gone "$out/lab-pids" "teardown: a lab process survived the printed teardown line"
  [ ! -e "$socket_dir" ] || fail "teardown: the private socket directory remains"
  [ ! -e "$lab" ] || fail "teardown: the lab home remains"
  assert_all_alive "$out/control-pids" "teardown: a process that is not the lab's was stopped"
  assert_all_alive "$out/herdr-pids" "teardown: a Herdr session its owner did not stop was stopped"
  pass "fm-lab-home: the printed teardown line stops the lab's tmux, dsh-style and keeper processes and leaves Herdr sessions and others running"
}

test_abandoned_lab_is_stopped() {
  local out lab socket_dir agent reaper_out
  out=$(start_lab abandoned) || exit 1
  lab=$(cat "$out/lab")
  socket_dir=$(cat "$out/socket-dir")
  agent=$(cat "$out/agent")
  AGENTS+=("$agent")
  start_controls "$out" "$lab"
  # While the process that minted the lab lives, the lab is in use: neither its
  # keeper nor a reaper scan of the temp dir may stop anything.
  sleep 3
  reaper_out=$("$ROOT/bin/fm-test-reap-orphans.sh" --tmpdir "$out/tmp" 2>&1) || fail "abandoned: reaper scan failed: $reaper_out"
  [ -z "$reaper_out" ] || fail "abandoned: a reaper scan stopped a live lab's process: $reaper_out"
  assert_all_alive "$out/lab-pids" "abandoned: a live lab lost a process before its owner ended"
  kill -KILL "$agent" || fail "abandoned: cannot end the stand-in agent"
  wait "$agent" 2>/dev/null || true
  assert_all_gone "$out/lab-pids" "abandoned: a lab process survived the end of its owner"
  [ ! -e "$socket_dir" ] || fail "abandoned: the private socket directory remains"
  [ ! -e "$lab" ] || fail "abandoned: the abandoned lab home remains"
  assert_all_alive "$out/control-pids" "abandoned: a process that is not the lab's was stopped"
  assert_all_alive "$out/herdr-pids" "abandoned: a Herdr session its owner did not stop was stopped"
  pass "fm-lab-home: when the process that minted a lab ends without teardown, its keeper stops the lab's processes and nothing else"
}

# An agent that deletes the lab home with plain rm -rf, skipping teardown, still
# loses its tmux server: the keeper stops the servers in the private socket
# directory, which lives outside the home.
test_removed_lab_stops_its_tmux() {
  local out lab socket_dir label pid identity
  out=$(start_lab removed) || exit 1
  AGENTS+=("$(cat "$out/agent")")
  lab=$(cat "$out/lab")
  socket_dir=$(cat "$out/socket-dir")
  grep -E '^(keeper|tmux-server)\|' "$out/lab-pids" > "$out/tmux-pids"
  [ "$(wc -l < "$out/tmux-pids")" -eq 2 ] || fail "removed: expected the keeper and the tmux server to be tracked"
  chmod -R u+w "$lab"
  rm -rf "$lab" || fail "removed: cannot remove the lab home"
  assert_all_gone "$out/tmux-pids" "removed: the lab's tmux server or keeper survived removal of the lab home"
  [ ! -e "$socket_dir" ] || fail "removed: the private socket directory remains"
  while IFS='|' read -r label pid identity; do
    ! same_process "$pid" "$identity" || kill -KILL "$pid" 2>/dev/null || true
  done < "$out/lab-pids"
  pass "fm-lab-home: a lab home removed without teardown still loses its tmux server"
}

# A sweep that cannot read the process list proves nothing was reaped, so
# teardown must fail and keep what attributes the lab, whether the caller owns
# the lab or its owner has ended.
test_failed_sweep_keeps_the_lab() {
  local out="$TMP_ROOT/sweep" form lab socket_dir
  mkdir -p "$out/bin"
  cat > "$out/bin/ps" <<'SH'
#!/usr/bin/env bash
for arg in "$@"; do [ "$arg" != -U ] || exit 1; done
exec /bin/ps "$@"
SH
  chmod +x "$out/bin/ps"
  for form in caller-owned owner-ended; do
    if [ "$form" = caller-owned ]; then
      "$LABHOME" create "$out/$form" > "$out/$form.path" || fail "sweep $form: create failed"
    else
      bash -c '"$1" create "$2"; :' owner "$LABHOME" "$out/$form" > "$out/$form.path" || fail "sweep $form: create failed"
    fi
    lab=$(cat "$out/$form.path")
    socket_dir=$("$LABHOME" tmux-dir "$lab") || fail "sweep $form: tmux-dir failed"
    ! PATH="$out/bin:$PATH" "$LABHOME" teardown "$lab" 2>"$out/$form.err" \
      || fail "sweep $form: teardown succeeded although the sweep failed"
    [ -f "$lab/.fm-lab-home" ] && [ -d "$socket_dir" ] && [ -f "$lab/state/.fm-lab-tmux-dir" ] \
      || fail "sweep $form: a failed sweep dropped the lab's ownership evidence: $(cat "$out/$form.err")"
    "$LABHOME" teardown "$lab" || fail "sweep $form: the retried teardown failed"
    [ ! -e "$socket_dir" ] || fail "sweep $form: the private socket directory remains"
  done
  pass "fm-lab-home: a failed ownership sweep fails teardown and keeps the lab's ownership evidence"
}

# A lab the ownership proof does not admit is not swept: one whose owner still
# lives outside the caller's ancestry, or whose marker names no owner.
test_unproven_sweep_keeps_the_lab() {
  local out="$TMP_ROOT/unproven" form lab socket_dir owner
  mkdir -p "$out"
  for form in live-owner no-owner; do
    owner=
    if [ "$form" = live-owner ]; then
      python3 -I -c 'import subprocess, sys, time
with open(sys.argv[3], "w") as path:
    subprocess.run([sys.argv[1], "create", sys.argv[2]], stdout=path, check=True)
open(sys.argv[3] + ".done", "w").close()
time.sleep(3600)' "$LABHOME" "$out/$form" "$out/$form.path" &
      owner=$!
      AGENTS+=("$owner")
      wait_file "$out/$form.path.done" || fail "unproven $form: create failed"
      lab=$(cat "$out/$form.path")
    else
      lab=$("$LABHOME" create "$out/$form") || fail "unproven $form: create failed"
      printf 'fm-lab-home v1\n' > "$lab/.fm-lab-home"
    fi
    socket_dir=$("$LABHOME" tmux-dir "$lab") || fail "unproven $form: tmux-dir failed"
    ! "$LABHOME" teardown "$lab" 2>"$out/$form.err" \
      || fail "unproven $form: teardown succeeded although the lab was not swept"
    [ -f "$lab/.fm-lab-home" ] && [ -d "$socket_dir" ] && [ -f "$lab/state/.fm-lab-tmux-dir" ] \
      || fail "unproven $form: teardown dropped the lab's ownership evidence: $(cat "$out/$form.err")"
    if [ -n "$owner" ]; then
      kill "$owner" || fail "unproven $form: cannot end the stand-in owner"
      wait "$owner" 2>/dev/null || true
      "$LABHOME" teardown "$lab" || fail "unproven $form: teardown failed after the owner ended"
      [ ! -e "$socket_dir" ] || fail "unproven $form: the private socket directory remains"
    else
      rmdir "$socket_dir"
    fi
  done
  pass "fm-lab-home: teardown fails and keeps the lab's ownership evidence when the lab cannot be swept"
}

# While the tmux server of a removed lab cannot be confirmed stopped, its keeper
# keeps the socket directory, and a later poll stops the server.
test_removed_lab_retries_a_failed_tmux_stop() {
  local out="$TMP_ROOT/retry" real_tmux lab socket_dir keeper sock
  mkdir -p "$out/bin" "$out/tmp"
  real_tmux=$(command -v tmux)
  cat > "$out/bin/tmux" <<SH
#!/usr/bin/env bash
[ ! -e "$out/broken" ] || exit 7
exec "$real_tmux" "\$@"
SH
  chmod +x "$out/bin/tmux"
  PATH="$out/bin:$PATH" TMPDIR="$out/tmp" "$LABHOME" env > "$out/exports" 2>"$out/env.err" \
    || fail "retry: env failed: $(cat "$out/env.err")"
  lab=$(eval "$(cat "$out/exports")" && printf '%s' "$FM_HOME")
  socket_dir=$(eval "$(cat "$out/exports")" && printf '%s' "$TMUX_TMPDIR")
  printf '%s\n' "$socket_dir" > "$out/socket-dir"
  keeper=$(sed -n 's/^keeper_pid=//p' "$lab/state/.fm-lab-keeper")
  track "$out/lab-pids" keeper "$keeper"
  env -u TMUX TMUX_TMPDIR="$socket_dir" "$real_tmux" -f /dev/null new-session -d -s firstmate 'sleep 3600' \
    || fail "retry: tmux did not start"
  for sock in "$socket_dir"/tmux-*/*; do
    track "$out/lab-pids" tmux-server "$("$real_tmux" -S "$sock" display-message -p '#{pid}')"
  done
  : > "$out/broken"
  rm -rf "$lab" || fail "retry: cannot remove the lab home"
  sleep 8
  assert_all_alive "$out/lab-pids" "retry: the keeper or server ended while the stop was failing"
  [ -d "$socket_dir" ] || fail "retry: the socket directory was removed before the server was confirmed gone"
  rm -f "$out/broken"
  assert_all_gone "$out/lab-pids" "retry: a later poll did not stop the server and end the keeper"
  [ ! -e "$socket_dir" ] || fail "retry: the private socket directory remains"
  pass "fm-lab-home: a removed lab whose tmux stop fails keeps its socket directory until a later poll stops the server"
}

test_failed_sweep_keeps_the_lab
test_unproven_sweep_keeps_the_lab
test_teardown_stops_the_lab
test_abandoned_lab_is_stopped
test_removed_lab_stops_its_tmux
test_removed_lab_retries_a_failed_tmux_stop
