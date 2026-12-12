# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-dsh-spawn.test.sh.

# A fake dsh-tui whose successful version probe advertises a different release
# and, when launched, records the environment, arguments, and git
# identity the worker would see. A fake dsh answers the CLI version.
make_fake_dsh() {  # <fakebin>
  cat > "$1/dsh-tui" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = version ]; then
  printf '@deepseek-harness-tui/dsh-tui 99.1.0 (launcher)\nprofile: 99.1.0  fake\n'
  exit 0
fi
# Like the real launcher, require its CLI through the worker's search path.
dsh --version >/dev/null || exit 1
# The recorder reads its output paths beside itself: the launch boundary
# keeps no test-only pane variable.
log=/dev/null repo=
record="${BASH_SOURCE[0]%/*}/dsh-record"
[ ! -f "$record" ] || { IFS= read -r log; IFS= read -r repo; } < "$record"
env > "$log"
printf '%s\n' "$@" > "$log.args"
# The environment as launched, and as the real dsh hands it to its tools: dsh's subprocess scrub
# (@deepseek-ai/dsh-subprocess, scrubbedParentEnv) drops every name matching /KEY|PASSWORD|SECRET|TOKEN/i
# and every DSH_* name, so a numbered GIT_CONFIG_KEY_n never reaches a tool while GIT_CONFIG_COUNT and
# GIT_CONFIG_VALUE_n do.
env -0 > "$log.env0"
env -0 | while IFS= read -r -d '' entry; do
  name=${entry%%=*}
  case "$(printf '%s' "$name" | tr '[:lower:]' '[:upper:]')" in
    *KEY* | *PASSWORD* | *SECRET* | *TOKEN* | DSH_*) continue ;;
  esac
  printf '%s\0' "$entry"
done > "$log.env0.scrubbed"
if [ -n "$repo" ]; then
  git -C "$repo" commit --allow-empty -q --no-verify -m probe
  git -C "$repo" log -1 --format=%ae > "$log.author"
  git -C "$repo" config --get core.hooksPath > "$log.hooks"
  git -C "$repo" hook list commit-msg > "$log.hooklist" 2>&1
fi
exit 0
SH
  cat > "$1/dsh" <<'SH'
#!/usr/bin/env bash
printf '99.2.0\n'
SH
  chmod +x "$1/dsh-tui" "$1/dsh"
}

# The spawn admits a screen only while this launch's own dsh-tui launcher is
# alive: a process shaped like `node .../dsh-tui --patch <launch patch>`. The
# fake is the real Python interpreter reached through a symlink named `node`,
# running a script named `dsh-tui` that sleeps, so ps shows that exact argv.
FAKE_DSH_DIR=$TMP_ROOT/fake-dsh
FAKE_DSH_PIDS=$TMP_ROOT/fake-dsh.pids
mkdir -p "$FAKE_DSH_DIR"
ln -s "$(python3 -c 'import os, sys; print(os.path.realpath(sys.executable))')" "$FAKE_DSH_DIR/node"
printf 'import sys, time\ntime.sleep(float(sys.argv[-1]))\n' > "$FAKE_DSH_DIR/dsh-tui"
: > "$FAKE_DSH_PIDS"
export FAKE_DSH_DIR FAKE_DSH_PIDS
start_fake_dsh() {  # <launch-patch>
  "$FAKE_DSH_DIR/node" "$FAKE_DSH_DIR/dsh-tui" --patch "$1" 60 >/dev/null 2>&1 &
  printf '%s\n' "$!" >> "$FAKE_DSH_PIDS"
}
stop_fake_dsh() {
  local pid
  while IFS= read -r pid; do
    [ -n "$pid" ] && kill -CONT "$pid" 2>/dev/null && kill "$pid" 2>/dev/null
  done < "$FAKE_DSH_PIDS"
  : > "$FAKE_DSH_PIDS"
}
trap 'stop_fake_dsh; fm_test_cleanup' EXIT

# A session-log writer standing in for the TUI: once the launch command has been
# sent it records the opening turn in the bound launch store, which is the
# start proof the spawn waits for, and starts the fake launcher for that
# launch's patch unless FM_FAKE_DSH_DEAD is set.
cat > "$TMP_ROOT/dsh-session-writer.py" <<'PY'
import json
import os
import sys
import time
import uuid
from pathlib import Path

state, task, launch = sys.argv[1:]
binding = Path(state) / f"{task}.dsh-session"
# No deadline: the caller kills this writer once its spawn returns, and the
# writer stops by itself if that caller is gone.
parent = os.getppid()
def wait_for(ready):
    while not ready():
        if os.getppid() != parent:
            sys.exit(1)
        time.sleep(0.02)
wait_for(lambda: binding.exists() and os.path.exists(launch) and os.path.getsize(launch) > 0)
bound = json.loads(binding.read_text())
# FM_FAKE_DSH_MODE shapes that process: live (default); dead (none);
# impostor (a non-dsh process carrying the patch); other-patch (a dsh launcher
# for another launch); stopped (this launch's launcher, parked by SIGSTOP).
mode = os.environ.get("FM_FAKE_DSH_MODE", "live")
if mode != "dead":
    import signal, subprocess
    fake = Path(os.environ["FAKE_DSH_DIR"])
    patch = str(Path(bound["root"]) / "launch.yml")
    argv = {"impostor": [sys.executable, str(fake / "dsh-tui"), "--patch", patch, "60"],
            "other-patch": [str(fake / "node"), str(fake / "dsh-tui"), "--patch", patch + ".other", "60"]
            }.get(mode, [str(fake / "node"), str(fake / "dsh-tui"), "--patch", patch, "60"])
    child = subprocess.Popen(argv, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
    if mode == "stopped":
        os.kill(child.pid, signal.SIGSTOP)
    with open(os.environ["FAKE_DSH_PIDS"], "a") as pids:
        pids.write(f"{child.pid}\n")
store = Path(bound["root"]) / "dsh" / "sessions" / "workspace" / "session"
store.mkdir(parents=True, exist_ok=True)
header = {"type": "session", "version": 4, "id": str(uuid.uuid4()), "cwd": bound["cwd"], "delegationDepth": 0}
# FM_FAKE_DSH_EVENTS names a file of recorded turn events to replay instead.
events = Path(os.environ["FM_FAKE_DSH_EVENTS"]).read_text() if os.environ.get("FM_FAKE_DSH_EVENTS") \
    else json.dumps({"type": "turn/start", "seq": 1}) + "\n" + json.dumps({"type": "assistant/message", "seq": 2}) + "\n"
log = store / "session.v4.jsonl"
log.write_text(json.dumps(header) + "\n" + events)
# FM_FAKE_DSH_LATER is appended only once the spawn has provably polled the
# earlier events: FM_FAKE_DSH_SYNC_LOG gains a line each time the spawn's start
# loop sleeps between polls, and two new lines after the write mean at least one
# poll began after it. The marker <launch>.observed-busy records that.
if os.environ.get("FM_FAKE_DSH_LATER"):
    sync = Path(os.environ["FM_FAKE_DSH_SYNC_LOG"])
    def polls():
        return len(sync.read_text().splitlines()) if sync.exists() else 0
    first = polls()
    wait_for(lambda: polls() >= first + 2)
    Path(launch + ".observed-busy").write_text(f"{first} {polls()}\n")
    with log.open("a") as stream:
        stream.write(Path(os.environ["FM_FAKE_DSH_LATER"]).read_text())
PY

make_dsh_case() {  # <name> <id> [crew-harness]
  local name=$1 id=$2 crew=${3-omp}
  CASE_DIR="$TMP_ROOT/$name"
  HOME_DIR="$CASE_DIR/home"
  PROJ_DIR="$CASE_DIR/project"
  WT_DIR="$CASE_DIR/wt"
  LAUNCH_LOG="$CASE_DIR/launch.log"
  FAKEBIN_DIR=$(make_spawn_fakebin "$CASE_DIR/fake" claude omp)
  make_fake_dsh "$FAKEBIN_DIR"
  fm_test_spawn_home "$HOME_DIR" "$crew"
  fm_git_worktree "$PROJ_DIR" "$WT_DIR" "wt-$name"
  fm_test_spawn_brief "$HOME_DIR" "$id"
  : > "$LAUNCH_LOG"
  printf '%s\n' '  ╭──────────────────────────────╮' '  ⌸ ❯                          ⛶' '  ╰──────────────────────────────╯' > "$CASE_DIR/screen"
  # The installed profile prepare reads, and the credentials it copies.
  local installed="$HOME_DIR/user-home/.dsh"
  mkdir -p "$installed/profiles/dsh-tui/node_modules/@deepseek-harness-tui/dsh-tui"
  printf '{}\n' > "$installed/profiles/dsh-tui/package.json"
  printf '{"version":"99.1.0"}\n' > "$installed/profiles/dsh-tui/node_modules/@deepseek-harness-tui/dsh-tui/package.json"
  printf 'secret\n' > "$installed/.credentials.yaml"
  mkdir -p "$HOME_DIR/user-home/.config/gh"
  printf 'github.com:\n    user: fixture-operator\n' > "$HOME_DIR/user-home/.config/gh/hosts.yml"
}

# Spawn on the current case with the session writer running; echoes the output.
run_dsh_spawn() {  # <id> <spawn-args...>
  local id=$1 writer status out
  shift
  python3 "$TMP_ROOT/dsh-session-writer.py" "$HOME_DIR/state" "$id" "$LAUNCH_LOG" &
  writer=$!
  out=$(DSH_HOME='' FM_DSH_SOURCE_HOME='' FM_BACKEND=tmux FM_DSH_START_POLL_INTERVAL=${FM_DSH_START_POLL_INTERVAL:-0.05} FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_CAPTURE_FILE="${FM_FAKE_CAPTURE_FILE:-$CASE_DIR/screen}" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "${DSH_EXTRA_BIN:+$DSH_EXTRA_BIN:}$FAKEBIN_DIR" "$id" "$PROJ_DIR" "$@")
  status=$?
  kill "$writer" 2>/dev/null
  wait "$writer" 2>/dev/null
  stop_fake_dsh
  printf '%s' "$out"
  return "$status"
}
