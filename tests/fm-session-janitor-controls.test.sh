#!/usr/bin/env bash
# Non-masked single-fault sensitivity controls for all 13 janitor decision_points
# in data/finished-session-janitor/case-plan.json (dp_janitor_* through dp_teardown_*).
# Runs every intact assertion then proves an isolated disposable bin/ copy
# single-fault mutation falsifies it without upstream or downstream masking.
# shellcheck disable=SC2030,SC2031 # Test subshells intentionally isolate shim PATH overrides.
set -u

# shellcheck source=tests/fm-session-janitor-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-session-janitor-helpers.sh"

TMP_ROOT=$(fm_test_tmproot fm-session-janitor-controls)
trap j_cleanup_all EXIT

j_dp_tag() {  # <bin-dir>
  if [ "$1" = "$ROOT/bin" ]; then printf 'intact'; else printf 'mut'; fi
}

assert_control_falsified() {  # <id> <fn>
  local dp_id=$1 fn=$2 mut_dir="$TMP_ROOT/mut-$1" rc=0
  "$fn" "$ROOT/bin" || fail "$dp_id: intact check failed"
  # A check returns 10 only for an observed invariant mismatch.
  ( "$fn" "$mut_dir/bin" ) > "$mut_dir/mutant.log" 2>&1 || rc=$?
  [ "$rc" -eq 10 ] \
    || fail "$dp_id: mutant exited $rc instead of a behavioral mismatch (0=masked, else broken run): $(cat "$mut_dir/mutant.log")"
  pass "$dp_id: intact passes and single-fault control mutation falsifies invariant"
}

check_dp_classify_gates() {
  local bin_dir=$1 home workpair proj wt out tag
  tag=$(j_dp_tag "$bin_dir")
  home=$(j_make_home "dp1-$tag")
  workpair=$(j_git_worktree "$home" p1 b1)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" t1 ship idle "done [at=$OLD]: awaiting" -- "project=$proj" "worktree=$wt" "branch=b1" "pr=https://github.com/acme/w/pull/1"
  printf 'v1 gen=g1.1.1 seq=1 state=idle source=claude-hook event=Stop ts=%s\n' "$((NOW - 60))" > "$home/state/t1.busy-state"
  fm_touch_epoch "$((NOW - 60))" "$home/state/t1.busy-state"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$bin_dir/fm-idle-session-reap.sh" janitor-scan) || { printf '%s\n' "$out"; return 1; }
  [ "$(j_row_class "$out" t1)" = janitor-keep ] || return 10
}

check_dp_frozen_fail_closed() {
  local bin_dir=$1 sm workpair proj wt out tag
  tag=$(j_dp_tag "$bin_dir")
  sm=$(j_make_home "dp2-$tag")
  printf 'sm1\n' > "$sm/.fm-secondmate-home"
  workpair=$(j_git_worktree "$sm" p1 b1)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$sm" t2 ship idle "done [at=$OLD]: awaiting" -- "project=$proj" "worktree=$wt" "branch=b1" "pr=https://github.com/acme/w/pull/1"
  out=$(FM_HOME="$sm" FM_STATE_OVERRIDE="$sm/state" FM_DATA_OVERRIDE="$sm/data" "$bin_dir/fm-idle-session-reap.sh" janitor-scan) || { printf '%s\n' "$out"; return 1; }
  [ "$(j_row_class "$out" t2)" = janitor-keep ] || return 10
}

check_dp_nm_sqlite_active() {
  local bin_dir=$1 home nm_dir db workpair proj wt out tag
  tag=$(j_dp_tag "$bin_dir")
  home=$(j_make_home "dp3-$tag")
  nm_dir="$home/.no-mistakes"
  mkdir -p "$nm_dir"
  db="$nm_dir/state.sqlite"
  workpair=$(j_git_worktree "$home" p1 b3)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" t3 ship idle "done [at=$OLD]: awaiting" -- "project=$proj" "worktree=$wt" "branch=b3" "pr=https://github.com/acme/w/pull/1"
  j_seed_nm_sqlite "$db" "$proj" "$nm_dir/worktrees/g3" "b3" "running" "2026-12-01T00:00:00Z" 1 "" "NULL" "https://github.com/acme/w/pull/1" \
    '[{"step":"lint","status":"completed"},{"step":"ci","status":"running","last_activity":"no CI checks reported - still monitoring"}]'
  out=$(HOME="$home" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    "$bin_dir/fm-idle-session-reap.sh" janitor-scan) || { printf '%s\n' "$out"; return 1; }
  [ "$(j_row_class "$out" t3)" = janitor-keep ] || return 10
}

check_dp_stage1_admission() {
  local bin_dir=$1 lab home workpair proj wt gen out rc=0 tag
  tag=$(j_dp_tag "$bin_dir")
  lab="$TMP_ROOT/dp4-$tag"
  j_init_tmux "$lab" || fail "tmux/cc required for dp4"
  home=$(j_make_home "dp4h-$tag")
  workpair=$(j_git_worktree "$home" p1 b4)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" t4 ship idle "done [at=$OLD]: awaiting" -- "project=$proj" "worktree=$wt" "branch=b4"
  gen=$(cat "$home/state/t4.busy-gen")
  j_spawn_tmux_claude "$home" t4 "$wt" 0 0 fmses
  # Synchronized hook inside agent_state() after locked admission, immediately before pre_busy=$(busy_verdict).
  cat > "$lab/hook.sh" <<SH
#!/usr/bin/env bash
case "\$*" in
  *pane_tty*)
    if [ ! -f "$home/admit.fired" ]; then
      : > "$home/admit.fired"
      "$ROOT/bin/fm-busy-event.sh" apply "$home/state" t4 busy --gen "$gen" --source claude-hook --event UserPromptSubmit >/dev/null 2>&1 || true
    fi
    ;;
esac
if [ "\${1:-}" = send-keys ] && [ -f "$home/admit.fired" ]; then
  : > "$home/interrupt.sent"
fi
SH
  chmod +x "$lab/hook.sh"
  out=$(FM_JANITOR_TMUX_HOOK="$lab/hook.sh" PATH="$J_TMUX_SHIM:$PATH" FM_HOME="$home" \
    FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_IDLE_JANITOR_ADMISSION=1 \
    "$bin_dir/fm-control.sh" t4 exit 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && [ ! -e "$home/interrupt.sent" ] \
    && [ "$(
      # shellcheck source=bin/fm-backend.sh
      . "$ROOT/bin/fm-backend.sh"
      PATH="$J_TMUX_SHIM:$PATH" fm_backend_agent_state tmux fmses:fm-t4
    )" = alive ] || { printf '%s\n' "$out"; return 10; }
}

check_dp_stage1_control_exit() {
  local bin_dir=$1 home workpair proj wt gen stub line tag
  tag=$(j_dp_tag "$bin_dir")
  home=$(j_make_home "dp5-$tag")
  workpair=$(j_git_worktree "$home" p1 b5)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" t5 ship idle "done [at=$OLD]: awaiting" -- "project=$proj" "worktree=$wt" "branch=b5" "pr=https://github.com/acme/w/pull/1"
  gen=$(cat "$home/state/t5.busy-gen")
  stub="$home/ctrl-miss-ce.sh"
  cat > "$stub" <<SH
#!/usr/bin/env bash
"$ROOT/bin/fm-busy-event.sh" retire "$home/state" t5 --gen "$gen" >/dev/null 2>&1
python3 -c 'import sys; p=sys.argv[1]; s=[l for l in open(p) if not l.startswith("busy_gen=")]; open(p,"w").writelines(s)' "$home/state/t5.meta"
# Intentionally omit .control-exit while writing valid bound .janitor-exit!
printf 'task=t5\ngen=%s\nspawn_gen=sg-t5\nwindow=fmses:fm-t5\nstage=exited\nts=%s\n' "$gen" "$OLD" > "$home/state/t5.janitor-exit"
printf 'stopped\n'
SH
  chmod +x "$stub"
  line=$(sed -n '$p' "$home/state/t5.status")
  (
    export FM_IDLE_JANITOR_CONTROL_BIN="$stub"
    export FM_IDLE_JANITOR_CLOSE_PANE=0
    j_source_idle_reap_lib "$bin_dir" || exit 2
    fm_janitor_release_one "$home" "$home/state" "$home/data" t5 "$line" || exit 2
    [ "$FM_JANITOR_ACTION_CLASS" = janitor-refused ] && [ -f "$home/state/.idle-reap/t5.janitor-refused" ] || exit 10
  )
}

check_dp_stage1_janitor_exit() {
  local bin_dir=$1 home workpair proj wt gen stub line tag
  tag=$(j_dp_tag "$bin_dir")
  home=$(j_make_home "dp6-$tag")
  workpair=$(j_git_worktree "$home" p1 b6)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" t6 ship idle "done [at=$OLD]: awaiting" -- "project=$proj" "worktree=$wt" "branch=b6" "pr=https://github.com/acme/w/pull/1"
  gen=$(cat "$home/state/t6.busy-gen")
  stub="$home/ctrl-miss-je.sh"
  cat > "$stub" <<SH
#!/usr/bin/env bash
"$ROOT/bin/fm-busy-event.sh" retire "$home/state" t6 --gen "$gen" >/dev/null 2>&1
python3 -c 'import sys; p=sys.argv[1]; s=[l for l in open(p) if not l.startswith("busy_gen=")]; open(p,"w").writelines(s)' "$home/state/t6.meta"
# Write valid .control-exit while intentionally omitting .janitor-exit!
printf 'gen=%s\n' "$gen" > "$home/state/t6.control-exit"
printf 'stopped\n'
SH
  chmod +x "$stub"
  line=$(sed -n '$p' "$home/state/t6.status")
  (
    export FM_IDLE_JANITOR_CONTROL_BIN="$stub"
    export FM_IDLE_JANITOR_CLOSE_PANE=0
    j_source_idle_reap_lib "$bin_dir" || exit 2
    fm_janitor_release_one "$home" "$home/state" "$home/data" t6 "$line" || exit 2
    [ "$FM_JANITOR_ACTION_CLASS" = janitor-refused ] && [ -f "$home/state/.idle-reap/t6.janitor-refused" ] || exit 10
  )
}

check_dp_stage2_close_pane() {
  local bin_dir=$1 home workpair proj wt tag spid rc=0
  tag=$(j_dp_tag "$bin_dir")
  home=$(j_make_home "dp7h-$tag")
  workpair=$(j_git_worktree "$home" p1 b7)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" t7 ship none "done [at=$OLD]: awaiting" -- \
    "project=$proj" "worktree=$wt" "branch=b7" "pr=https://github.com/acme/w/pull/1" "backend=herdr" "window=fm:p-7" \
    "endpoint_task_id=t7" "herdr_session=fm" "herdr_workspace_id=ws-1" "herdr_tab_id=tab-1" "herdr_pane_id=p-7"
  sed -i.bak '/^busy_gen=/d' "$home/state/t7.meta"
  spid=$(j_idle_shell "$home/shell.fifo")
  j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-7 "$spid"
  printf 'gen=g1\n' > "$home/state/t7.control-exit"
  printf 'task=t7\ngen=g1\nspawn_gen=sg-t7\nwindow=fm:p-7\nstage=exited\nts=%s\n' "$OLD" > "$home/state/t7.janitor-exit"
  mkdir -p "$home/state/t7.inbox"
  printf 'Order-B steer\n' > "$home/state/t7.inbox/008.msg"
  (
    PATH="$home/hbin:$PATH"
    j_source_idle_reap_lib "$bin_dir" || exit 2
    fm_janitor_close_pane_safe "$home" "$home/state" "$home/data" t7 || exit 2
    [ "$FM_JANITOR_ACTION_CLASS" = janitor-keep ] || exit 10
  ) || rc=$?
  kill -KILL "$spid" 2>/dev/null || true
  [ "$rc" -eq 0 ] || return "$rc"
  [ ! -e "$home/hstate/closed" ] || return 10
}

check_dp_tmux_window_safe() {
  local bin_dir=$1 lab home workpair proj wt spid tag
  tag=$(j_dp_tag "$bin_dir")
  lab="$TMP_ROOT/dp8-$tag"
  j_init_tmux "$lab" || fail "tmux/cc required for dp8"
  home=$(j_make_home "dp8h-$tag")
  workpair=$(j_git_worktree "$home" p1 b8)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" t8 ship none "done [at=$OLD]: awaiting" -- "project=$proj" "worktree=$wt" "branch=b8" "pr=https://github.com/acme/w/pull/1"
  sed -i.bak '/^busy_gen=/d' "$home/state/t8.meta"
  "$J_TMUX_SHIM/tmux" has-session -t "=fmses" 2>/dev/null || "$J_TMUX_SHIM/tmux" new-session -d -s fmses -n _c -c "$home" -- /bin/sh
  "$J_TMUX_SHIM/tmux" new-window -d -t "=fmses:" -n "fm-t8" -c "$wt" -- /bin/sh
  "$J_TMUX_SHIM/tmux" split-window -d -t "fmses:fm-t8" -c "$home" -- sleep 300
  "$J_TMUX_SHIM/tmux" select-pane -t "fmses:fm-t8.0" 2>/dev/null || true
  spid=$("$J_TMUX_SHIM/tmux" list-panes -t "fmses:fm-t8" -F '#{pane_pid}' | sed -n '2p')
  printf 'gen=g1\n' > "$home/state/t8.control-exit"
  printf 'task=t8\ngen=g1\nspawn_gen=sg-t8\nwindow=fmses:fm-t8\nstage=exited\nts=%s\n' "$OLD" > "$home/state/t8.janitor-exit"
  local verdict=0
  (
    PATH="$J_TMUX_SHIM:$PATH"
    j_source_idle_reap_lib "$bin_dir" || exit 2
    ! fm_janitor_endpoint_shell_only tmux fmses:fm-t8 "$home/state/t8.meta" || exit 10
  ) || verdict=$?
  grep -qxF fm-t8 < <("$J_TMUX_SHIM/tmux" list-windows -t "=fmses" -F '#{window_name}') || verdict=10
  kill -0 "$spid" 2>/dev/null || verdict=10
  kill "$spid" 2>/dev/null || true
  return "$verdict"
}

check_dp_endpoint_gone_ro() {
  local bin_dir=$1 home workpair proj wt hdir tag
  tag=$(j_dp_tag "$bin_dir")
  home=$(j_make_home "dp9-$tag")
  hdir="$home/hbin"
  mkdir -p "$hdir"
  cat > "$hdir/herdr" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *version*) printf 'herdr 0.9.5\n' ;;
  *--help*) printf 'agent\npane\nstatus\nworkspace\n' ;;
  *status\ --json*) printf '{"ok":true,"server":{"running":false}}\n' ;;
  *pane\ get*) exit 1 ;;
  *agent\ get*) exit 1 ;;
esac
SH
  chmod +x "$hdir/herdr"
  workpair=$(j_git_worktree "$home" p1 b9)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" t9 ship none "done [at=$OLD]: awaiting" -- \
    "project=$proj" "worktree=$wt" "branch=b9" "backend=herdr" "window=fm:p-9" "spawn_gen=sg-9" \
    "endpoint_task_id=t9" "herdr_session=fm" "herdr_workspace_id=ws-1" "herdr_tab_id=tab-1" "herdr_pane_id=p-9"
  sed -i.bak '/^busy_gen=/d' "$home/state/t9.meta"
  printf 'gen=g1\n' > "$home/state/t9.control-exit"
  printf 'task=t9\ngen=g1\nspawn_gen=sg-9\nwindow=fm:p-9\nstage=pane-closed\nts=%s\n' "$OLD" > "$home/state/t9.janitor-exit"
  j_merge_marker "$home" t9 acme/w 1
  local out
  out=$(PATH="$hdir:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$bin_dir/fm-idle-session-reap.sh" scan) || { printf '%s\n' "$out"; return 1; }
  [ "$(j_row_class "$out" t9)" = active ] || return 10
}

check_dp_reap_janitor_exited() {
  local bin_dir=$1 home workpair proj wt out tag
  tag=$(j_dp_tag "$bin_dir")
  home=$(j_make_home "dp10-$tag")
  workpair=$(j_git_worktree "$home" p1 b10)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  j_mk_task "$home" t10 ship none "done [at=$OLD]: PR https://github.com/acme/w/pull/1" -- \
    "project=$proj" "worktree=$wt" "branch=b10" "pr=https://github.com/acme/w/pull/1" "spawn_gen=sg-new"
  sed -i.bak '/^busy_gen=/d' "$home/state/t10.meta"
  printf 'gen=g1\n' > "$home/state/t10.control-exit"
  printf 'task=t10\ngen=g1\nspawn_gen=sg-old\nwindow=fmses:fm-t10\nstage=pane-closed\nts=%s\n' "$OLD" > "$home/state/t10.janitor-exit"
  j_merge_marker "$home" t10 acme/w 1
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$bin_dir/fm-idle-session-reap.sh" scan) || { printf '%s\n' "$out"; return 1; }
  [ "$(j_row_class "$out" t10)" = active ] || return 10
}

check_dp_sweep_budget() {
  local bin_dir=$1 home id workpair proj wt stub clog out tag
  tag=$(j_dp_tag "$bin_dir")
  home=$(j_make_home "dp11-$tag")
  clog="$home/ctrl.log"
  stub="$home/ctrl-ok.sh"
  cat > "$stub" <<SH
#!/usr/bin/env bash
printf '%s\n' "\$1" >> "$clog"
meta="$home/state/\$1.meta"
gen=\$(cat "$home/state/\$1.busy-gen" 2>/dev/null || echo g1)
"$ROOT/bin/fm-busy-event.sh" retire "$home/state" "\$1" --gen "\$gen" >/dev/null 2>&1 || true
python3 -c 'import sys; p=sys.argv[1]; s=[l for l in open(p) if not l.startswith("busy_gen=")]; open(p,"w").writelines(s)' "$home/state/\$1.meta"
printf 'gen=%s\n' "\$gen" > "$home/state/\$1.control-exit"
printf 'task=%s\ngen=%s\nspawn_gen=sg-%s\nwindow=fmses:fm-%s\nstage=exited\nts=%s\n' "\$1" "\$gen" "\$1" "\$1" "$OLD" > "$home/state/\$1.janitor-exit"
printf 'stopped\n'
SH
  chmod +x "$stub"
  for id in s1 s2 s3 s4 s5; do
    workpair=$(j_git_worktree "$home" "p-$id" "b-$id")
    proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
    j_mk_task "$home" "$id" ship idle "done [at=$OLD]: awaiting" -- "project=$proj" "worktree=$wt" "branch=b-$id" "pr=https://github.com/acme/w/pull/1"
  done
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
    FM_IDLE_JANITOR_CONTROL_BIN="$stub" FM_IDLE_JANITOR_CLOSE_PANE=0 "$bin_dir/fm-idle-session-reap.sh" reap) || { printf '%s\n' "$out"; return 1; }
  local exited=0
  for id in s1 s2 s3 s4 s5; do
    [ "$(j_row_class "$out" "$id")" = janitor-exited ] || continue
    [ -z "$(fm_meta_get "$home/state/$id.meta" busy_gen)" ] && [ -f "$home/state/$id.janitor-exit" ] || return 10
    exited=$((exited + 1))
  done
  [ "$exited" -eq 3 ] || { printf '%s\n' "$out"; return 10; }
}

check_dp_scan_dryrun() {
  local bin_dir=$1 tag out rc=0 home
  tag=$(j_dp_tag "$bin_dir")
  home="$TMP_ROOT/dp12-$tag"
  mkdir -p "$home"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/missing-state" FM_DATA_OVERRIDE="$home/data" "$bin_dir/fm-idle-session-reap.sh" janitor-scan 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || { printf '%s\n' "$out"; return 10; }
}

check_dp_teardown_runtime() {
  local bin_dir=$1 home workpair proj wt rc=0 out tag
  tag=$(j_dp_tag "$bin_dir")
  home=$(j_make_home "dp13-$tag")
  workpair=$(j_git_worktree "$home" p1 b13)
  proj=${workpair%%$'\t'*} wt=${workpair#*$'\t'}
  fm_git_add_origin "$proj" "$home/origin.git"
  git -C "$wt" push -q origin b13
  git -C "$proj" branch -D b13 >/dev/null 2>&1 || true
  j_mk_task "$home" t13 ship none "done [at=$OLD]: PR https://github.com/acme/w/pull/1" -- \
    "project=$proj" "worktree=$wt" "branch=b13" "pr=https://github.com/acme/w/pull/1"
  j_merge_marker "$home" t13 acme/w 1
  sed -i.bak '/^busy_gen=/d' "$home/state/t13.meta"
  mkdir -p "$home/state/t13.janitor-exit" "$home/th-bin"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$home/th-bin/treehouse"
  chmod +x "$home/th-bin/treehouse"
  out=$(PATH="$home/th-bin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$bin_dir/fm-teardown.sh" t13 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && [[ "$out" == *"is a directory, which cleanup cannot remove"* ]] && [ -d "$home/state/t13.janitor-exit" ] && [ -f "$home/state/t13.meta" ] \
    || { printf '%s\n' "$out"; return 10; }
}

# Build each exact single-fault disposable mutation BEFORE running assertions.
# shellcheck disable=SC2016 # Single-quoted mutation snippets match literal variable syntax in bin/.
test_all_janitor_sensitivity_controls() {
  j_mutate_bin_copy "$TMP_ROOT/mut-dp_janitor_classify_gates" fm-session-janitor-lib.sh \
    '  fm_janitor_busy_record_age_ok "$state" "$id" "$grace" "$now" || return 0' \
    '  # mutated: skip busy-state age floor'
  assert_control_falsified dp_janitor_classify_gates check_dp_classify_gates

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_janitor_frozen_fail_closed" fm-session-janitor-lib.sh \
    'fm_janitor_frozen_blocked() {  # <home> <state> <data> <id>' \
    'fm_janitor_frozen_blocked() { return 1; }
orig_fm_janitor_frozen_blocked() {  # <home> <state> <data> <id>'
  assert_control_falsified dp_janitor_frozen_fail_closed check_dp_frozen_fail_closed

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_janitor_stage1_admission" fm-control.sh \
    '  if [ "${FM_IDLE_JANITOR_ADMISSION:-0}" = 1 ]; then
    case "$pre_busy" in
      busy*)
        die "REFUSED: janitor exit cannot interrupt busy worker ($pre_busy)"
        ;;
    esac
  fi' \
    '  : # mutated: bypass busy non-interrupt refusal'
  assert_control_falsified dp_janitor_stage1_admission check_dp_stage1_admission

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_janitor_stage1_control_exit" fm-session-janitor-lib.sh \
    'fm_janitor_verify_control_receipt() {  # <state> <id> <expected_gen>' \
    'fm_janitor_verify_control_receipt() { return 0; }
orig_fm_janitor_verify_control_receipt() {  # <state> <id> <expected_gen>'
  assert_control_falsified dp_janitor_stage1_control_exit check_dp_stage1_control_exit

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_janitor_stage1_janitor_exit" fm-session-janitor-lib.sh \
    'fm_janitor_verify_janitor_receipt() {  # <state> <id> <expected_gen> <expected_spawn_gen> <expected_window>' \
    'fm_janitor_verify_janitor_receipt() { return 0; }
orig_fm_janitor_verify_janitor_receipt() {  # <state> <id> <expected_gen> <expected_spawn_gen> <expected_window>'
  assert_control_falsified dp_janitor_stage1_janitor_exit check_dp_stage1_janitor_exit

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_janitor_stage2_close_pane" fm-session-janitor-lib.sh \
    '  fm_janitor_classify "$home" "$state" "$data" "$id" close-pane' \
    '  JANITOR_CLASS=janitor-close-pane'
  assert_control_falsified dp_janitor_stage2_close_pane check_dp_stage2_close_pane

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_janitor_tmux_window_safe" fm-session-janitor-lib.sh \
    '  pane_pid=$(fm_janitor_tmux_lone_pane "$target") || return 1' \
    '  fm_mp_pane_agent_gone "$meta"; return $?'
  assert_control_falsified dp_janitor_tmux_window_safe check_dp_tmux_window_safe

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_janitor_endpoint_gone_ro" fm-session-janitor-lib.sh \
    '    herdr)
      fm_backend_herdr_parse_target "$target" || return 1
      while [ "$pass" -lt 2 ]; do
        pass=$((pass + 1))
        fm_backend_herdr_target_observable "$target" || return 1
        [ "$(fm_backend_herdr_pane_presence_state "$FM_BACKEND_HERDR_SESSION" "$FM_BACKEND_HERDR_PANE")" = dead ] || return 1' \
    '    herdr)
      [ "$(fm_backend_herdr_agent_state "$target")" = missing ] && return 0
      while [ "$pass" -lt 2 ]; do
        pass=$((pass + 1))'
  assert_control_falsified dp_janitor_endpoint_gone_ro check_dp_endpoint_gone_ro

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_idle_reap_janitor_exited" fm-idle-reap-lib.sh \
    '  fm_janitor_verify_janitor_receipt "$state" "$id" "$ce_gen" "$sg" "$target" || return 1' \
    '  sg_check=$(fm_janitor_kv_get "$(fm_janitor_exit_path "$state" "$id")" spawn_gen); fm_janitor_verify_janitor_receipt "$state" "$id" "$ce_gen" "$sg_check" "$target" || return 1'
  assert_control_falsified dp_idle_reap_janitor_exited check_dp_reap_janitor_exited

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_idle_reap_janitor_sweep" fm-idle-session-reap.sh \
    '  fm_janitor_sweep "$FM_HOME" "$STATE" "$DATA" ${janitor_candidates[@]+"${janitor_candidates[@]}"}' \
    '  FM_IDLE_JANITOR_BUDGET=99 fm_janitor_sweep "$FM_HOME" "$STATE" "$DATA" ${janitor_candidates[@]+"${janitor_candidates[@]}"}'
  assert_control_falsified dp_idle_reap_janitor_sweep check_dp_sweep_budget

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_idle_janitor_scan_dryrun" fm-idle-session-reap.sh \
    'cmd_janitor_scan() {
  local meta id kind
  [ -d "$STATE" ] || die "state directory not found: $STATE"' \
    'cmd_janitor_scan() {
  local meta id kind
  : # mutated: allow missing state dir'
  assert_control_falsified dp_idle_janitor_scan_dryrun check_dp_scan_dryrun

  j_mutate_bin_copy "$TMP_ROOT/mut-dp_teardown_janitor_runtime" fm-teardown.sh \
    '    "$STATE/.$ID.branch-outcome-index"
    "$STATE/.secondmate-relaunch-$ID" "$STATE/.secondmate-relaunch-bound-$ID"
    "$STATE/$ID.control-exit" "$STATE/$ID.janitor-exit" "$STATE/.session-end-relaunch-$ID" "$STATE/.session-end-handled-$ID"' \
    '    "$STATE/.$ID.branch-outcome-index"
    "$STATE/.secondmate-relaunch-$ID" "$STATE/.secondmate-relaunch-bound-$ID"
    "$STATE/$ID.control-exit" "$STATE/.session-end-relaunch-$ID" "$STATE/.session-end-handled-$ID"'
  assert_control_falsified dp_teardown_janitor_runtime check_dp_teardown_runtime
}

test_stage2_holds_the_status_log_through_pane_closure() {
  local mode home spid out holder
  for mode in append raw contended; do
    home=$(j_make_home "stage2-$mode")
    mk_exited_herdr "$home" t-s2 p-2
    spid=$(j_idle_shell "$home/shell.fifo") || fail "idle shell did not start"
    j_setup_herdr_pane_stub "$home/hbin" "$home/hstate" p-2 "$spid"
    holder=
    case "$mode" in
      append) cat > "$home/hstate/on-close-plan" <<SH
#!/bin/sh
[ -f "$home/append.rc" ] && exit 0
rc=0
"$ROOT/bin/fm-status-append.sh" "$home/state/t-s2.status" "needs-decision [at=$NOW]: late" >/dev/null 2>&1 || rc=\$?
printf '%s\n' "\$rc" > "$home/append.rc"
SH
        ;;
      raw) cat > "$home/hstate/on-close-plan" <<SH
#!/bin/sh
printf 'needs-decision [at=$NOW]: late\n' >> "$home/state/t-s2.status"
SH
        ;;
      contended)
        perl -e 'use Fcntl qw(:flock); open(my $f, "<", $ARGV[0]) or die; flock($f, LOCK_EX) or die; open(my $r, ">", $ARGV[1]) or die; close $r; sleep 120' \
          "$home/state/t-s2.status" "$home/locked" &
        holder=$!
        fm_test_wait_until --while-alive "$holder" -- test -e "$home/locked" || fail "status lock holder did not start"
        ;;
    esac
    [ ! -f "$home/hstate/on-close-plan" ] || chmod +x "$home/hstate/on-close-plan"
    out=$(PATH="$home/hbin:$PATH" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" \
      "$REAP" reap) || fail "$mode reap failed: $out"
    [ -z "$holder" ] || { kill "$holder" 2>/dev/null || true; }
    kill -KILL "$spid" 2>/dev/null || true
    case "$mode" in
      append)
        [ "$(cat "$home/append.rc")" = 75 ] || fail "a status append during closure must be held off: $out"
        assert_present "$home/hstate/closed" "the pane closes while the status writer is held off: $out"
        ;;
      raw) assert_absent "$home/hstate/closed" "a status event written during closure vetoes the close: $out" ;;
      contended)
        j_expect_class "$out" t-s2 janitor-lock-skipped "a contended status log is a retryable skip"
        assert_absent "$home/hstate/closed" "a contended status log leaves the pane open"
        ;;
    esac
  done
  pass "Stage 2 holds and rechecks the status log through pane closure"
}

janitor_controls_cases=(
test_stage2_holds_the_status_log_through_pane_closure
test_all_janitor_sensitivity_controls
)

fm_test_run_cases "${janitor_controls_cases[@]}" -- "$@"
