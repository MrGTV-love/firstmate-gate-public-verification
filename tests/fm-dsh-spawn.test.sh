#!/usr/bin/env bash
# tests/fm-dsh-spawn.test.sh - the portable regression for firstmate's wiring of
# the dsh adapter (DeepSeek Harness through dsh-tui): process detection, the
# crew default route onto dsh, the launch environment a worker inherits, the
# session launch policy, and the busy and liveness verdicts.
#
# Real processes, a fake dsh-tui and dsh, and the fake tmux of the spawn suites
# stand in for the vendor runtime, so CI needs no DeepSeek install.
# FM_DSH_LIVE=1 tests/fm-dsh-live-e2e.test.sh is the live guard against vendor
# drift; tests/fm-dsh-harness.test.sh owns the adapter helper's own contract.
#
# The load-bearing contracts:
#   1. dsh publishes no marker of its own: the anchored process names dsh and
#      dsh-tui, or a node argv naming the dsh script, are the ancestry
#      evidence, and FM_DSH_HARNESS=dsh is a precedence override that needs one.
#   2. With no harness named, a crewmate or scout on a DeepSeek model becomes a
#      dsh launch; only the recorded model decides.
#   3. The launch clears foreign markers, selects the danger-full-access
#      permission mode, and runs the worker under a private HOME that still
#      names the operator's git config and no-mistakes home.
#   4. config/session-launch-policy=omp-or-tc admits the dsh-tui DeepSeek adapter.
#   5. The busy verdict follows the launch's own session log and the tmux
#      liveness probe counts dsh as an agent.
#   6. The start proof judges the first turn beyond the launch position: it
#      starts the launch only once the provider accepted it (an
#      assistant/message); an error turn/end refuses with the provider text,
#      an end without acceptance or a window that ends first refuses as not
#      accepted, and a failed poll names its own cause.
#   7. A screen proves the composer only while this launch's own dsh-tui
#      launcher, carrying its --patch path, is running and not stopped.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=tests/git-config-env-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/git-config-env-helpers.sh"
# shellcheck source=bin/fm-busy-lib.sh
. "$ROOT/bin/fm-busy-lib.sh"
# shellcheck source=bin/fm-session-lock-lib.sh
. "$ROOT/bin/fm-session-lock-lib.sh"
# shellcheck source=bin/fm-session-launch-policy-lib.sh
. "$ROOT/bin/fm-session-launch-policy-lib.sh"

HARNESS="$ROOT/bin/fm-harness.sh"
TMP_ROOT=$(fm_test_tmproot fm-dsh-spawn)
DSH_MODEL=deepseek/deepseek-v4-flash
KNOWN_EMAIL=operator-known@example.test

# --- 1. Detection -------------------------------------------------------------

# Processes whose kernel-recorded identity is a bare dsh name: symlinks to the
# system shell, never copies (a copied platform binary fails macOS code
# signing). A node-named symlink running a script inside a
# @deepseek-harness-tui/dsh-tui package directory proves the argv evidence a
# real node-hosted dsh-tui carries.
make_dsh_processes() {  # <dir> -> echoes <bindir>
  local dir=$1 name
  mkdir -p "$dir/node_modules/@deepseek-harness-tui/dsh-tui/bin" "$dir/node_modules/other" "$dir/node_modules/claude-tool" \
    "$dir/node_modules/@deepseek-ai/dsh/lib" "$dir/cli-bin" "$dir/unrelated"
  for name in dsh dsh-tui dshd node claude; do
    ln -sf /bin/bash "$dir/$name"
  done
  # shellcheck disable=SC2016 # the body expands inside the named shell
  printf '%s\n' 'export FM_ANCESTRY_FIXTURE_PID=$$' '"$1"' ':' > "$dir/node_modules/@deepseek-harness-tui/dsh-tui/bin/dsh-tui.js"
  # shellcheck disable=SC2016 # the body expands inside the named shell
  printf '%s\n' 'export FM_ANCESTRY_FIXTURE_PID=$$' '"$1"' ':' > "$dir/node_modules/other/unrelated.js"
  # shellcheck disable=SC2016 # the body expands inside the named shell
  printf '%s\n' 'export FM_ANCESTRY_FIXTURE_PID=$$' '"$1"' ':' > "$dir/node_modules/claude-tool/run.js"
  # shellcheck disable=SC2016 # the body expands inside the node-named shell
  printf '%s\n' 'export FM_ANCESTRY_FIXTURE_PID=$$' '"$@"' ':' > "$dir/node_modules/@deepseek-ai/dsh/lib/bin.js"
  ln -s ../node_modules/@deepseek-ai/dsh/lib/bin.js "$dir/cli-bin/dsh"
  cp "$dir/node_modules/other/unrelated.js" "$dir/unrelated/dsh"
  cp "$dir/node_modules/other/unrelated.js" "$dir/node_modules/@deepseek-ai/dsh/lib/not-cli.js"
  ln -s ../node_modules/other/unrelated.js "$dir/cli-bin/not-dsh"
  ln -s ../cli-bin/cycle-b "$dir/cli-bin/cycle-a"
  ln -s ../cli-bin/cycle-a "$dir/cli-bin/cycle-b"
  ln -s ../node_modules/@deepseek-ai/dsh/lib/bin.js "$dir/cli-bin/finite-17"
  for ((name = 16; name >= 1; name--)); do
    ln -s "finite-$((name + 1))" "$dir/cli-bin/finite-$name"
  done
  printf '%s' "$dir"
}

test_detection_anchored_names_argv_and_marker_precedence() {
  local bin out
  bin=$(make_dsh_processes "$TMP_ROOT/dsh-procs")
  # Bound the ancestry walk at this shell: a real dsh may be running this suite,
  # and every decoy would otherwise inherit it.
  local -x FM_TEST_DETECTION_BOUNDARY=$$ FM_TEST_REAL_PS
  FM_TEST_REAL_PS=$(command -v ps)
  local PATH="$bin:$PATH"
  cat > "$bin/ps" <<'SH'
#!/usr/bin/env bash
if [ "$*" = "-o ppid= -p $FM_TEST_DETECTION_BOUNDARY" ]; then
  printf '1\n'
else
  exec "$FM_TEST_REAL_PS" "$@"
fi
SH
  chmod +x "$bin/ps"
  local -a clean=(env -u CLAUDECODE -u FM_OMP_HARNESS -u FM_DSH_HARNESS -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GROK_AGENT -u GEMINI_CLI)
  for name in dsh dsh-tui; do
    # shellcheck disable=SC2016 # the quoted body expands inside the named shell
    out=$("${clean[@]}" PATH="$bin:$PATH" "$bin/$name" -c 'export FM_ANCESTRY_FIXTURE_PID=$$; "$1"; :' _ "$HARNESS")
    [ "$out" = dsh ] || fail "a process named $name must detect as dsh, got '$out'"
  done
  out=$("${clean[@]}" PATH="$bin:$PATH" "$bin/node" "$bin/node_modules/@deepseek-harness-tui/dsh-tui/bin/dsh-tui.js" "$HARNESS")
  [ "$out" = dsh ] || fail "a node argv naming the dsh script must detect as dsh, got '$out'"
  local script
  for script in "$bin/node_modules/@deepseek-ai/dsh/lib/bin.js" "$bin/cli-bin/dsh" "$bin/cli-bin/finite-1"; do
    out=$("${clean[@]}" CLAUDECODE=1 PATH="$bin:$PATH" "$bin/node" "$script" "$HARNESS")
    [ "$out" = dsh ] || fail "the modern CLI must outrank inherited CLAUDECODE without a DSH marker, got '$out'"
  done
  ! fm_dsh_script_path "$bin/cli-bin/cycle-a" || fail "a symlink cycle must not establish DSH identity"
  for script in "$bin/unrelated/dsh" "$bin/cli-bin/not-dsh" "$bin/node_modules/@deepseek-ai/dsh/lib/not-cli.js"; do
    out=$("${clean[@]}" CLAUDECODE=1 PATH="$bin:$PATH" "$bin/node" "$script" "$HARNESS")
    [ "$out" = claude ] || fail "an unrelated script or symlink must not acquire DSH identity, got '$out'"
  done
  ! fm_dsh_args_are_dsh "node $bin/node_modules/other/unrelated.js $bin/node_modules/@deepseek-ai/dsh/lib/bin.js" \
    || fail "a later argument mentioning the DSH entrypoint must not identify another script"
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$("${clean[@]}" PATH="$bin:$PATH" "$bin/dshd" -c 'export FM_ANCESTRY_FIXTURE_PID=$$; "$1"; :' _ "$HARNESS")
  [ "$out" != dsh ] || fail "'dshd' merely contains dsh and must not detect as dsh"
  out=$("${clean[@]}" PATH="$bin:$PATH" "$bin/node" "$bin/node_modules/other/unrelated.js" "$HARNESS")
  [ "$out" != dsh ] || fail "a node argv that does not name the dsh script must not detect as dsh"
  # The marker beats an inherited CLAUDECODE only under a real dsh ancestor.
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS CLAUDECODE=1 FM_DSH_HARNESS=dsh \
    PATH="$bin:$PATH" "$bin/dsh" -c 'export FM_ANCESTRY_FIXTURE_PID=$$; "$1"; :' _ "$HARNESS")
  [ "$out" = dsh ] || fail "FM_DSH_HARNESS under a dsh ancestor must outrank an inherited CLAUDECODE, got '$out'"
  # A tool process under dsh whose script path merely names claude is the
  # nearest harness-shaped ancestor; the marker is what keeps it dsh.
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u CLAUDECODE FM_DSH_HARNESS=dsh \
    PATH="$bin:$PATH" "$bin/dsh" -c '"$1" "$2" "$3"; :' _ "$bin/node" "$bin/node_modules/claude-tool/run.js" "$HARNESS")
  [ "$out" = dsh ] || fail "FM_DSH_HARNESS must keep a worker dsh when a nearer tool process only mentions claude in its script path, got '$out'"
  # ...and is inert when it leaks into a worker whose ancestry holds no dsh.
  # shellcheck disable=SC2016 # the quoted body expands inside the named shell
  out=$(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS CLAUDECODE=1 FM_DSH_HARNESS=dsh \
    PATH="$bin:$PATH" bash -c 'export FM_ANCESTRY_FIXTURE_PID=$$; "$1"; :' _ "$HARNESS")
  [ "$out" = claude ] || fail "a leaked FM_DSH_HARNESS without a dsh ancestor must not relabel a claude worker, got '$out'"
  cat > "$bin/deep-tool.sh" <<'SH'
#!/usr/bin/env bash
if [ "$1" -gt 0 ]; then
  bash "$0" "$(( $1 - 1 ))" "$2"
else
  "$2"
fi
:
SH
  # The native session-start transport nests real bounded shell helpers;
  # its structural DSH marker proof must survive that depth.
  # shellcheck disable=SC2016 # this body expands in the dsh-named shell
  out=$("${clean[@]}" FM_DSH_HARNESS=dsh PATH="$bin:$PATH" \
    "$bin/dsh" -c 'bash "$1" 9 "$2"; :' _ "$bin/deep-tool.sh" "$HARNESS")
  [ "$out" = dsh ] || fail "nested native startup must still detect dsh, got '$out'"
  pass "fm-harness: dsh detects by anchored name or script argv, including nested native startup; its marker needs real dsh ancestry"
}

test_modern_cli_finite_chain_and_relative_argv() {
  local bin
  bin=$(make_dsh_processes "$TMP_ROOT/finite-chain-procs")
  [ -f "$bin/cli-bin/finite-1" ] || fail "the OS must resolve the finite 17-link fixture"
  fm_dsh_args_are_dsh "node $bin/cli-bin/finite-1 web" \
    || fail "an OS-valid finite 17-link launcher chain must identify DSH"
  ! fm_dsh_args_are_dsh "node $bin/cli-bin/cycle-a web" \
    || fail "a repeated canonical link path must reject the symlink cycle"
  (cd "$bin" && [ -f node_modules/@deepseek-ai/dsh/lib/bin.js ] && \
    ! fm_dsh_args_are_dsh 'node node_modules/@deepseek-ai/dsh/lib/bin.js web') \
    || fail "a relative modern argv path must not be resolved using the observer's cwd"
  pass "modern CLI: finite 17-link chains work, cycles and observer-relative argv stay out"
}

test_modern_cli_lock_boundary() {
  local bin out
  bin=$(make_dsh_processes "$TMP_ROOT/modern-lock-procs")
  local -x FM_TEST_DETECTION_BOUNDARY=$$ FM_TEST_REAL_PS
  FM_TEST_REAL_PS=$(command -v ps)
  local PATH="$bin:$PATH"
  cat > "$bin/ps" <<'SH'
#!/usr/bin/env bash
if [ "$*" = "-o ppid= -p $FM_TEST_DETECTION_BOUNDARY" ]; then
  printf '1\n'
else
  exec "$FM_TEST_REAL_PS" "$@"
fi
SH
  chmod +x "$bin/ps"
  cat > "$bin/lock-probe.sh" <<'SH'
#!/usr/bin/env bash
set -eu
. "$1/bin/fm-session-lock-lib.sh"
state=$2
mkdir -p "$state"
[ "$(bash "$1/bin/fm-harness.sh")" = dsh ]
[ "$(fm_harness_ancestry_pids)" = "$FM_ANCESTRY_FIXTURE_PID" ]
[ "$(fm_session_lock_anchor_pid)" = "$FM_ANCESTRY_FIXTURE_PID" ]
printf '%s\n' "$FM_OUTER_CLAUDE_PID" > "$state/.lock"
if fm_session_lock_owned_by_self "$state"; then exit 1; fi
printf '%s\n' "$FM_ANCESTRY_FIXTURE_PID" > "$state/.lock"
fm_session_lock_owned_by_self "$state"
printf 'modern DSH owns only its nearest-host lock\n'
SH
  # This recogniser-only case models non-Web ancestry ownership. Native Web
  # sidecars and same-server sibling refusal are tested by fm-dsh-primary.test.sh.
  # shellcheck disable=SC2016 # the body expands inside the outer Claude fixture
  out=$(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GROK_AGENT -u GEMINI_CLI \
    -u DSH_PROFILE -u DSH_SESSION_ID -u DSH_SHELL \
    -u FM_OMP_HARNESS -u FM_DSH_HARNESS -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID CLAUDECODE=1 \
    PATH="$bin:$PATH" "$bin/claude" -c 'export FM_OUTER_CLAUDE_PID=$$; "$@"; :' _ \
    "$bin/node" "$bin/cli-bin/dsh" bash "$bin/lock-probe.sh" "$ROOT" "$TMP_ROOT/modern-lock-state")
  [ "$out" = 'modern DSH owns only its nearest-host lock' ] \
    || fail "modern DSH must not inherit the outer Claude session lock, got '$out'"
  pass "session lock: modern DSH is the nearest host and cannot own its outer Claude lock"
}

test_legacy_tui_launcher_lock_survives_modern_recognition() {
  local bin out sibling
  bin=$(make_dsh_processes "$TMP_ROOT/legacy-launcher-procs")
  cat > "$bin/tui-probe.sh" <<'SH'
#!/usr/bin/env bash
set -eu
. "$1/bin/fm-session-lock-lib.sh"
state=$2
mkdir -p "$state"
cli=$FM_ANCESTRY_FIXTURE_PID
parent=$(ps -o ppid= -p "$cli" | tr -d ' ')
[ "$(fm_harness_ancestry_pids)" = "$cli" ]
[ "$(fm_session_lock_anchor_pid)" = "$cli" ]
if [ "$3" = direct ]; then
  printf '%s\n' "$parent" > "$state/.lock"
  fm_session_lock_owned_by_self "$state"
  if fm_session_lock_foreign_owner_live "$state"; then exit 1; fi
  out=$(FM_STATE_OVERRIDE="$state" bash "$1/bin/fm-lock.sh")
  [ "$out" = "lock acquired: harness pid $parent" ]
  [ "$(cat "$state/.lock")" = "$parent" ]
  printf '%s\n' "$4" > "$state/.lock"
  if fm_session_lock_owned_by_self "$state"; then exit 2; fi
  fm_session_lock_foreign_owner_live "$state"
  printf 'old launcher owns; live sibling launcher is foreign\n'
else
  launcher=$(ps -o ppid= -p "$parent" | tr -d ' ')
  for pid in "$parent" "$launcher"; do
    printf '%s\n' "$pid" > "$state/.lock"
    if fm_session_lock_owned_by_self "$state"; then exit 3; fi
  done
  fm_session_lock_foreign_owner_live "$state"
  printf 'a non-immediate launcher is foreign\n'
fi
SH
  printf '%s\n' '#!/usr/bin/env bash' "exec \"$bin/node\" \"$bin/cli-bin/dsh\" bash \"$bin/tui-probe.sh\" \"$ROOT\" \"$TMP_ROOT/legacy-launcher-state\" direct \"\$FM_SIBLING_LAUNCHER\"" > "$bin/direct-cli.sh"
  printf '%s\n' '#!/usr/bin/env bash' "\"$bin/node\" \"$bin/cli-bin/dsh\" bash \"$bin/tui-probe.sh\" \"$ROOT\" \"$TMP_ROOT/legacy-launcher-gap-state\" gap" ':' > "$bin/gap-cli.sh"
  printf '%s\n' '#!/usr/bin/env bash' 'read -r _' > "$bin/hold.sh"
  chmod +x "$bin/direct-cli.sh" "$bin/gap-cli.sh" "$bin/hold.sh"
  local -a clean=(env -u PI_CODING_AGENT -u CURSOR_AGENT -u CURSOR_INVOKED_AS -u GROK_AGENT -u GEMINI_CLI
    -u DSH_PROFILE -u DSH_SESSION_ID -u DSH_SHELL -u CLAUDECODE
    -u FM_OMP_HARNESS -u FM_DSH_HARNESS -u CLAUDE_PID -u CLAUDE_CODE_SESSION_ID -u FM_STATE_OVERRIDE)
  mkfifo "$bin/hold"
  "${clean[@]}" "$bin/node" "$bin/node_modules/@deepseek-harness-tui/dsh-tui/bin/dsh-tui.js" "$bin/hold.sh" < "$bin/hold" &
  sibling=$!
  exec 3> "$bin/hold"
  out=$("${clean[@]}" FM_SIBLING_LAUNCHER="$sibling" "$bin/node" \
    "$bin/node_modules/@deepseek-harness-tui/dsh-tui/bin/dsh-tui.js" "$bin/direct-cli.sh") || out="probe failed: $out"
  [ "$out" = 'old launcher owns; live sibling launcher is foreign' ] \
    || fail "a live TUI must keep its recorded immediate dsh-tui launcher lock, and only that one, got '$out'"
  out=$("${clean[@]}" "$bin/node" "$bin/node_modules/@deepseek-harness-tui/dsh-tui/bin/dsh-tui.js" "$bin/gap-cli.sh") \
    || out="probe failed: $out"
  [ "$out" = 'a non-immediate launcher is foreign' ] \
    || fail "a dsh-tui launcher that is not the CLI's immediate parent must stay foreign, got '$out'"
  exec 3>&-
  wait "$sibling" 2>/dev/null || :
  pass "session lock: a live TUI keeps its pre-recognition immediate launcher lock; sibling and non-immediate launchers stay foreign"
}

test_lock_identity_and_tmux_liveness_name_dsh() {
  local bin
  bin=$(make_dsh_processes "$TMP_ROOT/modern-classify-procs")
  fm_harness_process_matches node "node $bin/cli-bin/dsh web" \
    || fail "session-lock identity must accept the installed modern CLI symlink"
  ! fm_harness_process_matches node "node $bin/unrelated/dsh web" \
    || fail "session-lock identity must reject an unrelated script merely named dsh"
  fm_harness_process_matches dsh '' || fail "session-lock identity must accept the exact dsh name"
  fm_harness_process_matches dsh-tui '' || fail "session-lock identity must accept the exact dsh-tui name"
  fm_harness_process_matches /opt/nvm/bin/dsh-tui '' || fail "session-lock identity must accept a dsh-tui path"
  fm_harness_process_matches node 'node /opt/homebrew/bin/dsh-tui --patch launch.yml -- brief' \
    || fail "session-lock identity must accept the Homebrew dsh-tui launcher argv"
  fm_harness_process_matches node 'node /opt/lib/node_modules/@deepseek-harness-tui/dsh-tui/bin/dsh-tui.js --patch launch.yml' \
    || fail "session-lock identity must accept a node argv running a dsh-tui package script"
  ! fm_harness_process_matches dshd '' || fail "session-lock identity must not accept dshd"
  ! fm_harness_process_matches node 'node /tmp/unrelated.js' || fail "session-lock identity must not accept an unrelated node argv"
  # shellcheck source=bin/fm-backend.sh
  . "$ROOT/bin/fm-backend.sh"
  fm_backend_source tmux || fail "fm_backend_source tmux failed"
  [ "$(fm_agent_process_classify node '' "node $bin/cli-bin/dsh web")" = agent ] \
    || fail "shared process classification must accept the installed modern CLI symlink"
  [ "$(fm_agent_process_classify node '' "node $bin/unrelated/dsh web")" != agent ] \
    || fail "shared process classification must reject an unrelated script merely named dsh"
  [ "$(fm_agent_process_classify_name dsh)" = agent ] || fail "tmux liveness must classify dsh as an agent"
  [ "$(fm_agent_process_classify_name /opt/nvm/bin/dsh-tui)" = agent ] || fail "tmux liveness must classify a dsh-tui path as an agent"
  [ "$(fm_agent_process_classify_name dshd)" != agent ] || fail "tmux liveness must not classify dshd as an agent"
  [ "$(fm_agent_process_classify node '' 'node /opt/homebrew/bin/dsh-tui --patch launch.yml')" = agent ] \
    || fail "shared process classification must accept the Homebrew dsh-tui launcher argv"
  pass "session lock and process classification: dsh is anchored, decoys stay out"
}

# A tmux pane whose foreground group is one node process: tmux reports a tty,
# and the fake ps lists that one process with the command line under test.
make_node_pane() {  # <dir> <args> -> echoes <fakebin>
  local dir=$1 args=$2 fakebin
  fakebin=$(fm_fakebin "$dir")
  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  display-message)
    for a in "$@"; do
      case "$a" in
        *pane_tty*) printf '/dev/ttyfake\n'; exit 0 ;;
        *pane_current_command*) printf 'node\n'; exit 0 ;;
      esac
    done
    exit 0 ;;
  list-windows) printf 'win\n'; exit 0 ;;
esac
exit 0
SH
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
case "\$*" in
  *"-t ttyfake"*) printf '4242 4242 4242 node\n' ;;
  *"-p 4242 -o args="*) printf '%s\n' '$args' ;;
  *) exec /bin/ps "\$@" ;;
esac
SH
  chmod +x "$fakebin/tmux" "$fakebin/ps"
  printf '%s\n' "$fakebin"
}

test_tmux_agent_state_names_dsh() {
  local base=/usr/bin:/bin:/usr/sbin:/sbin fb out
  for comm in dsh dsh-tui; do
    fb=$(fm_fakebin "$TMP_ROOT/tmux-$comm")
    cat > "$fb/tmux" <<SH
#!/usr/bin/env bash
case "\${1:-}" in
  display-message)
    for a in "\$@"; do case "\$a" in *pane_current_command*) printf '%s\\n' '$comm'; exit 0 ;; esac; done
    exit 0 ;;
  list-windows) printf 'win\\n'; exit 0 ;;
esac
exit 0
SH
    chmod +x "$fb/tmux"
    out=$(PATH="$fb:$base" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
    [ "$out" = alive ] || fail "a live $comm foreground process should classify as alive, got '$out'"
  done
  fb=$(make_node_pane "$TMP_ROOT/tmux-dsh-argv" 'node /opt/homebrew/bin/dsh-tui --patch launch.yml -- brief')
  out=$(PATH="$fb:$base" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
  [ "$out" = alive ] || fail "a node foreground process running the dsh-tui launcher should classify as alive, got '$out'"
  fb=$(make_node_pane "$TMP_ROOT/tmux-node-other" 'node /opt/lib/node_modules/other/unrelated.js')
  out=$(PATH="$fb:$base" bash -c '. "$0/bin/fm-backend.sh"; fm_backend_agent_state tmux sess:win' "$ROOT")
  [ "$out" != alive ] || fail "a node foreground process running another script must not classify as alive"
  pass "fm_backend_tmux_agent_state: dsh is alive by name and by script argv, an unrelated node is not"
}

# --- 2. Busy state ------------------------------------------------------------

test_busy_classify_follows_the_launch_session_log() {
  local state="$TMP_ROOT/busy/state" root="$TMP_ROOT/busy/launch" cwd="$TMP_ROOT/busy/cwd" store header log
  mkdir -p "$state" "$cwd"
  store="$root/dsh/sessions/workspace/session"
  mkdir -p "$store"
  log="$store/session.v4.jsonl"
  header=$(printf '{"type":"session","version":4,"id":"11111111-1111-4111-8111-111111111111","cwd":"%s","delegationDepth":0}' "$cwd")
  [ "$(fm_busy_classify tmux fake:w dsh dsh-busy "$state")" = 'unknown dsh-session-log' ] \
    || fail "a launch with no binding must read unknown from the session log"
  printf '{"root":"%s","cwd":"%s","generation":"g1","model":"v4","effort":""}\n' "$root" "$cwd" > "$state/dsh-busy.dsh-session"
  [ "$(fm_busy_classify tmux fake:w dsh dsh-busy "$state")" = 'unknown dsh-session-log' ] \
    || fail "a bound launch with no log yet must read unknown"
  printf '%s\n{"type":"turn/start","seq":1}\n' "$header" > "$log"
  [ "$(fm_busy_classify tmux fake:w dsh dsh-busy "$state")" = 'busy dsh-session-log' ] \
    || fail "a durable turn/start must read busy"
  printf '%s\n{"type":"turn/start","seq":1}\n{"type":"turn/end","seq":2}\n' "$header" > "$log"
  [ "$(fm_busy_classify tmux fake:w dsh dsh-busy "$state")" = 'idle dsh-session-log' ] \
    || fail "a durable turn/end must read idle"
  printf '%s\n{"type":"turn/start","seq":1}\n{"type":"turn/end","seq":2}\n{"type":"turn/start","seq":3}\n' "$header" > "$log"
  [ "$(fm_busy_classify tmux fake:w dsh dsh-busy "$state")" = 'busy dsh-session-log' ] \
    || fail "a later turn/start must read busy again"
  pass "fm_busy_classify: dsh follows the launch's own durable session log"
}

# --- 3. Spawn -----------------------------------------------------------------

# shellcheck source=tests/fm-dsh-spawn-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-dsh-spawn-helpers.sh"

test_deepseek_model_without_a_harness_routes_to_dsh() {
  local id out status kind
  for kind in ship scout; do
    id="dsh-route-$kind"
    make_dsh_case "route-$kind" "$id"
    if [ "$kind" = scout ]; then
      out=$(run_dsh_spawn "$id" --model "$DSH_MODEL" --scout)
    else
      out=$(run_dsh_spawn "$id" --model "$DSH_MODEL" --mode local-only --yolo off)
    fi
    status=$?
    expect_code 0 "$status" "a $kind on a DeepSeek model with no harness must launch on dsh: $out"
    assert_contains "$out" "spawned $id harness=dsh" "the $kind spawn must report the dsh harness"
    assert_grep "harness=dsh" "$HOME_DIR/state/$id.meta" "the $kind meta must record dsh, not the crew default"
    assert_grep "model=$DSH_MODEL" "$HOME_DIR/state/$id.meta" "the $kind meta must record the DeepSeek model"
    assert_present "$HOME_DIR/state/$id.dsh-session" "the $kind spawn must bind its launch store"
    assert_contains "$(cat "$LAUNCH_LOG")" "FM_DSH_HARNESS=dsh" "the $kind launch must be the dsh template"
    python3 - "$HOME_DIR/state/$id.dsh-session" "$HOME_DIR/user-home" "$kind" <<'PY' || fail "$kind cannot use the linked operator gh configuration"
import json
from pathlib import Path
import sys
binding, operator, kind = map(Path, sys.argv[1:])
home = Path(json.loads(binding.read_text())['root']) / 'home'
gh_config = home / '.config/gh/hosts.yml'
assert gh_config.resolve() == (operator / '.config/gh/hosts.yml').resolve(), f'{kind} must link the operator gh configuration'
assert gh_config.read_text() == 'github.com:\n    user: fixture-operator\n', f'{kind} must read the operator gh configuration'
assert not (home / '.dsh-tui').is_symlink(), f'{kind} DSH preferences must remain launch-local'
PY
  done
  pass "fm-spawn: a ship and a scout on a DeepSeek model with no harness launch on dsh instead of the crew default"
}

test_deepseek_spelling_without_a_harness_routes_to_dsh() {
  local id out status spelling
  for spelling in 'DeepSeek/deepseek-v4-flash' ' DeepSeek / deepseek-v4-flash '; do
    id="dsh-spelled-${#spelling}"
    make_dsh_case "spelled-${#spelling}" "$id"
    out=$(run_dsh_spawn "$id" --model "$spelling" --scout 2>&1)
    status=$?
    expect_code 0 "$status" "'$spelling' with no harness must launch on dsh, not be refused: $out"
    assert_contains "$out" "spawned $id harness=dsh" "'$spelling' must report the dsh harness"
    assert_grep "harness=dsh" "$HOME_DIR/state/$id.meta" "'$spelling' meta must record dsh, not the crew default"
    assert_equals "$DSH_MODEL" "$(sed -n 's/^model=//p' "$HOME_DIR/state/$id.meta")" \
      "'$spelling' meta must record the canonical DeepSeek model"
    [ "$(jq -r .model "$HOME_DIR/state/$id.dsh-session")" = deepseek-v4-flash ] \
      || fail "'$spelling' must bind the bare DeepSeek id"
  done
  pass "fm-spawn: DeepSeek spellings omp would resolve to the deepseek provider route to dsh with no harness"
}

test_retired_deepseek_spelling_refuses_before_launch() {
  local id out status spelling
  for spelling in 'DeepSeek/deepseek-v4-flash' ' DeepSeek / deepseek-v4-flash '; do
    id="dsh-retired-${#spelling}"
    make_dsh_case "retired-${#spelling}" "$id"
    printf '{"version":1,"roles":{},"retired":["%s"]}\n' "$DSH_MODEL" > "$HOME_DIR/config/model-index.json"
    out=$(run_dsh_spawn "$id" --model "$spelling" --scout 2>&1)
    status=$?
    [ "$status" -ne 0 ] || fail "'$spelling' naming a retired DeepSeek id must refuse: $out"
    assert_contains "$out" "retired model: $DSH_MODEL" "'$spelling' refusal must name the canonical retired id"
    [ ! -s "$LAUNCH_LOG" ] || fail "'$spelling' naming a retired id must launch nothing"
    assert_absent "$HOME_DIR/state/$id.dsh-session" "'$spelling' naming a retired id must bind no launch store"
    assert_absent "$HOME_DIR/state/$id.meta" "'$spelling' naming a retired id must publish no task"
  done
  pass "fm-spawn: a DeepSeek spelling of a retired id refuses before launch once canonicalized"
}

test_explicit_harness_is_not_rerouted() {
  local id=dsh-explicit out status
  make_dsh_case explicit "$id" claude
  out=$(run_dsh_spawn "$id" --harness dsh --model "$DSH_MODEL" --scout)
  status=$?
  expect_code 0 "$status" "an explicit dsh harness must launch: $out"
  assert_grep "harness=dsh" "$HOME_DIR/state/$id.meta" "an explicit dsh pin must be recorded"
  out=$(run_dsh_spawn "$id-bad" --harness dsh --scout 2>&1)
  status=$?
  expect_code 1 "$status" "a dsh launch with no DeepSeek model must be refused: $out"
  assert_contains "$out" "dsh requires an explicit DeepSeek model id" "the refusal must name the missing model"
  assert_absent "$HOME_DIR/state/$id-bad.meta" "a refused dsh launch must publish no metadata"
  pass "fm-spawn: an explicit dsh pin is honored and a dsh launch without a DeepSeek model is refused"
}

# Runs the recorded launch command as a pane would: in a clean environment that
# still carries foreign harness markers, under the operator HOME the launch was
# prepared from. The fake dsh-tui records what it was given; extra arguments are
# further pane variables.
run_recorded_launch() {  # <out-log> <pane-vars...>
  local log=$1 launch real_home="$HOME_DIR/user-home" probe="$CASE_DIR/probe-repo"
  shift
  [ -d "$probe/.git" ] || fm_git_init_commit "$probe"
  launch=$(cat "$LAUNCH_LOG")
  : > "$log"
  printf '%s\n' "$log" "$probe" > "$FAKEBIN_DIR/dsh-record"
  env -i HOME="$real_home" PATH=/usr/bin:/bin \
    CLAUDECODE=1 FM_OMP_HARNESS=omp PI_CODING_AGENT=true GROK_AGENT=1 CURSOR_AGENT=1 "$@" \
    /bin/sh -c "$launch" </dev/null >/dev/null 2>&1 || return 1
}

test_launch_environment() {
  local id=dsh-env log launch_env state_home real_home out override
  make_dsh_case env "$id"
  real_home="$HOME_DIR/user-home"
  printf '[user]\n\tname = Known Operator\n\temail = %s\n' "$KNOWN_EMAIL" > "$real_home/.gitconfig"
  out=$(run_dsh_spawn "$id" --model "$DSH_MODEL" --scout) || fail "dsh scout spawn failed: $out"
  log="$CASE_DIR/dsh-env.log"
  run_recorded_launch "$log" DEEPSEEK_API_KEY=fake-deepseek-sentinel LINEAR_API_KEY=fake-linear-sentinel \
    || fail "the recorded dsh launch command failed: $(cat "$LAUNCH_LOG")"
  launch_env=$(cat "$log")
  assert_contains "$launch_env" "DEEPSEEK_API_KEY=fake-deepseek-sentinel" "dsh must keep the key name its launch patch reads"
  assert_not_contains "$launch_env" "LINEAR_API_KEY=" "an unrelated pane credential must not reach dsh"
  assert_contains "$launch_env" "FM_DSH_HARNESS=dsh" "the launch must establish its own marker"
  assert_contains "$launch_env" "DSH_PERMISSION_MODE=danger-full-access" "the launch must select the full-access permission mode"
  for foreign in CLAUDECODE FM_OMP_HARNESS PI_CODING_AGENT GROK_AGENT CURSOR_AGENT; do
    case "$launch_env" in
      *"
$foreign="*|"$foreign="*) fail "the launch must clear the inherited $foreign" ;;
    esac
  done
  state_home=$(sed -n 's/^HOME=//p' "$log")
  case "$state_home" in
    "$HOME_DIR/state/$id.dsh/"*"/home") ;;
    *) fail "the worker's HOME must be the task's private dsh home, got '$state_home'" ;;
  esac
  assert_present "$state_home/.dsh-tui/model.json" "the private HOME must carry the launch-local model preference"
  assert_contains "$(cat "$log.args")" "--patch" "the launch must hand dsh-tui its launch patch"
  assert_contains "$(cat "$log.args")" "brief for $id" "the brief must reach dsh-tui as the opening prompt"
  assert_equals "$KNOWN_EMAIL" "$(cat "$log.author")" \
    "a commit under the private HOME must keep the operator's configured git author"
  # A dsh launch cannot use a numbered entry (dsh's scrub drops the key names), so the task hooks reach it as
  # config hook rows: the operator's own core.hooksPath stays in force and the task hooks run beside it.
  assert_contains "$(cat "$log.hooklist")" "fm-scan-commit" \
    "the task Git hooks must survive, as config hook rows, beside the operator's global git config"
  assert_not_contains "$(cat "$log.hooks")" "$id.git-hooks" \
    "a dsh launch must not carry a numbered core.hooksPath entry that dsh's scrub would orphan"
  assert_equals "" "$(sed -n 's/^GIT_CONFIG_GLOBAL=//p' "$log")" \
    "with none exported the launch must not name a global git config file, which would hide the XDG one"
  assert_equals "$real_home/.no-mistakes" "$(sed -n 's/^NM_HOME=//p' "$log")" \
    "with no NM_HOME exported the worker must still reach the operator's no-mistakes home"
  override="$CASE_DIR/override.gitconfig"
  printf '[user]\n\tname = Override Operator\n\temail = override@example.test\n' > "$override"
  run_recorded_launch "$log" NM_HOME=/shared/nm GIT_CONFIG_GLOBAL="$override" || fail "the launch with exported paths failed"
  assert_equals /shared/nm "$(sed -n 's/^NM_HOME=//p' "$log")" "an exported NM_HOME must be carried unchanged"
  assert_equals "$override" "$(sed -n 's/^GIT_CONFIG_GLOBAL=//p' "$log")" "an exported GIT_CONFIG_GLOBAL must be carried unchanged"
  assert_equals override@example.test "$(cat "$log.author")" "a commit must keep the author an exported GIT_CONFIG_GLOBAL names"
  run_recorded_launch "$log" NM_HOME= || fail "the launch with an empty NM_HOME failed"
  assert_equals "$real_home/.no-mistakes" "$(sed -n 's/^NM_HOME=//p' "$log")" "an empty NM_HOME must select the operator's default home"
  pass "fm-spawn: the dsh launch clears foreign markers, selects full access, and keeps the operator's git config and no-mistakes home under a private HOME"
}

# dsh's own subprocess scrub removes every environment name that matches KEY, PASSWORD, SECRET or TOKEN
# (@deepseek-ai/dsh-subprocess, SENSITIVE_ENV_PATTERN), so a numbered GIT_CONFIG_KEY_n never reaches a dsh tool
# while GIT_CONFIG_COUNT and GIT_CONFIG_VALUE_n do, and every git call there fails ("missing config key").
# The recorder applies that scrub to the launched environment; the shared check (tests/git-config-env-helpers.sh,
# git_config_env_problems) must then find the environment consistent for a dsh worker and a dsh scout, on the
# DeepSeek model the fleet runs, with and without a numbered entry already in the pane.
test_dsh_launch_survives_the_dsh_credential_scrub() {
  local kind id log values probe
  for kind in scout ship scout-allowlist; do
    id="dsh-scrub-$kind"
    make_dsh_case "scrub-$kind" "$id"
    if [ "$kind" = scout-allowlist ]; then
      # The allowlist route: /bin/sh -c with exactly the listed names; the carrier still runs inside it.
      printf '%s\n' DEEPSEEK_API_KEY GIT_CONFIG_GLOBAL GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT GIT_CONFIG_KEY_0 GIT_CONFIG_VALUE_0 > "$HOME_DIR/config/launch-env-allowlist"
    fi
    if [ "$kind" != ship ]; then
      out=$(run_dsh_spawn "$id" --model "$DSH_MODEL" --scout) || fail "dsh scout spawn failed: $out"
    else
      out=$(run_dsh_spawn "$id" --model "$DSH_MODEL" --mode local-only --yolo off) || fail "dsh ship spawn failed: $out"
    fi
    probe="$CASE_DIR/probe-repo"
    for variant in plain pane-entry; do
      log="$CASE_DIR/dsh-$variant.log"
      if [ "$variant" = plain ]; then
        run_recorded_launch "$log" DEEPSEEK_API_KEY=fake-deepseek-sentinel || fail "$kind: the recorded dsh launch failed"
      elif [ "$kind" = scout-allowlist ]; then
        run_recorded_launch "$log" DEEPSEEK_API_KEY=fake-deepseek-sentinel \
          GIT_CONFIG_PARAMETERS="'http.sslVerify'='true'" \
          GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=http.sslVerify GIT_CONFIG_VALUE_0=false || fail "$kind: the recorded dsh allowlist precedence launch failed"
      else
        run_recorded_launch "$log" DEEPSEEK_API_KEY=fake-deepseek-sentinel \
          GIT_CONFIG_COUNT=3 GIT_CONFIG_KEY_0=fetch.prune GIT_CONFIG_VALUE_0=false \
          GIT_CONFIG_KEY_1=probe.quote GIT_CONFIG_VALUE_1="it's a \"test\" \\ \$HOME" \
          GIT_CONFIG_KEY_2=probe.tail GIT_CONFIG_VALUE_2=$'ends with a newline\n' || fail "$kind: the recorded dsh launch with pane entries failed"
      fi
      assert_git_config_env "$log.env0.scrubbed" "$probe" "dsh $kind ($variant), after dsh's scrub"
      assert_git_config_env "$log.env0" "$probe" "dsh $kind ($variant), as launched"
      values=$(git_config_entries "$log.env0.scrubbed" maintenance.pack-refs.enabled)
      assert_equals false "$values" "dsh $kind ($variant): the scrubbed environment does not hold exactly one maintenance.pack-refs.enabled=false"
      python3 -I -c 'import sys; sys.exit(0 if b"GIT_CONFIG_PARAMETERS=" in open(sys.argv[1], "rb").read() and b"hook.fm-scan-commit.event" in open(sys.argv[1], "rb").read() else 1)' "$log.env0.scrubbed" \
        || fail "dsh $kind ($variant): the task Git hook rows did not survive dsh's scrub"
      if [ "$variant" = pane-entry ] && [ "$kind" = scout-allowlist ]; then
        assert_equals "'true'" "$(git_config_value_in_env "$log.env0.scrubbed" "$probe" http.sslVerify)" \
          "dsh allowlist: converting numbered entries reversed GIT_CONFIG_PARAMETERS precedence over GIT_CONFIG_KEY_0"
      elif [ "$variant" = pane-entry ]; then
        assert_equals "'it\\'s a \"test\" \\\\ \$HOME'" "$(git_config_value_in_env "$log.env0.scrubbed" "$probe" probe.quote)" \
          "dsh $kind: a pane entry with quotes, spaces and a backslash was altered on its way into a parameter row"
        assert_equals "'ends with a newline\\n'" "$(git_config_value_in_env "$log.env0.scrubbed" "$probe" probe.tail)" \
          "dsh $kind: a pane entry ending in a newline lost its newline"
        assert_equals false "$(git_config_entries "$log.env0.scrubbed" fetch.prune)" \
          "dsh $kind: the pane's numbered fetch.prune entry was lost instead of carried through the scrub"
      fi
    done
  done
  pass "a dsh worker and a dsh scout keep a consistent git config environment through dsh's credential scrub, carrying the maintenance key, the task hooks and a pane entry as parameter rows"
}

# A raw launch is named by the basename of its executable: a raw dsh-tui command must get the numbered-entry-free
# carrier, because dsh's scrub orphans a numbered entry wherever dsh is launched from.
test_a_raw_dsh_launch_carries_no_numbered_entry() {
  local id=dsh-raw out launch log
  make_dsh_case raw "$id"
  out=$(run_dsh_spawn "$id" "dsh-tui --version" --scout 2>&1) || { printf 'note: %s\n' "$out"; }
  launch=$(cat "$LAUNCH_LOG" 2>/dev/null)
  [ -n "$launch" ] || fail "the raw dsh spawn staged no launch text: $out"
  assert_contains "$launch" "'hook.fm-scan-commit.event'" "a raw dsh launch did not carry the task hook rows"
  log="$CASE_DIR/dsh-raw.log"
  run_recorded_launch "$log" PATH="$FAKEBIN_DIR:/usr/bin:/bin" GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=fetch.prune GIT_CONFIG_VALUE_0=false || fail "the recorded raw launch failed"
  assert_git_config_env "$log.env0.scrubbed" "$CASE_DIR/probe-repo" "raw dsh launch, after dsh's scrub"
  assert_equals false "$(git_config_entries "$log.env0.scrubbed" maintenance.pack-refs.enabled)" "the raw launch's scrubbed environment does not hold exactly one maintenance key"
  assert_equals false "$(git_config_entries "$log.env0.scrubbed" fetch.prune)" "the raw launch lost the pane's numbered entry instead of carrying it"
  pass "a raw dsh-tui launch carries the hook rows and the maintenance key as parameter rows, with no numbered entry"
}

# The same fact flipped: a raw launch of another program whose path or argument merely contains dsh keeps its
# normal numbered carrier.
test_a_raw_launch_naming_dsh_only_in_an_argument_keeps_its_carrier() {
  local id=dsh-raw-arg out log
  make_dsh_case raw-arg "$id"
  cp "$FAKEBIN_DIR/dsh-tui" "$FAKEBIN_DIR/codex"
  out=$(run_dsh_spawn "$id" "codex --cd /work/dsh" --scout 2>&1) || { printf 'note: %s\n' "$out"; }
  [ -s "$LAUNCH_LOG" ] || fail "the raw codex spawn staged no launch text: $out"
  log="$CASE_DIR/dsh-raw-arg.log"
  run_recorded_launch "$log" PATH="$FAKEBIN_DIR:/usr/bin:/bin" || fail "the recorded raw codex launch failed"
  assert_git_config_env "$log.env0" "$CASE_DIR/probe-repo" "raw codex launch naming /work/dsh"
  assert_equals false "$(git_config_entries "$log.env0" maintenance.pack-refs.enabled)" "a raw codex launch naming /work/dsh does not hold exactly one maintenance key"
  grep -qa 'GIT_CONFIG_KEY_[0-9]*=maintenance.pack-refs.enabled' "$log.env0" \
    || fail "a raw codex launch naming /work/dsh did not carry the maintenance key as a numbered entry"
  grep -qa 'GIT_CONFIG_KEY_[0-9]*=core.hooksPath' "$log.env0" \
    || fail "a raw codex launch naming /work/dsh did not keep its legacy numbered core.hooksPath carrier"
  pass "a raw codex launch whose argument merely contains dsh keeps its numbered carrier"
}

# The scrub emulation above is only as good as its copy of dsh's rule: when the installed dsh package is
# present, call its own exported function on a launch-shaped environment and compare the surviving names.
test_scrub_emulation_matches_the_installed_dsh() {
  local pkg node out expect
  node=$(command -v node) || { printf 'pending: node is not installed, so the scrub emulation is not anchored to dsh itself\n'; return; }
  for pkg in /opt/homebrew/lib/node_modules/@deepseek-ai/dsh/node_modules/@deepseek-ai/dsh-subprocess "$HOME"/.dsh/node_modules/@deepseek-ai/dsh-subprocess; do
    [ -f "$pkg/lib/index.js" ] && break
    pkg=
  done
  [ -n "$pkg" ] || { printf 'pending: the dsh package is not installed here, so the scrub emulation is not anchored to dsh itself\n'; return; }
  out=$(GIT_CONFIG_COUNT=2 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/x GIT_CONFIG_KEY_1=maintenance.pack-refs.enabled GIT_CONFIG_VALUE_1=false \
    GIT_CONFIG_PARAMETERS="'a.b'='c'" FM_GIT_HOOK_ROWS=x DSH_PROBE=1 SOME_TOKEN=t \
    "$node" --input-type=module -e "import {scrubbedParentEnv} from '$pkg/lib/index.js'; console.log(Object.keys(scrubbedParentEnv()).filter(k=>/^(GIT_CONFIG_(COUNT|KEY_|VALUE_|PARAMETERS)|FM_GIT_HOOK_ROWS|DSH_PROBE|SOME_TOKEN)/.test(k)).sort().join(' '))") \
    || fail "the installed dsh package could not be called"
  expect="FM_GIT_HOOK_ROWS GIT_CONFIG_COUNT GIT_CONFIG_PARAMETERS GIT_CONFIG_VALUE_0 GIT_CONFIG_VALUE_1"
  assert_equals "$expect" "$out" "dsh's own scrub no longer treats GIT_CONFIG_* names as this suite's emulation does"
  pass "dsh's installed scrub drops GIT_CONFIG_KEY_n and keeps GIT_CONFIG_COUNT, GIT_CONFIG_VALUE_n and GIT_CONFIG_PARAMETERS, as the emulation does"
}

# An operator who keeps git identity only in the XDG git config has no
# ~/.gitconfig; the worker must still commit as that operator.
test_launch_reads_xdg_only_git_config() {
  local id=dsh-xdg log out real_home
  make_dsh_case xdg "$id"
  real_home="$HOME_DIR/user-home"
  mkdir -p "$real_home/.config/git"
  printf '[user]\n\tname = Known Operator\n\temail = %s\n' "$KNOWN_EMAIL" > "$real_home/.config/git/config"
  out=$(run_dsh_spawn "$id" --model "$DSH_MODEL" --scout) || fail "dsh scout spawn failed: $out"
  log="$CASE_DIR/dsh-xdg.log"
  run_recorded_launch "$log" || fail "the recorded dsh launch command failed: $(cat "$LAUNCH_LOG")"
  assert_absent "$real_home/.gitconfig" "the fixture operator must keep git config only in the XDG location"
  assert_equals "$KNOWN_EMAIL" "$(cat "$log.author")" \
    "a commit under the private HOME must keep the author configured only in the operator's XDG git config"
  pass "fm-spawn: the dsh launch keeps an operator's XDG-only git identity under a private HOME"
}

# A crew harness mirrored from a DSH primary with no model carries that
# session's bound model and stages from the operator's install, not from the
# primary's private runtime copy; without a live record it refuses.
mirror_spawn() {  # <dsh-home> <id> -> spawn output
  local writer status out
  python3 "$TMP_ROOT/dsh-session-writer.py" "$HOME_DIR/state" "$2" "$LAUNCH_LOG" &
  writer=$!
  # shellcheck disable=SC2016 # the body expands inside the dsh-named shell
  out=$(export -f fm_test_run_spawn fm_test_spawn_script; ROOT="$ROOT" FM_DSH_HARNESS=dsh DSH_HOME="$1" FM_DSH_SOURCE_HOME="$HOME_DIR/user-home/.dsh" \
    FM_BACKEND=tmux FM_DSH_START_POLL_INTERVAL=0.05 FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_CAPTURE_FILE="$CASE_DIR/screen" \
    "$CASE_DIR/ancestor/dsh" -c 'fm_test_run_spawn "$@"; exit "$?"' _ "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$2" "$PROJ_DIR" --scout)
  status=$?
  kill "$writer" 2>/dev/null
  wait "$writer" 2>/dev/null
  stop_fake_dsh
  printf '%s' "$out"
  return "$status"
}

test_mirrored_dsh_primary_carries_its_bound_model() {
  local id=dsh-mirror primary out status
  make_dsh_case mirror "$id" ''
  mkdir -p "$CASE_DIR/ancestor" "$CASE_DIR/primary-state" "$CASE_DIR/operator-home"
  ln -sf /bin/bash "$CASE_DIR/ancestor/dsh"
  primary=$(FM_DSH_OPERATOR_HOME="$CASE_DIR/operator-home" python3 "$ROOT/bin/fm-dsh.py" prepare-primary \
    "$CASE_DIR/primary-state" dsh-primary g1 "$HOME_DIR/user-home/.dsh" deepseek/deepseek-v4-pro max "$HOME_DIR" "$ROOT") \
    || fail "the primary runtime fixture could not be prepared"
  printf 'stale\n' > "$primary/dsh/.credentials.yaml"
  out=$(mirror_spawn "$primary/dsh" "$id")
  status=$?
  expect_code 0 "$status" "a mirrored dsh crew harness with no model must carry the primary's model: $out"
  assert_grep "harness=dsh" "$HOME_DIR/state/$id.meta" "the mirrored crew harness must stay dsh"
  assert_grep "model=deepseek/deepseek-v4-pro" "$HOME_DIR/state/$id.meta" "the worker must carry the DSH primary's bound model"
  assert_equals secret "$(cat "$HOME_DIR/state/$id.dsh/"*/dsh/.credentials.yaml)" \
    "the worker must stage credentials from the operator's DSH install, not the primary's runtime copy"
  out=$(mirror_spawn "$CASE_DIR/unbound/dsh" "$id-unbound" 2>&1)
  status=$?
  expect_code 1 "$status" "a mirrored dsh harness without a live session record must refuse: $out"
  assert_contains "$out" "has no configured model" "the refusal must name the missing model configuration"
  assert_absent "$HOME_DIR/state/$id-unbound.meta" "a refused mirror must publish no task"
  pass "fm-spawn: a dsh crew harness mirrored from a DSH primary carries its bound model and the operator's install, and refuses without a live record"
}

# Spawn a dsh secondmate of the current case into its own seeded home.
secondmate_spawn() {  # <id> [spawn-args...] -> spawn output
  local sm="$CASE_DIR/sm-$1" writer status out
  mkdir -p "$sm/bin" "$sm/data" "$sm/state" "$sm/config" "$sm/projects"
  cp "$ROOT/bin/fm-turnend-guard.sh" "$sm/bin/fm-turnend-guard.sh"
  printf '# Firstmate\n' > "$sm/AGENTS.md"
  printf '%s\n' "$1" > "$sm/.fm-secondmate-home"
  printf 'charter\n' > "$sm/data/charter.md"
  fm_git_init_commit "$sm"
  : > "$LAUNCH_LOG"
  python3 "$TMP_ROOT/dsh-session-writer.py" "$HOME_DIR/state" "$1" "$LAUNCH_LOG" &
  writer=$!
  out=$(DSH_HOME='' FM_DSH_SOURCE_HOME='' FM_DSH_OPERATOR_HOME="$CASE_DIR/spawner-operator" FM_BACKEND=tmux FM_DSH_START_POLL_INTERVAL=0.05 \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_CAPTURE_FILE="$CASE_DIR/screen" \
    fm_test_run_spawn "$HOME_DIR" "$sm" "$FAKEBIN_DIR" "$1" "$sm" dsh --secondmate --model "$DSH_MODEL" "${@:2}")
  status=$?
  kill "$writer" 2>/dev/null
  wait "$writer" 2>/dev/null
  stop_fake_dsh
  printf '%s' "$out"
  return "$status"
}

test_secondmate_launch_carries_brief_and_operator_home() {
  local id=dsh-sm out status log
  make_dsh_case secondmate "$id" claude
  mkdir -p "$CASE_DIR/spawner-operator/.config"
  out=$(secondmate_spawn "$id" 2>&1)
  status=$?
  expect_code 0 "$status" "a dsh secondmate must spawn: $out"
  assert_grep "harness=dsh" "$HOME_DIR/state/$id.meta" "the secondmate must launch on dsh"
  assert_equals "$CASE_DIR/spawner-operator/.config" "$(readlink "$HOME_DIR/state/$id.dsh/"*/home/.config)" \
    "the secondmate's private HOME must link the spawner's operator home"
  log="$CASE_DIR/sm-env.log"
  run_recorded_launch "$log" || fail "the recorded dsh secondmate launch failed: $(cat "$LAUNCH_LOG")"
  assert_equals "$CASE_DIR/spawner-operator" "$(sed -n 's/^FM_DSH_OPERATOR_HOME=//p' "$log")" \
    "nested spawns inside the secondmate must link the same operator home"
  assert_equals "$HOME_DIR/user-home/.dsh" "$(sed -n 's/^FM_DSH_SOURCE_HOME=//p' "$log")" \
    "nested spawns inside the secondmate must stage from the operator's DSH install"
  assert_equals -- "$(sed -n 3p "$log.args")" "the brief must reach dsh-tui as its positional opening prompt"
  [ -n "$(sed -n 4p "$log.args")" ] || fail "the secondmate brief must not be empty: $(cat "$log.args")"
  pass "fm-spawn: a dsh secondmate starts on its positional brief and carries the operator's DSH install and home to nested spawns"
}

# A plain relaunch of a dsh secondmate keeps its recorded model and effort even
# when the calling DSH primary is bound to another model, so it resumes the
# same generation's conversation instead of replacing it.
test_secondmate_plain_relaunch_resumes_its_recorded_dsh_profile() {
  local id=dsh-sm-resume sm primary binding generation session out status bin writer seq args
  make_dsh_case secondmate-resume "$id" claude
  mkdir -p "$CASE_DIR/spawner-operator" "$CASE_DIR/sentinel-source/profiles/dsh-tui/node_modules"
  printf '{}\n' > "$CASE_DIR/sentinel-source/profiles/dsh-tui/package.json"
  printf 'sentinel-inherited-source\n' > "$CASE_DIR/sentinel-source/.credentials.yaml"
  printf 'dsh\n' > "$HOME_DIR/config/secondmate-harness"
  out=$(FM_DSH_SOURCE_HOME="$CASE_DIR/sentinel-source" secondmate_spawn "$id" --effort high 2>&1)
  status=$?
  expect_code 0 "$status" "a dsh secondmate must spawn: $out"
  sm="$CASE_DIR/sm-$id"
  binding="$HOME_DIR/state/$id.dsh-session"
  generation=$(jq -r .root "$binding")
  assert_equals secret "$(cat "$generation/dsh/.credentials.yaml")" \
    "the spawn helper must stage from the fixture install, not an inherited FM_DSH_SOURCE_HOME"
  session=$(head -n 1 "$generation/dsh/sessions/workspace/session/session.v4.jsonl" | jq -r .id)
  primary=$(FM_DSH_OPERATOR_HOME="$CASE_DIR/spawner-operator" python3 "$ROOT/bin/fm-dsh.py" prepare-primary \
    "$CASE_DIR/primary-state" dsh-primary g1 "$HOME_DIR/user-home/.dsh" deepseek/deepseek-v4-pro max "$HOME_DIR" "$ROOT") \
    || fail "the DSH primary runtime fixture could not be prepared"
  bin="$CASE_DIR/relaunch-shell"
  mkdir -p "$bin"
  cat > "$bin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in
  *pane_current_command*) printf 'zsh\\n'; exit 0 ;;
esac
exec "$FAKEBIN_DIR/tmux" "\$@"
SH
  chmod +x "$bin/tmux"
  # A plain relaunch, an explicit bound model in any DeepSeek spelling without
  # --effort, and the exact profile bin/fm-control.sh hands over each resume the
  # same conversation.
  printf '{"version":1,"roles":{"bound":{"dsh":{"model":"%s"}}},"retired":[]}\n' "$DSH_MODEL" > "$HOME_DIR/config/model-index.json"
  seq=3
  for args in '' "--model $DSH_MODEL" "--model DeepSeek/${DSH_MODEL#deepseek/}" "--model role:bound" "--harness dsh --model $DSH_MODEL --effort high"; do
    : > "$LAUNCH_LOG"
    python3 - "$generation/dsh/sessions/workspace/session/session.v4.jsonl" "$LAUNCH_LOG" "$seq" <<'PY' &
import json, os, sys, time
log, launch, seq = sys.argv[1], sys.argv[2], int(sys.argv[3])
parent = os.getppid()  # no deadline: the caller kills this writer, and it stops if the caller is gone
while not (os.path.exists(launch) and os.path.getsize(launch) > 0):
    if os.getppid() != parent:
        sys.exit(1)
    time.sleep(0.02)
with open(log, "a") as stream:
    stream.write(json.dumps({"type": "turn/end", "seq": seq}) + "\n" + json.dumps({"type": "turn/start", "seq": seq + 1}) + "\n"
                 + json.dumps({"type": "assistant/message", "seq": seq + 2}) + "\n")
PY
    writer=$!
    start_fake_dsh "$generation/launch.yml"
    # shellcheck disable=SC2086 # each case is a deliberate word list of flags
    out=$(DSH_HOME="$primary/dsh" FM_DSH_SOURCE_HOME='' FM_DSH_OPERATOR_HOME="$CASE_DIR/spawner-operator" FM_BACKEND=tmux \
      FM_DSH_START_POLL_INTERVAL=0.05 FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_CAPTURE_FILE="$CASE_DIR/screen" \
      FM_FAKE_DUPLICATE_WINDOW="$(sed -n 's/^window=[^:]*://p' "$HOME_DIR/state/$id.meta")" \
      fm_test_run_spawn "$HOME_DIR" "$sm" "$bin:$FAKEBIN_DIR" "$id" --relaunch $args 2>&1)
    status=$?
    kill "$writer" 2>/dev/null
    wait "$writer" 2>/dev/null
    stop_fake_dsh
    seq=$((seq + 3))
    expect_code 0 "$status" "a dsh secondmate relaunch '$args' must resume it: $out"
    assert_grep "model=$DSH_MODEL" "$HOME_DIR/state/$id.meta" "relaunch '$args' must keep the recorded model, not the primary's"
    assert_grep "effort=high" "$HOME_DIR/state/$id.meta" "relaunch '$args' must keep the recorded effort"
    assert_equals "$generation" "$(jq -r .root "$binding")" "relaunch '$args' must resume the bound generation"
    assert_equals "$(basename "$generation")" "$(ls "$HOME_DIR/state/$id.dsh")" "relaunch '$args' must neither delete nor add a generation"
    assert_equals "$session" "$(jq -r '.[0].config.sessionId' "$generation/launch.yml")" \
      "relaunch '$args' must resume the recorded conversation"
  done
  cp "$generation/dsh/sessions/workspace/session/session.v4.jsonl" "$CASE_DIR/session.before"
  out=$(DSH_HOME="$primary/dsh" FM_DSH_SOURCE_HOME='' FM_DSH_OPERATOR_HOME="$CASE_DIR/spawner-operator" FM_BACKEND=tmux \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_CAPTURE_FILE="$CASE_DIR/screen" \
    FM_FAKE_DUPLICATE_WINDOW="$(sed -n 's/^window=[^:]*://p' "$HOME_DIR/state/$id.meta")" \
    fm_test_run_spawn "$HOME_DIR" "$sm" "$bin:$FAKEBIN_DIR" "$id" --relaunch --model role:absent 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a relaunch onto a missing role must refuse: $out"
  assert_contains "$out" "absent" "the refusal must name the missing role"
  assert_equals "$generation" "$(jq -r .root "$binding")" "a missing role must keep the bound generation"
  cmp -s "$CASE_DIR/session.before" "$generation/dsh/sessions/workspace/session/session.v4.jsonl" \
    || fail "a missing role must leave the bound conversation log untouched"
  rm -f "$HOME_DIR/config/model-index.json"
  pass "fm-spawn: a plain, same-model or same-model role dsh secondmate relaunch keeps its recorded model and effort and resumes the same generation"
}

# A ship relaunch resumes its conversation past a delegated subagent log, or a
# newer log version beside it, whose header is not yet committed, and refuses,
# keeping the bound generation and its conversation, when a log in the store
# opens with anything but a session header.
test_ship_relaunch_never_discards_an_unreadable_conversation() {
  local id=dsh-ship-resume binding generation log session subagent bin out status writer
  make_dsh_case ship-resume "$id"
  out=$(run_dsh_spawn "$id" --model "$DSH_MODEL" --mode local-only --yolo off 2>&1) || fail "the dsh ship must spawn: $out"
  binding="$HOME_DIR/state/$id.dsh-session"
  generation=$(jq -r .root "$binding")
  log="$generation/dsh/sessions/workspace/session/session.v4.jsonl"
  session=$(head -n 1 "$log" | jq -r .id)
  subagent="$generation/dsh/sessions/workspace/subagent"
  mkdir -p "$subagent"
  printf '{"type":"session","version":4,"id":"' > "$subagent/session.v4.jsonl"
  : > "$(dirname "$log")/session.v5.jsonl"
  bin="$CASE_DIR/relaunch-shell"
  mkdir -p "$bin"
  cat > "$bin/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in
  *pane_current_command*) printf 'zsh\\n'; exit 0 ;;
esac
exec "$FAKEBIN_DIR/tmux" "\$@"
SH
  chmod +x "$bin/tmux"
  : > "$LAUNCH_LOG"
  python3 - "$log" "$LAUNCH_LOG" <<'PY' &
import json, os, sys, time
log, launch = sys.argv[1:]
parent = os.getppid()  # no deadline: the caller kills this writer, and it stops if the caller is gone
while not (os.path.exists(launch) and os.path.getsize(launch) > 0):
    if os.getppid() != parent:
        sys.exit(1)
    time.sleep(0.02)
with open(log, "a") as stream:
    stream.write(json.dumps({"type": "turn/end", "seq": 3}) + "\n" + json.dumps({"type": "turn/start", "seq": 4}) + "\n"
                 + json.dumps({"type": "assistant/message", "seq": 5}) + "\n")
PY
  writer=$!
  start_fake_dsh "$generation/launch.yml"
  out=$(DSH_HOME='' FM_DSH_SOURCE_HOME='' FM_BACKEND=tmux FM_DSH_START_POLL_INTERVAL=0.05 \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_CAPTURE_FILE="$CASE_DIR/screen" \
    FM_FAKE_DUPLICATE_WINDOW="$(sed -n 's/^window=[^:]*://p' "$HOME_DIR/state/$id.meta")" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$bin:$FAKEBIN_DIR" "$id" --relaunch 2>&1)
  status=$?
  kill "$writer" 2>/dev/null
  wait "$writer" 2>/dev/null
  stop_fake_dsh
  expect_code 0 "$status" "a ship relaunch past uncommitted subagent and newer-version headers must resume: $out"
  assert_equals "$generation" "$(jq -r .root "$binding")" "the relaunch must resume the bound generation"
  assert_equals "$(basename "$generation")" "$(ls "$HOME_DIR/state/$id.dsh")" "the relaunch must neither delete nor add a generation"
  assert_equals "$session" "$(jq -r '.[0].config.sessionId' "$generation/launch.yml")" \
    "the relaunch must resume the recorded conversation"
  printf '{"type":"note"}\n' > "$subagent/session.v4.jsonl"
  cp "$log" "$CASE_DIR/session.before"
  : > "$LAUNCH_LOG"
  out=$(DSH_HOME='' FM_DSH_SOURCE_HOME='' FM_BACKEND=tmux FM_DSH_START_POLL_INTERVAL=0.05 \
    FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" FM_FAKE_CAPTURE_FILE="$CASE_DIR/screen" \
    FM_FAKE_DUPLICATE_WINDOW="$(sed -n 's/^window=[^:]*://p' "$HOME_DIR/state/$id.meta")" \
    fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$bin:$FAKEBIN_DIR" "$id" --relaunch 2>&1)
  status=$?
  [ "$status" -ne 0 ] || fail "a ship relaunch over an unreadable session log must refuse: $out"
  assert_contains "$out" "does not open with a session header" "the refusal must name the unreadable log"
  assert_equals "$generation" "$(jq -r .root "$binding")" "the refusal must keep the bound generation"
  assert_equals "$(basename "$generation")" "$(ls "$HOME_DIR/state/$id.dsh")" "the refusal must neither delete nor add a generation"
  cmp -s "$CASE_DIR/session.before" "$log" || fail "the refusal must leave the bound conversation log untouched"
  [ ! -s "$LAUNCH_LOG" ] || fail "the refusal must not launch dsh-tui: $(cat "$LAUNCH_LOG")"
  pass "fm-spawn: a dsh ship relaunch resumes past uncommitted subagent and newer-version headers and refuses rather than discard a conversation it cannot read"
}

test_launch_policy_admits_dsh() {
  local id=dsh-policy out status config
  make_dsh_case policy "$id"
  config="$HOME_DIR/config"
  printf 'omp-or-tc\n' > "$config/session-launch-policy"
  out=$(run_dsh_spawn "$id" --harness dsh --model "$DSH_MODEL" --scout 2>&1)
  status=$?
  expect_code 0 "$status" "the enabled policy must admit the dsh-tui DeepSeek adapter: $out"
  assert_grep "harness=dsh" "$HOME_DIR/state/$id.meta" "the policy must not put DeepSeek back on omp"
  assert_contains "$(cat "$LAUNCH_LOG")" "FM_DSH_HARNESS=dsh" "policy admission must launch dsh-tui"
  fm_session_launch_policy_check "$config" omp 0 || fail "the policy must keep admitting omp"
  ! fm_session_launch_policy_check "$config" dsh 1 2>/dev/null || fail "raw launches must stay refused"
  ! fm_session_launch_policy_check "$config" claude 0 2>/dev/null || fail "the unrelated Claude policy must not change"
  pass "fm-spawn: the restricted session policy admits canonical dsh-tui DeepSeek launches"
}

test_deepseek_cannot_launch_on_omp() {
  local id=dsh-not-omp out status route
  for route in explicit raw indexed; do
    make_dsh_case "not-omp-$route" "$id"
    case "$route" in
      explicit) out=$(run_dsh_spawn "$id" --harness omp --model "$DSH_MODEL" --scout 2>&1) ;;
      raw) out=$(run_dsh_spawn "$id" "omp --model $DSH_MODEL" --scout 2>&1) ;;
      indexed)
        printf '%s\n' '{"version":1,"roles":{"legacy":{"omp":{"model":"deepseek/deepseek-v4-flash"}}},"retired":[]}' > "$HOME_DIR/config/model-index.json"
        out=$(run_dsh_spawn "$id" --harness omp --model role:legacy --scout 2>&1)
        ;;
    esac
    status=$?
    expect_code 1 "$status" "$route DeepSeek-through-omp must refuse: $out"
    assert_contains "$out" "DeepSeek runs through dsh-tui, not omp" "refusal must name dsh-tui"
    [ ! -s "$LAUNCH_LOG" ] || fail "a contradictory route must launch nothing"
    assert_absent "$HOME_DIR/state/$id.meta" "a contradictory route must publish no task"
  done
  pass "fm-spawn: explicit, raw, and indexed DeepSeek-through-omp routes refuse before launch"
}

test_omp_default_cannot_hide_a_deepseek_route() {
  local model id out status config
  for model in deepseek/deepseek-v4-flash lab/native-model; do
    id="default-${model%%/*}"
    make_dsh_case "$id" "$id"
    config="$CASE_DIR/omp-config"
    mkdir -p "$config"
    printf 'modelRoles:\n  default: %s:high\n' "$model" > "$config/config.yml"
    cat > "$FAKEBIN_DIR/omp" <<'SH'
#!/bin/sh
case "$1" in
  --version) printf 'omp/18.1.20\n' ;;
  models) printf '{"models":[{"provider":"deepseek","id":"deepseek-v4-flash","selector":"deepseek/deepseek-v4-flash"},{"provider":"lab","id":"native-model","selector":"lab/native-model"}]}\n' ;;
  *) exit 0 ;;
esac
SH
    chmod +x "$FAKEBIN_DIR/omp"
    out=$(PI_CODING_AGENT_DIR="$config" OMP_PROFILE='' PI_PROFILE='' FM_BACKEND=tmux FM_FAKE_LAUNCH_LOG="$LAUNCH_LOG" \
      fm_test_run_spawn "$HOME_DIR" "$WT_DIR" "$FAKEBIN_DIR" "$id" "$PROJ_DIR" --harness omp --scout)
    status=$?
    if [ "${model%%/*}" = deepseek ]; then
      expect_code 1 "$status" "a catalog-listed DeepSeek default without --model must refuse: $out"
      assert_contains "$out" 'DeepSeek runs through dsh-tui, not omp' 'the inherited default must obey the same family route'
      assert_absent "$HOME_DIR/state/$id.meta" 'a contradictory inherited default must publish no task'
      [ ! -s "$LAUNCH_LOG" ] || fail 'a contradictory inherited default must launch nothing'
    else
      expect_code 0 "$status" "a non-DeepSeek default must retain its original route: $out"
      assert_grep 'harness=omp' "$HOME_DIR/state/$id.meta" 'a non-DeepSeek inherited default must remain omp'
    fi
  done
  pass 'fm-spawn: catalog-listed DeepSeek defaults refuse without --model; non-DeepSeek defaults retain omp'
}

test_unrecognized_dsh_screen_refuses_launch() {
  local id=dsh-unknown-screen out status
  make_dsh_case unknown-screen "$id"
  printf '%s\n' 'An incompatible frontend without a composer' > "$CASE_DIR/screen"
  out=$(FM_DSH_START_POLLS=10 run_dsh_spawn "$id" --model "$DSH_MODEL" --scout 2>&1)
  status=$?
  expect_code 1 "$status" "an unrecognized dsh frontend must refuse: $out"
  assert_contains "$out" 'could not parse the composer frame or its input content' "the refusal must name the unreadable screen shape"
  pass "fm-spawn: a successful version probe and durable turn cannot admit an unrecognized dsh screen"
}

# The first turn's own outcome is part of the start proof. The turn-error log
# is a real launch's, trimmed to its turn events, replayed so the spawn polls it
# busy before its turn/end lands: a `sleep` wrapper records each pause of the
# start loop (distinguished by its interval), and the writer appends the end
# only after two such pauses follow the write, leaving a marker the test
# asserts. The accepted log is a real successful first step trimmed to event
# types, seq and time plus the assistant/message usage and finish; the
# completed log adds a synthetic step/end and completed turn/end to it.
test_first_turn_error_refuses_launch() {
  local id out status fixtures=$ROOT/tests/fixtures sync_bin
  id=dsh-turn-error
  make_dsh_case turn-error "$id"
  head -n 4 "$fixtures/dsh-session-turn-error.jsonl" > "$CASE_DIR/opening.jsonl"
  tail -n 1 "$fixtures/dsh-session-turn-error.jsonl" > "$CASE_DIR/closing.jsonl"
  sync_bin=$CASE_DIR/sync-bin
  mkdir -p "$sync_bin"
  cat > "$sync_bin/sleep" <<SH
#!/bin/sh
[ "\$1" = 0.051 ] && printf 'poll\\n' >> "$CASE_DIR/polls.log"
exec /bin/sleep "\$@"
SH
  chmod +x "$sync_bin/sleep"
  # The case's default screen is a composer the check proves empty, so only
  # the acceptance rule keeps the busy window from passing.
  out=$(DSH_EXTRA_BIN=$sync_bin FM_DSH_START_POLL_INTERVAL=0.051 FM_DSH_START_POLLS=600 \
    FM_FAKE_DSH_EVENTS="$CASE_DIR/opening.jsonl" FM_FAKE_DSH_LATER="$CASE_DIR/closing.jsonl" FM_FAKE_DSH_SYNC_LOG="$CASE_DIR/polls.log" \
    run_dsh_spawn "$id" --model "$DSH_MODEL" --scout 2>&1)
  status=$?
  [ -s "$LAUNCH_LOG.observed-busy" ] || fail "the spawn must have polled the busy, unaccepted first turn before its turn/end: $out"
  expect_code 1 "$status" "a first turn that ended in error must refuse the launch, even after it was read busy: $out"
  assert_contains "$out" 'dsh: first turn failed: The supported API model names are deepseek-flash, deepseek-v4-pro, but you passed deepseek-v4.1-flash-1017. (request_id: 15009da4-da63-49a1-9307-efa3a7e9675a)' \
    'the refusal must carry the provider text verbatim'
  assert_not_contains "$out" 'could not parse the composer frame' 'a failed first turn must not be reported as an unreadable composer'
  assert_grep ']: dsh: first turn failed: The supported API model names' "$HOME_DIR/state/$id.status" \
    'the failed start must be recorded through the spawn failure path'
  id=dsh-turn-unaccepted
  make_dsh_case turn-unaccepted "$id"
  out=$(FM_DSH_START_POLLS=10 FM_FAKE_DSH_EVENTS="$CASE_DIR/../turn-error/opening.jsonl" \
    run_dsh_spawn "$id" --model "$DSH_MODEL" --scout 2>&1)
  status=$?
  expect_code 1 "$status" "a first turn the provider never accepted must refuse the launch: $out"
  assert_contains "$out" 'dsh: first turn not accepted by the provider within 0.5s' 'the refusal must name the unaccepted turn and the window'
  assert_not_contains "$out" 'could not parse the composer frame' 'an unaccepted first turn must not be reported as an unreadable composer'
  # A first turn that ended without acceptance refuses at once, by name.
  id=dsh-turn-aborted
  make_dsh_case turn-aborted "$id"
  { head -n 2 "$fixtures/dsh-session-turn-error.jsonl"
    printf '%s\n' '{"type": "turn/end", "seq": 18, "data": {"turn": 1, "reason": {"kind": "aborted"}}}'; } > "$CASE_DIR/aborted.jsonl"
  out=$(FM_DSH_START_POLLS=10 FM_FAKE_DSH_EVENTS="$CASE_DIR/aborted.jsonl" run_dsh_spawn "$id" --model "$DSH_MODEL" --scout 2>&1)
  status=$?
  expect_code 1 "$status" "a first turn that ended without acceptance must refuse the launch: $out"
  assert_contains "$out" 'dsh: first turn not accepted by the provider: it ended (aborted) without a response' 'the refusal must name the unaccepted end'
  # A later accepted turn cannot hide the first turn's error.
  id=dsh-turn-later
  make_dsh_case turn-later "$id"
  { cat "$fixtures/dsh-session-turn-error.jsonl"
    printf '%s\n' '{"type": "turn/start", "seq": 19, "data": {"turn": 2}}' '{"type": "assistant/message", "seq": 20, "data": {"turn": 2, "step": 1}}'; } > "$CASE_DIR/later.jsonl"
  out=$(FM_DSH_START_POLLS=10 FM_FAKE_DSH_EVENTS="$CASE_DIR/later.jsonl" run_dsh_spawn "$id" --model "$DSH_MODEL" --scout 2>&1)
  status=$?
  expect_code 1 "$status" "a later accepted turn must not hide the first turn's error: $out"
  assert_contains "$out" 'dsh: first turn failed: The supported API model names' 'the refusal must name the first turn'
  id=dsh-turn-accepted
  make_dsh_case turn-accepted "$id"
  out=$(FM_FAKE_DSH_EVENTS="$fixtures/dsh-session-accepted-busy.jsonl" run_dsh_spawn "$id" --model "$DSH_MODEL" --scout 2>&1)
  status=$?
  expect_code 0 "$status" "a first turn the provider accepted must launch while still busy: $out"
  id=dsh-turn-completed
  make_dsh_case turn-completed "$id"
  out=$(FM_FAKE_DSH_EVENTS="$fixtures/dsh-session-completed-synthetic.jsonl" run_dsh_spawn "$id" --model "$DSH_MODEL" --scout 2>&1)
  status=$?
  expect_code 0 "$status" "a first turn that completed must launch: $out"
  pass 'fm-spawn: a dsh first turn launches once the provider accepted it; an errored, unaccepted or superseded first turn refuses by name'
}

# A start-state poll that itself fails names that cause, rather than keeping an
# earlier poll's or none: a python3 wrapper fails only the start-state call.
test_failed_start_poll_names_its_cause() {
  local id=dsh-poll-crash out status bin
  make_dsh_case poll-crash "$id"
  bin=$CASE_DIR/crash-bin
  mkdir -p "$bin"
  cat > "$bin/python3" <<SH
#!/bin/sh
case " \$* " in *" start-state "*) exit 1 ;; esac
exec "$(command -v python3)" "\$@"
SH
  chmod +x "$bin/python3"
  out=$(DSH_EXTRA_BIN=$bin FM_DSH_START_POLLS=5 run_dsh_spawn "$id" --model "$DSH_MODEL" --scout 2>&1)
  status=$?
  expect_code 1 "$status" "a launch whose start-state poll fails must refuse: $out"
  assert_contains "$out" 'dsh-tui session log: bin/fm-dsh.py start-state failed' 'the refusal must name the failed poll'
  pass 'fm-spawn: a failed dsh start-state poll refuses with its own cause'
}

# The pre-usage status row proves a dsh composer only while this launch's own
# dsh-tui is alive: the same accepted log and the same screen (that row flush
# under the frame, blank rows below, as a dead launch leaves above an empty-PS1
# shell) launch with the launch's dsh-tui running, and refuse when it is gone,
# when only a non-dsh process carries its patch path, when only another
# launch's dsh-tui runs, or when its dsh-tui is stopped.
test_fresh_status_row_needs_the_live_launch() {
  local id out status mode
  for mode in live dead impostor other-patch stopped; do
    id=dsh-fresh-$mode
    make_dsh_case "fresh-$mode" "$id"
    printf '%s\n' '  ╭──────────────────────────────╮' '  ⌸ ❯                          ⛶' '  ╰──────────────────────────────╯' \
      "   ${DSH_MODEL#deepseek/} · high · $(basename "$WT_DIR")" '' '' > "$CASE_DIR/screen"
    out=$(FM_DSH_START_POLLS=10 FM_FAKE_DSH_MODE=$mode FM_FAKE_DSH_EVENTS="$ROOT/tests/fixtures/dsh-session-accepted-busy.jsonl" \
      run_dsh_spawn "$id" --model "$DSH_MODEL" --scout 2>&1)
    status=$?
    if [ "$mode" = live ]; then
      expect_code 0 "$status" "the pre-usage row of a live launch must prove its composer: $out"
    else
      expect_code 1 "$status" "a frame without this launch's live dsh-tui ($mode) must not prove a composer: $out"
      assert_contains "$out" 'dsh: the launched dsh-tui process for' "the $mode refusal must name the missing launch process"
      assert_contains "$out" 'is not running' "the $mode refusal must say the launch process is not running"
    fi
  done
  pass "fm-spawn: a dsh screen proves the composer only while this launch's own dsh-tui launcher is running"
}

test_exhausted_omp_replaces_deepseek_harness() {
  local id=dsh-replacement out status
  make_dsh_case replacement "$id"
  printf 'omp-or-tc\n' > "$HOME_DIR/config/session-launch-policy"
  printf '%s\n' '{"rules":[{"when":"work","use":{"harness":"omp","model":"openai-codex/gpt-6.1-sol","effort":"high"},"fallback":[{"harness":"dsh","model":"deepseek/deepseek-v4-flash","effort":"high"}]}]}' > "$HOME_DIR/config/crew-dispatch.json"
  cat > "$FAKEBIN_DIR/omp" <<'SH'
#!/bin/sh
case "$1" in
  usage) printf '{"reports":[{"provider":"openai-codex","fetchedAt":%s000,"metadata":{"meterStates":{"chat":{"allowed":false,"limitReached":true}}}}]}\n' "$(date +%s)" ;;
  --version) printf 'omp/18.1.20\n' ;;
  models) printf '{"models":[{"selector":"openai-codex/gpt-6.1-sol"}]}\n' ;;
  *) exit 1 ;;
esac
SH
  chmod +x "$FAKEBIN_DIR/omp"
  out=$(run_dsh_spawn "$id" --harness omp --model openai-codex/gpt-6.1-sol --effort high --dispatch-rule rule_1 --scout 2>&1)
  status=$?
  expect_code 0 "$status" "the declared DeepSeek stand-in must replace omp with dsh: $out"
  assert_grep "harness=dsh" "$HOME_DIR/state/$id.meta" "the replacement must record dsh"
  assert_grep "model=$DSH_MODEL" "$HOME_DIR/state/$id.meta" "the replacement must record DeepSeek"
  assert_contains "$(cat "$LAUNCH_LOG")" "FM_DSH_HARNESS=dsh" "the replacement must launch dsh-tui"
  assert_absent "$HOME_DIR/state/$id.omp-fallback.yml" "the dsh replacement must not receive an omp native fallback chain"
  pass "fm-spawn: exhausted omp replaces its declared DeepSeek stand-in with dsh-tui under the session policy"
}

# The opted-in live guard must fail, not pass, when a required lab input is
# missing. Stubbed tools record any call, so the refusal is proven to come
# before any herdr or dsh-tui action.
test_live_guard_refuses_missing_lab_inputs() {
  local dir="$TMP_ROOT/live-inputs" guard="$ROOT/tests/fm-dsh-live-e2e.test.sh" tool label out status
  local -a supplied
  mkdir -p "$dir/bin"
  for tool in herdr dsh-tui jq; do
    cat > "$dir/bin/$tool" <<SH
#!/bin/sh
printf '%s\\n' "$tool \$*" >> "$dir/calls"
exit 97
SH
    chmod +x "$dir/bin/$tool"
  done
  for label in both project copy; do
    case "$label" in
      both) supplied=() ;;
      project) supplied=(FM_DSH_LAB_COPY="$dir/copy") ;;
      copy) supplied=(FM_DSH_LAB_PROJECT="$dir/project") ;;
    esac
    out=$(env -u FM_LIVE -u FM_DSH_LAB_PROJECT -u FM_DSH_LAB_COPY PATH="$dir/bin:$PATH" \
      FM_DSH_LIVE=1 "${supplied[@]+"${supplied[@]}"}" bash "$guard" 2>&1)
    status=$?
    expect_code 1 "$status" "the live guard must fail when $label input is missing: $out"
    case "$label" in
      both|project) assert_contains "$out" 'FM_DSH_LAB_PROJECT is missing' "the refusal must name the missing project ($label)" ;;
      *) assert_not_contains "$out" 'FM_DSH_LAB_PROJECT is missing' "a supplied project must not be reported missing" ;;
    esac
    case "$label" in
      both|copy) assert_contains "$out" 'FM_DSH_LAB_COPY is missing' "the refusal must name the missing copy ($label)" ;;
      *) assert_not_contains "$out" 'FM_DSH_LAB_COPY is missing' "a supplied copy must not be reported missing" ;;
    esac
  done
  mkdir -p "$dir/no-model" "$dir/primary-bin"
  out=$(env -u FM_LIVE PATH="$dir/bin:$PATH" FM_DSH_LIVE=1 FM_DSH_LAB_PROJECT="$dir/project" FM_DSH_LAB_COPY="$dir/copy" \
    FM_DSH_OPERATOR_HOME="$dir/no-model" bash "$guard" 2>&1)
  status=$?
  expect_code 1 "$status" "the live guard must fail when no DeepSeek model preference resolves: $out"
  assert_contains "$out" 'choose one with /model in dsh-tui' "the refusal must name how to set the model preference"
  for tool in herdr jq dsh-tui dsh node; do
    cat > "$dir/primary-bin/$tool" <<SH
#!/bin/sh
case "\$*" in version|--version) printf 'fake\\n'; exit 0 ;; esac
printf '%s\\n' "$tool \$*" >> "$dir/primary-calls"
exit 97
SH
    chmod +x "$dir/primary-bin/$tool"
  done
  out=$(env -u FM_LIVE PATH="$dir/primary-bin:$PATH" FM_DSH_PRIMARY_LIVE=1 FM_DSH_OPERATOR_HOME="$dir/no-model" \
    bash "$ROOT/tests/fm-dsh-primary-live-e2e.test.sh" 2>&1)
  status=$?
  expect_code 1 "$status" "the live primary guard must fail when no DeepSeek model preference resolves: $out"
  assert_contains "$out" 'choose one with /model in dsh-tui' "the primary refusal must name how to set the model preference"
  assert_absent "$dir/primary-calls" "a missing-model refusal must precede every lab action: $(cat "$dir/primary-calls" 2>/dev/null)"
  out=$(env -u FM_LIVE -u FM_DSH_LAB_PROJECT -u FM_DSH_LAB_COPY PATH="$dir/bin:$PATH" \
    FM_DSH_LIVE=1 FM_DURATION_FILE="$dir/durations.jsonl" "$ROOT/bin/fm-test-run.sh" "$guard" 2>&1)
  status=$?
  expect_code 1 "$status" "fm-test-run must fail an opted-in guard with no lab inputs: $out"
  assert_contains "$out" 'exit=1 ' "fm-test-run must record the guard's nonzero exit"
  assert_contains "$out" 'FM_TEST_SUMMARY total=1 failed=1 skipped_gate=0' "fm-test-run must count the guard as failed, not passed or skipped"
  out=$(env -u FM_LIVE -u FM_DSH_LIVE -u FM_DSH_LAB_PROJECT -u FM_DSH_LAB_COPY PATH="$dir/bin:$PATH" bash "$guard" 2>&1)
  status=$?
  expect_code 0 "$status" "the guard without its opt-in must stay an ordinary skip: $out"
  assert_contains "$out" 'skip: live: opt-in; set FM_DSH_LIVE=1 to run' "the opt-out skip must be unchanged"
  assert_absent "$dir/calls" "a missing-input refusal must not reach herdr, dsh-tui or jq: $(cat "$dir/calls" 2>/dev/null)"
  pass "live guards: an opted-in run with a missing lab input or no DeepSeek model preference fails before any lab action; the opt-out still skips"
}

fm_test_only

test_detection_anchored_names_argv_and_marker_precedence
test_modern_cli_finite_chain_and_relative_argv
test_modern_cli_lock_boundary
test_legacy_tui_launcher_lock_survives_modern_recognition
test_lock_identity_and_tmux_liveness_name_dsh
test_tmux_agent_state_names_dsh
test_busy_classify_follows_the_launch_session_log
test_deepseek_model_without_a_harness_routes_to_dsh
test_deepseek_spelling_without_a_harness_routes_to_dsh
test_retired_deepseek_spelling_refuses_before_launch
test_explicit_harness_is_not_rerouted
test_launch_environment
test_dsh_launch_survives_the_dsh_credential_scrub
test_a_raw_dsh_launch_carries_no_numbered_entry
test_a_raw_launch_naming_dsh_only_in_an_argument_keeps_its_carrier
test_scrub_emulation_matches_the_installed_dsh
test_launch_reads_xdg_only_git_config
test_mirrored_dsh_primary_carries_its_bound_model
test_secondmate_launch_carries_brief_and_operator_home
test_secondmate_plain_relaunch_resumes_its_recorded_dsh_profile
test_ship_relaunch_never_discards_an_unreadable_conversation
test_launch_policy_admits_dsh
test_deepseek_cannot_launch_on_omp
test_omp_default_cannot_hide_a_deepseek_route
test_unrecognized_dsh_screen_refuses_launch
test_first_turn_error_refuses_launch
test_fresh_status_row_needs_the_live_launch
test_failed_start_poll_names_its_cause
test_exhausted_omp_replaces_deepseek_harness
test_live_guard_refuses_missing_lab_inputs
