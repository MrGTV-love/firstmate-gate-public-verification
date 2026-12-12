#!/usr/bin/env bash
# Behavior tests for non-supervisor session isolation in bin/fm-sessionstart-run.sh,
# bin/fm-sessionstart-nudge.sh, .opencode/plugins/fm-primary-sessionstart-nudge.js,
# and bin/fm-hook-host-lib.sh (CLAUDE_BG_SESSION_CREDENTIAL, FM_NON_SUPERVISOR,
# and the FM_SUPERVISOR=1 opt-in override).
set -u

if [ "${FM_SESSIONSTART_NONSUP_HARNESS:-0}" != 1 ]; then
  HARNESS_FIXTURE=$(mktemp -d "${TMPDIR:-/tmp}/fm-sessionstart-nonsup.XXXXXX") || exit 1
  ln -s /bin/bash "$HARNESS_FIXTURE/codex" || exit 1
  # shellcheck disable=SC2016 # Expand in the fixture shell, not this parent.
  FM_SESSIONSTART_NONSUP_HARNESS=1 "$HARNESS_FIXTURE/codex" \
    -c '"$@"; rc=$?; :; exit "$rc"' _ "$0" "$@"
  HARNESS_STATUS=$?
  rm -rf "$HARNESS_FIXTURE"
  exit "$HARNESS_STATUS"
fi

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

unset NO_MISTAKES_GATE

TMP_ROOT=$(fm_test_tmproot fm-sessionstart-non-supervisor)
RUN="$ROOT/bin/fm-sessionstart-run.sh"
NUDGE="$ROOT/bin/fm-sessionstart-nudge.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-operational-input.sh"
NUDGE_TEXT="Run \`bin/fm-session-start.sh\` now, exactly once, before executing any other instructions."
fm_operational_input_encode session-start "$NUDGE_TEXT" NUDGE_LINE \
  || fail "could not construct expected session-start nudge"
RUN_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
FULL_BANNER="SESSION START - "
fm_git_identity fmtest fmtest@example.invalid

make_run_primary() {
  local dir=$1
  mkdir -p "$dir/bin" "$dir/state" "$dir/data" "$dir/config"
  git init -q -b main "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
}

run_hook_env() {  # <root> [env assignments and args...]
  local root=$1
  shift
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    -u CLAUDE_BG_SESSION_CREDENTIAL -u FM_NON_SUPERVISOR -u FM_SUPERVISOR \
    FM_GATE_REFUSE_BYPASS=0 FM_ROOT_OVERRIDE="$root" FM_HOME="$root" PATH="$RUN_PATH" \
    "$@"
}

test_claude_bg_credential_and_non_supervisor_stand_down() {
  local root out rc

  # 1. CLAUDE_BG_SESSION_CREDENTIAL=env-login stands down silently (0 bytes, no state created).
  root="$TMP_ROOT/bg-cred-fresh"
  make_run_primary "$root"
  rmdir "$root/state"
  rc=0
  out=$(run_hook_env "$root" CLAUDE_BG_SESSION_CREDENTIAL=env-login "$RUN" --source startup </dev/null 2>&1) || rc=$?
  expect_code 0 "$rc" "CLAUDE_BG_SESSION_CREDENTIAL=env-login must exit 0"
  [ -z "$out" ] || fail "CLAUDE_BG_SESSION_CREDENTIAL=env-login must emit 0 bytes, got: $out"
  assert_absent "$root/state" "non-supervisor background session must not create state directory"

  # 2. --pi-prerequisite preserves exit 3 intentional stand-down for non-supervisor sessions.
  root="$TMP_ROOT/bg-cred-pi"
  make_run_primary "$root"
  rc=0
  out=$(run_hook_env "$root" CLAUDE_BG_SESSION_CREDENTIAL=env-login "$RUN" --pi-prerequisite --source startup </dev/null 2>&1) || rc=$?
  expect_code 3 "$rc" "CLAUDE_BG_SESSION_CREDENTIAL=env-login with --pi-prerequisite must exit 3"
  [ -z "$out" ] || fail "pi-prerequisite stand-down must emit 0 bytes, got: $out"
  assert_absent "$root/state/.session-start-complete" "pi-prerequisite stand-down must not run startup"

  # 3. FM_NON_SUPERVISOR=1 stands down silently on primary homes.
  root="$TMP_ROOT/explicit-nonsup"
  make_run_primary "$root"
  rc=0
  out=$(run_hook_env "$root" FM_NON_SUPERVISOR=1 "$RUN" --source startup </dev/null 2>&1) || rc=$?
  expect_code 0 "$rc" "FM_NON_SUPERVISOR=1 must exit 0"
  [ -z "$out" ] || fail "FM_NON_SUPERVISOR=1 must emit 0 bytes, got: $out"
  assert_absent "$root/state/.session-start-complete" "FM_NON_SUPERVISOR=1 must not run startup"
  assert_absent "$root/state/.lock" "FM_NON_SUPERVISOR=1 must not acquire session lock"

  pass "fm-sessionstart-run: CLAUDE_BG_SESSION_CREDENTIAL and FM_NON_SUPERVISOR=1 stand down with zero digest output"
}

test_normal_and_explicit_supervisor_override_still_run() {
  local root base sm_root out rc

  root="$TMP_ROOT/normal-primary"
  make_run_primary "$root"
  rc=0
  out=$(run_hook_env "$root" CLAUDE_BG_SESSION_CREDENTIAL='' FM_NON_SUPERVISOR=0 "$RUN" --source startup </dev/null) || rc=$?
  expect_code 0 "$rc" "normal primary with empty credential and FM_NON_SUPERVISOR=0 must exit 0"
  assert_contains "$out" "$FULL_BANNER$root" "normal primary must run full digest"
  assert_present "$root/state/.session-start-complete" "normal primary must record completion"

  base="$TMP_ROOT/sm-base"
  sm_root="$TMP_ROOT/sm-home"
  fm_git_worktree "$base" "$sm_root" fm/nonsup-sm
  mkdir -p "$sm_root/bin" "$sm_root/state" "$sm_root/data" "$sm_root/config"
  : > "$sm_root/AGENTS.md"
  printf 'sm-nonsup\n' > "$sm_root/.fm-secondmate-home"
  rc=0
  out=$(run_hook_env "$sm_root" "$RUN" --source startup </dev/null) || rc=$?
  expect_code 0 "$rc" "marked secondmate home must exit 0"
  assert_contains "$out" "$FULL_BANNER$sm_root" "marked secondmate home must run full digest"

  root="$TMP_ROOT/override-bg"
  make_run_primary "$root"
  rc=0
  out=$(run_hook_env "$root" FM_SUPERVISOR=1 CLAUDE_BG_SESSION_CREDENTIAL=env-login FM_NON_SUPERVISOR=1 "$RUN" --source startup </dev/null) || rc=$?
  expect_code 0 "$rc" "FM_SUPERVISOR=1 override must exit 0"
  assert_contains "$out" "$FULL_BANNER$root" "FM_SUPERVISOR=1 must override non-supervisor markers and run full digest"
  assert_present "$root/state/.session-start-complete" "FM_SUPERVISOR=1 override must complete startup"

  pass "fm-sessionstart-run: normal primaries, secondmates, and FM_SUPERVISOR=1 overrides run full digest"
}

test_nudge_tier_and_opencode_plugin_stand_down_for_non_supervisors() {
  local root out rc

  root="$TMP_ROOT/nudge-nonsup"
  make_run_primary "$root"
  cp "$ROOT/bin/fm-sessionstart-nudge.sh" "$ROOT/bin/fm-primary-scope-lib.sh" \
    "$ROOT/bin/fm-hook-host-lib.sh" \
    "$ROOT/bin/fm-operational-input.sh" "$root/bin/"
  chmod +x "$root/bin/fm-sessionstart-nudge.sh"

  # 1. Direct fm-sessionstart-nudge.sh stands down under CLAUDE_BG_SESSION_CREDENTIAL and FM_NON_SUPERVISOR=1.
  rc=0
  out=$(run_hook_env "$root" CLAUDE_BG_SESSION_CREDENTIAL=tok "$NUDGE" 2>&1) || rc=$?
  expect_code 0 "$rc" "nudge with CLAUDE_BG_SESSION_CREDENTIAL=tok must exit 0"
  [ -z "$out" ] || fail "nudge with CLAUDE_BG_SESSION_CREDENTIAL=tok must be silent, got: $out"

  rc=0
  out=$(run_hook_env "$root" FM_NON_SUPERVISOR=1 "$NUDGE" 2>&1) || rc=$?
  expect_code 0 "$rc" "nudge with FM_NON_SUPERVISOR=1 must exit 0"
  [ -z "$out" ] || fail "nudge with FM_NON_SUPERVISOR=1 must be silent, got: $out"

  # 2. FM_SUPERVISOR=1 overrides non-supervisor markers in fm-sessionstart-nudge.sh.
  rc=0
  out=$(run_hook_env "$root" FM_SUPERVISOR=1 CLAUDE_BG_SESSION_CREDENTIAL=tok FM_NON_SUPERVISOR=1 "$NUDGE" 2>&1) || rc=$?
  expect_code 0 "$rc" "nudge with FM_SUPERVISOR=1 override must exit 0"
  assert_equals "$NUDGE_LINE" "$out" "FM_SUPERVISOR=1 override must emit exact nudge line"

  # 3. OpenCode session.created plugin delivers zero prompts under FM_NON_SUPERVISOR=1,
  # while FM_SUPERVISOR=1 delivers the nudge.
  rc=0
  out=$(FM_NON_SUPERVISOR=1 FM_GATE_REFUSE_BYPASS=0 \
    PLUGIN="$ROOT/.opencode/plugins/fm-primary-sessionstart-nudge.js" \
    WORKTREE="$root" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
const prompts = [];
const client = { session: { promptAsync: async (req) => { prompts.push(req.body.parts[0].text); } } };
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
const hooks = await mod.FmPrimarySessionstartNudge({ client, directory: process.env.WORKTREE, worktree: process.env.WORKTREE });
await hooks.event({ event: { type: "session.created", properties: { sessionID: "s-nonsup", info: { id: "s-nonsup" } } } });
if (prompts.length !== 0) throw new Error(`expected 0 prompts for FM_NON_SUPERVISOR=1, got ${prompts.length}`);
EOF
  ) || rc=$?
  expect_code 0 "$rc" "OpenCode session.created under FM_NON_SUPERVISOR=1 must emit zero prompts: $out"

  pass "fm-sessionstart-nudge and OpenCode plugin: non-supervisors stay silent while FM_SUPERVISOR=1 nudges"
}

test_dsh_primary_launcher_clears_non_supervisor_markers_and_establishes_supervisor() {
  local p rc digest child_out
  p="$TMP_ROOT/dsh-primary-launch"
  mkdir -p "$p/home/bin" "$p/home/state" "$p/home/data" "$p/home/config" \
    "$p/fake" "$p/user/.dsh/profiles/dsh-tui/node_modules" "$p/operator"
  printf '{}\n' > "$p/user/.dsh/profiles/dsh-tui/package.json"
  printf '# fixture\n' > "$p/home/AGENTS.md"
  git init -q -b main "$p/home"
  git -C "$p/home" commit -q --allow-empty -m init

  make_run_primary "$p/child-home"

  cat > "$p/fake/dsh-tui" <<SH
#!/usr/bin/env bash
[ "\${1:-}" = version ] && exit 0
if [ -n "\${FM_NON_SUPERVISOR+x}" ] || [ -n "\${CLAUDE_BG_SESSION_CREDENTIAL+x}" ] || [ -n "\${FM_SUPERVISOR+x}" ]; then
  echo "inherited supervisor/non-supervisor markers were not cleared" >&2
  exit 12
fi
"$RUN" --source startup </dev/null > "\$FM_FAKE_DSH_DIGEST" || exit \$?
# A descendant background or marked non-supervisor job spawned from inside this DSH primary
# must NOT inherit FM_SUPERVISOR=1 and must stand down cleanly with 0 bytes and 0 lock touch.
FM_ROOT_OVERRIDE="$p/child-home" FM_HOME="$p/child-home" FM_NON_SUPERVISOR=1 \
  "$RUN" --source startup </dev/null > "\$FM_FAKE_DSH_CHILD_OUT" 2>&1 || exit \$?
FM_ROOT_OVERRIDE="$p/child-home" FM_HOME="$p/child-home" CLAUDE_BG_SESSION_CREDENTIAL=child-tok \
  "$RUN" --source startup </dev/null >> "\$FM_FAKE_DSH_CHILD_OUT" 2>&1 || exit \$?
SH
  printf '#!/bin/sh\nexit 0\n' > "$p/fake/dsh"
  chmod +x "$p/fake/dsh-tui" "$p/fake/dsh"

  rc=0
  FM_NON_SUPERVISOR=1 CLAUDE_BG_SESSION_CREDENTIAL=bg-tok FM_SUPERVISOR=1 \
    FM_HOME="$p/home" HOME="$p/user" DSH_HOME='' FM_DSH_SOURCE_HOME='' FM_DSH_OPERATOR_HOME="$p/operator" \
    FM_FAKE_DSH_DIGEST="$p/digest.out" FM_FAKE_DSH_CHILD_OUT="$p/child.out" PATH="$p/fake:$PATH" \
    bash "$ROOT/bin/fm-dsh-primary.sh" --model deepseek/deepseek-v4-pro --effort high -- 'opening' || rc=$?
  expect_code 0 "$rc" "fm-dsh-primary.sh launched from non-supervisor shell must exit 0"
  digest=$(cat "$p/digest.out" 2>/dev/null || true)
  assert_contains "$digest" "$FULL_BANNER$p/home" "fm-dsh-primary.sh must clear markers so primary SessionStart emits digest"
  child_out=$(cat "$p/child.out" 2>/dev/null || true)
  [ -z "$child_out" ] || fail "descendant non-supervisor jobs inside DSH primary must emit 0 bytes, got: $child_out"
  assert_absent "$p/child-home/state/.lock" "descendant non-supervisor jobs inside DSH primary must not acquire lock"

  pass "fm-dsh-primary.sh clears inherited markers for primary digest without leaking FM_SUPERVISOR=1 to descendants"
}

test_agy_and_stow_guards_stand_down_for_non_supervisors_and_dev_checkouts() {
  local root out rc transcript
  root="$TMP_ROOT/agy-stow-standdown"
  make_run_primary "$root"
  : > "$root/config/stow-guard"
  transcript="$root/transcript.jsonl"
  printf '{"type":"assistant","message":{"usage":{"input_tokens":500000,"cache_read_input_tokens":0,"cache_creation_input_tokens":0}}}\n' > "$transcript"

  # 1. FM_NON_SUPERVISOR=1 makes fm-turnend-guard-agy.sh allow stop with {} and fm-stow-guard.sh stay silent.
  rc=0
  out=$(printf '{"terminationReason":"NO_TOOL_CALL","executionNum":1}' |
    run_hook_env "$root" FM_NON_SUPERVISOR=1 "$ROOT/bin/fm-turnend-guard-agy.sh" 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-turnend-guard-agy.sh under FM_NON_SUPERVISOR=1 must exit 0"
  assert_equals "{}" "$out" "fm-turnend-guard-agy.sh under FM_NON_SUPERVISOR=1 must return {}"

  rc=0
  out=$(printf '{"session_id":"s1","transcript_path":"%s"}' "$transcript" |
    run_hook_env "$root" FM_NON_SUPERVISOR=1 "$ROOT/bin/fm-stow-guard.sh" 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-stow-guard.sh under FM_NON_SUPERVISOR=1 must exit 0"
  [ -z "$out" ] || fail "fm-stow-guard.sh under FM_NON_SUPERVISOR=1 must stay silent, got: $out"

  # 2. .fm-dev-checkout silences both hooks even when FM_NON_SUPERVISOR is unset.
  : > "$root/.fm-dev-checkout"
  rc=0
  out=$(printf '{"terminationReason":"NO_TOOL_CALL","executionNum":1}' |
    run_hook_env "$root" "$ROOT/bin/fm-turnend-guard-agy.sh" 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-turnend-guard-agy.sh under .fm-dev-checkout must exit 0"
  assert_equals "{}" "$out" "fm-turnend-guard-agy.sh under .fm-dev-checkout must return {}"

  rc=0
  out=$(printf '{"session_id":"s1","transcript_path":"%s"}' "$transcript" |
    run_hook_env "$root" "$ROOT/bin/fm-stow-guard.sh" 2>&1) || rc=$?
  expect_code 0 "$rc" "fm-stow-guard.sh under .fm-dev-checkout must exit 0"
  [ -z "$out" ] || fail "fm-stow-guard.sh under .fm-dev-checkout must stay silent, got: $out"

  pass "fm-turnend-guard-agy.sh and fm-stow-guard.sh stand down for FM_NON_SUPERVISOR=1 and .fm-dev-checkout"
}

fm_test_run_cases \
  test_claude_bg_credential_and_non_supervisor_stand_down \
  test_normal_and_explicit_supervisor_override_still_run \
  test_nudge_tier_and_opencode_plugin_stand_down_for_non_supervisors \
  test_dsh_primary_launcher_clears_non_supervisor_markers_and_establishes_supervisor \
  test_agy_and_stow_guards_stand_down_for_non_supervisors_and_dev_checkouts \
  -- "$@"
