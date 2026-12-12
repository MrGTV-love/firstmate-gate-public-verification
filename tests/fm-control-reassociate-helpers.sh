# shellcheck shell=bash
# Shared fixtures extracted from tests/fm-control-reassociate.test.sh.

reassociate_cleanup() {
  chmod -R u+w "$TMP_ROOT" 2>/dev/null || true
  rm -rf "$TMP_ROOT"
}
trap reassociate_cleanup EXIT
fm_git_identity fmtest fmtest@example.invalid

# A fake ps that reports this test shell as an omp harness, so the shell owns
# the case home's session lock exactly as a main Firstmate session would, and a
# fake tmux that records every call so a test can prove no endpoint was touched
# while still answering the reads fm-crew-state makes for an idle pane. A fake
# no-mistakes serves FM_FAKE_AXI_STATUS for the run lookup.
make_fakebin() {  # <case-dir>
  local fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/ps" <<'SH'
#!/usr/bin/env bash
primary=$(cat "$FM_FAKE_DIR/primary-pid")
case "$*" in
  "-o comm= -p $primary"|"-o args= -p $primary") printf 'omp\n' ;;
  "-o ppid= -p $primary") printf '1\n' ;;
  '-o comm= -p '*|'-o args= -p '*) printf 'bash\n' ;;
  '-o ppid= -p '*) printf '%s\n' "$primary" ;;
esac
SH
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_FAKE_DIR/endpoint-calls"
case "${1:-}" in
  display-message) printf '%%1\n' ;;
  capture-pane) printf 'all quiet\n> \n' ;;
esac
exit 0
SH
  cat > "$fb/no-mistakes" <<'SH'
#!/usr/bin/env bash
case "${1:-} ${2:-}" in
  "axi ") printf '%s\n' "${FM_FAKE_AXI_STATUS:-}" ;;
  "axi status")
    if [ "${3:-}" = --run ]; then printf '%s\n' "${FM_FAKE_AXI_STATUS_RUN:-}"; else printf '%s\n' "${FM_FAKE_AXI_STATUS:-}"; fi ;;
  "daemon status") printf 'daemon running (pid 4242)\n' ;;
esac
exit 0
SH
  cat > "$fb/gh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  fm_fake_exit0 "$fb" treehouse
  chmod +x "$fb/ps" "$fb/tmux" "$fb/no-mistakes" "$fb/gh"
}

# new_case <name> <id>: a home whose session lock this shell owns, a project
# with an origin, and the task's current copy as a linked worktree on fm/<id>
# carrying one extra commit.
new_case() {  # <name> <id>
  local dir="$TMP_ROOT/$1" id=$2
  mkdir -p "$dir/home/state" "$dir/home/data/$id" "$dir/fake"
  make_fakebin "$dir"
  printf '%s\n' "$$" > "$dir/fake/primary-pid"
  printf '%s\n' "$$" > "$dir/home/state/.lock"
  : > "$dir/fake/endpoint-calls"
  fm_git_worktree "$dir/proj" "$dir/old" "fm/$id"
  printf 'committed work\n' > "$dir/old/work.txt"
  git -C "$dir/old" add work.txt
  git -C "$dir/old" commit -q -m "old copy work"
  cat > "$dir/home/data/$id/brief.md" <<EOF
# Task
## Captain's intent
Exercise copy reassociation for $id.

# Definition of done
Delivery contract: mode=no-mistakes
Ship branch: fm/$id
EOF
  fm_write_meta "$dir/home/state/$id.meta" \
    "window=fmses:fm-$id" \
    "endpoint_task_id=$id" \
    "worktree=$dir/old" \
    "project=$dir/proj" \
    "harness=claude" \
    "kind=ship" \
    "mode=no-mistakes" \
    "yolo=off" \
    "branch=fm/$id" \
    "tasktmp=/tmp/fm-$id" \
    "model=default" \
    "effort=default" \
    "spawn_gen=s1.1.1"
  printf '%s\n' "$dir"
}

# add_copy <case-dir> <path> <branch>: a replacement copy, a linked worktree of
# the case project on its own branch.
add_copy() {  # <case-dir> <path> <branch>
  git -C "$1/proj" worktree add --quiet -b "$3" "$2"
}

# add_pool_slot <case-dir> <slot-name> <branch> -> slot path: a linked worktree
# in the fixed Treehouse <pool>/<slot>/<repo> layout, next to a pool state file
# that, as the real Treehouse writes it, holds a row for the slot (name, path and
# created_at; not leased).
add_pool_slot() {  # <case-dir> <slot-name> <branch>
  local pool="$1/pool" slot
  mkdir -p "$pool/$2"
  [ -f "$pool/treehouse-state.json" ] || printf '{"worktrees":[]}\n' > "$pool/treehouse-state.json"
  add_copy "$1" "$pool/$2/repo" "$3"
  slot=$(cd "$pool/$2/repo" && pwd -P) || return 1
  jq --arg name "$2" --arg path "$slot" '.worktrees += [{name: $name, path: $path, created_at: "2026-01-01T00:00:00Z"}]' \
    "$pool/treehouse-state.json" > "$pool/treehouse-state.json.next" && mv "$pool/treehouse-state.json.next" "$pool/treehouse-state.json" || return 1
  printf '%s\n' "$slot"
}

run_control() {  # <case-dir> <args...>
  local dir=$1
  shift
  (
    unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    [ -z "${FM_FAKE_TASK_ID:-}" ] || export FM_TASK_ID="$FM_FAKE_TASK_ID"
    [ -z "${FM_FAKE_ACTOR:-}" ] || export FM_SUPERVISION_ACTOR="$FM_FAKE_ACTOR"
    HOME="$dir/user-home" PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
      "$CONTROL" "$@" 2>&1
  )
}

run_crew_state() {  # <case-dir> <id>
  PATH="$1/fakebin:$PATH" FM_HOME="$1/home" FM_STATE_OVERRIDE="$1/home/state" \
    FM_FAKE_DIR="$1/fake" FM_CREW_STATE_NO_FORGE=1 "$CREW_STATE" "$2"
}

# assert_line / assert_no_line <exact-line> <file> <msg>: a whole-line match.
assert_line() {
  grep -Fxq -- "$1" "$2" || fail "$3"
}
assert_no_line() {
  ! grep -Fxq -- "$1" "$2" || fail "$3"
}

meta_field() {  # <case-dir> <id> <key>
  grep "^$3=" "$1/home/state/$2.meta" | tail -1 | cut -d= -f2-
}

# A content fingerprint of a copy: head, branch, porcelain status, and every
# file's bytes outside .git, so any change to the copy shows.
copy_fingerprint() {  # <path>
  local path=$1
  git -C "$path" rev-parse HEAD
  git -C "$path" symbolic-ref --quiet HEAD || printf 'detached\n'
  git -C "$path" status --porcelain --untracked-files=all
  (cd "$path" && find . -path ./.git -prune -o -type f -print | LC_ALL=C sort | while IFS= read -r f; do
    printf '%s ' "$f"
    cksum < "$f"
  done)
}

snapshot_case() {  # <case-dir>
  local dir=$1
  rm -rf "$dir/before"
  mkdir -p "$dir/before"
  cp -R "$dir/home/state" "$dir/before/state"
  cp -R "$dir/home/data" "$dir/before/data"
  copy_fingerprint "$dir/old" > "$dir/before/old.fp"
  : > "$dir/fake/endpoint-calls"
}

assert_case_unchanged() {  # <case-dir> <message>
  local dir=$1 msg=$2
  # Every project-lock release appends to the lock's .holds observation log
  # (bin/fm-project-lock-lib.sh), including the release after a refusal.
  diff -r -x '*.lock.holds' "$dir/before/state" "$dir/home/state" >/dev/null \
    || fail "$msg: the task record or other state changed"
  diff -r "$dir/before/data" "$dir/home/data" >/dev/null \
    || fail "$msg: the instructions changed"
  copy_fingerprint "$dir/old" | cmp -s - "$dir/before/old.fp" \
    || fail "$msg: the current copy changed"
  [ ! -s "$dir/fake/endpoint-calls" ] || fail "$msg: an endpoint was touched"
}

run_running() {  # <branch> <head>
  cat <<EOF
run:
  id: "01RUN"
  branch: $1
  status: running
  head: "$2"
  pr: ""
  findings: none
  steps[2]{step,status,findings,duration_ms}:
    intent,completed,0,0
    review,running,0,0
EOF
}
