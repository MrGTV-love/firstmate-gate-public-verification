#!/usr/bin/env bash
# Behavior tests for Step 5a Pre-Landing Finished-Session Janitor
# (bin/fm-session-janitor-lib.sh, bin/fm-control.sh Stage 1 admission & locks,
# bin/fm-idle-session-reap.sh scan/janitor-scan/reap, bin/fm-idle-reap-lib.sh,
# bin/fm-teardown.sh cleanup, no-mistakes SQLite, Option A crew-state/open-loops,
# and moving-inputs compatibility).
# shellcheck disable=SC2030,SC2031 # Test subshells intentionally isolate shim PATH overrides.
set -u

# shellcheck source=tests/fm-session-janitor-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-session-janitor-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-session-janitor)
trap j_cleanup_all EXIT

make_ctrl_stub() {  # <dir> <mode-file> <log-file>
  local mode_f=$2 log_f=$3 stub="$1/ctrl-stub.sh"
  cat > "$stub" <<SH
#!/usr/bin/env bash
set -u
id=\${1:-} verb=\${2:-}
printf '%s|%s\n' "\$id" "\$verb" >> "$log_f"
mode=\$(cat "$mode_f" 2>/dev/null || echo ok)
case "\$mode" in
  ok)
    meta="\$FM_STATE_OVERRIDE/\$id.meta"
    sg=\$(sed -n 's/^spawn_gen=//p' "\$meta" | head -n 1)
    win=\$(sed -n 's/^window=//p' "\$meta" | head -n 1)
    gen=\$(cat "\$FM_STATE_OVERRIDE/\$id.busy-gen" 2>/dev/null || true)
    [ -n "\$gen" ] || gen=\$(sed -n 's/^busy_gen=//p' "\$meta" | head -n 1)
    [ -n "\$gen" ] || gen=g1
    "$ROOT/bin/fm-busy-event.sh" retire "\$FM_STATE_OVERRIDE" "\$id" --gen "\$gen" >/dev/null 2>&1 || true
    python3 -c 'import sys; p=sys.argv[1]; s=[l for l in open(p) if not l.startswith("busy_gen=")]; open(p,"w").writelines(s)' "\$meta"
    printf 'gen=%s\n' "\$gen" > "\$FM_STATE_OVERRIDE/\$id.control-exit"
    printf 'task=%s\ngen=%s\nspawn_gen=%s\nwindow=%s\nstage=exited\nts=%s\n' \
      "\$id" "\$gen" "\$sg" "\$win" "\$(date +%s)" > "\$FM_STATE_OVERRIDE/\$id.janitor-exit"
    printf 'stopped\n'
    exit 0
    ;;
  lock-busy)
    echo "error: another lifecycle action is already running for task \$id" >&2
    exit 76
    ;;
  refuse)
    echo "REFUSED: janitor exit refused in stub" >&2
    exit 1
    ;;
esac
SH
  chmod +x "$stub"
  printf '%s\n' "$stub"
}

test_janitor_admission_matrix() {
  local home out ctrl_mode ctrl_log ctrl_bin id workpair proj wt
  home=$(j_make_home matrix)
  ctrl_mode="$home/ctrl-mode"
  ctrl_log="$home/ctrl-log"
  printf 'ok\n' > "$ctrl_mode"
  rm -f "$ctrl_log"
  ctrl_bin=$(make_ctrl_stub "$home" "$ctrl_mode" "$ctrl_log")
  export FM_IDLE_JANITOR_CONTROL_BIN="$ctrl_bin"
  export FM_IDLE_JANITOR_CLOSE_PANE=0

  # Eligible ships and scout-noreport.
  for id in elig-merge elig-pipe elig-scout; do
    workpair=$(j_git_worktree "$home" "p-$id" "b-$id")
    proj=${workpair%%$'\t'*}
    wt=${workpair#*$'\t'}
    if [ "$id" = elig-merge ]; then
      j_mk_task "$home" "$id" ship idle "done [at=$OLD]: PR https://github.com/acme/w/pull/10" -- \
        "project=$proj" "worktree=$wt" "branch=b-$id" "pr=https://github.com/acme/w/pull/10"
    elif [ "$id" = elig-pipe ]; then
      j_mk_task "$home" "$id" ship idle "done [at=$OLD]: finished implementation" -- \
        "project=$proj" "worktree=$wt" "branch=b-$id"
    else
      j_mk_task "$home" "$id" scout idle "done [at=$OLD]: waiting report" -- \
        "project=$proj" "worktree=$wt" "branch=b-$id"
      rm -f "$home/data/$id/report.md"
    fi
  done

  # Excluded tasks.
  workpair=$(j_git_worktree "$home" p-frozen frozen-b)
  proj=${workpair%%$'\t'*}
  wt=${workpair#*$'\t'}
  j_mk_task "$home" excl-busy ship busy "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "branch=b1" "pr=https://github.com/acme/w/pull/11"
  j_mk_task "$home" excl-unk ship none "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "branch=b2" "pr=https://github.com/acme/w/pull/12"
  j_mk_task "$home" excl-steer ship idle "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "branch=b3" "pr=https://github.com/acme/w/pull/13"
  mkdir -p "$home/state/excl-steer.inbox"; : > "$home/state/excl-steer.inbox/001.msg"
  j_mk_task "$home" excl-paused ship idle "paused [at=$OLD]: waiting external" -- "project=$proj" "worktree=$wt" "branch=b4"
  j_mk_task "$home" excl-blocked ship idle "blocked [at=$OLD]: missing key" -- "project=$proj" "worktree=$wt" "branch=b5"
  j_mk_task "$home" excl-dec ship idle "needs-decision [at=$OLD]: pick path" -- "project=$proj" "worktree=$wt" "branch=b6"
  j_mk_task "$home" excl-fail ship idle "failed [at=$OLD]: build red" -- "project=$proj" "worktree=$wt" "branch=b7"
  j_mk_task "$home" excl-sm secondmate idle "done [at=$OLD]: steady" -- "project=$proj" "worktree=$wt"
  j_mk_task "$home" excl-remote ship idle "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "remote_host=host2"
  j_mk_task "$home" excl-zellij ship idle "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "backend=zellij" "zellij_session=z1" "zellij_tab=t1"
  j_mk_task "$home" excl-young-done ship idle "done [at=$((NOW - 120))]: fresh" -- "project=$proj" "worktree=$wt"
  j_mk_task "$home" excl-young-busy ship idle "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "pr=https://github.com/acme/w/pull/14"
  printf 'v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=%s\n' "$((NOW - 120))" > "$home/state/excl-young-busy.busy-state"
  j_mk_task "$home" excl-relaunch ship idle "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "pr=https://github.com/acme/w/pull/15"
  printf 'phase=running\n' > "$home/state/excl-relaunch.control-relaunch"
  j_mk_task "$home" excl-opendec ship idle "question: confirm deploy?" "done [at=$OLD]: PR ready" -- "project=$proj" "worktree=$wt" "pr=https://github.com/acme/w/pull/16"

  # Held task + frozen project task via real fm-captain-hold.sh.
  j_mk_task "$home" excl-hold ship idle "done [at=$OLD]: finished" -- "project=$home/projects/p-elig-pipe" "worktree=$wt" "pr=https://github.com/acme/w/pull/17"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" hold excl-hold \
    --title "Hold task" --boundary owner-rule-change --if-no "Keep open" --reason "owner hold" --repo p-elig-pipe >/dev/null || fail "hold failed"
  j_mk_task "$home" excl-frozen ship idle "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "branch=frozen-b" "pr=https://github.com/acme/w/pull/18"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" hold freeze-p \
    --title "Freeze project" --boundary owner-rule-change --if-no "Keep frozen" --reason "owner freeze" --repo p-frozen >/dev/null || fail "freeze hold failed"
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" freeze freeze-p --project p-frozen >/dev/null || fail "freeze failed"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" janitor-scan) || fail "janitor-scan failed: $out"
  j_expect_class "$out" elig-merge janitor-exit "awaiting-merge eligible"
  j_expect_class "$out" elig-pipe janitor-exit "awaiting-pipeline eligible"
  j_expect_class "$out" elig-scout janitor-exit "scout-noreport eligible"
  for id in excl-busy excl-unk excl-steer excl-paused excl-blocked excl-dec excl-fail excl-sm excl-remote excl-zellij excl-young-done excl-young-busy excl-relaunch excl-opendec excl-hold excl-frozen; do
    j_expect_class "$out" "$id" janitor-keep "excluded task $id kept in janitor-scan"
  done
  assert_absent "$ctrl_log" "janitor-scan must invoke 0 control calls"
  assert_absent "$home/state/elig-merge.janitor-exit" "janitor-scan must write 0 exit receipts"

  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" reap) || fail "reap failed: $out"
  j_expect_class "$out" elig-merge janitor-exited "elig-merge acted"
  j_expect_class "$out" elig-pipe janitor-exited "elig-pipe acted"
  j_expect_class "$out" elig-scout janitor-exited "elig-scout acted"
  assert_equals "3" "$(wc -l < "$ctrl_log" | tr -d ' ')" "exactly 3 eligible tasks invoked control exit"
  for id in excl-busy excl-unk excl-steer excl-paused excl-blocked excl-dec excl-fail excl-sm excl-remote excl-zellij excl-young-done excl-young-busy excl-relaunch excl-opendec excl-hold excl-frozen; do
    assert_absent "$home/state/$id.control-exit" "excluded $id has no .control-exit"
    assert_absent "$home/state/$id.janitor-exit" "excluded $id has no .janitor-exit"
  done

  # Unbound secondmate home fail-closed check.
  local sm
  sm=$(j_make_home sm-unbound)
  printf 'sm1\n' > "$sm/.fm-secondmate-home"
  workpair=$(j_git_worktree "$sm" p-sm b-sm)
  j_mk_task "$sm" sm-ship ship idle "done [at=$OLD]: PR https://github.com/acme/w/pull/19" -- \
    "project=${workpair%%$'\t'*}" "worktree=${workpair#*$'\t'}" "branch=b-sm" "pr=https://github.com/acme/w/pull/19"
  out=$(FM_HOME="$sm" FM_STATE_OVERRIDE="$sm/state" FM_DATA_OVERRIDE="$sm/data" "$REAP" janitor-scan) || fail "unbound sm janitor-scan failed"
  j_expect_class "$out" sm-ship janitor-keep "unbound secondmate ordinary ship stays janitor-keep"

  unset FM_IDLE_JANITOR_CONTROL_BIN FM_IDLE_JANITOR_CLOSE_PANE
  pass "admission matrix separates all eligible ship/scout tasks from excluded, held, frozen, and unbound-secondmate tasks"
}

send_b_done() { { [ -z "$2" ] || ! kill -0 "$2" 2>/dev/null; } && [ -s "$1/send-b.rc" ]; }
test_stage1_locks_send_orders_and_busy_race() {
  local lab home wt proj workpair out rc gen pid_send
  lab="$TMP_ROOT/tmux-s1"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  unset FM_IDLE_JANITOR_CONTROL_BIN FM_IDLE_JANITOR_CLOSE_PANE

  # (a) Clean Stage 1 exit with SessionEnd retire + CONTROL_META_LOCK_HELD=1 + real .janitor-exit.
  home=$(j_make_home s1-clean)
  workpair=$(j_git_worktree "$home" p1 b-a)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" t-clean ship idle "done [at=$OLD]: awaiting merge" -- "project=$proj" "worktree=$wt" "branch=b-a"
  gen=$(cat "$home/state/t-clean.busy-gen")
  j_spawn_tmux_claude "$home" t-clean "$wt" 1 0 fmses
  rc=0
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_JANITOR_ADMISSION=1 "$ROOT/bin/fm-control.sh" t-clean exit 2>&1) || rc=$?
  expect_code 0 "$rc" "(a) clean Stage 1 failed: $out"
  assert_contains "$out" "stopped" "(a) stopped output"
  assert_absent "$home/state/t-clean.busy-gen" "(a) busy-gen retired"
  assert_absent "$home/state/t-clean.busy-state" "(a) busy-state retired"
  [ -z "$(fm_meta_get "$home/state/t-clean.meta" busy_gen)" ] || fail "(a) meta busy_gen cleared without deadlock"
  j_assert_line "gen=$gen" "$home/state/t-clean.control-exit" "(a) control-exit gen preserved"
  j_assert_line "stage=exited" "$home/state/t-clean.janitor-exit" "(a) bound janitor-exit written"
  j_assert_line "spawn_gen=sg-t-clean" "$home/state/t-clean.janitor-exit" "(a) spawn_gen bound"
  assert_absent "$home/state/t-clean.busy-state.lock" "(a) busy-state.lock released"

  # (b) Already-stopped open shell pane with stale .control-exit=stale1 refuses cleanly.
  home=$(j_make_home s1-stopped)
  workpair=$(j_git_worktree "$home" p1 b-b)
  wt=${workpair#*$'\t'} proj=${workpair%%$'\t'*}
  j_mk_task "$home" t-dead ship none "done [at=$OLD]: finished" -- "project=$proj" "worktree=$wt" "branch=b-b"
  printf 'gen=stale1\n' > "$home/state/t-dead.control-exit"
  "$J_TMUX_SHIM/tmux" new-window -d -t "=fmses:" -n "fm-t-dead" -c "$wt" -- /bin/sh
  rc=0
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_JANITOR_ADMISSION=1 "$ROOT/bin/fm-control.sh" t-dead exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "(b) stopped task must refuse Stage 1 exit: $out"
  j_assert_line "gen=stale1" "$home/state/t-dead.control-exit" "(b) stale control-exit preserved"
  assert_absent "$home/state/t-dead.janitor-exit" "(b) no janitor-exit written"

  # (c) Order-A steer via real fm-send.sh arrives BEFORE Stage 1 -> refuses cleanly.
  home=$(j_make_home s1-order-a)
  workpair=$(j_git_worktree "$home" p1 b-c)
  wt=${workpair#*$'\t'} proj=${workpair%%$'\t'*}
  j_mk_task "$home" t-ord-a ship idle "done [at=$OLD]: awaiting merge" -- "project=$proj" "worktree=$wt" "branch=b-c"
  j_spawn_tmux_claude "$home" t-ord-a "$wt" 0 0 fmses
  PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$ROOT/bin/fm-send.sh" t-ord-a "steer before janitor" >/dev/null 2>&1 || fail "(c) fm-send failed"
  rc=0
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_JANITOR_ADMISSION=1 "$ROOT/bin/fm-control.sh" t-ord-a exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "(c) Order-A steered task must refuse: $out"
  assert_contains "$out" "unhandled instruction" "(c) Order-A steer refused specifically for steer-pending"
  assert_equals "alive" "$(
    # shellcheck source=bin/fm-backend.sh
    . "$ROOT/bin/fm-backend.sh"
    PATH="$J_TMUX_SHIM:$PATH" fm_backend_agent_state tmux fmses:fm-t-ord-a
  )" "(c) agent stayed alive"

  # (d) Order-B concurrent fm-send.sh blocked by Stage 1 CONTROL_META_LOCK runs after Stage 1 -> inbox stops Stage 2!
  home=$(j_make_home s1-order-b)
  workpair=$(j_git_worktree "$home" p1 b-d)
  wt=${workpair#*$'\t'} proj=${workpair%%$'\t'*}
  j_mk_task "$home" t-ord-b ship idle "done [at=$OLD]: awaiting merge" -- "project=$proj" "worktree=$wt" "branch=b-d"
  mkdir -p "$home/state/t-ord-b.inbox"
  printf 'prior\n' > "$home/state/t-ord-b.inbox/007.done"
  j_spawn_tmux_claude "$home" t-ord-b "$wt" 1 0 fmses
  cat > "$lab/hook-order-b.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = send-keys ] && [ ! -f "$home/order-b.fired" ] && [ -f "$home/state/t-ord-b.control-exit" ]; then
  : > "$home/order-b.fired"
  (
    PATH="$J_TMUX_SHIM:\$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      FM_TASK_INBOX_LOCK_WAIT_SECS=30 "$ROOT/bin/fm-send.sh" t-ord-b "Order-B steer waiting on meta lock"
    echo \$? > "$home/send-b.rc"
  ) </dev/null > "$home/send-b.out" 2>&1 &
  echo \$! > "$home/send-b.pid"
  # Give background fm-send a brief spin so it observes HELD meta lock before Stage 1 finishes.
  i=0; while [ "\$i" -lt 10 ]; do [ -e "$home/state/.meta-t-ord-b.lock" ] || break; sleep 0.05; i=\$((i+1)); done
fi
SH
  chmod +x "$lab/hook-order-b.sh"
  rc=0
  out=$(FM_JANITOR_TMUX_HOOK="$lab/hook-order-b.sh" PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 \
    FM_CONTROL_POLL=0.2 "$ROOT/bin/fm-control.sh" t-ord-b exit 2>&1) || rc=$?
  expect_code 0 "$rc" "(d) Stage 1 completed cleanly: $out"
  pid_send=$(cat "$home/send-b.pid" 2>/dev/null || true)
  fm_test_wait_until --progress-file "$home/send-b.rc" --progress-file "$home/send-b.out" -- send_b_done "$home" "$pid_send" || true
  expect_code 0 "$(cat "$home/send-b.rc" 2>/dev/null || echo 1)" "(d) Order-B fm-send succeeded after Stage 1 lock release: $(cat "$home/send-b.out" 2>/dev/null)"
  assert_present "$home/state/t-ord-b.inbox/001.msg" "(d) inbox msg landed after Stage 1"
  j_assert_line "stage=exited" "$home/state/t-ord-b.janitor-exit" "(d) janitor-exit intact before Stage 2"
  # Now Stage 2 must see the inbox message and keep the open shell pane!
  (
    PATH="$J_TMUX_SHIM:$PATH"
    j_source_idle_reap_lib
    fm_janitor_close_pane_safe "$home" "$home/state" "$home/data" t-ord-b
    [ "$FM_JANITOR_ACTION_CLASS" = janitor-keep ]
  ) || fail "(d) Stage 2 must keep steered pane open"
  grep -qxF fm-t-ord-b < <("$J_TMUX_SHIM/tmux" list-windows -t "=fmses" -F '#{window_name}') || fail "(d) tmux pane kept open"

  # (e) Busy transition inside busy-state.lock before submit & (f) Direct pending text in composer.
  home=$(j_make_home s1-ef)
  workpair=$(j_git_worktree "$home" p1 b-ef)
  wt=${workpair#*$'\t'} proj=${workpair%%$'\t'*}
  j_mk_task "$home" t-ef ship idle "done [at=$OLD]: awaiting merge" -- "project=$proj" "worktree=$wt" "branch=b-ef"
  gen=$(cat "$home/state/t-ef.busy-gen")
  j_spawn_tmux_claude "$home" t-ef "$wt" 0 0 fmses
  # (f) Direct pending text in composer refuses without sending /exit.
  "$J_TMUX_SHIM/tmux" send-keys -t "fmses:fm-t-ef" -l "/draft"
  rc=0
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_JANITOR_ADMISSION=1 "$ROOT/bin/fm-control.sh" t-ef exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "(f) pending composer must refuse: $out"
  assert_contains "$out" "pending text" "(f) refused specifically for pending composer"
  "$J_TMUX_SHIM/tmux" send-keys -t "fmses:fm-t-ef" C-u
  # (e) Transition busy right as composer capture finishes (before busy-state.lock check).
  cat > "$lab/hook-e.sh" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = capture-pane ] && [ ! -f "$home/e.fired" ]; then
  : > "$home/e.fired"
  "$ROOT/bin/fm-busy-event.sh" apply "$home/state" t-ef busy --gen "$gen" --source claude-hook --event UserPromptSubmit >/dev/null 2>&1 || true
fi
SH
  chmod +x "$lab/hook-e.sh"
  rc=0
  out=$(FM_JANITOR_TMUX_HOOK="$lab/hook-e.sh" PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 \
    "$ROOT/bin/fm-control.sh" t-ef exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "(e) busy transition detected inside busy-state.lock must refuse: $out"
  assert_contains "$out" "aborted because busy-state is 'busy" "(e) busy-state.lock caught busy"
  assert_absent "$home/state/t-ef.control-exit" "(e) control-exit not written"

  # (g1) & (g2) Disclosed post-busy-state.lock / pre-submit busy race.
  for sub in g1 g2; do
    local hold_f=0 retire_f=1 id="t-$sub"
    [ "$sub" = g1 ] && { hold_f=1; retire_f=0; }
    home=$(j_make_home "s1-$sub")
    workpair=$(j_git_worktree "$home" p1 "b-$sub")
    wt=${workpair#*$'\t'} proj=${workpair%%$'\t'*}
    j_mk_task "$home" "$id" ship idle "done [at=$OLD]: awaiting merge" -- "project=$proj" "worktree=$wt" "branch=b-$sub"
    gen=$(cat "$home/state/$id.busy-gen")
    j_spawn_tmux_claude "$home" "$id" "$wt" "$retire_f" "$hold_f" fmses
    cat > "$lab/hook-$sub.sh" <<SH
#!/usr/bin/env bash
if [ ! -f "$home/$sub.fired" ] && [ -f "$home/state/$id.control-exit" ]; then
  : > "$home/$sub.fired"
  [ ! -e "$home/state/$id.busy-state.lock" ] || { echo "busy-state.lock STILL HELD before submit!" >&2; exit 9; }
  "$ROOT/bin/fm-busy-event.sh" apply "$home/state" "$id" busy --gen "$gen" --source claude-hook --event UserPromptSubmit \
    > "$home/$sub.apply.out" 2>&1 || exit 8
  printf 'wrote_busy_unlocked\n' > "$home/$sub.sync"
fi
SH
    chmod +x "$lab/hook-$sub.sh"
    rc=0
    out=$(FM_JANITOR_TMUX_HOOK="$lab/hook-$sub.sh" PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" \
      FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      FM_IDLE_JANITOR_ADMISSION=1 FM_CONTROL_EXIT_WAIT=1 FM_CONTROL_POLL=0.2 \
      "$ROOT/bin/fm-control.sh" "$id" exit 2>&1) || rc=$?
    j_assert_line "wrote_busy_unlocked" "$home/$sub.sync" "($sub) busy written without lock deadlock before submit"
    if [ "$sub" = g1 ]; then
      [ "$rc" -ne 0 ] || fail "(g1) staying alive past EXIT_WAIT must fail nonzero: $out"
      assert_present "$home/state/$id.busy-gen" "(g1) busy-gen intact"
      assert_grep "state=busy" "$home/state/$id.busy-state" "(g1) busy-state busy"
      j_assert_line "gen=$gen" "$home/state/$id.control-exit" "(g1) delivered-exit control-exit retained"
      assert_absent "$home/state/$id.janitor-exit" "(g1) no janitor-exit"
    else
      expect_code 0 "$rc" "(g2) SessionEnd retire + exit succeeded without deadlock: $out"
      assert_absent "$home/state/$id.busy-gen" "(g2) busy-gen retired"
      assert_absent "$home/state/$id.busy-state" "(g2) busy-state retired"
      [ -z "$(fm_meta_get "$home/state/$id.meta" busy_gen)" ] || fail "(g2) meta busy_gen cleared despite early SessionEnd retire"
      j_assert_line "gen=$gen" "$home/state/$id.control-exit" "(g2) control-exit gen matched"
      j_assert_line "stage=exited" "$home/state/$id.janitor-exit" "(g2) bound janitor-exit published"
    fi
  done
  pass "Stage 1 locks, busy-state.lock, Order-A/B steers, and (g1)/(g2) synchronized post-lock races behave per contract"
}

grok_pane_busy() { grep -qF "Ctrl+c:cancel" < <("$J_TMUX_SHIM/tmux" capture-pane -t "fmses:fm-s2-grok" -p 2>/dev/null); }
test_stage2_close_pane_split_and_relaunch() {
  local lab home workpair proj wt out rc bg_pid gen_old gen_new
  lab="$TMP_ROOT/tmux-s2"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  unset FM_IDLE_JANITOR_CONTROL_BIN FM_IDLE_JANITOR_CLOSE_PANE

  # (a) Single-pane tmux window retained + (b) Split window + (c) Background sleep job + (d) CLOSE_PANE=0.
  home=$(j_make_home s2)
  for sub in single split bgjob; do
    workpair=$(j_git_worktree "$home" "p-$sub" "b-$sub")
    proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
    j_mk_task "$home" "s2-$sub" ship idle "done [at=$OLD]: awaiting merge" -- \
      "project=$proj" "worktree=$wt" "branch=b-$sub" "pr=https://github.com/acme/w/pull/20"
  done
  j_spawn_tmux_claude "$home" s2-single "$home/wt-p-single-b-single" 1 0 fmses
  j_spawn_tmux_claude "$home" s2-split "$home/wt-p-split-b-split" 1 0 fmses
  "$J_TMUX_SHIM/tmux" split-window -d -t "fmses:fm-s2-split" -c "$home" -- sleep 300
  "$J_TMUX_SHIM/tmux" select-pane -t "fmses:fm-s2-split.0" 2>/dev/null || true
  local split_pid bg_pane_pid
  split_pid=$("$J_TMUX_SHIM/tmux" list-panes -t "fmses:fm-s2-split" -F '#{pane_pid}' | sed -n '2p')

  # Spawn bgjob pane with job-control background sleep (pgid != tpgid so tmux agent_state reads shell/agent cleanly while pane tree still holds sleep).
  "$J_TMUX_SHIM/tmux" new-window -d -t "=fmses:" -n "fm-s2-bgjob" -c "$home/wt-p-bgjob-b-bgjob" \
    -- /bin/bash -c "set -m; /bin/sleep 300 </dev/null >/dev/null 2>&1 & echo \$! > '$home/bg.pid'; exec /usr/bin/env -i HOME='$home' PATH='/usr/bin:/bin' TERM=xterm-256color PS1='\$ ' /bin/sh"
  bg_pane_pid=$("$J_TMUX_SHIM/tmux" display-message -p -t "fmses:fm-s2-bgjob" '#{pane_pid}')
  fm_test_wait_until --while-alive "$bg_pane_pid" -- test -s "$home/bg.pid" || fail "bg sleep pid not recorded"
  "$J_TMUX_SHIM/tmux" send-keys -t "fmses:fm-s2-bgjob" "FM_SPAWN_GEN=sg-s2-bgjob $J_AGENT_BIN" Enter
  bg_pid=$(cat "$home/bg.pid" 2>/dev/null || true)
  if [ -z "$bg_pid" ] || ! kill -0 "$bg_pid" 2>/dev/null; then
    fail "bg sleep not started"
  fi
  (
    PATH="$J_TMUX_SHIM:$PATH"
    # shellcheck source=bin/fm-backend.sh
    . "$ROOT/bin/fm-backend.sh"
    fm_backend_source tmux
    fm_test_wait_until --while-alive "$bg_pid" -- j_tmux_ready fmses:fm-s2-bgjob
  ) || fail "bgjob pane fake claude failed to become ready"

  # Budget = 3 handles bgjob, single, split in one reap pass; tmux windows are never closed.
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" reap) || fail "Stage 2 reap failed: $out"
  j_expect_class "$out" s2-single janitor-exited "single-pane tmux window retained for relaunch"
  j_expect_class "$out" s2-split janitor-refused "split window refused before Stage 1 input"
  assert_absent "$home/state/s2-split.control-exit" "split window gets no deliberate-exit record"
  j_expect_class "$out" s2-bgjob janitor-exited "bgjob window kept after Stage 1"
  grep -qxF fm-s2-single < <("$J_TMUX_SHIM/tmux" list-windows -t "=fmses" -F '#{window_name}') || fail "s2-single tmux window must be retained"
  j_assert_line "stage=exited" "$home/state/s2-single.janitor-exit" "s2-single retained window keeps stage=exited"
  grep -qxF fm-s2-split < <("$J_TMUX_SHIM/tmux" list-windows -t "=fmses" -F '#{window_name}') || fail "s2-split window wrongly closed"
  grep -qxF fm-s2-bgjob < <("$J_TMUX_SHIM/tmux" list-windows -t "=fmses" -F '#{window_name}') || fail "s2-bgjob window wrongly closed"
  kill -0 "$split_pid" 2>/dev/null || fail "split pane process killed"
  kill -0 "$bg_pid" 2>/dev/null || fail "background sleep process killed"
  kill "$split_pid" "$bg_pid" 2>/dev/null || true

  # (d) CLOSE_PANE=0 leaves open shell + stage=exited .janitor-exit.
  workpair=$(j_git_worktree "$home" "p-keepopen" "b-keepopen")
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" s2-keepopen ship idle "done [at=$OLD]: awaiting merge" -- \
    "project=$proj" "worktree=$wt" "branch=b-keepopen" "pr=https://github.com/acme/w/pull/20" \
    "endpoint_task_id=s2-keepopen" "mode=direct-PR" "yolo=off" "model=default" "effort=default" "tasktmp=$home/tmp-keepopen"
  j_spawn_tmux_claude "$home" s2-keepopen "$wt" 1 0 fmses
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_JANITOR_CLOSE_PANE=0 "$REAP" reap) || fail "CLOSE_PANE=0 reap failed: $out"
  j_expect_class "$out" s2-keepopen janitor-exited "CLOSE_PANE=0 stopped agent only"
  j_assert_line "stage=exited" "$home/state/s2-keepopen.janitor-exit" "(d) janitor-exit stage=exited"
  grep -qxF fm-s2-keepopen < <("$J_TMUX_SHIM/tmux" list-windows -t "=fmses" -F '#{window_name}') || fail "(d) pane must stay open"

  # (f) Semantic busy* (rendered grok-regex) with missing .busy-state & bound .janitor-exit refuses close-pane.
  j_mk_task "$home" s2-grok ship none "done [at=$OLD]: awaiting merge" -- \
    "project=$home/projects/p-keepopen" "worktree=$home/wt-p-keepopen-b-keepopen" "branch=b-keepopen" "harness=grok" "backend=tmux" "window=fmses:fm-s2-grok" "spawn_gen=sg-g"
  sed -i.bak '/^busy_gen=/d' "$home/state/s2-grok.meta"
  "$J_TMUX_SHIM/tmux" new-window -d -t "=fmses:" -n "fm-s2-grok" -c "$home/wt-p-keepopen-b-keepopen" -- /bin/sh
  "$J_TMUX_SHIM/tmux" send-keys -t "fmses:fm-s2-grok" "printf 'Thinking (Ctrl+c:cancel)\n'" Enter
  fm_test_wait_until --while-alive "$("$J_TMUX_SHIM/tmux" display-message -p -t "fmses:fm-s2-grok" '#{pane_pid}')" -- grok_pane_busy || true
  printf 'gen=-\n' > "$home/state/s2-grok.control-exit"
  printf 'task=s2-grok\ngen=-\nspawn_gen=sg-g\nwindow=fmses:fm-s2-grok\nstage=exited\nts=%s\n' "$OLD" > "$home/state/s2-grok.janitor-exit"
  (
    PATH="$J_TMUX_SHIM:$PATH"
    j_source_idle_reap_lib
    fm_janitor_classify "$home" "$home/state" "$home/data" s2-grok close-pane
    [ "$JANITOR_CLASS" = janitor-keep ] && case "$JANITOR_REASON" in *"busy grok-regex"*) true ;; *) false ;; esac
  ) || fail "(f) semantic busy grok-regex must keep close-pane open"
  grep -qxF fm-s2-grok < <("$J_TMUX_SHIM/tmux" list-windows -t "=fmses" -F '#{window_name}') || fail "(f) pane must stay open"

  # (e) Relaunch restores worker, updates spawn_gen & arms new busy-gen invalidating stale .janitor-exit.
  mkdir -p "$home/.claude" "$lab/tasktmp"
  # fm-spawn roots task scratch in /tmp; relaunch through a copy that keeps it inside this fixture.
  # shellcheck disable=SC2016 # The search strings are literal source text.
  j_mutate_bin_copy "$lab/rl" fm-spawn.sh \
    'TASK_TMP="/tmp/fm-$ID"' "TASK_TMP=\"$lab/tasktmp/fm-\$ID\"" \
    'LAUNCH_DIR="/tmp/fm-$ID+$LAUNCH_HOME_TOKEN"' "LAUNCH_DIR=\"$lab/tasktmp/fm-\$ID+\$LAUNCH_HOME_TOKEN\""
  gen_old=$(sed -n 's/^spawn_gen=//p' "$home/state/s2-keepopen.janitor-exit")
  rc=0
  out=$(HOME="$home" CLAUDE_CONFIG_DIR="$home/.claude" PATH="$J_TMUX_SHIM:$lab/agentbin:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$lab/rl/bin/fm-control.sh" s2-keepopen relaunch --note "post-janitor resume" 2>&1) || rc=$?
  expect_code 0 "$rc" "(e) post-janitor relaunch failed: $out"
  gen_new=$(fm_meta_get "$home/state/s2-keepopen.meta" spawn_gen)
  [ -n "$gen_new" ] && [ "$gen_new" != "$gen_old" ] || fail "(e) spawn_gen not updated on relaunch"
  assert_present "$home/state/s2-keepopen.busy-gen" "(e) fresh busy-gen armed"
  assert_present "$lab/tasktmp/fm-s2-keepopen" "(e) relaunch scratch stays inside the fixture"
  out=$(PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" janitor-scan) || fail "post-relaunch scan failed"
  j_expect_class "$out" s2-keepopen janitor-keep "stale .janitor-exit invalidated by relaunch"
  pass "Stage 2 single-pane kill, split-pane/bg-job refusals, CLOSE_PANE=0, semantic busy close refusal, and relaunch work cleanly"
}

test_post_janitor_teardown_merge_prune_crew_and_loops() {
  local lab home nm_dir db workpair proj wt out rc herdr_log
  lab="$TMP_ROOT/post"
  j_init_tmux "$lab" || { echo "skip: tmux or cc unavailable"; return 0; }
  home=$(j_make_home post)
  nm_dir="$home/.no-mistakes"
  mkdir -p "$nm_dir" "$lab/herdr-bin"
  db="$nm_dir/state.sqlite"
  herdr_log="$lab/herdr.log"

  # Fake Herdr supporting running-dead (`pane_not_found`) vs stopped-server retaining pane.
  j_setup_herdr_stub "$lab/herdr-bin" "$lab/herdr-stopped" "$herdr_log" "$lab/herdr-ensure.log"

  # 1. Closed-pane NM-backed & no-run ships (tmux), 2. Open-pane CLOSE_PANE=0 NM & no-run,
  # 3. Running-Herdr dead pane, 4. Stopped-Herdr saved pane, 5. Open .control-exit only,
  # 6. Semantic busy* (`herdr-native` & `grok-regex`) with missing .busy-state + .janitor-exit,
  # 7. Vanished working negative control.
  local id
  for id in nm-closed nm-open norun-closed norun-open herdr-dead herdr-stopped ctrl-only sem-busy work-gone; do
    workpair=$(j_git_worktree "$home" "p-$id" "b-$id")
    proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
    fm_git_add_origin "$proj" "$home/origin-$id.git"
    git -C "$wt" push -q origin "b-$id"
    j_mk_task "$home" "$id" ship none "done [at=$OLD]: PR https://github.com/acme/w/pull/30" -- \
      "project=$proj" "worktree=$wt" "branch=b-$id" "pr=https://github.com/acme/w/pull/30" "backend=tmux" "window=fmses:fm-$id" "spawn_gen=sg-$id"
    sed -i.bak '/^busy_gen=/d' "$home/state/$id.meta"
  done
  # Override working negative control status to started/working!
  printf 'started [at=%s]: editing\n' "$OLD" > "$home/state/work-gone.status"
  # Open shell windows for nm-open and norun-open ONLY.
  "$J_TMUX_SHIM/tmux" has-session -t "=fmses" 2>/dev/null \
    || "$J_TMUX_SHIM/tmux" new-session -d -s fmses -n _ctrl -c "$home" -- /bin/sh
  for id in nm-open norun-open; do
    "$J_TMUX_SHIM/tmux" new-window -d -t "=fmses:" -n "fm-$id" -c "$home/wt-p-$id-b-$id" -- /bin/sh
  done
  # Bind .control-exit + .janitor-exit on closed & open janitor tasks.
  for id in nm-closed norun-closed; do
    printf 'gen=g1\n' > "$home/state/$id.control-exit"
    printf 'task=%s\ngen=g1\nspawn_gen=sg-%s\nwindow=fmses:fm-%s\nstage=pane-closed\nts=%s\n' "$id" "$id" "$id" "$OLD" > "$home/state/$id.janitor-exit"
  done
  for id in nm-open norun-open; do
    printf 'gen=g1\n' > "$home/state/$id.control-exit"
    printf 'task=%s\ngen=g1\nspawn_gen=sg-%s\nwindow=fmses:fm-%s\nstage=exited\nts=%s\n' "$id" "$id" "$id" "$OLD" > "$home/state/$id.janitor-exit"
  done
  # Herdr tasks.
  for id in herdr-dead herdr-stopped sem-busy; do
    sed -i.bak 's/^backend=tmux$/backend=herdr/; s/^window=.*/window=fm:p-'"$id"'/' "$home/state/$id.meta"
    printf 'endpoint_task_id=%s\nherdr_session=fm\nherdr_workspace_id=ws-1\nherdr_tab_id=tab-1\nherdr_pane_id=p-%s\n' \
      "$id" "$id" >> "$home/state/$id.meta"
    printf 'gen=g1\n' > "$home/state/$id.control-exit"
    printf 'task=%s\ngen=g1\nspawn_gen=sg-%s\nwindow=fm:p-%s\nstage=pane-closed\nts=%s\n' "$id" "$id" "$id" "$OLD" > "$home/state/$id.janitor-exit"
  done
  # ctrl-only lacks .janitor-exit.
  printf 'gen=g1\n' > "$home/state/ctrl-only.control-exit"
  # Seed NM DB for nm-closed and nm-open ONLY.
  j_seed_nm_sqlite "$db" "$home/projects/p-nm-closed" "$home/wt-p-nm-closed-b-nm-closed" "b-nm-closed" "completed" "2026-12-01T00:00:00Z" 0 "" "NULL" "https://github.com/acme/w/pull/30" '[{"step":"pr","status":"completed"}]'
  j_seed_nm_sqlite "$db" "$home/projects/p-nm-open" "$home/wt-p-nm-open-b-nm-open" "b-nm-open" "completed" "2026-12-01T00:00:00Z" 0 "" "NULL" "https://github.com/acme/w/pull/30" '[{"step":"pr","status":"completed"}]'

  # Pre-merge: Option A fm-crew-state + fm_open_loops assertions.
  local nm_head
  nm_head=$(git -C "$home/wt-p-nm-closed-b-nm-closed" rev-parse HEAD)
  mkdir -p "$lab/nm-bin"
  cat > "$lab/nm-bin/no-mistakes" <<SH
#!/usr/bin/env bash
case "\$PWD" in
  *wt-p-nm-closed-b-nm-closed*)
    case "\${1:-} \${2:-}" in
      "axi status")
        cat <<EOF
run:
  id: "01RUN"
  branch: b-nm-closed
  status: completed
  head: "$nm_head"
  pr: "https://github.com/acme/w/pull/30"
  findings: none
outcome: passed
EOF
        exit 0 ;;
      "axi ")
        cat <<EOF
count: 1 of 1 total
runs[1]{id,branch,status,head,pr}:
  01RUN,b-nm-closed,completed,$nm_head,"https://github.com/acme/w/pull/30"
EOF
        exit 0 ;;
    esac ;;
esac
echo "error: repo not initialized (run 'no-mistakes init' first)"
exit 1
SH
  cat > "$lab/nm-bin/gh" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  cat > "$lab/nm-bin/gh-axi" <<'SH'
#!/usr/bin/env bash
exit 1
SH
  chmod +x "$lab/nm-bin/no-mistakes" "$lab/nm-bin/gh" "$lab/nm-bin/gh-axi"
  local cs
  cs=$(HOME="$home" NM_HOME="$nm_dir" PATH="$lab/nm-bin:$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-crew-state.sh" norun-closed)
  assert_contains "$cs" "unknown" "no-run closed-pane janitor task reports unknown in fm-crew-state"
  assert_contains "$cs" "backend target gone" "no-run closed-pane reports backend target gone"
  cs=$(HOME="$home" NM_HOME="$nm_dir" PATH="$lab/nm-bin:$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" "$ROOT/bin/fm-crew-state.sh" norun-open)
  assert_contains "$cs" "unknown" "no-run open-shell janitor task reports unknown"
  assert_contains "$cs" "harness state unavailable" "no-run open-shell janitor reports harness state unavailable"

  printf '# Backlog\n\n## In flight\n\n## Queued\n\n## Done\n' > "$home/data/backlog.md"
  local loops_out
  loops_out=$(HOME="$home" NM_HOME="$nm_dir" PATH="$lab/nm-bin:$J_TMUX_SHIM:$PATH" \
    FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    python3 "$ROOT/bin/fm_open_loops.py" --json 2>&1) || fail "fm_open_loops failed: $loops_out"
  if ! python3 - "$loops_out" <<'PY'
import json, sys
doc = json.loads(sys.argv[1])
rows = doc.get("rows", doc.get("items", []))
miss = {r["subject"] for r in rows if r.get("category") == "missing_worker"}
for ok_id in ("nm-closed", "nm-open", "norun-closed", "norun-open"):
    assert ok_id not in miss, f"janitor done task {ok_id} wrongly raised missing_worker: {rows}"
assert "work-gone" in miss, f"negative-control vanished working task did not raise missing_worker: {rows}"
PY
  then
    fail "fm_open_loops missing_worker assertions failed"
  fi
  rm -f "$home/data/backlog.md"

  # Semantic busy* with missing .busy-state & bound .janitor-exit stays active under BOTH MERGE_PRUNE=0 and =1.
  cat > "$lab/herdr-bin/herdr-busy" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *status\ --json*) printf '{"ok":true,"server":{"running":true}}\n' ;;
  *agent\ get*) printf '{"ok":true,"result":{"agent":{"agent":"claude","agent_status":"busy"}}}\n' ;;
  *pane\ get*) printf '{"ok":true,"result":{"pane":{"pane_id":"p-sem-busy"}}}\n' ;;
  *) printf '{"ok":true}\n' ;;
esac
SH
  # Post-merge checks (`j_merge_marker`).
  for id in nm-closed nm-open norun-closed norun-open herdr-dead herdr-stopped ctrl-only sem-busy; do
    j_merge_marker "$home" "$id" acme/w 30
  done
  out=$(PATH="$J_TMUX_SHIM:$lab/herdr-bin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" scan) || fail "post-merge scan failed"
  j_expect_class "$out" nm-closed reap "post-merge tmux closed-pane reap"
  j_expect_class "$out" nm-open reap "post-merge tmux open-shell reap"
  j_expect_class "$out" norun-closed reap "post-merge norun closed reap"
  j_expect_class "$out" norun-open reap "post-merge norun open reap"
  j_expect_class "$out" herdr-dead reap "post-merge running-Herdr pane_not_found reap"
  j_expect_class "$out" ctrl-only active "open control-exit without .janitor-exit refuses outside merge-prune"

  # Stopped Herdr server MUST keep herdr-stopped & NEVER call server_ensure!
  touch "$lab/herdr-stopped"
  rm -f "$lab/herdr-ensure.log"
  out=$(PATH="$J_TMUX_SHIM:$lab/herdr-bin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$REAP" scan) || fail "stopped herdr scan failed"
  j_expect_class "$out" herdr-stopped active "stopped Herdr server must not be judged dead/gone"
  assert_absent "$lab/herdr-ensure.log" "stopped Herdr read-only probe must not start server"
  rm -f "$lab/herdr-stopped"

  # Semantic busy* stays active under MERGE_PRUNE=0 and =1.
  cp "$lab/herdr-bin/herdr" "$lab/herdr-bin/herdr.orig"
  cp "$lab/herdr-bin/herdr-busy" "$lab/herdr-bin/herdr"
  chmod +x "$lab/herdr-bin/herdr"
  (
    PATH="$J_TMUX_SHIM:$lab/herdr-bin:$PATH"
    j_source_idle_reap_lib
    FM_IDLE_REAP_MERGE_PRUNE=0 fm_idle_reap_classify "$home" "$home/state" "$home/data" sem-busy
    [ "$IDLE_REAP_CLASS" = active ] || exit 1
    FM_IDLE_REAP_MERGE_PRUNE=1 fm_idle_reap_classify "$home" "$home/state" "$home/data" sem-busy
    [ "$IDLE_REAP_CLASS" = active ] || exit 2
  ) || fail "semantic busy* with missing .busy-state and .janitor-exit lifted by janitor/merge-prune"
  mv "$lab/herdr-bin/herdr.orig" "$lab/herdr-bin/herdr"

  # Real fm-teardown.sh cleanly removes merged janitor tasks AND deletes .janitor-exit!
  mkdir -p "$lab/th-bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$lab/th-bin/treehouse"
  chmod +x "$lab/th-bin/treehouse"
  rc=0
  out=$(PATH="$lab/th-bin:$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_REAP_ADMISSION=1 "$ROOT/bin/fm-teardown.sh" nm-closed 2>&1) || rc=$?
  expect_code 0 "$rc" "real fm-teardown failed on post-janitor nm-closed: $out"
  assert_absent "$home/state/nm-closed.meta" "teardown removed meta"
  assert_absent "$home/state/nm-closed.janitor-exit" "teardown removed .janitor-exit"
  rc=0
  out=$(PATH="$lab/th-bin:$J_TMUX_SHIM:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_REAP_ADMISSION=1 "$ROOT/bin/fm-teardown.sh" norun-open 2>&1) || rc=$?
  expect_code 0 "$rc" "real fm-teardown failed on post-janitor CLOSE_PANE=0: $out"
  assert_absent "$home/state/norun-open.janitor-exit" "teardown removed .janitor-exit on CLOSE_PANE=0"

  # Real bin/fm-merge-prune.sh pool-copy cleanup on janitor closed-pane slot.
  local mp_info mp_home mp_pool mp_copy mp_w
  mp_info=$(j_setup_mp_pool "$TMP_ROOT/mp-pool")
  IFS=$'\t' read -r mp_home mp_pool mp_copy mp_w <<< "$mp_info"
  FM_MERGE_PRUNE=1 FM_HOME="$mp_home" FM_STATE_OVERRIDE="$mp_home/state" FM_DATA_OVERRIDE="$mp_home/data" \
    "$ROOT/bin/fm-merge-prune.sh" arm t-mp >/dev/null
  rc=0
  out=$(PATH="$mp_w/bin:$J_TMUX_SHIM:$PATH" HOME="$mp_home" NM_HOME="$mp_home/.no-mistakes" \
    TREEHOUSE_ROOT="$mp_pool" FM_MERGE_PRUNE=1 FM_MERGE_PRUNE_EXIT_WAIT=0 \
    FM_HOME="$mp_home" FM_STATE_OVERRIDE="$mp_home/state" FM_DATA_OVERRIDE="$mp_home/data" \
    "$ROOT/bin/fm-merge-prune.sh" run t-mp --now 2>&1) || rc=$?
  expect_code 0 "$rc" "real fm-merge-prune failed on janitor closed-pane slot: $out"
  assert_absent "$mp_home/state/t-mp.meta" "fm-merge-prune retired janitor closed-pane task: $(cat "$mp_home/data/t-mp/merge-prune.log" 2>/dev/null) || $(cat "$mp_home/state/t-mp.merge-prune" 2>/dev/null)"
  assert_absent "$mp_home/state/t-mp.janitor-exit" "fm-merge-prune deleted .janitor-exit"
  assert_absent "$mp_copy" "fm-merge-prune removed janitor closed-pane pool copy"

  pass "post-janitor teardown, Herdr stopped-server guard, semantic busy* veto, fm-crew-state, and fm_open_loops align with contract"
}

test_scan_budget_lock_backoff_and_moving_inputs() {
  local home ctrl_mode ctrl_log ctrl_bin out id workpair proj wt path_prefix=""
  home=$(j_make_home budget)
  ctrl_mode="$home/ctrl-mode" ctrl_log="$home/ctrl-log"
  ctrl_bin=$(make_ctrl_stub "$home" "$ctrl_mode" "$ctrl_log")
  export FM_IDLE_JANITOR_CONTROL_BIN="$ctrl_bin"
  export FM_IDLE_JANITOR_CLOSE_PANE=0

  for id in b1 b2 b3 b4 b5; do
    workpair=$(j_git_worktree "$home" "p-$id" "b-$id")
    proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
    j_mk_task "$home" "$id" ship idle "done [at=$OLD]: awaiting" -- "project=$proj" "worktree=$wt" "branch=b-$id" "pr=https://github.com/acme/w/pull/1"
  done

  # scan & janitor-scan are side-effect-free.
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" scan) || fail "scan failed"
  assert_absent "$ctrl_log" "scan must not invoke control"
  assert_absent "$home/state/idle-sessions.report" "scan must not publish report"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" janitor-scan) || fail "janitor-scan failed"
  assert_absent "$ctrl_log" "janitor-scan must not invoke control"

  # FM_IDLE_JANITOR=0 runs 0 janitor exits.
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR=0 "$REAP" reap) || fail "janitor=0 failed"
  assert_absent "$ctrl_log" "FM_IDLE_JANITOR=0 ran control"

  # Budget = 3 bounds pass to 3 tasks.
  printf 'ok\n' > "$ctrl_mode"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" reap) || fail "reap budget failed"
  assert_equals "3" "$(wc -l < "$ctrl_log" | tr -d ' ')" "budget capped janitor at 3 per sweep"

  # Lock contention (76) writes NO refusal memo.
  : > "$ctrl_log"
  printf 'lock-busy\n' > "$ctrl_mode"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" reap) || fail "lock-busy reap failed"
  j_expect_class "$out" b4 janitor-lock-skipped "lock busy reports lock-skipped"
  assert_absent "$home/state/.idle-reap/b4.janitor-refused" "lock busy writes NO refusal memo"

  # Refusal writes memo & skips next pass until status line changes.
  printf 'refuse\n' > "$ctrl_mode"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" reap) || fail "refuse reap failed"
  j_expect_class "$out" b4 janitor-refused "refusal reports janitor-refused"
  assert_present "$home/state/.idle-reap/b4.janitor-refused" "refusal writes memo"
  : > "$ctrl_log"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" reap) || fail "repeat refuse reap failed"
  ! grep -qxF "b4|exit" "$ctrl_log" || fail "memo failed to skip repeat exit"

  # Moving inputs & extended schema compatibility (honoring optional FM_TEST_NEWEST_TOOL_BIN_DIR).
  if [ -n "${FM_TEST_NEWEST_TOOL_BIN_DIR:-}" ] && [ -d "$FM_TEST_NEWEST_TOOL_BIN_DIR" ]; then
    path_prefix="$FM_TEST_NEWEST_TOOL_BIN_DIR:"
  fi
  local mv_home mv_db mv_pair mv_proj mv_wt
  mv_home=$(j_make_home moving)
  mv_db="$mv_home/.no-mistakes/state.sqlite"
  mkdir -p "$mv_home/.no-mistakes"
  mv_pair=$(j_git_worktree "$mv_home" p-mv b-mv)
  mv_proj=${mv_pair%%$'\t'*} mv_wt=${mv_pair#*$'\t'}
  j_mk_task "$mv_home" t-mv ship idle "done [meta=extra] [at=$OLD]: extended trailing field [corr=abc]" -- \
    "extra_key=v" "project=$mv_proj" "worktree=$mv_wt" "branch=b-mv"
  # Reordered .busy-state fields are accepted; unknown extra token fails closed cleanly.
  printf 'v1 ts=%s event=Stop source=claude-hook state=idle seq=12 gen=g1.1.1\n' "$OLD" > "$mv_home/state/t-mv.busy-state"
  j_seed_nm_sqlite "$mv_db" "$mv_proj" "$mv_wt" "b-mv" "running" "2026-12-01T00:00:00Z" 0 "" "NULL" "https://github.com/acme/w/pull/1" \
    '[{"step":"ci","status":"completed","last_activity":"CI checks passed","extra_field":1}]' --legacy
  out=$(PATH="${path_prefix}$PATH" HOME="$mv_home" FM_HOME="$mv_home" FM_STATE_OVERRIDE="$mv_home/state" FM_DATA_OVERRIDE="$mv_home/data" \
    "$REAP" janitor-scan) || fail "moving inputs janitor-scan failed: $out"
  j_expect_class "$out" t-mv janitor-exit "legacy DB + extended status/meta + reordered busy-state accepted"
  # Reordered/extended .janitor-exit parses cleanly through fm_janitor_read_exit_record.
  local je_tmp="$mv_home/state/t-mv.janitor-exit"
  printf 'extra_rec=ignored\nts=%s\nwindow=fmses:fm-t-mv\nstage=exited\nspawn_gen=sg-t-mv\ngen=g1.1.1\ntask=t-mv\n' "$OLD" > "$je_tmp"
  (
    j_source_janitor_lib
    fm_janitor_read_exit_record "$je_tmp"
    [ "$FM_JANITOR_REC_TASK" = t-mv ] && [ "$FM_JANITOR_REC_GEN" = g1.1.1 ] \
      && [ "$FM_JANITOR_REC_SPAWN_GEN" = sg-t-mv ] && [ "$FM_JANITOR_REC_STAGE" = exited ]
  ) || fail "reordered/extended .janitor-exit failed to parse"
  rm -f "$je_tmp"
  # Unknown token on .busy-state must fail closed (janitor-keep).
  printf 'v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=%s extra=1\n' "$OLD" > "$mv_home/state/t-mv.busy-state"
  out=$(PATH="${path_prefix}$PATH" HOME="$mv_home" FM_HOME="$mv_home" FM_STATE_OVERRIDE="$mv_home/state" FM_DATA_OVERRIDE="$mv_home/data" \
    "$REAP" janitor-scan) || fail "unknown busy-state token scan failed: $out"
  j_expect_class "$out" t-mv janitor-keep "unknown extra token on .busy-state fails closed"
  printf 'v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=%s\n' "$OLD" > "$mv_home/state/t-mv.busy-state"
  unset FM_IDLE_JANITOR_CONTROL_BIN FM_IDLE_JANITOR_CLOSE_PANE
  pass "dry-run scan, budget=3, lock skip, refusal backoff, and extended format inputs verified"
}

janitor_test_cases=(
test_janitor_admission_matrix
test_stage1_locks_send_orders_and_busy_race
test_stage2_close_pane_split_and_relaunch
test_post_janitor_teardown_merge_prune_crew_and_loops
test_scan_budget_lock_backoff_and_moving_inputs
)

fm_test_run_cases "${janitor_test_cases[@]}" -- "$@"
