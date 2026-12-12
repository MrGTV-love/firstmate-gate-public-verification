# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-merge-prune.test.sh: the fake pool,
# the stand-in tools and the scenario helpers. The suite sets TMP_ROOT, NOW,
# OLD, PR, BIN_DIR, WN, SCN_WHY and WORKER_PIDS before sourcing this file.

# --- the fake pool ------------------------------------------------------------

# make_world builds one isolated world and sets W, HOME_DIR, STATE, DATA, POOL,
# ORIGIN and COPY (the task's pool copy: <pool root>/pool1/1/repo, a linked
# worktree of the task's project, the clone $W/project, with the pool's
# treehouse-state.json at <pool root>/pool1). The project ignores .claude/
# unless IGNORE_CLAUDE=0 is set, which leaves a clone under .claude/worktrees
# visible to `git status` as an untracked directory.
make_world() {
  local seed
  WN=$((WN + 1))
  W="$TMP_ROOT/w$WN"
  HOME_DIR="$W/home"
  STATE="$HOME_DIR/state"
  DATA="$HOME_DIR/data"
  POOL="$W/th"
  ORIGIN="$W/origin.git"
  COPY="$POOL/pool1/1/repo"
  mkdir -p "$STATE" "$DATA" "$HOME_DIR/config" "$POOL/pool1/1" "$W/bin" "$W/fakehome"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$HOME_DIR/.tasks.toml"
  git init -q --bare "$ORIGIN"
  git -C "$ORIGIN" symbolic-ref HEAD refs/heads/main
  seed="$W/seed"
  git clone -q "$ORIGIN" "$seed" 2>/dev/null
  git -C "$seed" checkout -q -b main
  printf '%s\n' '.venv/' 'node_modules/' '__pycache__/' '.DS_Store' '.tac/' '.mypy_cache/' '*.local' > "$seed/.gitignore"
  [ "${IGNORE_CLAUDE:-1}" = 0 ] || printf '%s\n' '.claude/' >> "$seed/.gitignore"
  printf 'readme\n' > "$seed/README.md"
  git -C "$seed" add -A
  git -C "$seed" commit -q -m base
  git -C "$seed" push -q origin main
  rm -rf "$seed"
  git clone -q "$ORIGIN" "$W/project" 2>/dev/null
  git -C "$W/project" worktree add -q -b fm/t1 "$COPY" origin/main
  printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"t1"}]}\n' "$COPY" > "$POOL/pool1/treehouse-state.json"
  printf 'work\n' > "$COPY/work.txt"
  git -C "$COPY" add work.txt
  git -C "$COPY" commit -q -m "task work"
  git -C "$COPY" push -q origin fm/t1
  squash_merge_into_main "$COPY"
  install_stubs
  mk_task t1 "$COPY"
}

# The task's PR is squash-merged: origin/main gets one new commit with exactly
# the tree of <copy>'s HEAD, which is not a commit of the task's branch.
squash_merge_into_main() {  # <copy>
  local squash
  squash=$(git -C "$1" commit-tree 'HEAD^{tree}' -p "$(git -C "$1" rev-parse origin/main)" -m "task work (#7)")
  git -C "$1" push -q origin "$squash:refs/heads/main"
  git -C "$1" fetch -q origin
}

install_stubs() {
  cat > "$W/bin/treehouse" <<'SH'
#!/usr/bin/env bash
# Stand-in for treehouse. It accepts exactly the call the reaper makes and
# removes the fake directory; every other call is logged and refused. Like the
# real tool it refuses a copy that has a process working inside it and a leased
# slot that is not merged (th-gate).
printf '%s\n' "$*" >> "$TH_LOG"
if [ "${1:-}" = destroy ] && [ "$#" -eq 4 ] && [ "$3" = --include-leased ] && [ "$4" = --yes ]; then
  case "$2" in
    "$TREEHOUSE_ROOT"/*/*/*) ;;
    *) echo "stub treehouse: $2 is outside the fake pool" >&2; exit 3 ;;
  esac
  [ ! -s "$TH_FAIL" ] || { echo "stub treehouse: destroy refused" >&2; exit 4; }
  "$(dirname "$0")/th-gate" "$2" || exit 1
  "$(dirname "$0")/th-remove" "$2"
  exit 0
fi
echo "stub treehouse: unexpected arguments: $*" >&2
exit 9
SH
  cat > "$W/bin/th-remove" <<'SH'
#!/usr/bin/env bash
# Removes a destroyed slot the way `treehouse destroy` does: the directory and
# the project's registration of that linked worktree.
common=$(git -C "$1" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) || common=
rm -rf "$1"
[ -z "$common" ] || git --git-dir="$common" worktree prune 2>/dev/null || true
exit 0
SH
  cat > "$W/bin/th-gate" <<'SH'
#!/usr/bin/env bash
# What the real `treehouse destroy <slot> --include-leased --yes` checks before
# it removes a leased slot, in the real tool's words: a process with its working
# directory inside the slot (the system lsof, not a fixture's; a process that
# only has a file open there does not block it), a dirty slot (any line of
# `git status --porcelain`, a nested clone's untracked directory included), and
# work that is not merged. A slot counts as merged when its HEAD is on
# origin/main or its tree is exactly origin/main's tree (a squash merge).
copy=$1
inuse=$(command -p lsof -a -d cwd +D "$copy" -t 2>/dev/null | sort -u | tr '\n' ' ')
if [ -n "${inuse// /}" ]; then
  echo "Skipped 1 worktree: [in-use:${inuse%% *}] $copy" >&2
  echo "did not destroy 1 (in-use); re-run with --include-in-use" >&2
  exit 1
fi
if [ -n "$(git -C "$copy" status --porcelain 2>/dev/null)" ]; then
  echo "Skipped 1 worktree: [leased,dirty] $copy re-run with --include-unlanded to include" >&2
  exit 1
fi
merged=0
if git -C "$copy" merge-base --is-ancestor HEAD origin/main 2>/dev/null; then
  merged=1
else
  head_tree=$(git -C "$copy" rev-parse 'HEAD^{tree}' 2>/dev/null) \
    && main_tree=$(git -C "$copy" rev-parse 'origin/main^{tree}' 2>/dev/null) \
    && [ "$head_tree" = "$main_tree" ] && merged=1
fi
if [ "$merged" != 1 ]; then
  echo "Skipped 1 worktree: [leased,unmerged] $copy" >&2
  echo "did not destroy 1 (leased); re-run with --include-unlanded" >&2
  exit 1
fi
exit 0
SH
  cat > "$W/bin/teardown-stub" <<'SH'
#!/usr/bin/env bash
# Stand-in for bin/fm-teardown.sh. Records how it was called, then behaves as
# the mode file says.
printf 'args=%s|admission=%s|prune=%s\n' "$*" "${FM_IDLE_REAP_ADMISSION:-}" "${FM_IDLE_REAP_MERGE_PRUNE:-}" >> "$STUB_LOG"
mode=$(cat "$STUB_MODE" 2>/dev/null || echo ok)
copy=$(sed -n 's/^worktree=//p' "$FM_STATE_OVERRIDE/$1.meta" 2>/dev/null)
# A completed teardown returns the slot the way `treehouse return` does: it
# releases the slot's lease in the pool's treehouse-state.json. A teardown that
# keeps the slot (shared with another task, or held for foreign copies) leaves
# the lease as it is (ok-keeps-lease).
release_lease() {
  local st="${copy%/*/*}/treehouse-state.json" tmp
  [ -n "$copy" ] && [ -f "$st" ] || return 0
  tmp=$(mktemp "$st.XXXXXX") && jq --arg p "$copy" '.worktrees |= map(if .path == $p then (.leased = false | del(.lease_holder)) else . end)' "$st" > "$tmp" && mv -f "$tmp" "$st"
}
done_ok() { [ "$mode" = ok-keeps-lease ] || release_lease; rm -f "$FM_STATE_OVERRIDE/$1.meta"; exit 0; }
case "$mode" in
  ok|ok-keeps-lease) rm -f "$FM_STATE_OVERRIDE/$1.status"; done_ok "$1" ;;
  flaky)
    n=$(cat "$STUB_COUNT" 2>/dev/null || echo 0)
    printf '%s\n' $((n + 1)) > "$STUB_COUNT"
    [ "$n" -ge 1 ] || exit 75
    done_ok "$1"
    ;;
  # Real teardown ends the agent working in the copy before it returns the slot.
  ok-ends-agents)
    for pid in $(command -p lsof -a -d cwd +D "$copy" -t 2>/dev/null | sort -u); do kill "$pid" 2>/dev/null; done
    for _ in 1 2 3 4 5 6 7 8 9 10; do
      [ -z "$(command -p lsof -a -d cwd +D "$copy" -t 2>/dev/null)" ] && break
      sleep 1
    done
    rm -f "$FM_STATE_OVERRIDE/$1.status"; done_ok "$1" ;;
  lock) exit 75 ;;
  lease) exit 6 ;;
  timeout) exit 124 ;;
  silent) exec sleep 30 ;;
  ineligible) echo "REFUSED: automatic reap ineligible: active: busy state busy" >&2; exit 1 ;;
  lifecycle) echo "error: another lifecycle action is already running for task $1; nothing was changed" >&2; exit 1 ;;
  pipeline) echo "REFUSED: no-mistakes run for $1 is still parked after axi abort" >&2; exit 1 ;;
  false-positive|ship-not-landed|closeout-own)
    # The two refusal classes that reach the fallback, in the words of
    # bin/fm-teardown.sh and bin/fm-teardown-nested-lib.sh; they stop once the
    # copy is gone.
    if [ -e "$copy" ]; then
      case "$mode" in
        false-positive) echo "REFUSED: Vernant's closeout driver did not release foreign copy $copy/.claude/worktrees/n1 (exit 1): exact tree not covered by the merged PR" >&2 ;;
        closeout-own) echo "REFUSED: Vernant's closeout driver did not release own nested copy $copy/.claude/worktrees/n1 (exit 1): exact tree not covered by the merged PR" >&2 ;;
        ship-not-landed)
          echo "REFUSED: the ship deliverable is not landed; a pushed branch alone is not completion." >&2
          echo "Land its PR, or get the captain's own words to drop it and pass --force --drop-file." >&2
          ;;
      esac
      exit 1
    fi
    done_ok "$1"
    ;;
  # An orphan nested copy refused for a HEAD that is not proved landed: teardown
  # (bin/fm-teardown-nested-lib.sh teardown_foreign_copies_prove, then bin/
  # fm-teardown.sh require_registered_slot_copies) always prints both lines.
  foreign-head)
    echo "REFUSED: foreign copy $copy/.claude/worktrees/n1 stays in pool slot $copy: its HEAD 0123456789ab is not proved landed." >&2
    echo "REFUSED: pool slot $copy contains registered copy $copy/.claude/worktrees/n1 that is not one of task $1's proven copies; its record and lease must stay in place, even with --force." >&2
    exit 1
    ;;
  # Refusals that are not landing refusals, in the words of bin/fm-teardown.sh.
  leaked-worktree) echo "REFUSED: leaked worktree processes for $1 remain after 3 reap attempts; preserving the worktree/tasktmp for manual inspection or retry." >&2; exit 1 ;;
  leaked-tasktmp) echo "REFUSED: leaked tasktmp processes for $1 remain after 3 reap attempts; preserving the worktree/tasktmp for manual inspection or retry." >&2; exit 1 ;;
  launchd-loaded) echo "REFUSED: no-mistakes launch agent com.example.nm.$1 (rooted in $1's copy) is still loaded after launchctl bootout; preserving the worktree and /tmp/agent.plist." >&2; exit 1 ;;
  # The paths are relative to the copy: bin/fm-merge-prune.sh caps a recorded reason at 300
  # characters, and a long temp path (a native run keeps it on a cache volume) would push the
  # clause the case asserts past the cap and cut it.
  ownership-unproven) echo "REFUSED: process 4242 (identity unavailable) matched path ./.claude/worktrees/n1 beneath scan root ., whose ownership by $1 is not proven; preserving it and task $1 without signalling." >&2; exit 1 ;;
  unknown-new) echo "REFUSED: a refusal text that teardown did not have when this list was written" >&2; exit 1 ;;
  mixed)
    echo "REFUSED: the ship deliverable is not landed; a pushed branch alone is not completion." >&2
    echo "REFUSED: leaked worktree processes for $1 remain after 3 reap attempts; preserving the worktree/tasktmp for manual inspection or retry." >&2
    exit 1
    ;;
esac
SH
  cat > "$W/bin/control-stub" <<'SH'
#!/usr/bin/env bash
# Stand-in for bin/fm-control.sh exit: stops the finished worker's session. Like
# the real verb it leaves the terminal pane open, records the deliberate exit in
# state/<id>.control-exit and retires the busy record (the real retire). When
# STOP_FAIL_FILE has content the agent is reported as not stopped and nothing
# changes. When STEAL_FILE names a task, a launch for that task takes the slot
# the stopped worker freed.
printf '%s\n' "$*" >> "$CONTROL_LOG"
[ ! -s "$STOP_FAIL_FILE" ] || exit 1
if [ -s "$WORKER_PID_FILE" ]; then
  kill "$(cat "$WORKER_PID_FILE")" 2>/dev/null || true
fi
gen=$(cat "$FM_STATE_OVERRIDE/$1.busy-gen" 2>/dev/null || true)
printf 'gen=%s\n' "${gen:--}" > "$FM_STATE_OVERRIDE/$1.control-exit"
[ -z "$gen" ] || "$BUSY_EVENT_BIN" retire "$FM_STATE_OVERRIDE" "$1" --gen "$gen" >/dev/null 2>&1
if [ -s "$STEAL_FILE" ]; then
  printf 'task=%s\nhome=/elsewhere\n' "$(cat "$STEAL_FILE")" > "$SLOT_MARKER"
fi
exit 0
SH
  cat > "$W/bin/tmux" <<'SH'
#!/usr/bin/env bash
# Stand-in for tmux: the pane's shell pid, its one-pane window fm-t1, and PANE_TAIL_FILE captures.
case "$*" in list-windows*'#{window_id}|#{window_name}'*) [ -s "$PANE_PID_FILE" ] && printf '@1|fm-t1\n' ;; list-windows*) [ -s "$PANE_PID_FILE" ] && printf 'fm-t1\n' ;;
  *'#{window_name}|#{pane_id}|#{pane_pid}'*) [ -s "$PANE_PID_FILE" ] && printf 'fm-t1|%%1|%s\n' "$(cat "$PANE_PID_FILE")" ;;
  *'#{pane_pid}'*) [ -s "$PANE_PID_FILE" ] && cat "$PANE_PID_FILE" ;;
  capture-pane*) [ -s "${PANE_TAIL_FILE:-}" ] && cat "$PANE_TAIL_FILE" ;;
esac
exit 0
SH
  cat > "$W/bin/herdr" <<'SH'
#!/usr/bin/env bash
# Stand-in for herdr: answers only `pane process-info` for pane t1.
case "$*" in
  "pane process-info --pane t1 "*)
    [ -s "$PANE_PID_FILE" ] || exit 1
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"t1","shell_pid":%s}}}\n' "$(cat "$PANE_PID_FILE")"
    ;;
  *) exit 1 ;;
esac
SH
  cat > "$W/bin/pane-idle" <<'SH'
#!/usr/bin/env bash
# An idle shell: blocked opening a FIFO nobody writes, so it has no child process.
read -r _ < "$1"
SH
  cat > "$W/bin/pane-returns-slot" <<'SH'
#!/usr/bin/env bash
# The idle `treehouse get` subshell of a pane. Like the real one it returns the
# slot to the pool when it ends: the slot is reset to a detached origin/main, so
# nothing is unmerged in it any more (th-gate counts it merged).
trap 'git -C "$2" checkout -q --detach origin/main; exit 0' HUP
read -r _ < "$1"
SH
  cat > "$W/bin/pane-stubborn" <<'SH'
#!/usr/bin/env bash
# An idle shell that ignores SIGHUP.
trap '' HUP
read -r _ < "$1"
SH
  cat > "$W/bin/pane-holder" <<'SH'
#!/usr/bin/env bash
# An idle shell that works elsewhere but holds a file of the copy open.
cd "$2" || exit 1
exec 3< "$1"
read -r _ < "$3"
SH
  cat > "$W/bin/pane-busy" <<'SH'
#!/usr/bin/env bash
# A shell running a job that works elsewhere: the job is its child process.
(cd / && exec sleep 300) &
wait
SH
  chmod +x "$W/bin/treehouse" "$W/bin/th-gate" "$W/bin/th-remove" "$W/bin/teardown-stub" "$W/bin/control-stub" "$W/bin/tmux" "$W/bin/herdr" \
    "$W/bin/pane-idle" "$W/bin/pane-returns-slot" "$W/bin/pane-busy" "$W/bin/pane-stubborn" "$W/bin/pane-holder"
  mkfifo "$W/hold"
  : > "$W/th.log"; : > "$W/stub.log"; : > "$W/control.log"; : > "$W/th.fail"
  printf 'false-positive\n' > "$W/stub.mode"
}

# mk_task <id> <copy>: a finished ship whose merge was verified, a day old.
mk_task() {
  local id=$1 copy=$2
  fm_write_meta "$STATE/$id.meta" "window=w:$id" "kind=ship" "harness=claude" "backend=herdr" \
    "worktree=$copy" "project=$W/project" "pr=$PR"
  printf 'done [at=%s]: PR %s checks green\n' "$OLD" "$PR" > "$STATE/$id.status"
  printf 'g1.1.1\n' > "$STATE/$id.busy-gen"
  printf 'v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=%s\n' "$NOW" > "$STATE/$id.busy-state"
  printf 'fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\nacme/widget\n7\n' > "$STATE/$id.pr-poll-merge-notified"
  chmod 0600 "$STATE/$id.pr-poll-merge-notified"
  fm_touch_epoch "$OLD" "$STATE/$id.pr-poll-merge-notified"
}

# prune <args...>: run the script under test (BIN_DIR) inside the current world.
prune() {
  HOME="$W/fakehome" FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$STATE" FM_DATA_OVERRIDE="$DATA" \
    TREEHOUSE_ROOT="$POOL" PATH="$W/bin:$PATH" \
    TH_LOG="$W/th.log" TH_FAIL="$W/th.fail" STUB_LOG="$W/stub.log" STUB_MODE="$W/stub.mode" \
    STUB_COUNT="$W/stub.count" CONTROL_LOG="$W/control.log" WORKER_PID_FILE="$W/worker.pid" \
    PANE_PID_FILE="$W/pane.pid" STEAL_FILE="$W/steal" SLOT_MARKER="$POOL/pool1/1/.fm-slot-owner" \
    STOP_FAIL_FILE="$W/stop-fail" BUSY_EVENT_BIN="$BIN_DIR/fm-busy-event.sh" \
    FM_MERGE_PRUNE_TEARDOWN_BIN="$W/bin/teardown-stub" FM_MERGE_PRUNE_CONTROL_BIN="$W/bin/control-stub" \
    FM_MERGE_PRUNE_EXIT_WAIT="${EXIT_WAIT:-0}" \
    "$BIN_DIR/fm-merge-prune.sh" "$@"
}

rec_field() {  # <id> <key>
  sed -n "s/^$2=//p" "$STATE/$1.merge-prune" 2>/dev/null | sed -n 1p
}

set_rec() {  # <id> <key> <value>
  local tmp="$STATE/.rec.tmp"
  sed "s/^$2=.*/$2=$3/" "$STATE/$1.merge-prune" > "$tmp" && mv -f "$tmp" "$STATE/$1.merge-prune"
}

wake_count() {
  local n
  n=$(grep -c 'merge-prune:t1' "$STATE/.wake-queue" 2>/dev/null) || n=0
  printf '%s' "$n"
}

stub_calls() { wc -l < "$W/stub.log" | tr -d ' '; }
destroy_calls() { grep -c '^destroy ' "$W/th.log" 2>/dev/null || true; }

# A process that works inside a directory, like a finished worker's session or a
# stray editor. The pid is recorded so the stub control can stop the worker.
start_inside() {  # <dir> <pidfile-or-empty>
  local pid
  (cd "$1" && exec sleep 300) &
  pid=$!
  WORKER_PIDS+=("$pid")
  [ -z "$2" ] || printf '%s\n' "$pid" > "$2"
}

# A stand-in terminal pane whose agent has exited, shaped like a real one: the
# pane's shell runs `treehouse get` (a stand-in named treehouse, working outside
# the copy), which starts <command...> with <dir> as its working directory, as
# the real one opens the slot's subshell, and stays its parent (PANE_CHILD). The
# pane process id is what tmux and herdr report as the pane's shell; the
# launcher ends when its child ends, and the pane stays open, an idle shell.
PANE_CHILD=
start_pane() {  # <dir> <command...>
  local dir=$1 pid
  shift
  bash -c 'dir=$1; shift; (cd "$dir" && exec "$@") & wait; read -r _ < "$0"' "$W/hold" "$dir" "$@" 2>/dev/null &
  pid=$!
  WORKER_PIDS+=("$pid")
  printf '%s\n' "$pid" > "$W/pane.pid"
  # shellcheck disable=SC2016 # The single-quoted sh -c body expands in the child shell.
  fm_test_wait_until --while-alive "$pid" -- sh -c '[ -n "$(pgrep -P "$1")" ]' _ "$pid" || true
  PANE_CHILD=$(pgrep -P "$pid" | sed -n 1p)
  WORKER_PIDS+=("$PANE_CHILD")
  wait_inside "$dir"
}

# The worker's agent still running in the pane: a process named claude inside
# the copy. It runs tests/lib.sh fm_agent_standin, not the host sleep, which a
# multicall coreutils (Ubuntu 26.04) refuses to run under a foreign name.
start_pane_agent() {
  local standin
  standin=$(fm_agent_standin "$W/standin") || return 1
  mkdir -p "$W/agent"
  ln -s "$standin" "$W/agent/claude"
  start_pane "$COPY" "$W/agent/claude"
}

# An idle shell inside <dir> that no pane started (STRAY_SHELL).
STRAY_SHELL=
start_stray_shell() {  # <dir>
  (cd "$1" && exec bash "$W/bin/pane-idle" "$W/hold") &
  STRAY_SHELL=$!
  WORKER_PIDS+=("$STRAY_SHELL")
  wait_inside "$1"
}

wait_inside() {  # <dir>: until some process works inside it
  # shellcheck disable=SC2016 # The single-quoted sh -c body expands in the child shell.
  fm_test_wait_until --while-alive "${WORKER_PIDS[${#WORKER_PIDS[@]}-1]}" -- sh -c '[ -n "$(lsof -t +D "$1" 2>/dev/null)" ]' _ "$1" || true
}

# The task's terminal pane lives on <tmux|herdr>; the world starts on herdr.
use_pane_backend() {  # <tmux|herdr>
  [ "$1" != tmux ] || sed -i.bak -e 's/^backend=.*/backend=tmux/' -e 's#^window=.*#window=firstmate:fm-t1#' "$STATE/t1.meta"
}

project_lock_path() {
  FM_HOME="$HOME_DIR" bash -c '. "$1/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$BIN_DIR" "$W/project"
}

kill_tree() {  # <pid>: the process and everything below it
  local child
  for child in $(pgrep -P "$1" 2>/dev/null); do
    kill_tree "$child"
  done
  kill "$1" 2>/dev/null || true
}

# shellcheck disable=SC2034 # The sourcing suite reads SCN_WHY.
why() { SCN_WHY=$1; return 1; }

# go: arm the task (once) and make one forced attempt, as the merge path does.
# go: arm the task (once) and make one forced attempt, as the merge path does.
go() {
  [ -e "$STATE/t1.merge-prune" ] || prune arm t1 >/dev/null 2>&1
  prune run t1 --now >/dev/null 2>&1
}
