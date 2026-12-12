#!/usr/bin/env bash
# Watcher, supervision host, and healthy-watcher fixtures for tests/fm-agy-primary.test.sh.
# shellcheck disable=SC2016 # single quotes are deliberate: variables expand inside the generated fixtures
# shellcheck shell=bash

# An arm fixture standing in for bin/fm-watch-arm.sh, speaking its real output
# contract: a "watcher: ..." status line, then the watcher's reason line on an
# actionable close, or a FAILED line and a nonzero exit.
write_arm_fixture() {  # <dir> <kind>
  local dir=$1 kind=$2
  case "$kind" in
    actionable)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'signal: state/task1.status\n'
exit 0
SH
      ;;
    failed)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
      ;;
    slow-failed)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
sleep 1.5
printf 'watcher: FAILED - cycle ended without an actionable reason\n'
exit 1
SH
      ;;
    died)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
printf 'watcher: FAILED - watcher cycle exited 1 without an actionable reason\n'
exit 1
SH
      ;;
    died-then-charged)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
. "$FM_HOME/bin/fm-wake-lib.sh"
. "$FM_HOME/bin/fm-supervision-lib.sh"
if [ ! -e "$FM_HOME/state/arm-verified" ]; then
  : > "$FM_HOME/state/arm-verified"
  fm_agy_repair_budget_charge "$FM_HOME/state"
  printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
fi
printf 'watcher: FAILED - watcher cycle exited 1 without an actionable reason\n'
exit 1
SH
      ;;
    attached-close)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: attached pid=%s (beacon 1s)\n' "$$"
exit 0
SH
      ;;
    slow)
      cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >> "$FM_HOME/state/arm-ran"
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
i=0
while [ ! -e "$FM_HOME/state/arm-release" ] && [ "$i" -lt 600 ]; do
  sleep 0.05
  i=$((i + 1))
done
printf 'signal: state/task1.status\n'
exit 0
SH
      ;;
  esac
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

# A supervision host fixture standing in for bin/fm-supervision-host.sh: it
# records its primary pin and arguments, then closes the way <kind> says.
write_host_fixture() {  # <dir> <kind>
  local dir=$1 kind=$2
  {
    printf '#!/usr/bin/env bash\n'
    printf 'printf "%%s\\t%%s\\n" "${FM_SUPERVISION_HOST_PRIMARY:-}" "$*" >> "$FM_HOME/state/host-ran"\n'
    case "$kind" in
      handback)
        printf 'printf "watcher: started pid=%%s (beacon fresh)\\n" "$$"\n'
        printf 'printf "stale: fixture-win needs a look\\n"\n'
        printf 'printf "supervision-host: the away session could not take this wake: fixture; this wake is yours\\n"\n'
        ;;
      stood-down)
        printf 'printf "supervision-host stood down: this session no longer owns supervision\\n"\n'
        ;;
    esac
    printf 'exit 0\n'
  } > "$dir/bin/fm-supervision-host.sh"
  chmod +x "$dir/bin/fm-supervision-host.sh"
}

make_healthy_watcher() {
  local dir=$1 pid=${2:-$$} identity
  mkdir -p "$dir/state/.watch.lock"
  [ -f "$dir/bin/fm-watch.sh" ] || {
    printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/bin/fm-watch.sh"
    chmod +x "$dir/bin/fm-watch.sh"
  }
  identity=$(fm_test_pid_identity "$pid")
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$dir" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$dir/bin/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
  : > "$dir/state/.last-watcher-beat"
}

# An arm that verifies a healthy watcher while running: it waits for the spent
# budget to clear, then loses that watcher and closes without a wake.
write_recovering_arm_fixture() {  # <dir> <watcher-pid>
  local dir=$1 watcher=$2
  make_healthy_watcher "$dir" "$watcher"
  cat > "$dir/bin/fm-watch-arm.sh" <<SH
#!/usr/bin/env bash
i=0
while [ -d "\$FM_HOME/state/.watch.lock" ] && [ -e "\$FM_HOME/state/.turnend-blocks" ] && [ "\$i" -lt 100 ]; do
  sleep 0.1
  i=\$((i + 1))
done
rm -rf "\$FM_HOME/state/.watch.lock"
printf 'watcher: FAILED - cycle ended without an actionable reason\\n'
exit 1
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

write_async_fixtures() {  # <dir>
  local dir=$1
  cp "$ROOT/bin/fm-agy-rewake.sh" "$dir/bin/fm-agy-rewake.sh"
  chmod +x "$dir/bin/fm-agy-rewake.sh"
  : > "$dir/config/agy-async"
  : > "$dir/state/task1.meta"
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
i=0
while [ ! -e "$FM_HOME/state/release-arm" ] && [ "$i" -lt 150 ]; do
  sleep 0.2
  i=$((i + 1))
done
rm -f "$FM_HOME/state/release-arm" 2>/dev/null || exit 1
printf 'signal: state/task1.status\n'
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
  cat > "$dir/fake-agentapi" <<SH
#!/usr/bin/env bash
[ "\$ANTIGRAVITY_LS_ADDRESS" = localhost:1 ] && [ "\$ANTIGRAVITY_CSRF_TOKEN" = tok ] || exit 1
first=0
[ -s "$dir/state/sent" ] || first=1
printf '%s\n' "\$*" >> "$dir/state/sent"
if [ "\$first" -eq 1 ]; then
  : > "$dir/state/sending"
  i=0
  while [ ! -e "$dir/state/send-ack" ] && [ "\$i" -lt 50 ]; do sleep 0.2; i=\$((i + 1)); done
fi
SH
  chmod +x "$dir/fake-agentapi"
}

# The primary session: register on the first turn end, end the second at once,
# then run the handling turn's Stop hook while the first wake is still sending
# and release a second watcher close.
# shellcheck disable=SC2034 # Read by the test scripts that source this helper.
ASYNC_CHILD_CMD='
  printf "%s\n" "$$" > "$FM_HOME/state/.lock"
  payload="{\"conversationId\":\"c-async\",\"executionNum\":0,\"terminationReason\":\"NO_TOOL_CALL\"}"
  printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out1"
  ANTIGRAVITY_CONVERSATION_ID=c-async ANTIGRAVITY_LS_ADDRESS=localhost:1 ANTIGRAVITY_CSRF_TOKEN=tok \
    ANTIGRAVITY_AGENTAPI_EXE="$FM_HOME/fake-agentapi" "$FM_HOME/bin/fm-agy-rewake.sh" register > /dev/null
  printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out2"
  [ ! -s "$FM_HOME/state/sent" ] || exit 1
  : > "$FM_HOME/state/release-arm"
  i=0
  while [ ! -e "$FM_HOME/state/sending" ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
  printf "%s" "$payload" | "$FM_HOME/bin/fm-turnend-guard-agy.sh" > "$FM_HOME/state/out3"
  : > "$FM_HOME/state/send-ack"
  : > "$FM_HOME/state/release-arm"
  i=0
  while [ "$(wc -l < "$FM_HOME/state/sent" 2>/dev/null || echo 0)" -lt 2 ] && [ "$i" -lt 100 ]; do sleep 0.2; i=$((i + 1)); done
  i=0
  while [ -e "$FM_HOME/state/.agy-rewake.pid" ] && [ "$i" -lt 50 ]; do sleep 0.2; i=$((i + 1)); done
'

assert_two_async_wakes() {  # <dir> <label>
  local dir=$1 label=$2 out1 out2 out3 sent mode
  out1=$(cat "$dir/state/out1" 2>/dev/null || true)
  out2=$(cat "$dir/state/out2" 2>/dev/null || true)
  out3=$(cat "$dir/state/out3" 2>/dev/null || true)
  assert_equals "continue" "$(printf '%s' "$out1" | jq -r '.decision // empty')" "$label: an unregistered conversation must continue once to register"
  assert_contains "$(printf '%s' "$out1" | jq -r '.reason // empty')" "bin/fm-agy-rewake.sh register" "$label: the registration turn must name the register command"
  case "$(uname -s)" in
    Darwin) mode=$(stat -f '%Lp' "$dir/state/.agy-rewake-channel" 2>/dev/null) ;;
    *) mode=$(stat -c '%a' "$dir/state/.agy-rewake-channel" 2>/dev/null) ;;
  esac
  assert_equals "600" "$mode" "$label: the wake channel must be private"
  assert_equals "{}" "$out2" "$label: a registered conversation must end the turn at once"
  assert_equals "{}" "$out3" "$label: the handling turn must end at once while the wake is delivered"
  sent=$(cat "$dir/state/sent" 2>/dev/null || true)
  assert_equals "2" "$(printf '%s\n' "$sent" | grep -c 'agentapi send-message .*c-async firstmate watcher wake')" \
    "$label: the handling turn's Stop must start a second cycle that delivers a second wake"
  assert_contains "$sent" "signal: state/task1.status" "$label: the delivered wake must carry the watcher reason"
  [ ! -e "$dir/state/.agy-rewake.pid" ] || fail "$label: the rewaker must exit after its delivered wake"
}
