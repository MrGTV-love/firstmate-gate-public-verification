#!/usr/bin/env bash
# Exercise the real spawn entrypoint and terminal with a fake process-leased get.
# The herdr argument uses a generated, guarded lab session; the default uses private tmux.
# FM_TEST_ACQUISITION_CASES=contention runs the successful sibling and contention only.
# The late, laterexit, earlyexit, clock and gone cases read the pane's foreground process and run on tmux only.
# FM_TEST_ACQUISITION_CASES=cleanup-writer leaves a detached child writing during this script's own cleanup.
# The pass-over case, whose get is still in flight when the spawn gives up, drives the real treehouse and lives in
# tests/fm-spawn-acquisition-real-treehouse.test.sh; both files share tests/fm-spawn-acquisition-helpers.sh.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
BACKEND=${1:-tmux}
if [ "$BACKEND" = herdr ]; then
  fm_test_herdr_bin >/dev/null 2>&1 || { echo "skip: herdr not found"; exit 0; }
else
  command -v "$BACKEND" >/dev/null 2>&1 || { echo "skip: $BACKEND not found"; exit 0; }
fi
# shellcheck source=tests/fm-spawn-acquisition-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-spawn-acquisition-helpers.sh"

# Leave a detached child writing into the socket directory, then exit into the
# real cleanup trap. Its parent is gone and only its working directory names this
# fixture, the same shape as the refresh that fm-spawn.sh detaches.
if [ "${FM_TEST_ACQUISITION_CASES:-all}" = cleanup-writer ]; then
  [ "$BACKEND" = tmux ] || fail 'cleanup-writer runs on tmux only'
  printf '%s\n' "$LAB_TMUX_DIR" > "$FM_TEST_CLEANUP_WRITER_CASE/socket-dir" || fail 'cannot record the socket directory'
  (nohup bash "$FM_TEST_CLEANUP_WRITER_CASE/child-write.sh" "$LAB_TMUX_DIR" "$FM_TEST_CLEANUP_WRITER_CASE" >/dev/null 2>&1 </dev/null &)
  fm_test_wait_until --progress-file "$FM_TEST_CLEANUP_WRITER_CASE/writer.proc" --progress-file "$LAB_TMUX_DIR" \
    -- holds_lease "$FM_TEST_CLEANUP_WRITER_CASE/writer.proc" "$LAB_TMUX_DIR/child-write.0" || fail 'the writing child never started'
  exit 0
fi

if [ "$BACKEND" = herdr ] && [ "${2:-off}" = on ]; then
  load_acquisition_herdr "$@"
  parent_out=$("$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" workspace create --cwd "$PROJECT" --label firstmate --no-focus) \
    || fail 'cannot establish projected acquisition parent'
  HERDR_PANE_ID=$(printf '%s' "$parent_out" | jq -er '.result.root_pane.pane_id') || fail 'missing projected acquisition parent pane'
  HERDR_SOCKET_PATH=$(PATH="$FAKEBIN:$PATH" fm_backend_herdr_presentation_session_socket_path "$HERDR_LAB_SESSION") \
    || fail 'cannot resolve projected acquisition session socket'
  export HERDR_PANE_ID HERDR_SOCKET_PATH
fi

for MODE in success spawning foreign dirty gone; do
  [ "${FM_TEST_ACQUISITION_CASES:-all}" != contention ] || [ "$MODE" = success ] || continue
  case "$MODE" in gone) [ "$BACKEND" = tmux ] || continue ;; esac
  ID="get-cleanup-$MODE-$$"
  CASE="$TMP_ROOT/case-$MODE"
  mkdir -p "$CASE"
  LEASE="$CASE/lease"
  PIDFILE="$CASE/pid"
  ALLOW="$CASE/allow"
  ARRIVED="$CASE/arrived"
  DEST=$FOREIGN
  [ "$MODE" != spawning ] || DEST=$PROJECT
  HARNESS=codex
  [ "$MODE" != dirty ] || DEST=$DIRTY
  [ "$MODE" != foreign ] || HARNESS=claude
  [ "$MODE" != success ] || DEST=$CLEAN
  [ "$MODE" != late ] || DEST=$LATE
  GET_MODE=$MODE
  # A get that must arrive keeps the real clock, so a slow host cannot spend its
  # 600s no-progress allowance in a few polls. Only cases that must reach the limit scale it.
  TICK_SECONDS=
  TTY_STALL=
  case "$MODE" in
    slow|spawning|earlyexit) TICK_SECONDS=60 ;;
    clock) GET_MODE=slow; TICK_SECONDS=180 ;;
    gone) GET_MODE=exits; TICK_SECONDS=60 ;;
    late) TICK_SECONDS=3; TTY_STALL=1.5 ;;
    laterexit) TICK_SECONDS=3 ;;
  esac
  TICKS="$CASE/ticks"
  : > "$TICKS"
  printf 'MODE=%q\nLEASE=%q\nPIDFILE=%q\nALLOW=%q\nARRIVED=%q\nDEST=%q\nTICKS=%q\n' \
    "$GET_MODE" "$LEASE" "$PIDFILE" "$ALLOW" "$ARRIVED" "$DEST" "$TICKS" > "$TMP_ROOT/get-config"
  fm_test_spawn_brief "$FM_HOME" "$ID" 'Refused acquisition must release its process lease.'
  out=$(FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 CLAUDE_CONFIG_DIR="$CASE/claude" PATH="$FAKEBIN:$PATH" \
    FM_TEST_TICK_FILE="$TICKS" FM_TEST_TICK_SECONDS="$TICK_SECONDS" FM_TEST_TICK_GATE="$PIDFILE" FM_TEST_TTY_STALL="$TTY_STALL" BASH_ENV="$TMP_ROOT/clock.sh" \
    bash "$ROOT/bin/fm-spawn.sh" "$ID" "$PROJECT" --backend "$BACKEND" --harness "$HARNESS" --allow-api-key --mode no-mistakes --yolo off 2>&1)
  rc=$?
  if [ "$MODE" = late ]; then
    # A get that outlasts the old 60-poll window while still running is waited for,
    # even when it reaches its worktree while the poll is still reading the foreground.
    expect_code 0 "$rc" "a get still running past the old window was refused: $out"
    [ "$(wc -l < "$TICKS")" -ge 75 ] || fail "late get was not held past the old window: $(wc -l < "$TICKS") polls"
    [ -e "$LEASE" ] || fail 'late acquisition released its slot'
    pass "$BACKEND a get that outlasts the old 60-poll window is accepted"
    continue
  fi
  if [ "$MODE" = success ]; then
    expect_code 0 "$rc" "clean acquisition did not launch: $out"
    [ -e "$LEASE" ] || fail 'successful spawn released its acquisition lease'
    protected_lease=$LEASE
    pass "$BACKEND successful launch retains its slot"
    continue
  fi
  [ "$rc" -ne 0 ] || fail "$MODE spawn unexpectedly launched: $out"
  case "$MODE" in
    spawning)
      assert_contains "$out" 'did not yield an isolated worktree' 'missing isolation refusal'
      [ ! -e "$FM_HOME/state/$ID.meta" ] || fail 'an unacquired spawn published task metadata'
      ;;
    gone)
      assert_contains "$out" 'treehouse get --lease failed' 'missing acquisition refusal'
      assert_contains "$out" 'aborting acquisition' 'missing explicit acquisition abort'
      [ ! -e "$FM_HOME/state/$ID.meta" ] || fail 'an unacquired spawn published task metadata'
      ;;
    foreign) assert_contains "$out" 'could not pre-register Claude workspace trust' 'missing foreign-copy refusal' ;;
    dirty) assert_contains "$out" 'not clean' 'missing post-acquisition refusal' ;;
  esac
  [ -f "$PIDFILE" ] || fail "fake get never started: $out"
  if [ "$MODE" != dirty ]; then
    [ ! -e "$LEASE" ] || fail "$MODE acquisition retained its slot after refusal: $out"
  fi
  if [ "$BACKEND" = tmux ]; then
    tmux_windows=$("$REAL_TMUX" list-windows -t firstmate -F '#{window_id} #{window_name}') || fail 'spawn destroyed unrelated session'
    assert_not_contains "$tmux_windows" "fm-$ID" 'refused attempt pane remained'
    case $'\n'"$tmux_windows"$'\n' in
      *$'\n'"$SENTINEL_WINDOW sentinel"$'\n'*) ;;
      *)
        if kill -0 "$SENTINEL_PID" 2>/dev/null; then sentinel_state=alive; else sentinel_state=exited; fi
        fail "spawn closed a pane it did not create: sentinel window $SENTINEL_WINDOW is gone while its pane process $SENTINEL_PID is $sentinel_state"
        ;;
    esac
  fi
  if [ "$BACKEND" = herdr ]; then
    "$HERDR_LAB_HELPER" run "$HERDR_LAB_SESSION" pane get "$sentinel" >/dev/null || fail 'spawn closed an unrelated Herdr pane'
  fi
  if [ ! -e "$protected_lease" ]; then
    fail 'refused attempt ended another worker acquisition'
  fi
  pass "$BACKEND $MODE refusal cleans up its pane and lease"
done

if [ "$BACKEND" = tmux ]; then
  # An owned child still writing must not make cleanup fail or leave the socket
  # directory behind. The child recreates the directory if it goes first, so a
  # cleanup that removes it too early fails either way the race lands.
  WRITER_CASE="$TMP_ROOT/case-cleanup-writer"
  mkdir -p "$WRITER_CASE"
  cat > "$WRITER_CASE/child-write.sh" <<'SH'
fm_test_record_process "$2/writer.proc"
i=0
while [ "$SECONDS" -lt "$FM_TEST_STUB_MAX_BLOCK_SECONDS" ]; do  # fixed-wait: pacing - the stub leak cap on a detached writer
  { : > "$1/child-write.$((i % 64))"; } 2>/dev/null || mkdir -p "$1"
  i=$((i + 1))
done
SH
  fm_test_track_process "$WRITER_CASE/writer.proc" child-write
  out=$(FM_TEST_ACQUISITION_CASES=cleanup-writer FM_TEST_CLEANUP_WRITER_CASE="$WRITER_CASE" bash "$ROOT/tests/fm-spawn-acquisition-cleanup.test.sh" tmux 2>&1)
  rc=$?
  writer_dir=$(cat "$WRITER_CASE/socket-dir") || fail "cleanup-writer case recorded no socket directory: $out"
  writer_dir_left=no
  if [ -e "$writer_dir" ]; then
    writer_dir_left=yes
    rm -rf "$writer_dir"
  fi
  ! fm_test_process_alive "$WRITER_CASE/writer.proc" child-write || fail 'cleanup left its writing child alive'
  expect_code 0 "$rc" "cleanup did not stop its writing child before removing the socket directory: $out"
  [ "$writer_dir_left" = no ] || fail "the writing child kept the socket directory after cleanup: $out"
  pass 'tmux cleanup stops its writing child before removing the socket directory'

  # A provisioner models the actual ownership requirement with real process
  # ancestry: the acquired get process must be an ancestor of its invocation.
  # Supervisor-side execution fails even though the pane is a valid isolated copy.
  SLOT_PROJECT="$TMP_ROOT/slot-project"
  SLOT_COPY="$TMP_ROOT/slot-copy"
  SLOT_CASE="$TMP_ROOT/case-slot-provision"
  SLOT_ID="get-slot-provision-$$"
  mkdir -p "$SLOT_CASE"
  fm_git_worktree "$SLOT_PROJECT" "$SLOT_COPY" slot-before
  mkdir -p "$SLOT_PROJECT/scripts/git-stability"
  cat > "$SLOT_PROJECT/scripts/git-stability/provision_existing_slot.py" <<'PY'
import argparse
import json
import os
import pathlib
import subprocess
import sys
p = argparse.ArgumentParser()
for flag in ('repo-root', 'worktree-path', 'owner-id', 'branch', 'base-sha'):
    p.add_argument('--' + flag, required=True)
p.add_argument('--owned-path', action='append', required=True)
a = p.parse_args()
holder = int(pathlib.Path(os.environ['FM_TEST_SLOT_HOLDER']).read_text())
parents = {}
try:
    table = subprocess.check_output(['ps', '-A', '-o', 'pid=,ppid='], text=True)
except PermissionError:
    table = subprocess.check_output([sys.executable, os.environ['FM_TEST_PROC_INFO'],
                                     'table', 'pid,ppid'], text=True)
if not table.strip():
    raise RuntimeError('fixture process ancestry is unavailable')
for row in table.splitlines():
    fields = row.split()
    if len(fields) == 2:
        parents[int(fields[0])] = int(fields[1])
pid, seen = os.getpid(), set()
while pid > 1 and pid not in seen:
    seen.add(pid)
    pid = parents.get(pid, 0)
if holder not in seen:
    tmux_env = os.environ.get('TMUX', '').split(',')
    tmux_pane = os.environ.get('TMUX_PANE', '')
    if tmux_pane and tmux_env and tmux_env[0]:
        holder = int(subprocess.check_output(['tmux', '-S', tmux_env[0], 'display-message', '-t', tmux_pane, '-p', '#{pane_pid}'], text=True).strip())
    else:
        holder = -1
if holder not in seen or pathlib.Path(os.environ.get('FM_TEST_SLOT_REFUSE', '/nonexistent')).exists():
    print(json.dumps({'state': 'BLOCKED', 'reason': 'manifest_live_owner'}))
    sys.exit(2)
record = dict(repo_root=a.repo_root, worktree_path=a.worktree_path, owner_id=a.owner_id,
              branch=a.branch, base_sha=a.base_sha, owned_paths=a.owned_path,
              lifecycle_state='worktree_active')
manifest = pathlib.Path(os.environ['FM_TEST_SLOT_RECORD'])
manifest.write_text(json.dumps(record))
print(json.dumps(dict(state='PASS', manifest_path=str(manifest), **record)))
PY
  git -C "$SLOT_PROJECT" add scripts
  git -C "$SLOT_PROJECT" -c user.name=Tests -c user.email=tests@example.invalid commit -qm 'fixture ancestry-governed provisioner'
  git -C "$SLOT_PROJECT" push -q origin main
  printf 'MODE=success\nLEASE=%q\nPIDFILE=%q\nALLOW=%q\nARRIVED=%q\nDEST=%q\nTICKS=%q\n' \
    "$SLOT_CASE/lease" "$SLOT_CASE/get-pid" "$SLOT_CASE/allow" "$SLOT_CASE/arrived" "$SLOT_COPY" "$SLOT_CASE/ticks" > "$TMP_ROOT/get-config"
  : > "$SLOT_CASE/ticks"
  "$REAL_TMUX" set-environment -g FM_TEST_PROC_INFO "$FM_TEST_PROC_INFO"
  "$REAL_TMUX" set-environment -g FM_TEST_SLOT_HOLDER "$SLOT_CASE/get-pid"
  "$REAL_TMUX" set-environment -g FM_TEST_SLOT_RECORD "$SLOT_CASE/manifest.json"
  fm_test_spawn_brief "$FM_HOME" "$SLOT_ID" 'Provision from the actual acquired pane before admission.'
  out=$(FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$FAKEBIN:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$SLOT_ID" "$SLOT_PROJECT" --backend tmux --harness codex --allow-api-key \
      --mode local-only --yolo off --owned-path scripts 2>&1)
  rc=$?
  expect_code 0 "$rc" "provisioner did not run in the acquired pane's ancestry: $out"
  assert_contains "$out" "spawned $SLOT_ID" 'real-pane provisioning did not admit the task'
  [ -f "$SLOT_CASE/manifest.json" ] || fail 'real-pane provisioning published no declaration'
  [ -e "$SLOT_CASE/lease" ] || fail 'real-pane provisioning released its acquisition lease'
  [ "$(git -C "$SLOT_COPY" branch --show-current)" = "fm/$SLOT_ID" ] || fail 'real-pane provisioning admitted the wrong branch'
  assert_absent "$SLOT_COPY/.claude/worktrees" 'real-pane provisioning created nested isolation'
  pass 'tmux provisioning runs in the acquired shell ancestry before admitting its worker'

  # The acquired-pane wait is bounded by the acquisition budgets, and a stop
  # ends only this attempt's own provisioner before the checkout is restored.
  # Each case owns its project, copy, endpoint and task id; its clock moves only
  # once the owned gate opens, so a busy host cannot spend a budget early.
  run_slot_wait_case() { # <busy|stalled>
    local shape=$1 wid="get-slot-wait-$1-$$" wcase="$TMP_ROOT/case-slot-wait-$1" wproject wcopy before tip gate get_mode lock out rc pid
    wproject="$wcase/project" wcopy="$wcase/copy"
    mkdir -p "$wcase"
    fm_git_worktree "$wproject" "$wcopy" "slot-wait-$shape-before"
    mkdir -p "$wproject/scripts/git-stability"
    cat > "$wproject/scripts/git-stability/provision_existing_slot.py" <<'PY'
import os
import signal
import time
from pathlib import Path
case = Path(os.environ["FM_TEST_SLOT_WAIT_CASE"])
(case / "provisioner.pid").write_text(str(os.getpid()))
signal.signal(signal.SIGTERM, signal.SIG_IGN)
while not (case / "release").exists():
    time.sleep(0.05)
(case / "late-pass").write_text("PASS")
print('{"state": "PASS"}')
PY
    git -C "$wproject" add scripts
    git -C "$wproject" -c user.name=Tests -c user.email=tests@example.invalid commit -qm 'fixture stalled provisioner'
    git -C "$wproject" push -q origin main
    before=$(git -C "$wcopy" rev-parse HEAD)
    # The copy sits behind origin's new tip, so the spawn moves it forward before it provisions.
    tip=$(git -C "$wproject" rev-parse HEAD)
    get_mode=success
    gate="$wcase/provisioner.pid"
    if [ "$shape" = busy ]; then
      get_mode=busy
      gate="$wcase/arrived"
    fi
    : > "$wcase/ticks"
    printf 'MODE=%s\nLEASE=%q\nPIDFILE=%q\nALLOW=%q\nARRIVED=%q\nDEST=%q\nTICKS=%q\n' \
      "$get_mode" "$wcase/lease" "$wcase/get-pid" "$wcase/release" "$wcase/arrived" "$wcopy" "$wcase/ticks" > "$TMP_ROOT/get-config"
    [ ! -e "/tmp/fm-$wid" ] && [ ! -L "/tmp/fm-$wid" ] || fail "task temp already exists: /tmp/fm-$wid"
    fm_test_spawn_brief "$FM_HOME" "$wid" 'Bound the acquired-pane provisioning wait.'
    "$REAL_TMUX" set-environment -g FM_TEST_SLOT_WAIT_CASE "$wcase"
    out=$(FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$FAKEBIN:$PATH" BASH_ENV="$TMP_ROOT/clock.sh" \
      FM_TEST_TICK_SECONDS=60 FM_TEST_TICK_GATE="$gate" \
      bash "$ROOT/bin/fm-spawn.sh" "$wid" "$wproject" --backend tmux --harness codex --allow-api-key \
        --mode local-only --yolo off --owned-path scripts 2>&1)
    rc=$?
    "$REAL_TMUX" set-environment -gu FM_TEST_SLOT_WAIT_CASE
    [ "$rc" -ne 0 ] || fail "$shape provisioning wait admitted a worker: $out"
    if [ "$shape" = busy ]; then
      assert_contains "$out" 'did not start provisioning within 600s' 'a shell that never started the helper was not bounded'
    else
      assert_contains "$out" 'provisioning reached the absolute extreme 1800s' 'a stalled provisioner was not bounded'
      pid=$(cat "$wcase/provisioner.pid") || fail 'stalled provisioner never started'
      ! kill -0 "$pid" 2>/dev/null || fail "stalled provisioner $pid survived its cancelled attempt"
    fi
    assert_contains "$out" 'its helper is stopped and no worker admitted' "$shape refusal did not confirm its helper stopped"
    assert_grep 'recovery=slot-provision-refused' "$FM_HOME/state/$wid.meta" "$shape refusal lost recovery metadata"
    [ "$(git -C "$wcopy" rev-parse HEAD)" = "$tip" ] || fail "$shape refusal moved the assigned checkout off the tip it was moved to"
    # Main 1886 CUT: nothing is switched back. The preparation detached the copy before the move; the prior branch is where it was.
    [ "$(git -C "$wcopy" rev-parse "refs/heads/slot-wait-$shape-before")" = "$before" ] || fail "$shape refusal moved the prior branch"
    [ -e "$wcase/lease" ] || fail "$shape refusal released its assigned copy lease"
    grep -qx "fm-$wid" < <("$REAL_TMUX" list-windows -t firstmate -F '#{window_name}') || fail "$shape refusal closed its retained endpoint"
    grep -qx "$SENTINEL_WINDOW" < <("$REAL_TMUX" list-windows -t firstmate -F '#{window_id}') || fail "$shape refusal closed the unrelated sentinel"
    kill -0 "$SENTINEL_PID" 2>/dev/null || fail "$shape refusal ended the unrelated sentinel process"
    lock=$(fm_treehouse_project_lock_path "$wproject") || fail 'cannot resolve the case project lock'
    (. "$ROOT/bin/fm-project-lock-lib.sh" && fm_project_lock_try "$lock" probe && fm_project_lock_release "$lock") \
      || fail "$shape refusal still holds its project lock"
    # Releasing the stalled program afterwards can neither start nor finish a helper.
    touch "$wcase/release"
    if [ "$shape" = busy ]; then
      fm_test_wait_until --while-alive "$("$REAL_TMUX" display-message -p -t "firstmate:fm-$wid" '#{pane_pid}')" \
        -- pane_shows "firstmate:fm-$wid" 'No such file' || true
      grep -q 'No such file' < <("$REAL_TMUX" capture-pane -p -t "firstmate:fm-$wid") || fail 'the late shell never reached the cancelled helper line'
      [ ! -e "$wcase/provisioner.pid" ] || fail 'a shell that started late ran the cancelled provisioner'
    else
      /bin/sleep 1  # fixed-wait: negative-assertion - the released, cancelled provisioner may not write a late PASS
    fi
    [ ! -e "$wcase/late-pass" ] || fail "$shape cancelled provisioner wrote a late PASS"
    [ ! -e "$FM_HOME/state/$wid.meta" ] || ! grep -q '^slot_manifest=' "$FM_HOME/state/$wid.meta" || fail "$shape refusal recorded a manifest"
    pass "tmux $shape provisioning wait is bounded and stops only its own helper before restoring the copy"
  }
  run_slot_wait_case stalled
  printf 'MODE=success\nLEASE=%q\nPIDFILE=%q\nALLOW=%q\nARRIVED=%q\nDEST=%q\nTICKS=%q\n' \
    "$SLOT_CASE/lease" "$SLOT_CASE/get-pid" "$SLOT_CASE/allow" "$SLOT_CASE/arrived" "$SLOT_COPY" "$SLOT_CASE/ticks" > "$TMP_ROOT/get-config"

  # A contract fixture supplies a transient refusal. The public control path,
  # real terminal/process liveness, prior refs and checkout are not mocked.
  standin=$(fm_agent_standin "$SLOT_CASE/native") || {
    echo 'skip: no native stand-in for public retained-slot relaunch'
    exit 0
  }
  ln -s "$standin" "$SLOT_CASE/native/codex"
  cat > "$FAKEBIN/codex" <<SH
#!/usr/bin/env bash
case "\${1:-}" in --version) echo 'codex-cli 0.153.4'; exit 0 ;; --help) exit 0 ;; esac
printf '%s\\n' "\${FM_TASK_ID:-unset}" >> '$SLOT_CASE/admitted'
exec '$SLOT_CASE/native/codex' "\$@"
SH
  chmod +x "$FAKEBIN/codex"
  "$REAL_TMUX" kill-window -t "firstmate:fm-$SLOT_ID"
  # The earlier task is retired, so its record no longer holds the copy; a live record naming it would be refused by
  # the relaunch's copy-custody check before the provisioner this case exercises ever runs.
  rm -f "$FM_HOME/state/$SLOT_ID.meta"
  git -C "$SLOT_COPY" checkout -qb retained-ahead
  printf 'prior work must survive recovery\n' >> "$SLOT_COPY/README.md"
  git -C "$SLOT_COPY" add README.md
  git -C "$SLOT_COPY" -c user.name=Tests -c user.email=tests@example.invalid commit -qm 'fixture retained ahead work'
  prior_head=$(git -C "$SLOT_COPY" rev-parse HEAD)
  # A copy whose HEAD neither origin's default branch nor the selected base holds is skipped untouched, so the earlier
  # work is first landed on origin and on the project's main; it is the baseline every preparation below starts from.
  git -C "$SLOT_COPY" push -q origin "HEAD:refs/heads/main"
  git -C "$SLOT_PROJECT" pull -q --ff-only origin main
  slot_base=$prior_head
  cp "$SLOT_COPY/README.md" "$SLOT_CASE/prior-readme"
  cp "$SLOT_CASE/manifest.json" "$SLOT_CASE/manifest-before"
  touch "$SLOT_CASE/refuse"
  "$REAL_TMUX" set-environment -g FM_TEST_SLOT_REFUSE "$SLOT_CASE/refuse"
  RETRY_ID="get-slot-recovery-$$"
  fm_test_spawn_brief "$FM_HOME" "$RETRY_ID" 'Recover the same retained copy and exact declared scope.'
  # A copy that is dirty at the proof is skipped, so the dirt appears after the proof, at the preparation's own read.
  fm_test_late_dirt_shim "$FAKEBIN" "$SLOT_COPY" "$SLOT_COPY/README.md" 'uncommitted prior work must survive'
  out=$(FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$FAKEBIN:$PATH" \
    bash "$ROOT/bin/fm-spawn.sh" "$RETRY_ID" "$SLOT_PROJECT" --backend tmux --harness codex --allow-api-key \
      --mode local-only --yolo off --owned-path scripts --owned-path README.md 2>&1)
  rc=$?
  rm -f "$FAKEBIN/git" "$FAKEBIN/late-dirt.done"
  [ "$rc" -ne 0 ] || fail 'dirty pre-preparation refusal admitted the task'
  assert_contains "$out" dirty_worktree 'initial refusal did not stop before preparation'
  assert_absent "$SLOT_CASE/admitted" 'refused task entered the harness'
  cmp -s "$SLOT_CASE/manifest.json" "$SLOT_CASE/manifest-before" || fail 'refusal overwrote the prior declaration'
  [ "$(git -C "$SLOT_COPY" rev-parse HEAD)" = "$prior_head" ] || fail 'dirty refusal moved the prior checkout'
  # Preserve the dirty work outside the copy and restore the tracked file (a commit would put HEAD ahead of the recorded
  # base, which the move refuses), then let the public retry finish first-admission preparation but refuse provision.
  cp "$SLOT_COPY/README.md" "$SLOT_CASE/preserved-dirt"
  git -C "$SLOT_COPY" checkout -q -- README.md
  out=$(FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$FAKEBIN:$PATH" \
    bash "$ROOT/bin/fm-control.sh" "$RETRY_ID" relaunch --note 'Prior dirty work is committed; finish the original preparation without replacing its owner.' 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail 'first prepared retry bypassed the transient provisioner refusal'
  assert_contains "$out" manifest_live_owner 'first prepared retry lost the actual provisioner refusal'
  [ "$(git -C "$SLOT_COPY" rev-parse HEAD)" = "$prior_head" ] || fail 'prepared refusal did not restore the prior checkout'
  # Upstream advances between refused relaunches. The already prepared task
  # branch must remain at A rather than being freshened to this new B.
  printf 'later upstream work\n' > "$SLOT_PROJECT/upstream-change"
  git -C "$SLOT_PROJECT" add upstream-change
  git -C "$SLOT_PROJECT" -c user.name=Tests -c user.email=tests@example.invalid commit -qm 'fixture upstream advances after prepared refusal'
  git -C "$SLOT_PROJECT" push -q origin main
  [ "$(git -C "$SLOT_COPY" rev-parse origin/main)" != "$slot_base" ] || fail 'upstream advancement setup was vacuous'
  out=$(FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$FAKEBIN:$PATH" \
    bash "$ROOT/bin/fm-control.sh" "$RETRY_ID" relaunch --note 'The provisioner still refuses; do not replace the prepared commit when upstream advances.' 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail 'repeat retry bypassed the provisioner refusal'
  assert_contains "$out" manifest_live_owner "repeat retry stranded or replaced its prepared identity: $out"
  [ "$(git -C "$SLOT_COPY" rev-parse "fm/$RETRY_ID")" = "$slot_base" ] || fail 'repeat retry moved the prepared branch'
  [ "$(git -C "$SLOT_COPY" rev-parse HEAD)" = "$prior_head" ] || fail 'repeat refusal changed the restored prior checkout'
  cmp -s "$SLOT_CASE/manifest.json" "$SLOT_CASE/manifest-before" || fail 'repeat refusal overwrote the prior declaration'
  assert_absent "$SLOT_CASE/admitted" 'repeated refusal entered the harness'
  # Removing the fixture's refusal is not provisioner proof; the separate real
  # provisioner smoke must establish holder-exit adoption against its own guard.
  rm "$SLOT_CASE/refuse"
  git -C "$SLOT_COPY" checkout -q "fm/$RETRY_ID"
  printf 'independent prepared-branch work\n' > "$SLOT_COPY/prepared-change"
  git -C "$SLOT_COPY" add prepared-change
  git -C "$SLOT_COPY" -c user.name=Tests -c user.email=tests@example.invalid commit -qm 'fixture changed prepared branch'
  changed_head=$(git -C "$SLOT_COPY" rev-parse HEAD)
  git -C "$SLOT_COPY" checkout -q retained-ahead
  out=$(FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$FAKEBIN:$PATH" \
    bash "$ROOT/bin/fm-control.sh" "$RETRY_ID" relaunch --note 'The refusal cleared but independent prepared-branch work must not be reset.' 2>&1)
  rc=$?
  [ "$rc" -ne 0 ] || fail 'relaunch admitted a changed prepared branch'
  assert_contains "$out" 'changed or is missing since provisioning refusal' 'changed prepared branch lost its refusal cause'
  [ "$(git -C "$SLOT_COPY" rev-parse "fm/$RETRY_ID")" = "$changed_head" ] || fail 'relaunch reset independent prepared-branch work'
  [ "$(git -C "$SLOT_COPY" rev-parse HEAD)" = "$prior_head" ] || fail 'relaunch moved the prior ahead checkout on refusal'
  assert_absent "$SLOT_CASE/admitted" 'changed prepared branch entered the harness'
  # Explicitly preserve the injected fixture work on its own named branch and
  # recreate the original prepared ref; no force, reset or manifest edit.
  git -C "$SLOT_COPY" branch -m "fm/$RETRY_ID" retained-prepared-change
  git -C "$SLOT_COPY" branch "fm/$RETRY_ID" "$slot_base"
  out=$(FM_ROOT_OVERRIDE='' FM_SPAWN_NO_GUARD=1 PATH="$FAKEBIN:$PATH" \
    bash "$ROOT/bin/fm-control.sh" "$RETRY_ID" relaunch --note 'The transient refusal cleared; resume the exact assigned copy.' 2>&1)
  rc=$?
  expect_code 0 "$rc" "public retained-copy relaunch failed: $out"
  [ "$(cat "$SLOT_CASE/admitted")" = "$RETRY_ID" ] || fail 'relaunch did not admit the same task'
  [ "$(git -C "$SLOT_COPY" rev-parse HEAD)" = "$slot_base" ] || fail 'relaunch selected the old ahead work instead of the prepared baseline'
  [ "$(git -C "$SLOT_COPY" branch --show-current)" = "fm/$RETRY_ID" ] || fail 'relaunch selected the wrong task branch'
  [ "$(git -C "$SLOT_COPY" rev-parse retained-ahead)" = "$prior_head" ] || fail 'relaunch moved the prior branch'
  git -C "$SLOT_COPY" show retained-ahead:README.md > "$SLOT_CASE/retained-readme"
  cmp -s "$SLOT_CASE/prior-readme" "$SLOT_CASE/retained-readme" || fail 'relaunch lost prior committed contents'
  python3 - "$SLOT_CASE/manifest.json" "$SLOT_COPY" "$RETRY_ID" "$slot_base" <<'PY'
import json, sys
record = json.load(open(sys.argv[1]))
assert record['worktree_path'] == sys.argv[2]
assert record['owner_id'] == sys.argv[3]
assert record['branch'] == 'fm/' + sys.argv[3]
assert record['base_sha'] == sys.argv[4]
assert record['owned_paths'] == ['scripts', 'README.md']
PY
  rc=$?
  expect_code 0 "$rc" 'relaunch changed the retained scope, copy or task identity'
  [ -e "$SLOT_CASE/lease" ] || fail 'relaunch released its assigned copy lease'
  assert_absent "$SLOT_COPY/.claude/worktrees" 'relaunch created nested isolation'
  pass 'tmux public relaunch recovers refusal with exact scope and prepared base while preserving prior work'
fi
