#!/usr/bin/env bash
# Shared fixtures and isolated real-tmux/sqlite helpers for
# tests/fm-session-janitor.test.sh and tests/fm-session-janitor-controls.test.sh.
# shellcheck disable=SC2034
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_HOME NM_HOME
# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"

# Cases source these libraries afresh in their own subshells through these
# loaders. ShellCheck inlines a library's whole source closure at every source
# site it follows, so one site per library keeps each test root's analysis to
# one copy instead of one per case.
j_source_idle_reap_lib() {  # [bin-dir]
  # shellcheck source=bin/fm-idle-reap-lib.sh
  . "${1:-$ROOT/bin}/fm-idle-reap-lib.sh"
}

j_source_janitor_lib() {
  # shellcheck source=bin/fm-session-janitor-lib.sh
  . "$ROOT/bin/fm-session-janitor-lib.sh"
}

j_assert_line() {  # <exact-line> <file> <msg>
  grep -qxF -- "$1" "$2" 2>/dev/null || fail "$3"
}

REAP="$ROOT/bin/fm-idle-session-reap.sh"
NOW=$(date +%s)
OLD=$((NOW - 7200))
J_TMUX_SOCKET=""
J_TMUX_SHIM=""
J_AGENT_BIN=""
J_AGENT_C=""
J_REAL_TMUX=""
J_SYSTEM_TMUX=$(command -v tmux 2>/dev/null || true)

j_cleanup_all() {
  local socket
  # A file, because sensitivity controls start servers from subshells.
  if [ -f "${TMP_ROOT:-}/tmux-sockets" ]; then
    while IFS= read -r socket; do
      "$J_SYSTEM_TMUX" -L "$socket" kill-server >/dev/null 2>&1 || true
    done < "$TMP_ROOT/tmux-sockets"
  fi
  fm_test_cleanup
}

j_make_home() {  # <subpath>
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  fm_test_tasks_toml "$home/.tasks.toml"
  printf '%s\n' "$home"
}

j_git_worktree() {  # <home> <proj-name> <branch> -> prints proj\twt
  local home=$1 proj_name=$2 branch=$3 proj wt
  proj="$home/projects/$proj_name"
  wt="$home/wt-$proj_name-$branch"
  fm_git_identity
  fm_git_init_commit "$proj"
  git -C "$proj" worktree add -q -b "$branch" "$wt"
  printf '%s\t%s\n' "$proj" "$wt"
}

# j_mk_task <home> <id> <kind> <busy> <status-line>... [-- <extra meta...>]
j_mk_task() {
  local home=$1 id=$2 kind=$3 busy=$4 line gen=g1.1.1 key tmp
  shift 4
  mkdir -p "$home/data/$id"
  printf '# Task\nComplete the assigned task work.\n' > "$home/data/$id/brief.md"
  fm_write_meta "$home/state/$id.meta" \
    "window=fmses:fm-$id" "kind=$kind" "harness=claude" "backend=tmux" \
    "spawn_gen=sg-$id" "busy_gen=$gen"
  : > "$home/state/$id.status"
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    printf '%s\n' "$1" >> "$home/state/$id.status"
    shift
  done
  [ "${1:-}" != -- ] || shift
  for line in "$@"; do
    key=${line%%=*}
    if [ -n "$key" ] && [ "$line" != "$key" ] && grep -q -- "^${key}=" "$home/state/$id.meta" 2>/dev/null; then
      tmp="$home/state/$id.meta.tmp.$$"
      grep -v -- "^${key}=" "$home/state/$id.meta" > "$tmp" || true
      mv "$tmp" "$home/state/$id.meta"
    fi
    printf '%s\n' "$line" >> "$home/state/$id.meta"
  done
  printf '%s\n' "$gen" > "$home/state/$id.busy-gen"
  case "$busy" in
    none)
      rm -f "$home/state/$id.busy-state" "$home/state/$id.busy-gen"
      ;;
    *)
      printf 'v1 gen=%s seq=1 state=%s source=claude-hook event=Stop ts=%s\n' \
        "$gen" "$busy" "$OLD" > "$home/state/$id.busy-state"
      fm_touch_epoch "$OLD" "$home/state/$id.busy-state"
      ;;
  esac
}

j_merge_marker() {  # <home> <id> <owner/repo> <num>
  printf 'fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\n%s\n%s\n' "$3" "$4" \
    > "$1/state/$2.pr-poll-merge-notified"
  chmod 0600 "$1/state/$2.pr-poll-merge-notified"
  fm_touch_epoch "$OLD" "$1/state/$2.pr-poll-merge-notified"
}

j_scout_report() {  # <home> <id>
  mkdir -p "$1/data/$2"
  printf '# report\nfindings\n' > "$1/data/$2/report.md"
  fm_touch_epoch "$OLD" "$1/data/$2/report.md"
}

j_row_class() {  # <out> <id>
  local out=$1 id=$2 line found=
  while IFS= read -r line; do
    case "$line" in *$'\t'"$id"$'\t'*) found=${line%%$'\t'*} ;; esac
  done <<EOF
$out
EOF
  [ -z "$found" ] || printf '%s' "$found"
}

j_row_detail() {  # <out> <id>
  local out=$1 id=$2 line found=
  while IFS= read -r line; do
    case "$line" in *$'\t'"$id"$'\t'*) found=${line##*$'\t'} ;; esac
  done <<EOF
$out
EOF
  [ -z "$found" ] || printf '%s' "$found"
}

j_expect_class() {  # <out> <id> <class> <label>
  local got
  got=$(j_row_class "$1" "$2")
  [ "$got" = "$3" ] || fail "$4: expected class $3 for $2, got '${got:-none}' in:"$'\n'"$1"
}

j_init_tmux() {  # <lab-dir>
  local lab=$1 cc_bin
  J_REAL_TMUX=$J_SYSTEM_TMUX
  [ -n "$J_REAL_TMUX" ] || return 1
  mkdir -p "$lab/shim" "$lab/agentbin"
  J_TMUX_SOCKET="fm-janitor-$$-${lab##*/}"
  printf '%s\n' "$J_TMUX_SOCKET" >> "$TMP_ROOT/tmux-sockets"
  J_TMUX_SHIM="$lab/shim"
  cat > "$lab/shim/tmux" <<SH
#!/usr/bin/env bash
if [ -n "\${FM_JANITOR_TMUX_HOOK:-}" ]; then
  "\$FM_JANITOR_TMUX_HOOK" "\$@" || exit \$?
fi
exec "$J_REAL_TMUX" -L "$J_TMUX_SOCKET" "\$@"
SH
  chmod +x "$lab/shim/tmux"

  cat > "$lab/agent.c" <<'C'
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

static void draw_prompt(void) {
  printf("\n────────────────────────────────────────\n❯ \n────────────────────────────────────────\n\033[2A\033[3G");
  fflush(stdout);
}

int main(int argc, char **argv) {
  char buf[512];
  const char *hold = getenv("FM_FAKE_AGENT_HOLD_ALIVE");
  const char *retire = getenv("FM_FAKE_AGENT_RETIRE_CMD");
  const char *state_dir = getenv("FM_FAKE_AGENT_STATE");
  const char *task_id = getenv("FM_FAKE_AGENT_ID");
  if (argc >= 3 && strcmp(argv[1], "auth") == 0 && strcmp(argv[2], "status") == 0) {
    puts("{\"loggedIn\":true}");
    return 0;
  }
  if (argc >= 2 && strcmp(argv[1], "--version") == 0) {
    puts("2.1.300");
    return 0;
  }
  draw_prompt();
  while (fgets(buf, sizeof(buf), stdin) != NULL) {
    size_t len = strlen(buf);
    while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r')) {
      buf[--len] = '\0';
    }
    if (strcmp(buf, "/exit") == 0) {
      if (hold && strcmp(hold, "1") == 0) {
        printf("\033[2J\033[H");
        draw_prompt();
        continue;
      }
      if (retire && retire[0] && state_dir && state_dir[0] && task_id && task_id[0]) {
        char cmd[2048];
        snprintf(cmd, sizeof(cmd), "%s retire %s %s --current-gen >/dev/null 2>&1", retire, state_dir, task_id);
        int unused = system(cmd);
        (void)unused;
      }
      printf("\033[2J\033[Hexiting\n");
      fflush(stdout);
      return 0;
    }
  }
  return 0;
}
C
  cc_bin=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
  if [ -n "$cc_bin" ] && "$cc_bin" -O0 -o "$lab/agentbin/claude" "$lab/agent.c" 2>/dev/null; then
    J_AGENT_BIN="$lab/agentbin/claude"
  else
    return 1
  fi
  "$J_REAL_TMUX" -L "$J_TMUX_SOCKET" kill-server >/dev/null 2>&1 || true
  return 0
}

j_tmux_ready() {  # <target>
  [ "$(fm_backend_agent_state tmux "$1" 2>/dev/null || true)" = alive ] \
    && [ "$(fm_backend_composer_state tmux "$1" 2>/dev/null || true)" = empty ]
}

j_spawn_tmux_claude() {  # <home> <id> <wt> [retire_on_exit=0] [hold_alive=0] [session=fmses] [spawn-gen-pin=sg-<id>]
  local home=$1 id=$2 wt=$3 retire=${4:-0} hold=${5:-0} session=${6:-fmses}
  local pane_target launch_cmd="" retire_arg="" pane_pid=""
  PATH="$J_TMUX_SHIM:$PATH"
  export PATH
  "$J_TMUX_SHIM/tmux" has-session -t "=$session" 2>/dev/null \
    || "$J_TMUX_SHIM/tmux" new-session -d -s "$session" -n _ctrl -c "$home" -- /bin/sh
  pane_target=$("$J_TMUX_SHIM/tmux" new-window -d -P -F '#{pane_id}' -t "=$session:" -n "fm-$id" -c "$wt" \
    -- /usr/bin/env -i HOME="$home" PATH="${J_AGENT_BIN%/*}:/opt/homebrew/bin:/usr/bin:/bin" TERM=xterm-256color PS1='$ ' /bin/sh)
  "$J_TMUX_SHIM/tmux" set-window-option -t "$pane_target" automatic-rename off 2>/dev/null || true
  "$J_TMUX_SHIM/tmux" set-window-option -t "$pane_target" allow-rename off 2>/dev/null || true
  pane_pid=$("$J_TMUX_SHIM/tmux" display-message -p -t "$pane_target" '#{pane_pid}')
  [ -n "$pane_pid" ] || fail "failed to read pane_pid for $pane_target"
  if [ "$retire" = 1 ]; then
    retire_arg="$ROOT/bin/fm-busy-event.sh"
  fi
  printf -v launch_cmd 'FM_SPAWN_GEN=%q FM_FAKE_AGENT_HOLD_ALIVE=%q FM_FAKE_AGENT_RETIRE_CMD=%q FM_FAKE_AGENT_STATE=%q FM_FAKE_AGENT_ID=%q %q' \
    "${7:-sg-$id}" "$hold" "$retire_arg" "$home/state" "$id" "$J_AGENT_BIN"
  "$J_TMUX_SHIM/tmux" send-keys -t "$pane_target" "$launch_cmd" Enter

  (
    # shellcheck source=bin/fm-backend.sh
    . "$ROOT/bin/fm-backend.sh"
    fm_backend_source tmux
    fm_test_wait_until --while-alive "$pane_pid" -- j_tmux_ready "$pane_target"
  ) || fail "fake claude in $pane_target failed to become live with empty composer"
}

j_seed_nm_sqlite() {  # <db> <repo_wp> <wt_dir> <branch> <status> <ci_ready_at> <no_ci> <rerun_state> <awaiting_agent_since> <pr_url> <steps_json> [--legacy]
  python3 - "$@" <<'PY'
import hashlib, json, sqlite3, sys
args = sys.argv[1:]
legacy = False
if args and args[-1] == "--legacy":
    legacy = True
    args = args[:-1]
db, repo_wp, wt_dir, branch, status, ci_ready_at, no_ci, rerun, awaiting, pr_url, steps_s = args
ci_ready = None if ci_ready_at == "NULL" else ci_ready_at
awaiting_v = None if awaiting == "NULL" else awaiting
steps = json.loads(steps_s)
conn = sqlite3.connect(db)
conn.executescript("""
CREATE TABLE IF NOT EXISTS repos (id TEXT PRIMARY KEY, working_path TEXT);
CREATE TABLE IF NOT EXISTS runs (
  id TEXT PRIMARY KEY,
  repo_id TEXT,
  branch TEXT,
  status TEXT,
  worktree_dir TEXT,
  ci_ready_at TEXT,
  ci_ready_no_ci INTEGER DEFAULT 0,
  ci_rerun_state TEXT,
  awaiting_agent_since TEXT,
  pr_url TEXT
);
CREATE TABLE IF NOT EXISTS step_results (
  run_id TEXT,
  step_name TEXT,
  status TEXT,
  last_activity TEXT,
  log_path TEXT
);
""")
if legacy:
    # Rebuild without ci_ready_no_ci when creating fresh legacy schema.
    cols = {r[1] for r in conn.execute("PRAGMA table_info(runs)")}
    if "ci_ready_no_ci" in cols and conn.execute("SELECT COUNT(*) FROM runs").fetchone()[0] == 0:
        conn.executescript("""
        DROP TABLE runs;
        CREATE TABLE runs (
          id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, status TEXT,
          worktree_dir TEXT, ci_ready_at TEXT, ci_rerun_state TEXT,
          awaiting_agent_since TEXT, pr_url TEXT
        );
        """)
rid = "repo-" + hashlib.sha256(repo_wp.encode("utf-8")).hexdigest()[:8]
conn.execute("INSERT OR IGNORE INTO repos (id, working_path) VALUES (?, ?)", (rid, repo_wp))
run_id = "run-" + branch + "-" + str(conn.execute("SELECT COUNT(*) FROM runs").fetchone()[0] + 1)
if legacy:
    conn.execute(
        "INSERT INTO runs (id, repo_id, branch, status, worktree_dir, ci_ready_at, ci_rerun_state, awaiting_agent_since, pr_url) VALUES (?,?,?,?,?,?,?,?,?)",
        (run_id, rid, branch, status, wt_dir, ci_ready, rerun, awaiting_v, pr_url),
    )
else:
    conn.execute(
        "INSERT INTO runs (id, repo_id, branch, status, worktree_dir, ci_ready_at, ci_ready_no_ci, ci_rerun_state, awaiting_agent_since, pr_url) VALUES (?,?,?,?,?,?,?,?,?,?)",
        (run_id, rid, branch, status, wt_dir, ci_ready, int(no_ci), rerun, awaiting_v, pr_url),
    )
for s in steps:
    conn.execute(
        "INSERT INTO step_results (run_id, step_name, status, last_activity, log_path) VALUES (?,?,?,?,?)",
        (run_id, s["step"], s["status"], s.get("last_activity", ""), s.get("log_path", "")),
    )
conn.commit()
conn.close()
PY
}

# Build a disposable bin/ copy under <dest>, apply literal replacements to
# <rel-file>, and abort loudly if any target text did not match once.
j_mutate_bin_copy() {  # <dest-bin> <rel-file> <old> <new> [<old> <new>...]
  local dest=$1 rel=$2
  rm -rf "$dest"
  mkdir -p "$dest"
  cp -R "$ROOT/bin" "$dest/"
  shift 2
  python3 - "$dest/bin/$rel" "$@" <<'PY' || fail "could not mutate $rel"
import sys
path, pairs = sys.argv[1], sys.argv[2:]
text = open(path, encoding="utf-8").read()
for old, new in zip(pairs[::2], pairs[1::2]):
    count = text.count(old)
    if count != 1:
        sys.stderr.write(f"mutation error in {path}: expected 1 match for {old!r}, got {count}\n")
        sys.exit(2)
    text = text.replace(old, new, 1)
open(path, "w", encoding="utf-8").write(text)
PY
  bash -n "$dest/bin/$rel" || fail "mutated $rel does not parse"
}

j_setup_herdr_stub() {  # <bin-dir> <stopped-flag> <log-file> <ensure-log>
  local bin_dir=$1 stopped_flag=$2 herdr_log=$3 ensure_log=$4
  mkdir -p "$bin_dir"
  cat > "$bin_dir/herdr" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$herdr_log"
case "\$*" in
  *version*) printf 'herdr 0.9.5\n'; exit 0 ;;
  *--help*) printf 'agent\npane\nstatus\nworkspace\n'; exit 0 ;;
  *status\ --json*)
    if [ -f "$stopped_flag" ]; then
      printf '{"ok":true,"server":{"running":false}}\n'
    else
      printf '{"ok":true,"server":{"running":true}}\n'
    fi
    exit 0 ;;
  *server\ ensure*|*server\ start*)
    echo "server_ensure called" >> "$ensure_log"
    exit 0 ;;
  *pane\ get*)
    if [ -f "$stopped_flag" ]; then exit 1; fi
    printf '{"ok":false,"error":{"code":"pane_not_found"}}\n'; exit 1 ;;
  *agent\ get*)
    printf '{"ok":false,"error":{"code":"pane_not_found"}}\n'; exit 1 ;;
esac
exit 0
SH
  chmod +x "$bin_dir/herdr"
}

# A Herdr stub whose pane <pane> is present until `pane close`, whose shell is
# the real process <shell-pid>, and whose close is recorded in <state-dir>/closed.
# With <state-dir>/job-during-close, a foreground job starts once close planning
# first lists workspaces.
j_setup_herdr_pane_stub() {  # <bin-dir> <state-dir> <pane> <shell-pid>
  local bin_dir=$1 sdir=$2 pane=$3 shell_pid=$4
  mkdir -p "$bin_dir" "$sdir"
  cat > "$bin_dir/herdr" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$sdir/log"
case "\$*" in
  *version*) printf 'herdr 0.9.5\n' ;;
  *--help*) printf 'agent\npane\nstatus\nworkspace\n' ;;
  *status\ --json*) printf '{"ok":true,"server":{"running":true}}\n' ;;
  *pane\ get*)
    if [ -f "$sdir/closed" ]; then printf '{"ok":false,"error":{"code":"pane_not_found"}}\n'; exit 1; fi
    printf '{"ok":true,"result":{"pane":{"pane_id":"$pane"}}}\n' ;;
  *pane\ process-info*)
    if [ -f "$sdir/busy" ]; then printf '{"ok":true,"result":{"type":"pane_process_info","process_info":{"pane_id":"$pane","shell_pid":$shell_pid,"foreground_process_group_id":2,"foreground_processes":[]}}}\n'; exit 0; fi
    printf '{"ok":true,"result":{"type":"pane_process_info","process_info":{"pane_id":"$pane","shell_pid":$shell_pid,"foreground_process_group_id":$shell_pid,"foreground_processes":[{"pid":$shell_pid,"name":"bash","argv0":"bash"}]}}}\n' ;;
  *pane\ close*) : > "$sdir/closed"; printf '{"ok":true}\n' ;;
  *session\ list*) printf '{"sessions":[{"name":"fm","running":true,"socket_path":"$sdir/herdr.sock"}]}\n' ;;
  *workspace\ list*) [ ! -f "$sdir/job-during-close" ] || : > "$sdir/busy"; [ ! -x "$sdir/on-close-plan" ] || "$sdir/on-close-plan"; exit 1 ;;
  *agent\ get*) printf '{"ok":false,"error":{"code":"agent_not_found"}}\n'; exit 1 ;;
esac
exit 0
SH
  chmod +x "$bin_dir/herdr"
}

# Prints the pid of a bash on its own pseudo-terminal: by default an interactive
# shell at its prompt, a pane shell with no agent and no children; with a script,
# a non-interactive `bash -c` running it.
j_idle_shell() {  # <path-prefix> [<shell-script> <script-arg>]
  python3 -I -c 'import os, pty, resource, sys
script = sys.argv[2]
pid, fd = pty.fork()
if pid == 0:
    soft = resource.getrlimit(resource.RLIMIT_NOFILE)[0]
    limit = 65536 if soft == resource.RLIM_INFINITY or soft > 65536 else max(3, soft)
    os.closerange(3, limit)
    os.environ["HISTFILE"] = "/dev/null"
    os.environ.pop("PS1", None)
    argv = ["bash", "-c", script, "_", sys.argv[3]] if script else ["bash", "--norc", "--noprofile", "-i"]
    os.execvp("bash", argv)
seen = b""
while not script and b"$ " not in seen and b"# " not in seen:
    seen += os.read(fd, 1024)
with open(sys.argv[1] + ".tmp", "w") as out:
    out.write("%d\n" % pid)
os.rename(sys.argv[1] + ".tmp", sys.argv[1])
while True:
    try:
        if not os.read(fd, 1024):
            break
    except OSError:
        break
os.waitpid(pid, 0)' "$1.pid" "${2:-}" "${3:-}" </dev/null >/dev/null 2>&1 &
  # shellcheck disable=SC2031 # $! is the job started just above.
  local _jpid=$!
  fm_test_wait_until --while-alive "$_jpid" -- test -s "$1.pid" || return 1
  cat "$1.pid"
}

# Prints the pid of a childless bash blocked in a `read` builtin on a private fifo.
j_fifo_read_shell() {  # <fifo-path>
  mkfifo "$1"
  bash -c 'exec <> "$1"; read -r _x' _ "$1" </dev/null >/dev/null 2>&1 &
  # shellcheck disable=SC2031 # $! is the job started just above.
  local _jpid=$!
  printf '%s\n' "$_jpid"
}

# Prints the pid of a pane shell that holds one background shell job.
j_shell_with_job() {  # <fifo-path>
  mkfifo "$1"
  bash -c 'bash -c '\''exec 3<> "$1"; read -r -u 3 _x'\'' _ "$1" & wait' _ "$1" </dev/null >/dev/null 2>&1 &
  # shellcheck disable=SC2031 # $! is the job started just above.
  printf '%s\n' "$!"
}

# Prints the pid of a pane shell running a `treehouse get` launcher and its idle
# subshell, which record their pids in <dir>/launcher and <dir>/subshell.
j_treehouse_get_shell() {  # <dir>
  mkdir -p "$1"
  ln -s "$(command -v bash)" "$1/treehouse"
  cat > "$1/get" <<'SH'
printf '%s\n' "$$" > launcher
bash -c 'exec 3<> fifo; printf "%s\n" "$$" > subshell; read -r -u 3 _x'
:
SH
  mkfifo "$1/fifo"
  bash -c 'cd "$1" || exit 1; ./treehouse get & wait' _ "$1" </dev/null >/dev/null 2>&1 &
  # shellcheck disable=SC2031 # $! is the job started just above.
  printf '%s\n' "$!"
}

j_setup_mp_pool() {  # <root> -> prints mp_home\tmp_pool\tmp_copy\tmp_w
  local mp_w=$1 mp_pool="$1/th" mp_origin="$1/origin.git"
  local mp_copy mp_home="$1/home" mp_head sq_sha
  mkdir -p "$mp_pool/pool1/1"
  mp_pool=$(cd "$mp_pool" && pwd -P)
  mp_copy="$mp_pool/pool1/1/repo"
  mkdir -p "$mp_home/state" "$mp_home/data/t-mp" "$mp_home/config" "$mp_home/.no-mistakes" "$mp_w/bin" "$mp_w/seed"
  fm_test_tasks_toml "$mp_home/.tasks.toml"
  fm_git_identity
  git init -q --bare "$mp_origin"
  git -C "$mp_origin" symbolic-ref HEAD refs/heads/main
  git clone -q "$mp_origin" "$mp_w/seed" 2>/dev/null
  git -C "$mp_w/seed" checkout -q -b main
  printf 'base\n' > "$mp_w/seed/README.md"
  git -C "$mp_w/seed" add README.md && git -C "$mp_w/seed" commit -q -m base && git -C "$mp_w/seed" push -q origin main
  rm -rf "$mp_w/seed"
  git clone -q "$mp_origin" "$mp_w/project" 2>/dev/null
  git -C "$mp_w/project" remote set-head origin main 2>/dev/null || true
  git -C "$mp_w/project" worktree add -q -b fm/t-mp "$mp_copy" origin/main
  printf 'task\n' > "$mp_copy/work.txt" && git -C "$mp_copy" add work.txt && git -C "$mp_copy" commit -q -m work
  git -C "$mp_copy" push -q origin fm/t-mp
  mp_head=$(git -C "$mp_copy" rev-parse HEAD)
  git -C "$mp_copy" checkout -q --detach >/dev/null 2>&1 || true
  sq_sha=$(git -C "$mp_copy" commit-tree 'HEAD^{tree}' -p "$(git -C "$mp_copy" rev-parse origin/main)" -m "sq")
  git -C "$mp_copy" push -q origin "$sq_sha:refs/heads/main" && git -C "$mp_copy" fetch -q origin
  git -C "$mp_copy" checkout -q fm/t-mp
  printf '{"worktrees":[{"name":"1","path":"%s","leased":true,"lease_holder":"t-mp"}]}\n' "$mp_copy" > "$mp_pool/pool1/treehouse-state.json"
  cat > "$mp_w/bin/treehouse" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  return)
    for a in "$@"; do wt=$a; done
    git -C "$wt" checkout -q --detach origin/main && git -C "$wt" reset -q --hard && git -C "$wt" clean -ffdxq || exit $?
    real=$(cd "$wt" && pwd -P) || exit 1
    st="${real%/*/*}/treehouse-state.json"
    tmp=$(mktemp "$st.XXXXXX") || exit 1
    jq --arg a "$wt" --arg b "$real" '.worktrees |= map(if (.path == $a or .path == $b) then (.leased = false | del(.lease_holder)) else . end)' "$st" > "$tmp" && mv -f "$tmp" "$st"
    exit $? ;;
  destroy)
    rm -rf "$2"; exit 0 ;;
esac
exit 0
SH
  cat > "$mp_w/bin/gh-axi" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "pr list") printf '%s\n' "count: 1 (showing first 1)" "pull_requests[1]{number,state}:" "  77,merged"; exit 0 ;;
  "pr view") printf '%s\n' "pull_request:" "  number: 77" "  state: merged" '  merged: "2026-12-01T00:00:00Z"'; exit 0 ;;
esac
exit 0
SH
  cat > "$mp_w/bin/gh" <<SH
#!/usr/bin/env bash
case "\${1:-} \${2:-}" in
  "pr view")
    case " \$* " in
      *"state,headRefOid,mergeCommit"*) printf '%s\t%s\t%s\n' MERGED "$mp_head" ''; exit 0 ;;
      *"state,headRefOid,url"*) printf '%s\t%s\t%s\n' MERGED "$mp_head" 'https://github.com/acme/w/pull/77'; exit 0 ;;
      *"--json state "*) printf '%s\n' MERGED; exit 0 ;;
      *"headRefOid"*) printf '%s\n' "$mp_head"; exit 0 ;;
    esac ;;
esac
echo "error: pull request not found" >&2; exit 1
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$mp_w/bin/no-mistakes"
  chmod +x "$mp_w/bin/treehouse" "$mp_w/bin/gh-axi" "$mp_w/bin/gh" "$mp_w/bin/no-mistakes"
  fm_fake_docker "$mp_w/bin"
  j_mk_task "$mp_home" t-mp ship none "done [at=$OLD]: PR https://github.com/acme/w/pull/77" -- \
    "project=$mp_w/project" "worktree=$mp_copy" "branch=fm/t-mp" "pr=https://github.com/acme/w/pull/77" "pr_head=$mp_head" \
    "endpoint_task_id=t-mp" "mode=direct-PR" "backend=tmux" "window=fmses:fm-t-mp" "spawn_gen=sg-mp"
  sed -i.bak '/^busy_gen=/d' "$mp_home/state/t-mp.meta"
  printf 'gen=g1\n' > "$mp_home/state/t-mp.control-exit"
  printf 'task=t-mp\ngen=g1\nspawn_gen=sg-mp\nwindow=fmses:fm-t-mp\nstage=pane-closed\nts=%s\n' "$OLD" > "$mp_home/state/t-mp.janitor-exit"
  j_merge_marker "$mp_home" t-mp acme/w 77
  printf '%s\t%s\t%s\t%s\n' "$mp_home" "$mp_pool" "$mp_copy" "$mp_w"
}

# mk_exited_herdr <home> <id> <pane>: an exited Herdr worker with bound receipts.
mk_exited_herdr() {
  local home=$1 id=$2 pane=$3 pair
  pair=$(j_git_worktree "$home" "p-$id" "b-$id")
  j_mk_task "$home" "$id" ship none "done [at=$OLD]: PR https://github.com/acme/w/pull/1" -- \
    "project=${pair%%$'\t'*}" "worktree=${pair#*$'\t'}" "branch=b-$id" "pr=https://github.com/acme/w/pull/1" \
    "backend=herdr" "window=fm:$pane" "endpoint_task_id=$id" "herdr_session=fm" \
    "herdr_workspace_id=ws-1" "herdr_tab_id=tab-1" "herdr_pane_id=$pane"
  sed -i.bak '/^busy_gen=/d' "$home/state/$id.meta"
  printf 'gen=g1\n' > "$home/state/$id.control-exit"
  printf 'task=%s\ngen=g1\nspawn_gen=sg-%s\nwindow=fm:%s\nstage=exited\nts=%s\n' "$id" "$id" "$pane" "$OLD" \
    > "$home/state/$id.janitor-exit"
}

nm_scan() {
  env -u NM_HOME HOME="$1" FM_HOME="$1" FM_STATE_OVERRIDE="$1/state" FM_DATA_OVERRIDE="$1/data" "$REAP" janitor-scan
}

# A FM_PYTHON_BIN stand-in that runs the isolated state.sqlite reader behind the
# fault injection in $FM_TEST_PY_PRELUDE.
j_python_wrapper() {  # <path>
  cat > "$1" <<'SH'
#!/bin/sh
if [ "${1:-} ${2:-}" = "-I -" ]; then
  shift 2
  { cat "$FM_TEST_PY_PRELUDE"; cat; } | python3 -I - "$@"
  exit
fi
exec python3 "$@"
SH
  chmod +x "$1"
}
