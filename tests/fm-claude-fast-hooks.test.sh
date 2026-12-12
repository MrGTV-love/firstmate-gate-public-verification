#!/usr/bin/env bash
# Behavior tests for Claude fast hooks: bin/fm-host-mirror.sh (hook claude),
# bin/fm-claude-hold-release.sh, bin/fm-procevent-posttool-check.sh, and
# bin/fm-claude-stop-autoarm.sh, plus cooperation with untouched guards.
#
# Covers DP7-DP8, DP10-DP12, C1, C6 (4-hook fallback), C7-C18 strictly through
# runtime behavior, durable artifacts, process groups, and disposable mutants.
# shellcheck disable=SC2016 # single quotes expand inside child fixture shells
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-claude-fast-hooks)
trap fm_test_cleanup EXIT
fm_git_identity fmtest fmtest@example.invalid

command -v jq >/dev/null 2>&1 || { printf 'skip: jq absent\n'; exit 0; }
command -v perl >/dev/null 2>&1 || { printf 'skip: perl absent\n'; exit 0; }

MIRROR_BIN="$ROOT/bin/fm-host-mirror.sh"
HOLD_BIN="$ROOT/bin/fm-claude-hold-release.sh"
POSTTOOL_BIN="$ROOT/bin/fm-procevent-posttool-check.sh"
AUTOARM_BIN="$ROOT/bin/fm-claude-stop-autoarm.sh"
TURNEND_BIN="$ROOT/bin/fm-turnend-guard.sh"
WAKE_LIB="$ROOT/bin/fm-wake-lib.sh"
DUR_BIN="$ROOT/bin/fm-duration.py"

if [ -x /opt/homebrew/bin/python3 ]; then
  PY_REAL=/opt/homebrew/bin/python3
elif [ -x /usr/bin/python3 ]; then
  PY_REAL=/usr/bin/python3
else
  PY_REAL=$(command -v python3)
fi

PROMPT_TAG=$(printf 'cap%s' 'tain')

FAKEBIN=$(fm_fakebin "$TMP_ROOT/fakebin")
ln -s /bin/bash "$FAKEBIN/claude"
FAKE_CLAUDE="$FAKEBIN/claude"

make_home() {  # <name> [attended|off]
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/config"
  git -C "$home" init -q
  : > "$home/AGENTS.md"
  ln -s "$ROOT/bin" "$home/bin"
  if [ "${2:-attended}" = off ]; then
    : > "$home/config/supervision-host-off"
  else
    : > "$home/config/supervision-host"
  fi
  printf '%s\n' "$home"
}

make_disposable_bin_home() {  # <name>
  local home="$TMP_ROOT/$1" entry
  mkdir -p "$home/state" "$home/config" "$home/bin"
  git -C "$home" init -q
  : > "$home/AGENTS.md"
  : > "$home/config/supervision-host"
  for entry in "$ROOT"/bin/*; do
    ln -s "$entry" "$home/bin/${entry##*/}"
  done
  printf '%s\n' "$home"
}

run_with_pgrp_deadline() {  # <seconds> <cmd...>
  local secs=$1; shift
  perl -e '
    use POSIX qw(setsid WNOHANG); use Time::HiRes qw(time);
    my $t = shift @ARGV; my $pid = fork(); die "fork: $!" unless defined $pid;
    if ($pid == 0) { setsid() or die "setsid: $!"; exec @ARGV; exit 127; }
    my $dl = time() + $t;
    while (1) {
      my $r = waitpid($pid, WNOHANG);
      exit(($? & 127) ? (128 + ($? & 127)) : ($? >> 8)) if $r > 0;
      if (time() >= $dl) { kill -15, $pid; select(undef, undef, undef, 1.0); kill -9, $pid; waitpid($pid, 0); exit 124; }
      select(undef, undef, undef, 0.05);
    }
  ' "$secs" "$@"
}

spawn_live_foreign_claude() {  # <lock-dir-for-.lock> -> echoes foreign pid
  local sdir=$1 ready="$1/.foreign-ready.$$" pid
  rm -f "$ready"
  "$FAKE_CLAUDE" -c 'sleep 60 & sp=$!; trap '\''kill "$sp" 2>/dev/null || true; exit 0'\'' EXIT TERM INT; printf "%s\n" "$$" > "$1/.lock"; : > "$2"; wait "$sp"' _ "$sdir" "$ready" >/dev/null 2>&1 </dev/null &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- test -e "$ready" || fail "the live foreign claude never became ready"
  rm -f "$ready"
  printf '%s\n' "$pid"
}

stop_foreign() { kill "$1" 2>/dev/null || true; wait "$1" 2>/dev/null || true; }

assert_pids_dead() {  # <pid-file> <msg>
  local p
  while IFS= read -r p; do
    [ -z "$p" ] || ! kill -0 "$p" 2>/dev/null || fail "$2 (pid=$p)"
  done < "$1"
}

make_jq_hold() {  # <dir> <sentinel-file>
  mkdir -p "$1"
  cat > "$1/jq" <<SH
#!/usr/bin/env bash
case "\$*" in *--rawfile*) printf '%s\n' "\$\$" > "$2.pid"; : > "$2"; sleep 30; exit 0 ;; esac
exec $(printf '%q' "$(command -v jq)") "\$@"
SH
  chmod +x "$1/jq"
}

test_seatbelt_timeout_contrast_and_four_hook_fallback() {
  local work delaybin cand_home base_home base_bin foreign_home calls rc
  work="$TMP_ROOT/c1-and-c6"
  delaybin="$work/delaybin"
  mkdir -p "$delaybin"
  cat > "$delaybin/python3" <<SH
#!/usr/bin/env bash
set -u
REAL_PY=$(printf '%q' "$PY_REAL")
case "\$*" in
  *fm-proc-chain.py*) printf 'chain\n' >> "\$FM_PY_LOG"; sleep 0.40 ;;
  *fm-proc-info.py*) printf 'info\n' >> "\$FM_PY_LOG"; sleep 0.40 ;;
esac
exec "\$REAL_PY" "\$@"
SH
  chmod +x "$delaybin/python3"

  cat > "$work/run-3hop.sh" <<'SH'
#!/usr/bin/env bash
if [ "$1" -gt 0 ]; then "$0" $(($1 - 1)) "$2" "$3"; :; else printf '%s' "$3" | FM_HOME="$2" FM_ROOT_OVERRIDE="$2" FM_STATE_OVERRIDE="$2/state" FM_CONFIG_OVERRIDE="$2/config" "$2/bin/fm-host-mirror.sh" hook claude; fi
SH
  chmod +x "$work/run-3hop.sh"

  # C1: Candidate clears inside 10s deadline with <=2 fm-proc-chain.py calls under DSH_PROFILE=web + 0.40s delay.
  cand_home=$(make_home c1-cand attended)
  : > "$cand_home/py.log"
  rc=0
  DSH_PROFILE=web FM_PY_LOG="$cand_home/py.log" PATH="$delaybin:$PATH" \
    "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$1/state/.lock"
      "$2" 3 "$1" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"c1\",\"prompt\":\"hello mirror\"}"
    ' _ "$cand_home" "$work/run-3hop.sh" || rc=$?
  expect_code 0 "$rc" "C1: candidate UserPromptSubmit must finish under the 0.40s delay"
  assert_present "$cand_home/state/.host-mirror.jsonl" "C1: candidate mirror file must be created"
  assert_grep "\"tag\":\"$PROMPT_TAG\",\"text\":\"hello mirror\"" "$cand_home/state/.host-mirror.jsonl" "C1: submitted prompt must land in mirror"
  calls=$(grep -c '^chain$' "$cand_home/py.log" 2>/dev/null || echo 0)
  [ "$calls" -ge 1 ] && [ "$calls" -le 2 ] || fail "C1: expected 1..2 fm-proc-chain.py calls, got $calls"

  # Foreign-owner session performs zero mirror writes under same conditions.
  foreign_home=$(make_home c1-foreign attended)
  local fpid
  fpid=$(spawn_live_foreign_claude "$foreign_home/state")
  : > "$foreign_home/py.log"
  DSH_PROFILE=web FM_PY_LOG="$foreign_home/py.log" PATH="$delaybin:$PATH" \
    "$FAKE_CLAUDE" -c '
      printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"f1\",\"prompt\":\"should not write\"}" \
        | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
          "$1/bin/fm-host-mirror.sh" hook claude
    ' _ "$foreign_home" || fail "C1 foreign check errored"
  stop_foreign "$fpid"
  assert_absent "$foreign_home/state/.host-mirror.jsonl" "C1: foreign owner must write no mirror"

  # C1 sensitivity control: unmodified HEAD baseline (from 2ab8b502...) with /bin/ps 126 + 0.40s python3 delay times out >10s.
  base_home=$(make_disposable_bin_home c1-base)
  base_bin="$base_home/bin"
  rm -f "$base_bin/fm-proc-chain.py" "$base_bin/fm-claude-fast-lock-lib.sh" "$base_bin/fm-host-mirror.sh" "$base_bin/fm-session-lock-lib.sh"
  git --no-optional-locks -C "$ROOT" show 2ab8b502835ab07fc07863f1391b960be71e1d1d:bin/fm-session-lock-lib.sh > "$base_bin/fm-session-lock-lib.sh"
  git --no-optional-locks -C "$ROOT" show 2ab8b502835ab07fc07863f1391b960be71e1d1d:bin/fm-host-mirror.sh > "$base_bin/fm-host-mirror.sh"
  chmod +x "$base_bin/fm-host-mirror.sh"
  local ps126="$work/ps126" real_ps
  real_ps=$(command -v ps)
  mkdir -p "$ps126"
  if [ "$(uname -s)" = Darwin ]; then
    printf '#!/bin/sh\nexit 126\n' > "$ps126/ps"
  else
    printf '#!/bin/sh\nsleep 0.50\nexec %s "$@"\n' "$real_ps" > "$ps126/ps"
  fi
  chmod +x "$ps126/ps"
  : > "$base_home/py.log"
  rc=0
  DSH_PROFILE=web FM_PY_LOG="$base_home/py.log" PATH="$delaybin:$ps126:$PATH" \
    run_with_pgrp_deadline 10 "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$1/state/.lock"
      "$2" 3 "$1" "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"b1\",\"prompt\":\"baseline slow\"}"
    ' _ "$base_home" "$work/run-3hop.sh" || rc=$?
  expect_code 124 "$rc" "C1 sensitivity control: unmodified baseline must time out at 10s"  # fixed-wait: negative-assertion - the slow baseline must NOT finish inside the 10s hook budget
  assert_absent "$base_home/state/.host-mirror.jsonl" "C1 sensitivity control: timed-out baseline writes 0 mirror rows"

  # C6 / C17 fallback across ALL 4 modified Claude hook entry points when fm-claude-fast-lock-lib.sh is absent OR chmod 000.
  local fmode fhome f_rc
  for fmode in absent chmod000; do
    fhome=$(make_disposable_bin_home "fallback-$fmode")
    rm -f "$fhome/bin/fm-claude-fast-lock-lib.sh" "$fhome/bin/fm-watch-arm.sh"
    if [ "$fmode" = chmod000 ]; then
      cp "$ROOT/bin/fm-claude-fast-lock-lib.sh" "$fhome/bin/fm-claude-fast-lock-lib.sh"
      chmod 000 "$fhome/bin/fm-claude-fast-lock-lib.sh"
    fi
    : > "$fhome/state/task.meta"
    printf 'pending:downtime:1\n' > "$fhome/state/.watcher-down"
    printf '123 1700000000 42\n' > "$fhome/state/.main-eligible-rows.held"
    mkdir -p "$fhome/state/procevent-inbox"
    printf 'lavish\n' > "$fhome/state/procevent-inbox/lavish-fb.1.adapter"
    printf '{"kind":"done"}\n' > "$fhome/state/procevent-inbox/lavish-fb.1.result"
    printf '#!/usr/bin/env bash\nprintf "signal: demo.status wake\\n"\n' > "$fhome/bin/fm-watch-arm.sh"
    chmod +x "$fhome/bin/fm-watch-arm.sh"
    : > "$fhome/config/supervision-host-off"
    "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$1/state/.lock"
      FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" bash -c "
        rm -f \"$1/config/supervision-host-off\"
        printf '\''{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"fb1\",\"prompt\":\"fallback ok\"}'\'' \
          | \"$1/bin/fm-host-mirror.sh\" hook claude || exit 41
        printf '\''{}'\'' | \"$1/bin/fm-claude-hold-release.sh\" || exit 42
        out=\$(printf '\''{\"tool_name\":\"Bash\"}'\'' | \"$1/bin/fm-procevent-posttool-check.sh\") || exit 43
        case \"\$out\" in *additionalContext*lavish-fb*) ;; *) exit 44 ;; esac
      " || exit $?
    ' _ "$fhome" || fail "fallback ($fmode) failed on mirror/hold/posttool (rc=$?)"
    assert_grep '"text":"fallback ok"' "$fhome/state/.host-mirror.jsonl" "fallback ($fmode): mirror missing row"
    assert_absent "$fhome/state/.main-eligible-rows.held" "fallback ($fmode): .held must clear"
    : > "$fhome/config/supervision-host-off"
    f_rc=0
    "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$1/state/.lock"
      printf '\''{"session_id":"fb-arm","stop_hook_active":false}'\'' \
        | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
          "$1/bin/fm-claude-stop-autoarm.sh" >/dev/null 2> "$1/auto.err"
    ' _ "$fhome" || f_rc=$?
    expect_code 2 "$f_rc" "fallback ($fmode): fm-claude-stop-autoarm.sh must fall back and exit 2"
    [ "$fmode" != chmod000 ] || chmod 644 "$fhome/bin/fm-claude-fast-lock-lib.sh" 2>/dev/null || true
  done

  # C6 / DP8 / DP10 / DP11 / DP12 sensitivity control: remove [ -r ... fm-claude-fast-lock-lib.sh ] guard.
  local shome script
  shome=$(make_disposable_bin_home sens-noguard)
  : > "$shome/state/task.meta"
  printf 'hold-tok\n' > "$shome/state/.main-eligible-rows.held"
  rm -f "$shome/bin/fm-claude-fast-lock-lib.sh"
  for script in fm-host-mirror.sh fm-claude-hold-release.sh fm-procevent-posttool-check.sh fm-claude-stop-autoarm.sh; do
    rm -f "$shome/bin/$script"
    "$PY_REAL" -c 'import sys; s=open(sys.argv[1]).read(); old="-r \"$SCRIPT_DIR/fm-claude-fast-lock-lib.sh\""; assert old in s, "target missing"; open(sys.argv[2],"w").write(s.replace(old, "-n \"1\""))' \
      "$ROOT/bin/$script" "$shome/bin/$script"
    chmod +x "$shome/bin/$script"
  done
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"sens\"}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude 2>/dev/null || true
    printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-claude-hold-release.sh" 2>/dev/null || true
  ' _ "$shome"
  assert_absent "$shome/state/.host-mirror.jsonl" "DP8 sensitivity control: unguarded missing fast-lib breaks mirror"
  assert_present "$shome/state/.main-eligible-rows.held" "DP10 sensitivity control: unguarded missing fast-lib preserves broken hold"
  pass "fast-hooks: C1 Seatbelt contrast and C6/C17 4-hook absent/chmod-000 fallbacks pass"
}

test_cursor_isolation_standdown_and_mirror_privacy() {
  local ih _slog fpid jqshim pyw canary
  ih=$(make_disposable_bin_home isolation)
  _slog="$ih/fast-lib-sourced.log"
  rm -f "$ih/bin/fm-claude-fast-lock-lib.sh"
  cat > "$ih/bin/fm-claude-fast-lock-lib.sh" <<SH
printf 'sourced\n' >> $(printf '%q' "$_slog")
. "\$(cd "\$(dirname "\${BASH_SOURCE[0]}")" && pwd)/fm-session-lock-lib.sh"
fm_claude_fast_owned_by_self() { fm_session_lock_owned_by_self "\$@"; }
fm_claude_fast_pid_alive() { fm_harness_pid_alive "\$@"; }
SH
  chmod +x "$ih/bin/fm-claude-fast-lock-lib.sh"

  # Non-Claude mirror routes and untouched guards MUST NOT source fm-claude-fast-lock-lib.sh.
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" verified claude
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" verified cursor
    printf "{\"hook_event_name\":\"beforeSubmitPrompt\",\"generation_id\":\"g1\",\"prompt\":\"cur\",\"cursor_version\":\"x\"}" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook cursor
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" check
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" feed s1 new >/dev/null
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" commit
    printf "{\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-turnend-guard.sh" --claude >/dev/null 2>&1 || true
    printf "{\"hook_event_name\":\"stop\",\"stop_hook_active\":false}" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-turnend-guard.sh" --cursor >/dev/null 2>&1 || true
  ' _ "$ih"
  assert_absent "$_slog" "DP8/C7: hook cursor, verified, check, feed, commit, and turnend-guard must NOT source fast lock lib"

  # hook claude DOES source fm-claude-fast-lock-lib.sh.
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"p1\",\"prompt\":\"hi\"}" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude
  ' _ "$ih"
  assert_present "$_slog" "DP8: hook claude must source fm-claude-fast-lock-lib.sh"

  # DP8 sensitivity control: mutating disposable hook cursor to source fast lib is caught immediately.
  rm -f "$_slog" "$ih/bin/fm-host-mirror.sh"
  "$PY_REAL" -c 'import sys; s=open(sys.argv[1]).read(); old="writer_in_scope || exit 0"; assert old in s, "target missing"; open(sys.argv[2],"w").write(s.replace(old, "writer_in_scope claude || exit 0"))' \
    "$MIRROR_BIN" "$ih/bin/fm-host-mirror.sh"
  chmod +x "$ih/bin/fm-host-mirror.sh"
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"hook_event_name\":\"beforeSubmitPrompt\",\"generation_id\":\"g2\",\"prompt\":\"cur2\",\"cursor_version\":\"x\"}" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook cursor
  ' _ "$ih"
  assert_present "$_slog" "DP8 sensitivity control: mutant hook cursor sourcing fast lib tripped witness"

  # C7/C14: Cursor, Grok, and /.pi/ payloads stand down across hooks; CURSOR_AGENT / CURSOR_INVOKED_AS
  # inside Claude hooks falls back without widening permissions (foreign lock still denied!).
  local shome ups_cmd
  shome=$(make_home standdown attended)
  ups_cmd=$(jq -r '.hooks.UserPromptSubmit[].hooks[] | select(.command | contains("fm-host-mirror.sh")) | .command' "$ROOT/.claude/settings.json")
  fpid=$(spawn_live_foreign_claude "$shome/state")
  printf 'hold-tok\n' > "$shome/state/.main-eligible-rows.held"
  "$FAKE_CLAUDE" -c '
    printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"from cur\",\"cursor_version\":\"1.0\"}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" hook claude
    (cd "$1" && GROK_AGENT=1 CLAUDE_PROJECT_DIR="$1" bash -c "$5" <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"from grok\"}")
    (cd "$1" && GROK_HOOK_EVENT=UserPromptSubmit CLAUDE_PROJECT_DIR="$1" bash -c "$5" <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt\":\"from grok2\"}")
    GROK_AGENT=1 FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$4" <<< "{\"tool_name\":\"Bash\"}"
    printf "{\"transcript_path\":\"/u/.pi/sess.jsonl\",\"hook_event_name\":\"Stop\",\"stop_hook_active\":false}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$3" >/dev/null
  ' _ "$shome" "$MIRROR_BIN" "$AUTOARM_BIN" "$POSTTOOL_BIN" "$ups_cmd"
  assert_absent "$shome/state/.host-mirror.jsonl" "C7/C14: foreign cursor_version and GROK must stand down"

  # Spoofing CURSOR_AGENT=1 or CURSOR_INVOKED_AS under foreign lock grants zero permissions.
  printf '{"hook_event_name":"UserPromptSubmit","prompt":"spoof"}' | CURSOR_AGENT=1 FM_HOME="$shome" FM_ROOT_OVERRIDE="$shome" "$MIRROR_BIN" hook claude
  printf '{}' | CURSOR_INVOKED_AS=agent FM_HOME="$shome" FM_ROOT_OVERRIDE="$shome" "$HOLD_BIN"
  assert_absent "$shome/state/.host-mirror.jsonl" "C7: CURSOR_AGENT=1 foreign session must not mirror"
  assert_present "$shome/state/.main-eligible-rows.held" "C7: CURSOR_INVOKED_AS foreign session must not release hold"
  stop_foreign "$fpid"

  # C7/C18: Privacy (jq shim AND python3 argv/stderr wrapper keeping real FM_PROC_CHAIN_V1) + unknown fields + operational drop.
  local phome jqshim pyw canary
  phome=$(make_home privacy-home attended)
  jqshim="$TMP_ROOT/priv-jq"; pyw="$TMP_ROOT/priv-py"
  mkdir -p "$jqshim" "$pyw"
  printf '#!/usr/bin/env bash\nprintf '\''%%s\\n'\'' "$@" >> %q\nexec %q "$@"\n' "$phome/jq-argv.log" "$(command -v jq)" > "$jqshim/jq"
  printf '#!/usr/bin/env bash\nprintf '\''%%s\\n'\'' "$@" >> %q\nexec %q "$@" 2>> %q\n' "$phome/py-argv.log" "$PY_REAL" "$phome/py-stderr.log" > "$pyw/python3"
  chmod +x "$jqshim/jq" "$pyw/python3"
  canary="canary-secret-42b9"
  PATH="$jqshim:$pyw:$PATH" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"p1\",\"unknown_2027\":{\"k\":1},\"prompt\":\"%s\"}" "$2" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$3" hook claude
    op=$(printf "%s" "signal: demo.status" | "$1/bin/fm-operational-input.sh" encode)
    jq -cn --arg p "$op" "{hook_event_name:\"UserPromptSubmit\", prompt_id:\"op1\", prompt:\$p}" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$3" hook claude
  ' _ "$phome" "$canary" "$MIRROR_BIN" || fail "privacy mirror check failed"
  assert_grep "\"$canary\"" "$phome/state/.host-mirror.jsonl" "unseen unknown JSON field must mirror cleanly"
  [ "$(wc -l < "$phome/state/.host-mirror.jsonl" | tr -d ' ')" -eq 1 ] || fail "C18 operational encode->classify prompt must be dropped"
  assert_grep 'fm-proc-chain.py' "$phome/py-argv.log" "privacy run must exercise real fm-proc-chain.py fast path"
  assert_no_grep "$canary" "$phome/jq-argv.log" "C7: canary must never appear in jq argv"
  assert_no_grep "$canary" "$phome/py-argv.log" "C7: canary must never appear in python3 argv"
  assert_no_grep "$canary" "$phome/py-stderr.log" "C7: canary must never appear in python3 stderr"

  # C7 sensitivity control: forwarding $TEXT via jq --arg in disposable copy hits jq-argv.log.
  local pjhome
  pjhome=$(make_disposable_bin_home sens-priv)
  rm -f "$pjhome/bin/fm-host-mirror.sh"
  "$PY_REAL" -c 'import sys; s=open(sys.argv[1]).read(); old="--arg id \"$id\""; assert old in s, "target missing"; open(sys.argv[2],"w").write(s.replace(old, "--arg leak \"$text\" --arg id \"$id\""))' \
    "$MIRROR_BIN" "$pjhome/bin/fm-host-mirror.sh"
  chmod +x "$pjhome/bin/fm-host-mirror.sh"
  : > "$phome/jq-argv.log"
  PATH="$jqshim:$PATH" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"p1\",\"prompt\":\"%s\"}" "$2" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude
  ' _ "$pjhome" "$canary"
  assert_grep "$canary" "$phome/jq-argv.log" "C7 sensitivity control: passing text to jq argv must be caught"
  pass "fast-hooks: Cursor/hook isolation, foreign stand-downs, privacy, and C18 unknown fields pass"
}

test_mirror_parity_mixed_lock_race_and_faults() {
  local work rhome thome thome2 rc
  work="$TMP_ROOT/mirror-race-faults"
  mkdir -p "$work"

  # C12: >300 (300->200) trim parity + sequence continuation above cursor + mixed concurrent hook/feed/commit/.steal race.
  rhome=$(make_home mirror-race attended)
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    awk "BEGIN { for (i = 1; i <= 299; i++) printf \"{\\\"seq\\\":%d,\\\"epoch\\\":1,\\\"key\\\":\\\"k\\\",\\\"id\\\":\\\"i%d\\\",\\\"tag\\\":\\\"main\\\",\\\"text\\\":\\\"line %d\\\"}\\n\", i, i, i }" \
      > "$1/state/.host-mirror.jsonl"
    printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"t300\",\"prompt\":\"entry 300\"}" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" hook claude
    [ "$(wc -l < "$1/state/.host-mirror.jsonl" | tr -d " ")" -eq 300 ] || exit 11
    printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"t301\",\"prompt\":\"entry 301\"}" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" hook claude
    [ "$(wc -l < "$1/state/.host-mirror.jsonl" | tr -d " ")" -eq 200 ] || exit 12
    head -n 1 "$1/state/.host-mirror.jsonl" | jq -e ".seq == 102" >/dev/null || exit 13
    tail -n 1 "$1/state/.host-mirror.jsonl" | jq -e ".seq == 301 and .text == \"entry 301\"" >/dev/null || exit 14
  ' _ "$rhome" "$MIRROR_BIN" || fail "300->200 fast trim parity failed (rc=$?)"

  # Synchronized concurrent hook claude + feed + commit + stale .steal race,
  # active critical-section witness, cursor checks, mid_acquire_is_fresh, and lock-disabled mutant.
  local rh mh
  rh=$(make_disposable_bin_home c12-race)
  mkdir -p "$rh/witness"
  rm -f "$rh/bin/fm-wake-lib.sh"
  "$PY_REAL" -c '
import sys
s = open(sys.argv[1]).read()
old1 = "  [ \"$rc\" -eq 0 ] || return 1"
rep1 = old1 + "\n  if [ -n \"${FM_C12_WITNESS:-}\" ] && [ \"$lockdir\" = \"$STATE/.host-mirror.lock\" ]; then\n    mkdir \"$FM_C12_WITNESS/active\" 2>/dev/null || : > \"$FM_C12_WITNESS/overlap\"\n    printf \"%s\\n\" \"$$\" > \"$FM_C12_WITNESS/owner\"\n    printf \"enter %s %s\\n\" \"${FM_C12_ROLE:-caller}\" \"$$\" >> \"$FM_C12_WITNESS/cs.log\"\n    [ -z \"${FM_C12_HOLD_SLEEP:-}\" ] || sleep \"$FM_C12_HOLD_SLEEP\"\n  fi"
old2 = "fm_lock_release() {\n  local lockdir=$1 pid current ownerdir\n  fm_current_pid current || return 1"
rep2 = old2 + "\n  if [ -n \"${FM_C12_WITNESS:-}\" ] && [ \"$lockdir\" = \"$STATE/.host-mirror.lock\" ] && [ -d \"$FM_C12_WITNESS/active\" ]; then\n    if [ \"$(cat \"$FM_C12_WITNESS/owner\" 2>/dev/null)\" = \"$$\" ]; then\n      printf \"leave %s %s\\n\" \"${FM_C12_ROLE:-caller}\" \"$$\" >> \"$FM_C12_WITNESS/cs.log\"\n      rm -f \"$FM_C12_WITNESS/owner\"\n      rmdir \"$FM_C12_WITNESS/active\" 2>/dev/null || : > \"$FM_C12_WITNESS/overlap\"\n    fi\n  fi"
assert old1 in s and old2 in s, "wake-lib target missing"
open(sys.argv[2], "w").write(s.replace(old1, rep1, 1).replace(old2, rep2, 1))
' "$WAKE_LIB" "$rh/bin/fm-wake-lib.sh"
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"r0\",\"prompt\":\"seed\"}" || exit 20
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" feed s1 new >/dev/null || exit 21
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" commit || exit 22
    c1=$(cut -f1 "$1/state/.host-mirror-cursor")
    [ "$c1" = 1 ] || exit 23
    mkdir -p "$1/state/.host-mirror.lock.owner.stale" "$1/state/.host-mirror.lock.steal.owner.stale"
    printf "999999\n" > "$1/state/.host-mirror.lock.owner.stale/pid"
    printf "999998\n" > "$1/state/.host-mirror.lock.steal.owner.stale/pid"
    ln -s "$1/state/.host-mirror.lock.owner.stale" "$1/state/.host-mirror.lock"
    ln -s "$1/state/.host-mirror.lock.steal.owner.stale" "$1/state/.host-mirror.lock.steal"
    export FM_C12_WITNESS="$1/witness" FM_C12_HOLD_SLEEP=0.05
    FM_C12_ROLE=h1 FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"r1\",\"prompt\":\"msg1\"}" & p1=$!
    FM_C12_ROLE=h2 FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"r2\",\"prompt\":\"msg2\"}" & p2=$!
    FM_C12_ROLE=h3 FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude <<< "{\"hook_event_name\":\"Stop\",\"prompt_id\":\"r3\",\"last_assistant_message\":\"msg3\"}" & p3=$!
    FM_C12_ROLE=feed1 FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" feed s1 resume >/dev/null || exit 24
    FM_C12_ROLE=commit1 FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" commit || exit 25
    c2=$(cut -f1 "$1/state/.host-mirror-cursor")
    wait "$p1" && wait "$p2" && wait "$p3" || exit 26
    FM_C12_ROLE=feed2 FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" feed s1 resume >/dev/null || exit 27
    FM_C12_ROLE=commit2 FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" commit || exit 28
    c3=$(cut -f1 "$1/state/.host-mirror-cursor")
    [ "$c2" -ge "$c1" ] && [ "$c3" -ge "$c2" ] && [ "$c3" -eq 4 ] || exit 29
    [ "$(cut -f2 "$1/state/.host-mirror-cursor")" = s1 ] || exit 30
    FM_C12_ROLE=chk FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" check || exit 31
    [ "$(wc -l < "$1/state/.host-mirror.jsonl" | tr -d " ")" -eq 4 ] || exit 32
    jq -se "map(.seq) == [1,2,3,4]" "$1/state/.host-mirror.jsonl" >/dev/null || exit 33
  ' _ "$rh" || fail "C12 concurrent mixed mirror race failed (rc=$?)"
  assert_absent "$rh/witness/overlap" "C12 critical-section witness detected lock overlap"
  awk '$1=="enter"{d++; e++; if(d>1) bad=1} $1=="leave"{d--; if(d<0) bad=1} END{exit !(e>=7 && d==0 && !bad)}' \
    "$rh/witness/cs.log" || fail "C12 critical-section witness log unbalanced"

  # Fresh mid_acquire_is_fresh window: concurrent hook claude waits rather than stealing prematurely.
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    rm -f "$1/state/.lock-monitor.wait."*
    mkdir "$1/state/.host-mirror.lock"
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_LOCK_STALE_AFTER=4 "$1/bin/fm-host-mirror.sh" hook claude \
      <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"mid1\",\"prompt\":\"mid-acquire ok\"}" &
    mpid=$!
    while kill -0 "$mpid" 2>/dev/null; do
      for wf in "$1/state/.lock-monitor.wait."*; do [ -e "$wf" ] && break 2; done
      sleep 0.02
    done
    compgen -G "$1/state/.lock-monitor.wait.*" >/dev/null || exit 34
    sleep 0.4
    kill -0 "$mpid" 2>/dev/null || exit 35
    [ -d "$1/state/.host-mirror.lock" ] && [ ! -L "$1/state/.host-mirror.lock" ] || exit 36
    ! grep -q "mid-acquire ok" "$1/state/.host-mirror.jsonl" || exit 37
    rmdir "$1/state/.host-mirror.lock"
    wait "$mpid" || exit 38
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" check || exit 39
    [ "$(wc -l < "$1/state/.host-mirror.jsonl" | tr -d " ")" -eq 5 ] || exit 40
  ' _ "$rh" || fail "C12 mid_acquire_is_fresh failed (rc=$?)"

  # C12 lock-disabled mutant: two concurrent hook claude writers overwrite each other (lost row).
  mh=$(make_disposable_bin_home c12-nolock)
  rm -f "$mh/bin/fm-wake-lib.sh" "$mh/bin/fm-host-mirror.sh"
  cp "$WAKE_LIB" "$mh/bin/fm-wake-lib.sh"
  printf '\nfm_lock_acquire_wait() { return 0; }\nfm_lock_release() { return 0; }\n' >> "$mh/bin/fm-wake-lib.sh"
  "$PY_REAL" -c 'import sys; s=open(sys.argv[1]).read(); old="if ! mv -f \"$tmp\" \"$MIRROR\" 2>/dev/null; then"; assert old in s; open(sys.argv[2],"w").write(s.replace(old, "sleep 0.4\n    " + old, 1))' "$MIRROR_BIN" "$mh/bin/fm-host-mirror.sh"
  chmod +x "$mh/bin/fm-host-mirror.sh"
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"m0\",\"prompt\":\"seed\"}"
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"m1\",\"prompt\":\"race1\"}" & m1=$!
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"m2\",\"prompt\":\"race2\"}" & m2=$!
    wait "$m1" "$m2"
    [ "$(wc -l < "$1/state/.host-mirror.jsonl" | tr -d " ")" -lt 3 ]
  ' _ "$mh" || fail "C12 lock-disabled mutant did not lose a concurrent row"

  # C13: Catchable TERM/INT/HUP trap cleanup + separate SIGKILL stale .steal recovery!
  local sig
  for sig in TERM INT HUP; do
    thome=$(make_home "trap-$sig" attended)
    local jqhold="$work/jq-hold-$sig"
    make_jq_hold "$jqhold" "$thome/jq.locked"
    "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$1/state/.lock"
      printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"base\",\"prompt\":\"prior valid\"}" \
        | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" hook claude
      : > "$1/state/.host-mirror.jsonl.tmp.keepme"
      PATH="$3:$PATH" FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" hook claude \
        <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"n\",\"prompt\":\"mid-sig\"}" > "$1/hook.out" 2> "$1/hook.err" &
      hpid=$!
      while [ ! -e "$1/jq.locked" ] && kill -0 "$hpid" 2>/dev/null; do sleep 0.02; done
      [ -e "$1/jq.locked" ] || exit 31
      kill -"$4" "$hpid" 2>/dev/null || true; wait "$hpid"; printf "%s\n" "$?" > "$1/hook.rc"
    ' _ "$thome" "$MIRROR_BIN" "$jqhold" "$sig" || fail "trap setup failed ($sig)"
    expect_code 0 "$(cat "$thome/hook.rc")" "C13 catchable $sig must exit 0 cleanly"
    assert_equals "" "$(cat "$thome/hook.out")$(cat "$thome/hook.err")" "C13 catchable $sig must be silent"
    assert_absent "$thome/state/.host-mirror.lock" "C13 catchable $sig must release mirror lock"
    assert_present "$thome/state/.host-mirror.jsonl.tmp.keepme" "C13 catchable $sig must preserve unrelated tmpfile"
    [ -z "$(find "$thome/state" -name '.host-mirror.jsonl.tmp.*' ! -name '*.keepme')" ] || fail "C13 catchable $sig leaked caller tmpfile"
    "$FAKE_CLAUDE" -c 'FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" check' _ "$thome" "$MIRROR_BIN" || fail "C13 prior mirror damaged after $sig"
  done

  thome2=$(make_home sigkill-recover attended)
  local jqkill="$work/jq-kill"
  make_jq_hold "$jqkill" "$thome2/jq.locked"
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"k0\",\"prompt\":\"before kill\"}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" hook claude
    PATH="$3:$PATH" FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" hook claude <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"k1\",\"prompt\":\"killed\"}" &
    hpid=$!
    while [ ! -e "$1/jq.locked" ] && kill -0 "$hpid" 2>/dev/null; do sleep 0.02; done
    kill -KILL "$hpid" 2>/dev/null || true; wait "$hpid" 2>/dev/null || true
    printf "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"k2\",\"prompt\":\"after steal\"}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" hook claude || exit 41
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" check || exit 42
    [ "$(wc -l < "$1/state/.host-mirror.jsonl" | tr -d " ")" -eq 2 ] || exit 43
  ' _ "$thome2" "$MIRROR_BIN" "$jqkill" || fail "C13 SIGKILL recovery failed (rc=$?)"

  # DP7 sensitivity control: removing trap in disposable copy leaves .host-mirror.lock leaked on SIGTERM.
  local notrap jqkill2="$work/jq-notrap"
  notrap=$(make_disposable_bin_home sens-notrap)
  rm -f "$notrap/bin/fm-host-mirror.sh"
  "$PY_REAL" -c 'import sys; lines=open(sys.argv[1]).readlines(); pat="exit 0\x27 INT TERM HUP"; assert any(pat in l for l in lines), "trap line missing"; open(sys.argv[2],"w").writelines([("    : # trap stripped\n" if pat in l else l) for l in lines])' \
    "$MIRROR_BIN" "$notrap/bin/fm-host-mirror.sh"
  chmod +x "$notrap/bin/fm-host-mirror.sh"
  make_jq_hold "$jqkill2" "$notrap/jq.locked"
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    PATH="$2:$PATH" FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-host-mirror.sh" hook claude <<< "{\"hook_event_name\":\"UserPromptSubmit\",\"prompt_id\":\"x\",\"prompt\":\"nt\"}" &
    hpid=$!
    while [ ! -e "$1/jq.locked" ] && kill -0 "$hpid" 2>/dev/null; do sleep 0.02; done
    kill -TERM "$hpid" 2>/dev/null || true; wait "$hpid" 2>/dev/null || true
  ' _ "$notrap" "$jqkill2"
  assert_present "$notrap/state/.host-mirror.lock" "DP7 sensitivity control: trap-less mutant must leak mirror lock on SIGTERM"

  pass "fast-hooks: mirror trim, mixed-caller lock race, catchable traps, and SIGKILL steal pass"
}

test_outer_cancellation_containment_and_hold_release() {
  local work h_own h_c11 pyhang holder target target_bin target_arg target_in fpid rc
  work="$TMP_ROOT/c8-c9-c11"
  pyhang="$work/pyhang"
  mkdir -p "$pyhang"
  cat > "$pyhang/python3" <<SH
#!/usr/bin/env bash
case "\$*" in *fm-proc-chain.py*) printf '%s\\n' "\$\$" >> "\$FM_HANG_LOG"; sleep 15 ;; esac
exec $(printf '%q' "$PY_REAL") "\$@"
SH
  chmod +x "$pyhang/python3"

  # C8: Hung ownership lookup cancelled at 10s leaves 0 group survivors, no leaked hook lock, intact mirror/.held.
  for target in mirror hold; do
    h_own=$(make_home "c8-own-$target" attended)
    printf 'existing\n' > "$h_own/state/.main-eligible-rows.held"
    printf '{"seq":1,"epoch":1,"key":"k","id":"0","tag":"main","text":"safe"}\n' > "$h_own/state/.host-mirror.jsonl"
    : > "$h_own/hang.pids"
    rc=0
    if [ "$target" = mirror ]; then
      target_bin=$MIRROR_BIN; target_arg="hook claude"; target_in='{"hook_event_name":"UserPromptSubmit","prompt":"slow"}'
    else
      target_bin=$HOLD_BIN; target_arg=""; target_in='{}'
    fi
    FM_HANG_LOG="$h_own/hang.pids" PATH="$pyhang:$PATH" \
      run_with_pgrp_deadline 10 "$FAKE_CLAUDE" -c '
        printf "%s\n" "$$" > "$1/state/.lock"
        printf "%s" "$3" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" ${4:-}
      ' _ "$h_own" "$target_bin" "$target_in" "$target_arg" || rc=$?
    expect_code 124 "$rc" "C8 ($target) hung ownership must hit 10s containment deadline"  # fixed-wait: product-timeout - the 10s outer cancellation of a 15s hang is the containment under test
    assert_pids_dead "$h_own/hang.pids" "C8 ($target) left surviving child"
    assert_absent "$h_own/state/.host-mirror.lock" "C8 ($target) leaked mirror lock"
    assert_present "$h_own/state/.main-eligible-rows.held" "C8 ($target) preserved .held"
  done

  # C9: Token comparison + R2-N1 synchronized claim-to-hold concurrency + split-lock mutant.
  local hc9 hc9s cw
  hc9=$(make_disposable_bin_home c9-tokens)
  cw="$hc9/witness"
  mkdir -p "$cw"
  rm -f "$hc9/bin/fm-wake-lib.sh"
  "$PY_REAL" -c 'import sys; s=open(sys.argv[1]).read()
for fn in ("fm_lock_acquire_wait_bounded()","fm_lock_acquire_wait_max()","fm_lock_release()","fm_wake_main_presentation_hold()"):
  assert s.count(fn)==1, fn; s=s.replace(fn,"_orig_"+fn)
open(sys.argv[2],"w").write(s)' "$WAKE_LIB" "$hc9/bin/fm-wake-lib.sh"
  cat >> "$hc9/bin/fm-wake-lib.sh" <<'SH'
_c9_enter() {
  [ -n "${FM_C9_WITNESS:-}" ] && [ "$1" = "$FM_WAKE_QUEUE_LOCK" ] || return 0
  mkdir "$FM_C9_WITNESS/active" 2>/dev/null || : > "$FM_C9_WITNESS/overlap"
  printf '%s\n' "$$" > "$FM_C9_WITNESS/owner"; printf 'enter %s\n' "${FM_C9_ROLE:-unknown}" >> "$FM_C9_WITNESS/cs.log"
}
_c9_leave() {
  [ -n "${FM_C9_WITNESS:-}" ] && [ "$1" = "$FM_WAKE_QUEUE_LOCK" ] && [ -d "$FM_C9_WITNESS/active" ] || return 0
  [ "$(cat "$FM_C9_WITNESS/owner" 2>/dev/null)" = "$$" ] || return 0
  printf 'leave %s\n' "${FM_C9_ROLE:-unknown}" >> "$FM_C9_WITNESS/cs.log"
  rm -f "$FM_C9_WITNESS/owner"; rmdir "$FM_C9_WITNESS/active" 2>/dev/null || : > "$FM_C9_WITNESS/overlap"
}
fm_lock_acquire_wait_bounded() { _orig_fm_lock_acquire_wait_bounded "$@" || return $?; _c9_enter "$1"; }
fm_lock_acquire_wait_max() { _orig_fm_lock_acquire_wait_max "$@" || return $?; _c9_enter "$1"; }
fm_lock_release() { _c9_leave "$1"; _orig_fm_lock_release "$@"; }
fm_wake_main_presentation_hold() {
  if [ "${FM_C9_PAUSE_HOLD:-0}" = 1 ] && [ -n "${FM_C9_WITNESS:-}" ]; then
    : > "$FM_C9_WITNESS/claim.in_cs"
    until [ -e "$FM_C9_WITNESS/release.done" ]; do for wf in "$STATE/.lock-monitor.wait."*; do [ -e "$wf" ] && break 2; done; sleep 0.02; done
    _orig_fm_wake_main_presentation_hold "$@"; sleep 0.2; return
  fi
  _orig_fm_wake_main_presentation_hold "$@"
}
SH
  printf '101 1700000000 1\n' > "$hc9/state/.main-eligible-rows.held"
  FM_HOME="$hc9" FM_STATE_OVERRIDE="$hc9/state" bash -c '
    . "$1"; fm_wake_main_presentation_release "99 1699999999 9" || exit 1
    [ -e "$2/state/.main-eligible-rows.held" ] || exit 2
    fm_wake_main_presentation_release "101 1700000000 1" || exit 3
    [ ! -e "$2/state/.main-eligible-rows.held" ] || exit 4
  ' _ "$hc9/bin/fm-wake-lib.sh" "$hc9" || fail "C9 stale vs matching token check failed (rc=$?)"

  printf '101 1700000000 1\n' > "$hc9/state/.main-eligible-rows.held"
  printf '1700000000\t1\tsignal\tdemo.status\tdone\n' > "$hc9/state/.wake-queue"
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_STATE_OVERRIDE="$1/state" FM_C9_WITNESS="$2" FM_C9_ROLE=claim FM_C9_PAUSE_HOLD=1 \
      "$1/bin/fm-wake-drain.sh" >/dev/null 2>&1 &
    cpid=$!; while [ ! -e "$2/claim.in_cs" ] && kill -0 "$cpid" 2>/dev/null; do sleep 0.02; done
    [ -e "$2/claim.in_cs" ] || exit 11
    printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_STATE_OVERRIDE="$1/state" FM_C9_WITNESS="$2" FM_C9_ROLE=release \
      "$1/bin/fm-claude-hold-release.sh"; rrc=$?; : > "$2/release.done"; [ "$rrc" -eq 0 ] || exit 12
    wait "$cpid" || exit 13
  ' _ "$hc9" "$cw" || fail "C9 R2-N1 claim-to-hold race failed (rc=$?)"
  assert_absent "$cw/overlap" "C9 R2-N1 witness detected lock overlap"
  assert_equals $'enter claim\nleave claim\nenter release\nleave release' "$(cat "$cw/cs.log")" "C9 R2-N1 critical-section order"
  assert_present "$hc9/state/.main-eligible-rows" "C9 R2-N1 claim missing"
  assert_present "$hc9/state/.main-eligible-rows.held" "C9 R2-N1 newer hold B must survive stale release(A)"
  [ "$(cat "$hc9/state/.main-eligible-rows.held")" != "101 1700000000 1" ] || fail "C9 R2-N1 did not advance to token B"

  # C9 sensitivity control: split-lock mutant checks current outside $FM_WAKE_QUEUE_LOCK and deletes newer token B.
  hc9s=$(make_disposable_bin_home sens-c9)
  mkdir -p "$hc9s/witness"
  rm -f "$hc9s/bin/fm-wake-lib.sh"
  "$PY_REAL" -c 'import sys; s=open(sys.argv[1]).read(); old="  fm_lock_acquire_wait_max \"$FM_WAKE_QUEUE_LOCK\" 10 || return 1\n  current=$(cat \"$STATE/.main-eligible-rows.held\" 2>/dev/null || true)"; rep="  current=$(cat \"$STATE/.main-eligible-rows.held\" 2>/dev/null || true)\n  _orig_fm_lock_acquire_wait_max \"$FM_WAKE_QUEUE_LOCK\" 10 || return 1"; assert old in s; open(sys.argv[2],"w").write(s.replace(old,rep,1))' \
    "$hc9/bin/fm-wake-lib.sh" "$hc9s/bin/fm-wake-lib.sh"
  printf '101 1700000000 1\n' > "$hc9s/state/.main-eligible-rows.held"
  printf '1700000000\t1\tsignal\tdemo.status\tdone\n' > "$hc9s/state/.wake-queue"
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_STATE_OVERRIDE="$1/state" FM_C9_WITNESS="$2" FM_C9_ROLE=claim FM_C9_PAUSE_HOLD=1 \
      "$1/bin/fm-wake-drain.sh" >/dev/null 2>&1 &
    cpid=$!; while [ ! -e "$2/claim.in_cs" ] && kill -0 "$cpid" 2>/dev/null; do sleep 0.02; done
    printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_STATE_OVERRIDE="$1/state" "$1/bin/fm-claude-hold-release.sh"; rrc=$?; : > "$2/release.done"; [ "$rrc" -eq 0 ] || exit 14
    wait "$cpid" || exit 15
  ' _ "$hc9s" "$hc9s/witness" || fail "C9 split-lock mutant setup failed (rc=$?)"
  assert_absent "$hc9s/state/.main-eligible-rows.held" "C9 sensitivity control: split-lock mutant must delete newer token B"

  # C11 (a)-(d): UserPromptSubmit / StopFailure hold release: uncontended, synchronized 4s contention + 0.40s delay,
  # preserved >10s contention & chmod 500 EACCES limits, and .held matrix.
  h_c11=$(make_home c11-matrix attended)
  local delaypy="$work/c11-delay"
  mkdir -p "$delaypy"
  printf '#!/usr/bin/env bash\ncase "$*" in *fm-proc-chain.py*|*fm-proc-info.py*) sleep 0.40 ;; esac\nexec %s "$@"\n' "$(printf '%q' "$PY_REAL")" > "$delaypy/python3"
  chmod +x "$delaypy/python3"
  printf 'tok-a\n' > "$h_c11/state/.main-eligible-rows.held"
  "$FAKE_CLAUDE" -c 'printf "%s\n" "$$" > "$1/state/.lock"; printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2"' _ "$h_c11" "$HOLD_BIN"
  assert_absent "$h_c11/state/.main-eligible-rows.held" "C11(a): uncontended hold release failed"

  # (b) Synchronized 4s $FM_WAKE_QUEUE_LOCK hold starting once fm-claude-hold-release.sh reaches release: clears <10s.
  printf 'tok-4s\n' > "$h_c11/state/.main-eligible-rows.held"
  rm -f "$h_c11/state/.lock-monitor.wait."* "$h_c11/state/q.held" "$h_c11/state/q.synced"
  FM_HOME="$h_c11" FM_STATE_OVERRIDE="$h_c11/state" bash -c '
    . "$1"; fm_lock_try_acquire "$2/.wake-queue.lock" || exit 1; : > "$2/q.held"
    until [ -e "$2/hook.done" ]; do for wf in "$2/.lock-monitor.wait."*; do [ -e "$wf" ] && break 2; done; sleep 0.02; done
    compgen -G "$2/.lock-monitor.wait.*" >/dev/null && : > "$2/q.synced"
    sleep 4; fm_lock_release "$2/.wake-queue.lock"
  ' _ "$WAKE_LIB" "$h_c11/state" &
  holder=$!
  fm_test_wait_until --while-alive "$holder" -- test -e "$h_c11/state/q.held" || fail "C11(b): the 4s holder never took the queue lock"
  rc=0
  DSH_PROFILE=web PATH="$delaypy:$PATH" "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"; printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2"
  ' _ "$h_c11" "$HOLD_BIN" || rc=$?; : > "$h_c11/state/hook.done"
  wait "$holder" 2>/dev/null || true
  expect_code 0 "$rc" "C11(b): synchronized 4s lock + 0.40s delay must clear inside 10s"
  assert_present "$h_c11/state/q.synced" "C11(b): 4s hold was not synchronized to release entry"
  assert_absent "$h_c11/state/.main-eligible-rows.held" "C11(b): .held must clear after 4s release"

  # (c) Preserved baseline limits: >10s (12s) contention preserves .held; chmod 500 $STATE preserves .held.
  printf 'tok-12s\n' > "$h_c11/state/.main-eligible-rows.held"
  rm -f "$h_c11/state/q.held"
  FM_HOME="$h_c11" FM_STATE_OVERRIDE="$h_c11/state" bash -c '
    . "$1"; fm_lock_try_acquire "$2/.wake-queue.lock" || exit 1; : > "$2/q.held"; sleep 12; fm_lock_release "$2/.wake-queue.lock"
  ' _ "$WAKE_LIB" "$h_c11/state" &
  holder=$!; fm_test_wait_until --while-alive "$holder" -- test -e "$h_c11/state/q.held" || fail "C11(c): the 12s holder never took the queue lock"
  "$FAKE_CLAUDE" -c 'printf "%s\n" "$$" > "$1/state/.lock"; printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2"' _ "$h_c11" "$HOLD_BIN"
  stop_foreign "$holder"
  rm -rf "$h_c11/state/.wake-queue.lock"
  assert_present "$h_c11/state/.main-eligible-rows.held" "C11(c): >10s queue lock contention preserves .held"

  # (d) .held value matrix: foreign refused, empty 0-byte & chmod 000 preserved, arbitrary string cleared, absent exit 0.
  fpid=$(spawn_live_foreign_claude "$h_c11/state")
  printf 'arbitrary-unformatted-value\n' > "$h_c11/state/.main-eligible-rows.held"
  printf '{}' | FM_HOME="$h_c11" FM_ROOT_OVERRIDE="$h_c11" "$HOLD_BIN"
  assert_present "$h_c11/state/.main-eligible-rows.held" "C11(d): foreign owner must never clear .held"
  stop_foreign "$fpid"
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"; : > "$1/state/.main-eligible-rows.held"
    printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2"; [ -e "$1/state/.main-eligible-rows.held" ] || exit 51
    printf "x\n" > "$1/state/.main-eligible-rows.held"; chmod 000 "$1/state/.main-eligible-rows.held"
    printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2"; [ -e "$1/state/.main-eligible-rows.held" ] || exit 52
    chmod 600 "$1/state/.main-eligible-rows.held"; printf "arbitrary-unformatted-value\n" > "$1/state/.main-eligible-rows.held"
    printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2"; [ ! -e "$1/state/.main-eligible-rows.held" ] || exit 53
    printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2" || exit 54
  ' _ "$h_c11" "$HOLD_BIN" || fail "C11(d) .held behavior matrix failed (rc=$?)"

  # chmod 500 $STATE EACCES check (restore 755 for cleanup).
  printf 'tok-eacces\n' > "$h_c11/state/.main-eligible-rows.held"
  chmod 500 "$h_c11/state"
  "$FAKE_CLAUDE" -c 'printf "%s\n" "$$" > "$1/state/.lock" 2>/dev/null || true; printf "{}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2"' _ "$h_c11" "$HOLD_BIN" || true
  chmod 755 "$h_c11/state"
  assert_present "$h_c11/state/.main-eligible-rows.held" "C11(c): unwritable state EACCES preserves .held"

  # C11 sensitivity control: bypassing fm_claude_fast_owned_by_self lets foreign illegally clear .held.
  local h_c11s
  h_c11s=$(make_disposable_bin_home sens-c11)
  rm -f "$h_c11s/bin/fm-claude-hold-release.sh"
  "$PY_REAL" -c 'import sys; s=open(sys.argv[1]).read(); old="fm_claude_fast_owned_by_self \"$STATE\" || exit 0"; assert old in s; open(sys.argv[2],"w").write(s.replace(old,"true"))' \
    "$HOLD_BIN" "$h_c11s/bin/fm-claude-hold-release.sh"
  chmod +x "$h_c11s/bin/fm-claude-hold-release.sh"
  fpid=$(spawn_live_foreign_claude "$h_c11s/state")
  printf 'arbitrary-unformatted-value\n' > "$h_c11s/state/.main-eligible-rows.held"
  printf '{}' | FM_HOME="$h_c11s" FM_ROOT_OVERRIDE="$h_c11s" "$h_c11s/bin/fm-claude-hold-release.sh"
  stop_foreign "$fpid"
  assert_absent "$h_c11s/state/.main-eligible-rows.held" "C11 sensitivity control: bypassed ownership check must trip oracle"
  pass "fast-hooks: C8 10s containment, C9 tokens, and C11 contention/EACCES/matrix pass"
}

test_stop_autoarm_park_timeout_queue_and_turnend_cooperation() {
  local work h1a rc
  work="$TMP_ROOT/c10-c16-dp12"
  mkdir -p "$work"

  # C10 (1a): Real-entry-point fm-claude-stop-autoarm.sh -> fm-supervision-host.sh with
  # FM_SUPERVISION_HOST_PARK_SECONDS UNSET driving park-clock across 26,999 vs 27,000!
  h1a=$(make_disposable_bin_home c10-1a)
  : > "$h1a/state/task.meta"
  printf 'pending:downtime:100\n' > "$h1a/state/.watcher-down"
  rm -f "$h1a/bin/fm-watch-arm.sh"
  cat > "$h1a/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --stop ]; then exit 0; fi
printf 'watcher: started pid=%s recovery-generation=100\n' "$$"
while [ "$SECONDS" -lt "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" ]; do sleep 0.2; done  # fixed-wait: pacing - leak cap for the fake watcher; the host stops it first
exit 0
SH
  chmod +x "$h1a/bin/fm-watch-arm.sh"
  printf '26999\n' > "$h1a/park-clock"
  unset FM_SUPERVISION_HOST_PARK_SECONDS FM_SUPERVISION_HOST_PARK_LIMIT 2>/dev/null || true
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"session_id\":\"s-1a\",\"stop_hook_active\":false}" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_TEST_SUPERVISION_HOST_CLOCK="$1/park-clock" \
        "$1/bin/fm-claude-stop-autoarm.sh" > "$1/hook.out" 2> "$1/hook.err"
    printf "%s\n" "$?" > "$1/hook.rc"
  ' _ "$h1a" &
  local spid=$!
  fm_test_wait_until --while-alive "$spid" -- test -s "$h1a/state/.supervision-host" || fail "C10(1a): supervision host never activated with PARK_SECONDS unset"
  sleep 1.2
  [ ! -s "$h1a/hook.rc" ] || fail "C10(1a): host exited prematurely at 26,999s (< 27,000s default)"
  assert_no_grep 'boundary' "$h1a/state/.supervision-host.log" "C10(1a): must stay parked at 26,999s"
  printf '27000\n' > "$h1a/park-clock"
  wait "$spid" || true
  expect_code 2 "$(cat "$h1a/hook.rc")" "C10(1a): 27,000s boundary must deliver exit 2 rewake"
  assert_grep 'cycle boundary' "$h1a/hook.err" "C10(1a): rewake banner missing cycle boundary"
  assert_grep 'outcome=rewake' "$h1a/state/.claude-autoarm-epoch" "C10(1a): epoch missing outcome=rewake"

  # C10(1a) sensitivity control: unintended 25,000s override at 26,000s triggers early cycle boundary.
  local h1as
  h1as=$(make_disposable_bin_home c10-1a-sens)
  : > "$h1as/state/task.meta"
  printf 'pending:downtime:101\n' > "$h1as/state/.watcher-down"
  rm -f "$h1as/bin/fm-watch-arm.sh"
  cp "$h1a/bin/fm-watch-arm.sh" "$h1as/bin/fm-watch-arm.sh"
  printf '26000\n' > "$h1as/park-clock"
  rc=0
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"session_id\":\"s-1as\",\"stop_hook_active\":false}" \
      | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_SUPERVISION_HOST_PARK_SECONDS=25000 \
        FM_TEST_SUPERVISION_HOST_CLOCK="$1/park-clock" "$1/bin/fm-claude-stop-autoarm.sh" >/dev/null 2> "$1/hook.err"
  ' _ "$h1as" || rc=$?
  expect_code 2 "$rc" "C10(1a) sensitivity control: shorter 25,000s override triggers at 26,000s"

  # C10(1b): Override normalization (<28800 vs >=28800 / huge normalized to 27000) via real park-clock boundary!
  local h1b pval
  for pval in 28799 28800 100000000000000000000; do
    h1b=$(make_disposable_bin_home "c10-1b-$pval")
    : > "$h1b/state/task.meta"
    printf 'pending:downtime:102\n' > "$h1b/state/.watcher-down"
    rm -f "$h1b/bin/fm-watch-arm.sh"; cp "$h1a/bin/fm-watch-arm.sh" "$h1b/bin/fm-watch-arm.sh"
    printf '27500\n' > "$h1b/park-clock"
    "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$1/state/.lock"
      FM_HOME="$1" FM_ROOT_OVERRIDE="$1" FM_STATE_OVERRIDE="$1/state" FM_CONFIG_OVERRIDE="$1/config" \
        FM_SUPERVISION_HOST_PARK_SECONDS="$2" FM_TEST_SUPERVISION_HOST_CLOCK="$1/park-clock" "$1/bin/fm-supervision-host.sh" park > "$1/host.out" 2>&1 &
      hp=$!
      if [ "$2" = 28799 ]; then
        while [ ! -s "$1/host.out" ] && kill -0 "$hp" 2>/dev/null; do sleep 0.1; done; sleep 1.2
      else
        while kill -0 "$hp" 2>/dev/null; do sleep 0.1; done
      fi
      if kill -0 "$hp" 2>/dev/null; then printf "parked\n" > "$1/res"; kill -TERM "$hp" 2>/dev/null || true; wait "$hp" 2>/dev/null || true
      else wait "$hp" 2>/dev/null || true; printf "exited\n" > "$1/res"; fi
    ' _ "$h1b" "$pval"
    if [ "$pval" = 28799 ]; then
      assert_equals "parked" "$(cat "$h1b/res")" "C10(1b): 28799 (<28800) must stay parked at clock=27500"
    else
      assert_equals "exited" "$(cat "$h1b/res")" "C10(1b): $pval (>=28800) must normalize to 27000 and exit at clock=27500"
      assert_grep 'cycle boundary' "$h1b/host.out" "C10(1b): $pval must hit cycle boundary"
    fi
  done

  # C10(2): Scaled async outer timeout terminates group with 0 survivors & drops exit 2; paired with compliant close.
  local h2_to h2_ok
  h2_to=$(make_disposable_bin_home c10-2-timeout)
  : > "$h2_to/config/supervision-host-off"; : > "$h2_to/state/task.meta"
  rm -f "$h2_to/bin/fm-watch-arm.sh"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$$" >> "$FM_HOME/arm.pids"\nsleep 12\nprintf "signal: demo.status wake\\n"\n' > "$h2_to/bin/fm-watch-arm.sh"
  chmod +x "$h2_to/bin/fm-watch-arm.sh"
  rc=0
  run_with_pgrp_deadline 4 "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"session_id\":\"s-to\",\"stop_hook_active\":false}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-claude-stop-autoarm.sh" 2> "$1/to.err"
  ' _ "$h2_to" || rc=$?
  expect_code 124 "$rc" "C10(2): scaled outer timeout must expire on 12s arm stub"  # fixed-wait: product-timeout - the 4s outer timeout of a 12s arm is the signal handling under test
  assert_pids_dead "$h2_to/arm.pids" "C10(2): outer timeout left survivor"
  assert_grep 'INTERRUPTED by TERM' "$h2_to/to.err" "C10(2): handle_autoarm_signal failed banner missing"
  assert_grep 'outcome=failed ' "$h2_to/state/.claude-autoarm-epoch" "C10(2): durable failed epoch missing"

  h2_ok=$(make_disposable_bin_home c10-2-ok)
  : > "$h2_ok/config/supervision-host-off"; : > "$h2_ok/state/task.meta"
  rm -f "$h2_ok/bin/fm-watch-arm.sh"
  cat > "$h2_ok/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: started pid=%s (beacon fresh)\n' "$$"
[ -z "${FM_WATCH_PREDECESSOR_ARM_PID:-}" ] || exit 0
printf 'pending:downtime:fixture-gen\n' > "$FM_HOME/state/.watcher-down"
touch "$FM_HOME/state/.last-watcher-beat"
printf 'signal: demo.status wake\n'
SH
  chmod +x "$h2_ok/bin/fm-watch-arm.sh"
  rc=0
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"session_id\":\"s-ok\",\"stop_hook_active\":false}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-claude-stop-autoarm.sh" 2> "$1/ok.err"
  ' _ "$h2_ok" || rc=$?
  expect_code 2 "$rc" "C10(2): compliant actionable close inside timeout must deliver exit 2"

  # C10(3): Synchronized 4s (<10s clears .held + rewake) vs 12s (>10s exhausts inner queue lock wait).
  local h3 hold_s mktempw
  for hold_s in 4 12; do
    h3=$(make_disposable_bin_home "c10-3-$hold_s")
    : > "$h3/config/supervision-host-off"; : > "$h3/state/task.meta"
    printf 'hold-at-stop\n' > "$h3/state/.main-eligible-rows.held"
    rm -f "$h3/bin/fm-watch-arm.sh"; cp "$h2_ok/bin/fm-watch-arm.sh" "$h3/bin/fm-watch-arm.sh"
    mktempw="$work/mktemp-$hold_s"; mkdir -p "$mktempw"
    cat > "$mktempw/mktemp" <<SH
#!/usr/bin/env bash
if [ "\${FM_IN_AUTOARM:-0}" = 1 ]; then case "\$*" in *.wake-queue.lock.owner.*) : > "$h3/release.entered" ;; esac; fi
exec $(printf '%q' "$(command -v mktemp)") "\$@"
SH
    chmod +x "$mktempw/mktemp"
    FM_HOME="$h3" FM_STATE_OVERRIDE="$h3/state" bash -c '
      . "$1"; fm_lock_try_acquire "$2/.wake-queue.lock" || exit 1; : > "$2/q.held"
      while [ ! -e "$3/release.entered" ] && [ ! -e "$3/hook.done" ]; do sleep 0.05; done
      sleep "$4"; fm_lock_release "$2/.wake-queue.lock"
    ' _ "$WAKE_LIB" "$h3/state" "$h3" "$hold_s" &
    local qh=$!
    fm_test_wait_until --while-alive "$qh" -- test -e "$h3/state/q.held" || fail "C10(3): queue lock holder never started"
    rc=0
    FM_IN_AUTOARM=1 PATH="$mktempw:$PATH" "$FAKE_CLAUDE" -c '
      printf "%s\n" "$$" > "$1/state/.lock"
      printf "{\"session_id\":\"s-q\",\"stop_hook_active\":false}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-claude-stop-autoarm.sh" 2>/dev/null
    ' _ "$h3" || rc=$?; : > "$h3/hook.done"
    wait "$qh" 2>/dev/null || true
    expect_code 2 "$rc" "C10(3) hold=$hold_s must still deliver exit 2 rewake"
    if [ "$hold_s" -eq 4 ]; then
      assert_absent "$h3/state/.main-eligible-rows.held" "C10(3): 4s (<10s) synchronized queue lock must clear .held"
    else
      assert_present "$h3/state/.main-eligible-rows.held" "C10(3): 12s (>10s) preserved inner wait leaves .held intact"
    fi
  done

  # C16: Untouched bin/fm-turnend-guard.sh --claude cooperation with modified fm-claude-stop-autoarm.sh.
  local h16 payload_ok fpid
  h16=$(make_home c16-coop off); : > "$h16/state/task.meta"
  payload_ok='{"session_id":"c16","stop_hook_active":false,"last_assistant_message":"done"}'
  rc=0
  FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "%s" "$2" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$3" --claude >/dev/null 2>"$1/g.err"
  ' _ "$h16" "$payload_ok" "$TURNEND_BIN" || rc=$?
  expect_code 2 "$rc" "C16: own lock without autoarm must block unhealthy Stop"
  rm -f "$h2_ok/state/.claude-autoarm-epoch" "$h2_ok/state/.watcher-down" "$h2_ok/state/.claude-autoarm-failure-notified"
  "$FAKE_CLAUDE" -c '
    printf "%s\n" "$$" > "$1/state/.lock"
    printf "{\"session_id\":\"c16\",\"stop_hook_active\":false}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-claude-stop-autoarm.sh" 2>/dev/null
    [ "$?" -eq 2 ] || exit 11
    printf "%s" "$2" | FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$1/bin/fm-turnend-guard.sh" --claude >/dev/null 2>"$1/g2.err" || exit 12
  ' _ "$h2_ok" "$payload_ok" || fail "C16(b) modified autoarm + untouched turnend-guard cooperation failed (rc=$?)"
  fpid=$(spawn_live_foreign_claude "$h16/state")
  local f_out
  f_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 "$FAKE_CLAUDE" -c '
    printf "%s" "$2" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$3" --claude 2>/dev/null
  ' _ "$h16" "$payload_ok" "$TURNEND_BIN") || fail "C16 foreign Stop must exit 0"
  assert_contains "$f_out" "OWNED BY ANOTHER LIVE SESSION" "C16 foreign Stop must print systemMessage"
  stop_foreign "$fpid"

  # DP12: fm-procevent-posttool-check.sh owner vs helper (agent_id) vs foreign behavior.
  local hp12 pt_owner pt_helper pt_foreign
  hp12=$(make_home dp12 attended); mkdir -p "$hp12/state/procevent-inbox"
  printf 'lavish\n' > "$hp12/state/procevent-inbox/lavish-dp12.1.adapter"
  printf '{"ok":true}\n' > "$hp12/state/procevent-inbox/lavish-dp12.1.result"
  pt_owner=$("$FAKE_CLAUDE" -c 'printf "%s\n" "$$" > "$1/state/.lock"; printf "{\"tool_name\":\"Bash\"}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2"' _ "$hp12" "$POSTTOOL_BIN")
  assert_contains "$pt_owner" "lavish-dp12 1" "DP12: owner must receive additionalContext"
  pt_helper=$("$FAKE_CLAUDE" -c 'printf "{\"tool_name\":\"Bash\",\"agent_id\":\"sub-1\"}" | FM_HOME="$1" FM_ROOT_OVERRIDE="$1" "$2"' _ "$hp12" "$POSTTOOL_BIN")
  assert_equals "" "$pt_helper" "DP12: helper must stay silent"
  fpid=$(spawn_live_foreign_claude "$hp12/state")
  pt_foreign=$(printf '{"tool_name":"Bash"}' | FM_HOME="$hp12" FM_ROOT_OVERRIDE="$hp12" "$POSTTOOL_BIN")
  stop_foreign "$fpid"
  assert_equals "" "$pt_foreign" "DP12: foreign session must stay silent"

  # C17 sensitivity control: fm-duration.py check-literals fails non-zero on unannotated TIMEOUT=42 in disposable git repo.
  local drepo="$work/dur-repo"
  mkdir -p "$drepo/bin"; git -C "$drepo" init -q
  printf '#!/usr/bin/env bash\n' > "$drepo/bin/sample.sh"
  cp "$DUR_BIN" "$ROOT/bin/fm-cpu-pass.py" "$drepo/bin/"
  git -C "$drepo" add bin/ && git -C "$drepo" -c user.name=t -c user.email=t@e.com commit -qm init
  printf 'TIMEOUT=42\n' >> "$drepo/bin/sample.sh"
  rc=0; "$PY_REAL" "$drepo/bin/fm-duration.py" check-literals --base HEAD >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C17 sensitivity control: check-literals failed to flag unannotated TIMEOUT=42"
  pass "fast-hooks: C10 park/timeout/queue, C16 turnend cooperation, DP12 posttool, and C17 duration check pass"
}

test_seatbelt_timeout_contrast_and_four_hook_fallback
test_cursor_isolation_standdown_and_mirror_privacy
test_mirror_parity_mixed_lock_race_and_faults
test_outer_cancellation_containment_and_hold_release
test_stop_autoarm_park_timeout_queue_and_turnend_cooperation
