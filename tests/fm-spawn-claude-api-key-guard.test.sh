#!/usr/bin/env bash
# tests/fm-spawn-claude-api-key-guard.test.sh - every claude worker this fleet
# launches must be refused when ANTHROPIC_API_KEY or ANTHROPIC_AUTH_TOKEN would
# reach it, unless --allow-api-key opts in or the worker-account pin shed strips
# the variable from the launch environment. Without config/launch-env-allowlist
# the launch boundary drops both, so only an allowlist that lists one refuses.
# On the tmux backend the check also covers the tmux session and global
# environment a new worker window inherits.
#
# The assertions never read bin/fm-spawn.sh's source. They drive the real spawn
# against a fake pane and a real isolated git worktree, then check the exit
# code and error message for refusal or success.
#
# The remote second-mate route cannot set these variables in its pane and is
# covered by a different test surface.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-spawn-claude-api-key-guard)
export FM_GUARD_EVENT_LOG="$TMP_ROOT/guard-events.jsonl"

# make_case <name> <harness> <id>...
# Echoes "<case-dir>|<home>|<project>|<worktree>|<fakebin>|<launch-log>|<pane-log>".
make_case() {
  local name=$1 harness=$2 case_dir home proj wt fakebin launchlog panelog id
  shift 2
  case_dir="$TMP_ROOT/$name"
  home="$case_dir/home"
  proj="$case_dir/project"
  wt="$case_dir/wt"
  launchlog="$case_dir/launch.log"
  panelog="$case_dir/pane.log"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir/fake")
  fm_test_spawn_home "$home" "$harness"
  fm_git_worktree "$proj" "$wt" "wt-$name"
  for id in "$@"; do
    fm_test_spawn_brief "$home" "$id" 'Exercise Claude launch credential filtering.'
  done
  printf '%s\n' "$case_dir|$home|$proj|$wt|$fakebin|$launchlog|$panelog"
}

read_case() {
  IFS='|' read -r CASE_DIR HOME_DIR PROJ_DIR WT_DIR FAKEBIN_DIR LAUNCH_LOG PANE_LOG <<EOF
$1
EOF
}

# install_signed_in_pin: pin the current case's claude workers to a throwaway
# root that a fake claude reports as signed in.
install_signed_in_pin() {
  cat > "$FAKEBIN_DIR/claude" <<'SH'
#!/bin/sh
case "${1:-}" in
auth) printf '{\n  "status": "signed_in"\n}\n' && exit 0 ;;
*)   exit 1 ;;
esac
SH
  chmod +x "$FAKEBIN_DIR/claude"
  mkdir -p "$CASE_DIR/auth-pin"
  printf '%s\n' "$CASE_DIR/auth-pin" > "$HOME_DIR/config/claude-account"
}

run_case_spawn() {
  : > "$LAUNCH_LOG"
  : > "$PANE_LOG"
  FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_PANE_LOG="$PANE_LOG" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$@"
}

# --- tests ------------------------------------------------------------------

# Test 1: with no allowlist an ambient key spawns, because the default launch
# boundary drops it, and the worker never receives it.
test_ambient_key_without_allowlist_is_dropped() {
  local rec out status var
  for var in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN; do
    rec=$(make_case "ambient-$var" claude ambient-key-a1)
    read_case "$rec"
    out=$(export "$var=sk-ant-ambient-fake"
      run_case_spawn ambient-key-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
    status=$?
    [ "$status" -eq 0 ] || fail "claude spawn should succeed when the launch drops an ambient $var"$'\n'"$out"
    assert_not_contains "$(cat "$LAUNCH_LOG")" sk-ant-ambient-fake "the launch text must not carry the ambient $var"
    observe_launch
    assert_grep 'API_KEY=unset' "$CASE_DIR/observed" "an ambient API key must not reach Claude"
    assert_grep 'AUTH_TOKEN=unset' "$CASE_DIR/observed" "an ambient auth token must not reach Claude"
  done
  pass "claude spawn without an allowlist drops an ambient key instead of refusing"
}

# Test 2: an allowlist that lists a set key carries it past the boundary, so
# the spawn refuses before launching anything.
test_refuse_allowlisted_key() {
  local rec out status var
  for var in ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN; do
    rec=$(make_case "listed-$var" claude listed-key-a1)
    read_case "$rec"
    printf '%s\n' HOME PATH "$var" > "$HOME_DIR/config/launch-env-allowlist"
    out=$(export "$var=sk-ant-listed-fake"
      run_case_spawn listed-key-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "claude spawn should refuse when the allowlist lists a set $var"$'\n'"$out"
    assert_contains "$out" "$var is set and would reach the claude worker through config/launch-env-allowlist" \
      "the refusal message should name the variable and its route"
    assert_not_contains "$out" sk-ant-listed-fake "the refusal must not print the credential"
    [ ! -s "$LAUNCH_LOG" ] || fail "a refused spawn must not launch anything"
  done
  pass "claude spawn refuses a set key that config/launch-env-allowlist lists"
}

# Test 3: claude spawn succeeds when neither variable is set.
test_succeed_unset() {
  local rec out status
  rec=$(make_case succeed-unset claude succeed-unset-a1)
  read_case "$rec"
  out=$(run_case_spawn succeed-unset-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn should succeed when no API key is set"$'\n'"$out"
  pass "claude spawn succeeds when no API key is set"
}

# Test 4: claude spawn succeeds when ANTHROPIC_API_KEY is set but allowlist
# filters it out.
test_succeed_api_key_filtered_by_allowlist() {
  local rec out status
  rec=$(make_case succeed-filtered claude succeed-filtered-a1)
  read_case "$rec"
  # Write an allowlist that does NOT include ANTHROPIC_API_KEY.
  printf '%s\n' 'HOME' 'PATH' 'USER' 'LOGNAME' 'SHELL' 'TERM' 'TMPDIR' > "$HOME_DIR/config/launch-env-allowlist"
  out=$(ANTHROPIC_API_KEY=sk-ant-test-key \
    run_case_spawn succeed-filtered-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn should succeed when ANTHROPIC_API_KEY is filtered out by allowlist"$'\n'"$out"
  pass "claude spawn succeeds when ANTHROPIC_API_KEY is filtered out by allowlist"
}

# Test 5: claude spawn succeeds with --allow-api-key when ANTHROPIC_API_KEY is set.
test_succeed_with_allow_api_key_flag() {
  local rec out status
  rec=$(make_case succeed-allow-flag claude succeed-allow-flag-a1)
  read_case "$rec"
  out=$(ANTHROPIC_API_KEY=sk-ant-test-key \
    run_case_spawn succeed-allow-flag-a1 "$PROJ_DIR" --mode no-mistakes --yolo off --allow-api-key 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn should succeed with --allow-api-key when ANTHROPIC_API_KEY is set"$'\n'"$out"
  assert_contains "$out" "spawned" \
    "the spawn should succeed and print the spawned line"
  pass "claude spawn succeeds with --allow-api-key flag"
}

# Test 6: non-claude harness succeeds when ANTHROPIC_API_KEY is set.
test_non_claude_harness_ignores_api_key() {
  local rec out status
  rec=$(make_case non-claude-ignores codex non-claude-ignores-a1)
  read_case "$rec"
  out=$(ANTHROPIC_API_KEY=sk-ant-test-key \
    run_case_spawn non-claude-ignores-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "non-claude harness should succeed when ANTHROPIC_API_KEY is set"$'\n'"$out"
  pass "non-claude harness ignores ANTHROPIC_API_KEY"
}

# Test 7: claude spawn succeeds with worker-account pin when ANTHROPIC_API_KEY
# is set, because the pin shed strips it from the launch (F2).
test_succeed_with_pin_shed() {
  local rec out status
  rec=$(make_case succeed-pin-shed claude succeed-pin-shed-a1)
  read_case "$rec"
  install_signed_in_pin
  printf '%s\n' HOME PATH ANTHROPIC_API_KEY > "$HOME_DIR/config/launch-env-allowlist"
  out=$(ANTHROPIC_API_KEY=sk-ant-test-key \
    run_case_spawn succeed-pin-shed-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn should succeed with worker-account pin when ANTHROPIC_API_KEY is set"$'\n'"$out"
  pass "claude spawn succeeds with pin shed when ANTHROPIC_API_KEY is set"
}

# Test 8: --allow-api-key is recorded in task metadata.
test_allow_api_key_recorded_in_meta() {
  local rec out status meta
  rec=$(make_case record-api-key claude record-api-key-a1)
  read_case "$rec"
  out=$(ANTHROPIC_API_KEY=sk-ant-test-key \
    run_case_spawn record-api-key-a1 "$PROJ_DIR" --mode no-mistakes --yolo off --allow-api-key 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "spawn with --allow-api-key should succeed"$'\n'"$out"
  meta="$HOME_DIR/state/record-api-key-a1.meta"
  [ -f "$meta" ] || fail "task meta should exist after spawn"
  assert_grep 'api_key=allow' "$meta" \
    "task meta should record api_key=allow when --allow-api-key is used"
  pass "task meta records api_key=allow when --allow-api-key is used"
}

# Test 9: a key only in the tmux session environment is dropped by the default
# boundary. With an allowlist that lists it, it is refused, because a new window
# in that session inherits it even though fm-spawn's own env is clean.
test_refuse_tmux_session_env() {
  local rec out status
  rec=$(make_case refuse-tmux-session claude refuse-tmux-session-a0 refuse-tmux-session-a1)
  read_case "$rec"
  out=$(unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
    FM_FAKE_TMUX_ENV_ANTHROPIC_API_KEY=sk-ant-session-key \
    run_case_spawn refuse-tmux-session-a0 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn without an allowlist should drop a tmux session key"$'\n'"$out"
  printf '%s\n' HOME PATH ANTHROPIC_API_KEY > "$HOME_DIR/config/launch-env-allowlist"
  out=$(unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
    FM_FAKE_TMUX_ENV_ANTHROPIC_API_KEY=sk-ant-session-key \
    run_case_spawn refuse-tmux-session-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "claude spawn should refuse when the tmux session environment holds ANTHROPIC_API_KEY"$'\n'"$out"
  assert_contains "$out" "ANTHROPIC_API_KEY is set in the tmux session environment" \
    "the refusal should name the variable and the tmux session scope"
  assert_not_contains "$out" "sk-ant-session-key" "the refusal must not print the credential"
  pass "claude spawn refuses a key set only in the tmux session environment"
}

# Test 10: a listed key only in the tmux global environment is refused. A
# session lookup alone reports "unknown variable" here, yet a new window
# inherits the global value. Without an allowlist the boundary drops it.
test_refuse_tmux_global_env() {
  local rec out status
  rec=$(make_case refuse-tmux-global claude refuse-tmux-global-a0 refuse-tmux-global-a1)
  read_case "$rec"
  out=$(unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
    FM_FAKE_TMUX_GLOBAL_ENV_ANTHROPIC_AUTH_TOKEN=sk-ant-global-token \
    run_case_spawn refuse-tmux-global-a0 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn without an allowlist should drop a tmux global token"$'\n'"$out"
  printf '%s\n' HOME PATH ANTHROPIC_AUTH_TOKEN > "$HOME_DIR/config/launch-env-allowlist"
  out=$(unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
    FM_FAKE_TMUX_GLOBAL_ENV_ANTHROPIC_AUTH_TOKEN=sk-ant-global-token \
    run_case_spawn refuse-tmux-global-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "claude spawn should refuse when the tmux global environment holds ANTHROPIC_AUTH_TOKEN"$'\n'"$out"
  assert_contains "$out" "ANTHROPIC_AUTH_TOKEN is set in the tmux global environment" \
    "the refusal should name the variable and the tmux global scope"
  assert_not_contains "$out" "sk-ant-global-token" "the refusal must not print the credential"
  pass "claude spawn refuses a key set only in the tmux global environment"
}

# Test 11: a session removal marker (-NAME) wins over a global value, as it
# does for the window tmux creates.
test_succeed_tmux_session_removal_marker() {
  local rec out status
  rec=$(make_case succeed-tmux-removed claude succeed-tmux-removed-a1)
  read_case "$rec"
  printf '%s\n' HOME PATH ANTHROPIC_API_KEY > "$HOME_DIR/config/launch-env-allowlist"
  out=$(unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
    FM_FAKE_TMUX_ENV_ANTHROPIC_API_KEY=- \
    FM_FAKE_TMUX_GLOBAL_ENV_ANTHROPIC_API_KEY=sk-ant-global-key \
    run_case_spawn succeed-tmux-removed-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn should succeed when the tmux session removes the global key"$'\n'"$out"
  pass "claude spawn honors a tmux session removal marker over a global key"
}

# Test 12: a tmux-environment key does not refuse when the worker-account pin
# shed strips it from the launch.
test_succeed_tmux_env_with_pin_shed() {
  local rec out status
  rec=$(make_case succeed-tmux-pin claude succeed-tmux-pin-a1)
  read_case "$rec"
  install_signed_in_pin
  printf '%s\n' HOME PATH ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN > "$HOME_DIR/config/launch-env-allowlist"
  out=$(unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
    FM_FAKE_TMUX_ENV_ANTHROPIC_API_KEY=sk-ant-session-key \
    FM_FAKE_TMUX_GLOBAL_ENV_ANTHROPIC_AUTH_TOKEN=sk-ant-global-token \
    run_case_spawn succeed-tmux-pin-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn should succeed with a pin when only the tmux environment holds a key"$'\n'"$out"
  pass "claude spawn succeeds with pin shed when the tmux environment holds a key"
}

# Test 13: a tmux-environment key the allowlist does not list is filtered out
# of the launch, so it does not refuse; a listed one does.
test_tmux_env_follows_the_allowlist() {
  local rec out status
  rec=$(make_case tmux-allowlist claude tmux-allowlist-a1 tmux-allowlist-a2)
  read_case "$rec"
  printf '%s\n' 'HOME' 'PATH' > "$HOME_DIR/config/launch-env-allowlist"
  out=$(unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
    FM_FAKE_TMUX_GLOBAL_ENV_ANTHROPIC_API_KEY=sk-ant-global-key \
    run_case_spawn tmux-allowlist-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn should succeed when the allowlist filters out the tmux key"$'\n'"$out"
  printf '%s\n' 'HOME' 'PATH' 'ANTHROPIC_API_KEY' > "$HOME_DIR/config/launch-env-allowlist"
  out=$(unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
    FM_FAKE_TMUX_GLOBAL_ENV_ANTHROPIC_API_KEY=sk-ant-global-key \
    run_case_spawn tmux-allowlist-a2 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "claude spawn should refuse when the allowlist forwards the tmux key"$'\n'"$out"
  assert_contains "$out" "ANTHROPIC_API_KEY is set in the tmux global environment" \
    "the refusal should name the forwarded variable"
  pass "claude spawn tmux-environment check follows config/launch-env-allowlist"
}

# Execute the generated launch in a synthetic pane, which may have a captured
# credential that is absent from the spawning process and tmux server.
observe_launch() {
  # The recorder names its own output path: the launch boundary keeps no
  # test-only pane variable.
  {
    printf '#!/usr/bin/env bash\nFM_OBSERVED=%q\n' "$CASE_DIR/observed"
    cat <<'SH'
observed="$FM_OBSERVED"
session=none
if [ "${1:-}" = --session-id ]; then
  session=${2:-}
  shift 2
fi
case "${1:-}:${2:-}:${3:-}" in
  --version:*) observed="$FM_OBSERVED.version" ;;
  --dangerously-skip-permissions:--print:compound-worker) observed="$FM_OBSERVED.worker" ;;
esac
printf 'API_KEY=%s\nAUTH_TOKEN=%s\nCONFIG_DIR=%s\n' \
  "${ANTHROPIC_API_KEY-unset}" "${ANTHROPIC_AUTH_TOKEN-unset}" \
  "${CLAUDE_CONFIG_DIR-unset}" > "$observed"
printf '%s\n' "$session" > "$observed.session"
printf 'AWS_REGION=%s\n' "${AWS_REGION-unset}" > "$observed.companion"
SH
  } > "$FAKEBIN_DIR/claude"
  chmod +x "$FAKEBIN_DIR/claude"
  env -i HOME="$HOME_DIR/user-home" PATH="$FAKEBIN_DIR:$PATH" AWS_REGION=us-fake-1 \
    FM_OBSERVED="$CASE_DIR/observed" ANTHROPIC_API_KEY=sk-ant-pane-only \
    ANTHROPIC_AUTH_TOKEN=sk-ant-pane-token CLAUDE_CONFIG_DIR="$CASE_DIR/stale-claude" \
    bash -c "$(cat "$LAUNCH_LOG")" \
    || fail "synthetic pane could not execute the Claude launch"
}

# A credential captured by an old pane must be shed for a non-opt-in launch.
test_launch_sheds_captured_credentials() {
  local rec out status
  rec=$(make_case launch-sheds-captured claude launch-sheds-captured-a1)
  read_case "$rec"
  out=$(run_case_spawn launch-sheds-captured-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn should succeed"$'\n'"$out"
  observe_launch
  assert_grep 'API_KEY=unset' "$CASE_DIR/observed" "the pane's API key must not reach Claude"
  assert_grep 'AUTH_TOKEN=unset' "$CASE_DIR/observed" "the pane's auth token must not reach Claude"
  assert_grep 'AWS_REGION=us-fake-1' "$CASE_DIR/observed.companion" "the pane's non-secret provider companion must reach Claude"
  pass "a non-opt-in launch sheds credentials captured by the pane and keeps its provider companion"
}

# An explicit billing opt-in must allow the pane's credentials through.
test_launch_preserves_credentials_with_opt_in() {
  local rec out status
  rec=$(make_case launch-opt-in claude launch-opt-in-a1)
  read_case "$rec"
  out=$(run_case_spawn launch-opt-in-a1 "$PROJ_DIR" --mode no-mistakes --yolo off --allow-api-key 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "claude spawn with --allow-api-key should succeed"$'\n'"$out"
  observe_launch
  assert_grep 'API_KEY=sk-ant-pane-only' "$CASE_DIR/observed" "the opted-in pane API key should reach Claude"
  assert_grep 'AUTH_TOKEN=sk-ant-pane-token' "$CASE_DIR/observed" "the opted-in pane token should reach Claude"
  pass "an opted-in launch passes credentials captured by the pane"
}

test_compound_launch_credentials_and_account() {
  local scenario pin allowlist opt_in rec id out status probe expected actual root
  local expected_key expected_token
  local -a flags
  for scenario in ambient allowlist opt-in-ambient opt-in-allowlist \
    named ordinary named-opt-in ordinary-opt-in named-allowlist ordinary-allowlist; do
    pin=none
    allowlist=0
    opt_in=0
    case "$scenario" in
      named*) pin=named ;;
      ordinary*) pin=ordinary ;;
    esac
    case "$scenario" in
      *allowlist) allowlist=1 ;;
    esac
    case "$scenario" in
      *opt-in*) opt_in=1 ;;
    esac
    id="compound-$scenario-a1"
    rec=$(make_case "compound-$scenario" claude "$id")
    read_case "$rec"
    root="$CASE_DIR/stale-claude"
    if [ "$pin" != none ]; then
      install_signed_in_pin
      root="$CASE_DIR/auth-pin"
      if [ "$pin" = ordinary ]; then
        printf 'ordinary\n' > "$HOME_DIR/config/claude-account"
        root='unset'
      fi
    fi
    if [ "$allowlist" -eq 1 ]; then
      printf '%s\n' HOME PATH FM_OBSERVED ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN \
        CLAUDE_CONFIG_DIR > "$HOME_DIR/config/launch-env-allowlist"
    fi
    flags=()
    [ "$opt_in" -eq 0 ] || flags+=(--allow-api-key)
    out=$(
      unset ANTHROPIC_API_KEY ANTHROPIC_AUTH_TOKEN
      if [ "$opt_in" -eq 1 ] || [ "$pin" != none ]; then
        export ANTHROPIC_API_KEY=sk-ant-pane-only ANTHROPIC_AUTH_TOKEN=sk-ant-pane-token
      fi
      FM_OBSERVED="$CASE_DIR/observed" run_case_spawn "$id" "$PROJ_DIR" \
        'claude --version && claude --dangerously-skip-permissions --print compound-worker' \
        --mode no-mistakes --yolo off "${flags[@]+"${flags[@]}"}" 2>&1
    )
    status=$?
    [ "$status" -eq 0 ] || fail "$scenario compound Claude spawn should succeed"$'\n'"$out"
    observe_launch
    expected_key='unset'
    expected_token='unset'
    if [ "$opt_in" -eq 1 ] && [ "$pin" = none ]; then
      expected_key=sk-ant-pane-only
      expected_token=sk-ant-pane-token
    fi
    # A confined launch clears a pane's stale CLAUDE_CONFIG_DIR so an unpinned
    # Claude runs under the default root its write profile grants.
    if [ "$pin" = none ] && grep -qx 'write_confinement=seatbelt-v1' "$HOME_DIR/state/$id.meta"; then
      root='unset'
    fi
    for probe in version worker; do
      [ -f "$CASE_DIR/observed.$probe" ] \
        || fail "$scenario compound launch did not execute the $probe invocation"
      actual=$(cat "$CASE_DIR/observed.$probe")
      expected=$(printf 'API_KEY=%s\nAUTH_TOKEN=%s\nCONFIG_DIR=%s' \
        "$expected_key" "$expected_token" "$root")
      [ "$actual" = "$expected" ] \
        || fail "$scenario $probe invocation must receive the expected credentials and account"$'\n'"expected: $expected"$'\n'"actual: $actual"
      expected=none
      if grep -qx 'write_confinement=seatbelt-v1' "$HOME_DIR/state/$id.meta"; then
        expected=$(grep '^claude_session_id=' "$HOME_DIR/state/$id.meta" | tail -1 | cut -d= -f2-)
      fi
      [ -n "$expected" ] && [ "$(cat "$CASE_DIR/observed.$probe.session")" = "$expected" ] \
        || fail "$scenario $probe invocation must lead with the recorded session id, then its own arguments"
    done
    pass "$scenario compound Claude launch enforces credentials and account on both invocations"
  done
}

# Exercise the shared guard's non-tmux backend without starting Herdr.
test_non_tmux_guard() {
  local out status
  # shellcheck source=bin/fm-api-key-guard-lib.sh
  . "$ROOT/bin/fm-api-key-guard-lib.sh"
  out=$(ANTHROPIC_API_KEY=sk-ant-herdr-test \
    fm_api_key_guard claude 0 '' 1 ANTHROPIC_API_KEY herdr 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "the Herdr Claude guard must refuse an allowlisted API key"
  assert_contains "$out" "ANTHROPIC_API_KEY" "the refusal should identify the API key"
  out=$(ANTHROPIC_AUTH_TOKEN=sk-ant-herdr-test \
    fm_api_key_guard claude 0 '' 1 ANTHROPIC_AUTH_TOKEN herdr 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "the Herdr Claude guard must refuse an allowlisted auth token"
  assert_contains "$out" "ANTHROPIC_AUTH_TOKEN" "the refusal should identify the auth token"
  ANTHROPIC_API_KEY=sk-ant-herdr-test ANTHROPIC_AUTH_TOKEN=sk-ant-herdr-test \
    fm_api_key_guard claude 0 '' 0 '' herdr \
    || fail "the default launch boundary drops an ambient key, so it must not refuse"
  ANTHROPIC_API_KEY=sk-ant-herdr-test fm_api_key_guard claude 1 '' 1 ANTHROPIC_API_KEY herdr \
    || fail "an explicit API billing opt-in must permit the Herdr launch"
  ANTHROPIC_API_KEY=sk-ant-herdr-test fm_api_key_guard claude 0 '' 1 'HOME' herdr \
    || fail "a filtered-out key must not refuse the Herdr launch"
  pass "the shared guard refuses only allowlisted non-tmux Claude keys and respects opt-in and filtering"
}

# --- run --------------------------------------------------------------------

# Test: the guard holds unchanged when config/claude-launcher routes Claude
# through TeamClaude, and --allow-api-key still reaches the TeamClaude launch.
test_teamclaude_launcher_keeps_the_api_key_guard() {
  local rec out status
  rec=$(make_case teamclaude-api-key claude teamclaude-api-key-a1 teamclaude-api-key-a2)
  read_case "$rec"
  fm_test_fake_teamclaude "$FAKEBIN_DIR"
  printf 'teamclaude\n' > "$HOME_DIR/config/claude-launcher"
  printf '%s\n' HOME PATH ANTHROPIC_API_KEY > "$HOME_DIR/config/launch-env-allowlist"
  out=$(ANTHROPIC_API_KEY=sk-ant-test-key \
    run_case_spawn teamclaude-api-key-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a TeamClaude claude spawn should refuse when ANTHROPIC_API_KEY is set"$'\n'"$out"
  assert_contains "$out" "ANTHROPIC_API_KEY" "the refusal message should name the variable"
  [ ! -s "$LAUNCH_LOG" ] || fail "a refused TeamClaude spawn must not launch anything"
  assert_absent "$HOME_DIR/state/teamclaude-api-key-a1.meta" "a refused TeamClaude spawn must leave no task record"

  out=$(ANTHROPIC_API_KEY=sk-ant-test-key \
    run_case_spawn teamclaude-api-key-a2 "$PROJ_DIR" --mode no-mistakes --yolo off --allow-api-key 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "a TeamClaude claude spawn should honor --allow-api-key"$'\n'"$out"
  # The closing quote ends the program word at any quoting level; a confined
  # launch nests the command in one more single-quoted level.
  assert_contains "$(cat "$LAUNCH_LOG")" "$ROOT/bin/fm-teamclaude-launch.sh'" \
    "an allowed API-key launch should still start through TeamClaude"
  pass "config/claude-launcher=teamclaude keeps the API-key refusal and the --allow-api-key opt-in"
}

test_opt_in_local_attempt_metadata() {
  local rec out launch status
  rec=$(make_case local-attempts claude local-attempts-a1 local-attempts-a2)
  read_case "$rec"
  out=$(FM_CLAUDE_ATTEMPT_CAPTURE_PORT='8080;false' \
    run_case_spawn local-attempts-a1 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -ne 0 ] && [ ! -s "$LAUNCH_LOG" ] || fail 'invalid local collector input must not launch'
  assert_contains "$out" 'must be a local collector port' 'the port refusal names the expected input'
  out=$(FM_CLAUDE_ATTEMPT_CAPTURE_PORT=43210 \
    run_case_spawn local-attempts-a2 "$PROJ_DIR" --mode no-mistakes --yolo off 2>&1)
  status=$?
  [ "$status" -eq 0 ] || fail "ordinary Claude launch did not receive the capture settings: $out"
  launch=$(<"$LAUNCH_LOG")
  assert_contains "$launch" 'OTEL_EXPORTER_OTLP_LOGS_ENDPOINT=http://127.0.0.1:43210/v1/logs' 'logs stay local'
  assert_contains "$launch" 'OTEL_EXPORTER_OTLP_TRACES_ENDPOINT=http://127.0.0.1:43210/v1/traces' 'traces stay local'
  assert_contains "$launch" 'OTEL_LOG_RAW_API_BODIES=0' 'raw API payload export stays off'
  assert_not_contains "${launch#*CLAUDE_CODE_ENABLE_PROMPT_SUGGESTION=}" 'ANTHROPIC_BASE_URL=' 'instrumentation does not redirect inference'
  pass 'ordinary Claude launch accepts only a local attempt collector'
}

test_opt_in_local_attempt_metadata
test_ambient_key_without_allowlist_is_dropped
test_refuse_allowlisted_key
test_succeed_unset
test_succeed_api_key_filtered_by_allowlist
test_succeed_with_allow_api_key_flag
test_non_claude_harness_ignores_api_key
test_succeed_with_pin_shed
test_allow_api_key_recorded_in_meta
test_refuse_tmux_session_env
test_refuse_tmux_global_env
test_succeed_tmux_session_removal_marker
test_succeed_tmux_env_with_pin_shed
test_tmux_env_follows_the_allowlist
test_launch_sheds_captured_credentials
test_launch_preserves_credentials_with_opt_in
test_compound_launch_credentials_and_account
test_non_tmux_guard
test_teamclaude_launcher_keeps_the_api_key_guard
