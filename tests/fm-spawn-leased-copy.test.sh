#!/usr/bin/env bash
# Behavior tests for H6: acquire copies with `treehouse get --lease` from the
# spawn process instead of an auto-returning pane, and drop auto-returning-pane
# allowances from pane checks.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

command -v tmux >/dev/null 2>&1 || { echo "skip: tmux not found"; exit 0; }
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

TMP_ROOT=$(fm_test_tmproot fm-spawn-leased-copy)
export HISTFILE="$TMP_ROOT/terminal-history"
LAB_HOME_HELPER="$ROOT/bin/fm-lab-home.sh"
REAL_TMUX=$(command -v tmux)
LAB_TMUX_DIR="$TMP_ROOT/tmux-sock"
mkdir -p "$LAB_TMUX_DIR"
PIDS_TO_KILL=()
HOMES_TO_TEARDOWN=()

pid_gone() { ! kill -0 "$1" 2>/dev/null; }

cleanup() {
  local rc=$?
  local p h lab_server
  for p in ${PIDS_TO_KILL[@]+"${PIDS_TO_KILL[@]}"}; do
    kill -TERM "$p" 2>/dev/null || true
    kill -KILL "$p" 2>/dev/null || true
  done
  if [ -d "$LAB_TMUX_DIR" ]; then
    lab_server=$(TMUX_TMPDIR="$LAB_TMUX_DIR" "$REAL_TMUX" display-message -p '#{pid}' 2>/dev/null) || lab_server=
    TMUX_TMPDIR="$LAB_TMUX_DIR" "$REAL_TMUX" kill-server 2>/dev/null || true
    [ -z "$lab_server" ] || fm_test_wait_until --while-alive "$lab_server" -- pid_gone "$lab_server" || rc=1
  fi
  for h in ${HOMES_TO_TEARDOWN[@]+"${HOMES_TO_TEARDOWN[@]}"}; do
    "$LAB_HOME_HELPER" teardown "$h" >/dev/null 2>&1 || rc=1
  done
  fm_test_cleanup
  exit "$rc"
}
trap cleanup EXIT

make_fake_tmux() {
  local bin=$1
  cat > "$bin/tmux" <<SH
#!/usr/bin/env bash
TMUX_TMPDIR='$LAB_TMUX_DIR' exec '$REAL_TMUX' "\$@"
SH
  chmod +x "$bin/tmux"
}

make_fake_codex() {
  local bin=$1
  cat > "$bin/codex" <<'SH'
#!/usr/bin/env bash
printf 'codex-stub ready\n'
while :; do /bin/sleep 60; done
SH
  chmod +x "$bin/codex"
}

make_fake_treehouse() {
  local bin=$1 pool=$2 slot=$3 log=$4 returned=$5 base_sha=$6 json_cap=$7
  cat > "$bin/treehouse" <<SH
#!/bin/bash
set -u
POOL='$pool'
SLOT='$slot'
LOG='$log'
RETURNED='$returned'
TH_PIDFILE='\${RETURNED}.pid'
BASE_SHA='$base_sha'
JSON_CAP='$json_cap'
STATE="\$POOL/treehouse-state.json"

write_state() {
  local leased=\$1 holder=\$2
  if [ "\$leased" = true ]; then
    jq -n --arg path "\$SLOT" --arg holder "\$holder" \
      '{worktrees:[{name:"1",path:\$path,branch:"",detached:true,flavor:"git",created_at:"2026-12-07T00:00:00Z",leased:true,lease_id:"lease-1",lease_holder:\$holder,leased_at:"2026-12-07T00:00:01Z"}]}' > "\$STATE"
  else
    jq -n --arg path "\$SLOT" \
      '{worktrees:[{name:"1",path:\$path,branch:"",detached:true,flavor:"git",created_at:"2026-12-07T00:00:00Z",leased:false}]}' > "\$STATE"
  fi
}

case "\${1:-}" in
  pool-dir)
    printf '%s\n' "\$POOL"
    exit 0
    ;;
  status)
    cat "\$STATE"
    exit 0
    ;;
  return)
    shift
    write_state false ""
    exit 0
    ;;
  get)
    shift
    for a in "\$@"; do
      if [ "\$a" = --help ] || [ "\$a" = -h ]; then
        printf 'Usage:\n  treehouse get [flags]\n\nFlags:\n'
        printf '      --lease                 Durably lease a worktree without opening a subshell\n'
        printf '      --lease-holder string   Optional label recorded as the lease holder\n'
        if [ "\$JSON_CAP" = 1 ]; then
          printf '      --json                  Print lease allocation as JSON (requires --lease)\n'
        fi
        exit 0
      fi
    done
    printf 'get %s\n' "\$*" >> "\$LOG"
    lease=0
    want_json=0
    holder=""
    while [ "\$#" -gt 0 ]; do
      case "\$1" in
        --lease) lease=1 ;;
        --json)
          if [ "\$JSON_CAP" != 1 ]; then
            printf 'unknown flag: --json\n' >&2
            exit 1
          fi
          want_json=1
          ;;
        --lease-holder) shift; holder=\${1:-} ;;
        --lease-holder=*) holder=\${1#--lease-holder=} ;;
      esac
      shift
    done
    if [ "\$lease" = 1 ]; then
      write_state true "\$holder"
      if [ "\$want_json" = 1 ]; then
        jq -nc --arg path "\$SLOT" --arg holder "\$holder" \
          '{path:\$path,lease_id:"lease-1",lease_holder:\$holder,base_branch:"main"}'
      else
        printf '%s\n' "\$SLOT"
      fi
      exit 0
    fi
    # Interactive process-leased treehouse get: enters the slot in a subshell
    # and auto-returns (resets to base and prunes) when the subshell exits.
    printf '%s\n' "\$\$" > "\$TH_PIDFILE"
    write_state false ""
    reset_on_exit() {
      git -C "\$SLOT" checkout --detach --force "\$BASE_SHA" >/dev/null 2>&1 || true
      git -C "\$SLOT" clean -fd >/dev/null 2>&1 || true
      git -C "\$SLOT" reflog expire --expire=now --all >/dev/null 2>&1 || true
      git -C "\$SLOT" gc --prune=now >/dev/null 2>&1 || true
      write_state false ""
      printf 'returned\n' > "\$RETURNED"
    }
    trap reset_on_exit EXIT HUP TERM
    cd "\$SLOT" || exit 1
    /bin/bash --noprofile --norc -i
    exit 0
    ;;
esac
exit 0
SH
  chmod +x "$bin/treehouse"
}

setup_project_and_pool() {
  local dir=$1
  local remote="$dir/origin.git"
  local proj="$dir/proj"
  local pool="$dir/pool"
  local slot="$pool/1/proj"
  mkdir -p "$dir" "$pool/1"
  git init -q --bare -b main "$remote"
  git init -q -b main "$proj"
  git -C "$proj" config user.email "test@example.com"
  git -C "$proj" config user.name "Test"
  printf 'hello\n' > "$proj/README.md"
  git -C "$proj" add README.md
  git -C "$proj" commit -qm "init"
  git -C "$proj" remote add origin "$remote"
  git -C "$proj" push -q -u origin main
  git -C "$proj" remote set-head origin main
  git -C "$proj" worktree add -q --detach "$slot" main
  jq -n --arg path "$slot" '{worktrees:[{name:"1",path:$path,branch:"",detached:true,flavor:"git",created_at:"2026-12-07T00:00:00Z",leased:false}]}' > "$pool/treehouse-state.json"
  printf '%s\t%s\t%s\t%s' "$proj" "$pool" "$slot" "$(git -C "$proj" rev-parse HEAD)"
}

# Case 1: Spawn, commit on a detached HEAD, kill the pane shell.
# On trunk the pane's `treehouse get` exits, returns the slot, and the detached
# commit is unreachable. With H6, `treehouse get --lease --json` runs in the
# spawn process, so killing the pane shell leaves the copy and commit untouched.
test_detached_head_commit_survives_pane_kill() {
  local case_dir="$TMP_ROOT/case-detached"
  local home="$case_dir/home"
  local fakebin="$case_dir/bin"
  local th_log="$case_dir/treehouse.log"
  local returned="$case_dir/slot.returned"
  local info proj pool slot base_sha id out rc wt commit_sha win pane_pid leased
  mkdir -p "$case_dir" "$fakebin"
  "$LAB_HOME_HELPER" create "$home" >/dev/null || fail "cannot create lab home"
  HOMES_TO_TEARDOWN+=("$home")

  info=$(setup_project_and_pool "$case_dir/repo")
  IFS=$'\t' read -r proj pool slot base_sha <<< "$info"
  make_fake_tmux "$fakebin"
  make_fake_codex "$fakebin"
  make_fake_treehouse "$fakebin" "$pool" "$slot" "$th_log" "$returned" "$base_sha" 1

  id="leased-detached-$$"
  fm_test_spawn_brief "$home" "$id" "Verify pane exit does not reset a leased copy."
  # Hold a sentinel tmux window so killing the task window does not tear down the server.
  TMUX_TMPDIR="$LAB_TMUX_DIR" "$REAL_TMUX" new-session -d -s firstmate -n sentinel '/bin/sleep 300'

  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$id" "$proj" \
    --backend tmux --harness codex --allow-api-key --mode direct-PR --yolo off 2>&1)
  rc=$?
  expect_code 0 "$rc" "spawn with treehouse get --lease --json failed: $out"

  wt=$(sed -n 's/^worktree=//p' "$home/state/$id.meta" | head -n 1)
  [ -n "$wt" ] && [ -d "$wt" ] || fail "spawn did not record an existing worktree: $wt"

  git -C "$wt" checkout -q --detach HEAD || fail "could not detach HEAD in $wt"
  printf 'detached work\n' > "$wt/detached-work.txt"
  git -C "$wt" add detached-work.txt
  git -C "$wt" commit -qm "detached work" || fail "could not commit on detached HEAD"
  commit_sha=$(git -C "$wt" rev-parse HEAD)

  win=$(sed -n 's/^window=//p' "$home/state/$id.meta" | head -n 1)
  pane_pid=$(TMUX_TMPDIR="$LAB_TMUX_DIR" "$REAL_TMUX" display-message -p -t "$win" '#{pane_pid}' 2>/dev/null) || fail "cannot read pane_pid for $win"
  TMUX_TMPDIR="$LAB_TMUX_DIR" "$REAL_TMUX" kill-window -t "$win" || fail "cannot kill window $win"
  fm_test_wait_until --while-alive "$pane_pid" -- pid_gone "$pane_pid" || fail "pane shell $pane_pid did not exit"
  if [ -s "${returned}.pid" ]; then
    th_pid=$(cat "${returned}.pid")
    fm_test_wait_until --while-alive "$th_pid" -- pid_gone "$th_pid" || true
  fi

  assert_absent "$returned" "killing the pane shell must not auto-return the slot"
  assert_equals "$commit_sha" "$(git -C "$wt" rev-parse HEAD)" "detached-HEAD commit must remain at HEAD after pane exit"
  [ -f "$wt/detached-work.txt" ] || fail "committed file must remain in the copy after pane exit"
  git -C "$wt" cat-file -e "${commit_sha}^{commit}" 2>/dev/null || fail "detached-HEAD commit $commit_sha became unreachable"
  leased=$(jq -r '.worktrees[0].leased' "$pool/treehouse-state.json")
  assert_equals "true" "$leased" "pool slot must remain durably leased after pane exit"
  assert_contains "$(cat "$th_log")" "--lease" "spawn must invoke treehouse get --lease"
  assert_contains "$(cat "$th_log")" "--json" "spawn must pass --json when treehouse advertises it"
  pass "detached-HEAD commit survives killing the pane shell"
}

# Case 2: Treehouse v2.0.1 shape (--lease without --json) still works.
test_v2_lease_without_json() {
  local case_dir="$TMP_ROOT/case-v2"
  local home="$case_dir/home"
  local fakebin="$case_dir/bin"
  local th_log="$case_dir/treehouse.log"
  local returned="$case_dir/slot.returned"
  local info proj pool slot base_sha id out rc wt
  mkdir -p "$case_dir" "$fakebin"
  "$LAB_HOME_HELPER" create "$home" >/dev/null || fail "cannot create lab home"
  HOMES_TO_TEARDOWN+=("$home")

  info=$(setup_project_and_pool "$case_dir/repo")
  IFS=$'\t' read -r proj pool slot base_sha <<< "$info"
  make_fake_tmux "$fakebin"
  make_fake_codex "$fakebin"
  make_fake_treehouse "$fakebin" "$pool" "$slot" "$th_log" "$returned" "$base_sha" 0

  id="leased-v2-$$"
  fm_test_spawn_brief "$home" "$id" "Verify treehouse get --lease works without --json."

  out=$(FM_HOME="$home" FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$fakebin:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$id" "$proj" \
    --backend tmux --harness codex --allow-api-key --mode direct-PR --yolo off 2>&1)
  rc=$?
  expect_code 0 "$rc" "spawn with v2 treehouse get --lease (no --json) failed: $out"

  wt=$(sed -n 's/^worktree=//p' "$home/state/$id.meta" | head -n 1)
  assert_equals "$(cd "$slot" && pwd -P)" "$(cd "$wt" && pwd -P)" "spawn must record the leased slot path"
  assert_contains "$(cat "$th_log")" "--lease" "spawn must invoke treehouse get --lease"
  assert_not_contains "$(cat "$th_log")" "--json" "spawn must not pass --json when treehouse does not advertise it"
  pass "treehouse get --lease works when --json is not supported"
}

# Case 3: fm_mp_pane_agent_gone no longer exempts a `treehouse get` process.
test_pane_agent_gone_rejects_treehouse_get() {
  local case_dir="$TMP_ROOT/case-pane-gone"
  local th_dir="$case_dir/th"
  local meta="$case_dir/t1.meta"
  local pane_pid launcher_pid rc=0
  mkdir -p "$th_dir"
  ln -s "$(command -v bash)" "$th_dir/treehouse"
  cat > "$th_dir/get" <<'SH'
printf '%s\n' "$$" > "$1/launcher.pid"
/bin/sleep 300
SH
  bash -c 'cd "$1" || exit 1; ./treehouse get "$1" & wait' _ "$th_dir" </dev/null >/dev/null 2>&1 &
  pane_pid=$!
  PIDS_TO_KILL+=("$pane_pid")
  fm_test_wait_until --while-alive "$pane_pid" -- test -s "$th_dir/launcher.pid" \
    || fail "fake treehouse get child did not start"
  read -r launcher_pid < "$th_dir/launcher.pid"
  PIDS_TO_KILL+=("$launcher_pid")
  printf 'backend=tmux\nwindow=firstmate:fm-t1\n' > "$meta"

  bash -c '
    . "$1/fm-merge-prune-lib.sh"
    test_pane_pid=$2
    fm_mp_pane_pid() { printf %s "$test_pane_pid"; }
    fm_mp_pane_agent_gone "$3"
  ' _ "$ROOT/bin" "$pane_pid" "$meta" 2>/dev/null || rc=$?
  [ "$rc" -ne 0 ] || fail "fm_mp_pane_agent_gone must not allow a treehouse get process in the pane"
  pass "fm_mp_pane_agent_gone rejects a treehouse get process"
}

test_detached_head_commit_survives_pane_kill
test_v2_lease_without_json
test_pane_agent_gone_rejects_treehouse_get
echo "PASS: all fm-spawn-leased-copy tests passed"
