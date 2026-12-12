#!/usr/bin/env bash
# fm-control.sh: the agent lifecycle CONTROL plane.
#
# These tests pin the control plane's observable behavior hermetically - a
# stubbed session provider, no real agent - through the executable interface
# firstmate actually calls:
#   1. Adapter contract: every verified harness gets its own verified exit
#      command and interrupt key, delivered as bytes to the endpoint.
#   2. Backend capability: a backend that cannot deliver the harness's
#      interrupt key, and a backend with no recovery-grade agent-state
#      classifier, both refuse instead of acting blind.
#   3. Exact-id scoping: a window label, an explicit endpoint, an unknown id,
#      and a record bound to another task are all refused.
#   4. Verb allowlist: no arbitrary text, no raw keys, no resume.
#   5. Lifecycle states: busy interrupts first, idle does not, already-stopped
#      is idempotent success, and an agent that does not stop fails closed.
#   6. Marker non-regression: a control command to a kind=secondmate task
#      carries NO from-firstmate marker and opens no pending-reply expectation,
#      while fm-send's marking of the same task is untouched.
#   7. Claude's background-task exit picker: exit answers it only for a finished
#      claude ship or scout and refuses every other task, harness, and dialog;
#      stay closes it for a live task and leaves the agent running.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-control-lib.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-marker-lib.sh"

CONTROL="$ROOT/bin/fm-control.sh"
SEND="$ROOT/bin/fm-send.sh"
# fm_test_tmproot's own cleanup trap fires when its command substitution exits,
# so recreate the root before resolving it and clean it up from this file's trap.
TMP_ROOT=$(fm_test_tmproot fm-control)
mkdir -p "$TMP_ROOT"
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
trap 'fm_test_cleanup; rm -rf "$TMP_ROOT"' EXIT

VERIFIED_HARNESSES="claude codex opencode pi pi-signed grok kimi cursor muse omp devin"

# The expectation table, written out independently of the implementation so a
# silent change to either side shows up here. The fourth field is the composer
# clear that must FOLLOW the interrupt key, empty for every adapter that leaves
# its composer empty on cancel.
verified_adapter_contract() {  # <harness> -> exit command, interrupt key, repeat, clear key
  case "$1" in
    claude) printf '/exit\tEscape\t1\t\n' ;;
    codex) printf '/quit\tEscape\t1\t\n' ;;
    opencode) printf '/exit\tEscape\t2\t\n' ;;
    pi) printf '/quit\tEscape\t1\t\n' ;;
    pi-signed) printf '/quit\tEscape\t1\t\n' ;;
    omp) printf '/quit\tEscape\t1\t\n' ;;
    devin) printf '/quit\tEscape\t2\t\n' ;;
    grok) printf '/exit\tC-c\t1\t\n' ;;
    kimi) printf '/exit\tEscape\t1\t\n' ;;
    cursor) printf '/exit\tEscape\t1\t\n' ;;
    muse) printf '/exit\tEscape\t1\tC-u\n' ;;
    *) return 1 ;;
  esac
}

# --- fake session provider --------------------------------------------------
#
# A tmux stub whose whole model is four files under $FM_FAKE_DIR:
#   command  the pane's foreground process name, which IS the agent-state
#            classifier's input (bin/backends/tmux.sh).
#   cwd      the pane's current path.
#   literal  every `send-keys -l` payload, one per line - exactly what was
#            typed into the composer.
#   keys     every named key send, one per line.
#   pane     optional capture-pane override, for an adapter whose busy verdict
#            is read from the rendered tail.
#   key-times  every named key with its wall-clock send time.
#   devin    optional Devin screen model, which capture-pane renders as the
#            rows devin 3000.11.1 draws: `running`, `armed`, `cancelled`,
#            `idle`, `primed`, or `picker`. Escape moves running->armed (the
#            `esc again` hint), armed->cancelled, primed (an idle agent whose
#            last Escape was a moment ago) ->picker, and picker->idle unless
#            FM_FAKE_DEVIN_PICKER_STUCK is set. Real sleeps apply while it
#            exists, so key-times carry the true gap between presses.
#   picker   optional Claude background-task exit picker model: `typed` after
#            the exit command was typed (the composer shows its ordinary pane),
#            `open` once the submitting Enter opened the picker (capture-pane
#            renders picker-screen), `closed` afterwards. Enter on `open` is
#            the confirming key and stops the agent; Escape on `open` is Stay.
#            A test starts with `open` for a picker that was already up.
#   command-after-enter  optional process name the first Enter replaces
#            `command` with, so the agent-state reader stops proving a live
#            agent once the submitting Enter has run: a name it cannot
#            attribute reads ambiguous, an empty one reads unreadable.
# Two transitions make it a lifecycle model rather than a recorder: a literal
# that is the harness's exit command flips `command` to a shell (the agent
# stopped), and a literal carrying a launch brief flips it to the value in
# `becomes` (a new agent came up). FM_FAKE_NEVER_DIES suppresses the first, so
# a stubborn agent can be tested too.
make_tmux_stub() {  # <dir> -> echoes fakebin dir
  local dir=$1 fb="$1/fakebin"
  mkdir -p "$fb"
  cat > "$fb/tmux" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
# The rows devin 3000.11.1 renders for each modelled screen (live capture).
devin_screen() {  # <running|armed|cancelled|idle|picker>
  # The idle placeholder is dark truecolor text, as Devin draws it.
  local composer=$'❭ \e[38;2;124;124;124mAsk Devin to build features, fix bugs, or work on your code\e[0m'
  case "$1" in
    running|armed)
      printf ' ○ Running command\n │ $ sleep 30\n'
      if [ "$1" = armed ]; then
        printf '⢀⣀ Running tools · 6s (esc again to interrupt)\n'
      else
        printf '⢀⡄ Running tools · 6s (esc twice to interrupt)\n'
      fi
      composer='❭ Guide Devin while it works'
      ;;
    cancelled) printf ' ✗ Canceled due to user interrupt\n ✱ Canceled. What should Devin do?\n' ;;
    idle) printf ' done\n' ;;
    picker)
      printf ' done\nRevert to step:\n────\n/ Type to search\n────\n❭ Step 1\n  Append the line...\n'
      printf 'type search · ↑↓ select · ↵ revert · esc cancel\n'
      return 0
      ;;
  esac
  printf '──── (bypass permissions on) ─\n%s\n────\nSWE-2 Medium\n' "$composer"
}
case "${1:-}" in
  send-keys)
    shift
    literal=0
    while [ $# -gt 0 ]; do
      case "$1" in
        -t) shift 2 ;;
        -l) literal=1; shift ;;
        *) break ;;
      esac
    done
    payload=${1:-}
    if [ "$literal" = 1 ]; then
      [ -z "${FM_FAKE_SEND_FAILS:-}" ] || exit 1
      printf '%s\n' "$payload" >> "$D/literal"
      if [ -z "${FM_FAKE_NEVER_DIES:-}" ] \
         && { [ "$payload" = /exit ] || [ "$payload" = /quit ]; }; then
        printf 'zsh' > "$D/command"
      fi
      case "$payload" in
        *'encode launch-brief'* | *'Firstmate operational input waiting: read'*) cat "$D/becomes" > "$D/command" ;;
      esac
      if [ -f "$D/picker" ] && [ "$payload" = /exit ]; then printf typed > "$D/picker"; fi
    else
      printf '%s\n' "$payload" >> "$D/keys"
      printf '%s %s\n' "$(perl -MTime::HiRes=time -e 'printf "%.3f", time')" "$payload" >> "$D/key-times"
      if [ "$payload" = Enter ] && [ -f "$D/command-after-enter" ]; then
        cat "$D/command-after-enter" > "$D/command"
      fi
      if [ -f "$D/picker" ]; then
        case "$(cat "$D/picker"):$payload" in
          typed:Enter) printf open > "$D/picker" ;;
          open:Enter) printf zsh > "$D/command"; printf closed > "$D/picker" ;;
          open:Escape) [ -n "${FM_FAKE_PICKER_STUCK:-}" ] || printf closed > "$D/picker" ;;
        esac
      fi
      if [ "$payload" = Escape ] && [ -f "$D/devin" ]; then
        case "$(cat "$D/devin")" in
          running) printf armed > "$D/devin" ;;
          armed) printf cancelled > "$D/devin" ;;
          primed) printf picker > "$D/devin" ;;
          picker) [ -n "${FM_FAKE_DEVIN_PICKER_STUCK:-}" ] || printf idle > "$D/devin" ;;
        esac
      fi
      if [ -n "${FM_FAKE_INTERRUPT_STOPS_AGENT:-}" ] \
         && { [ "$payload" = Escape ] || [ "$payload" = C-c ]; }; then
        printf 'zsh' > "$D/command"
      fi
      if [ "$payload" = Escape ] && [ -n "${FM_FAKE_MUSE_LOG:-}" ]; then
        if [ -n "${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" ]; then
          : > "$D/muse-ack-pending"
        else
          printf '%s\n' '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"terminal","terminal":"cancelled","reason":null}}}' >> "$FM_FAKE_MUSE_LOG"
        fi
      fi
    fi
    exit 0 ;;
  display-message)
    for a in "$@"; do
      case "$a" in
        *cursor_y*)
          # A modelled Devin screen parks the cursor on its composer row.
          if [ -f "$D/devin" ]; then
            devin_screen "$(cat "$D/devin")" | awk '/^❭ /{ print NR - 1; exit }'
          else
            printf '1\n'
          fi
          exit 0 ;;
        *pane_current_command*) cat "$D/command"; printf '\n'; exit 0 ;;
        *pane_current_path*) cat "$D/cwd"; printf '\n'; exit 0 ;;
      esac
    done
    printf 'fakepane\n'; exit 0 ;;
  capture-pane)
    if [ -f "$D/busy-on-capture" ]; then
      cp "$D/busy-on-capture" "$D/../home/state/t1.busy-state"
    fi
    if [ -f "$D/picker" ] && [ "$(cat "$D/picker")" = open ]; then
      cat "$D/picker-screen"
      exit 0
    fi
    if [ -f "$D/after-enter" ] && [ -f "$D/keys" ] && grep -qx Enter "$D/keys"; then
      # after-enter-late holds how many captures after Enter still show the
      # ordinary pane, for a screen that renders after the submit has read it.
      late=0
      [ ! -f "$D/after-enter-late" ] || late=$(cat "$D/after-enter-late")
      if [ "$late" -gt 0 ]; then
        printf '%s' "$((late - 1))" > "$D/after-enter-late"
      else
        cat "$D/after-enter"
        exit 0
      fi
    fi
    if [ -f "$D/devin" ]; then devin_screen "$(cat "$D/devin")"; elif [ -f "$D/pane" ]; then cat "$D/pane"; else printf '╭────╮\n│    │\n╰────╯\n'; fi
    exit 0 ;;
  list-windows)
    if [ -f "$D/windows" ]; then cat "$D/windows"; fi
    exit 0 ;;
esac
exit 0
SH
  chmod +x "$fb/tmux"
  cat > "$fb/sleep" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_FAKE_DIR/devin" ]; then exec /bin/sleep "$@"; fi
if [ -n "${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" ] \
   && [ -e "$FM_FAKE_DIR/muse-ack-pending" ]; then
  rm -f "$FM_FAKE_DIR/muse-ack-pending"
  printf 'zsh' > "$FM_FAKE_DIR/command"
  printf '%s\n' '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"terminal","terminal":"cancelled","reason":null}}}' >> "$FM_FAKE_MUSE_LOG"
fi
exit 0
SH
  chmod +x "$fb/sleep"
  # The working-directory table the absence proof reads, canned so a case never
  # depends on the machine's real processes: unrelated tmux servers and shells,
  # plus (holder-cwd present) one staged agent process holding that directory.
  cat > "$fb/lsof" <<'SH'
#!/usr/bin/env bash
D=$FM_FAKE_DIR
encode_cwd() {
  local path=$1
  path=${path//\\/\\\\}
  path=${path//$'\xc3\xa9'/\\xc3\\xa9}
  printf '%s' "$path"
}
excluded=
while [ "$#" -gt 0 ]; do
  if [ "$1" = -p ]; then excluded=${2:-}; shift; fi
  shift
done
if [ "$excluded" != "^$$" ]; then
  printf 'p%s\nn%s\n' "$$" "$(encode_cwd "$(pwd -P)")"
fi
printf 'p111\nn/\np222\nn/private/tmp\n'
[ ! -f "$D/holder-cwd" ] || printf 'p4343\nn%s\n' "$(encode_cwd "$(cat "$D/holder-cwd")")"
exit 0
SH
  chmod +x "$fb/lsof"
  cat > "$fb/ps" <<'SH'
#!/usr/bin/env bash
if [ "$*" = '-p 4343 -o comm=' ]; then printf 'claude\n'; exit 0; fi
if [ "$*" = '-p 4343 -o args=' ]; then printf 'claude --resume\n'; exit 0; fi
exec /bin/ps "$@"
SH
  chmod +x "$fb/ps"
  # The state reader exit consults only while the exit picker is showing.
  # Default: a task that is still working, so no picker is ever answered
  # unless a case writes a finished state to $FM_FAKE_DIR/crew-state.
  cat > "$fb/crew-state" <<'SH'
#!/usr/bin/env bash
if [ -f "$FM_FAKE_DIR/crew-state" ]; then cat "$FM_FAKE_DIR/crew-state"; else
  printf 'state: working · source: run-step · step: review\n'
fi
if [ -f "$FM_FAKE_DIR/crew-state-exit" ]; then exit "$(cat "$FM_FAKE_DIR/crew-state-exit")"; fi
SH
  chmod +x "$fb/crew-state"
  printf '%s\n' "$fb"
}

# new_case <name> -> echoes a case dir holding home/, fake/, and fakebin.
new_case() {
  local dir
  dir=$(mktemp -d "$TMP_ROOT/$1-XXXXXX")
  mkdir -p "$dir/home/state" "$dir/home/data" "$dir/fake"
  : > "$dir/fake/literal"
  : > "$dir/fake/keys"
  printf 'zsh' > "$dir/fake/command"
  printf 'claude' > "$dir/fake/becomes"
  make_tmux_stub "$dir" >/dev/null
  printf '%s\n' "$dir"
}

# add_task <case-dir> <id> <harness> [kind] [backend] [window]
# Builds the task's worktree (a real git worktree so the relaunch checkpoint
# has something to account for), its brief, and its state/<id>.meta.
add_task() {
  local dir=$1 id=$2 harness=$3 kind=${4:-ship} backend=${5:-tmux}
  local window=${6:-fmses:fm-$id}
  local home="$dir/home" proj="$dir/proj-$id" wt="$dir/wt-$id"
  fm_git_worktree "$proj" "$wt" "task-$id"
  mkdir -p "$home/data/$id"
  printf '# brief for %s\n' "$id" | fm_test_brief "$home/data/$id/brief.md"
  {
    echo "window=$window"
    echo "endpoint_task_id=$id"
    echo "worktree=$wt"
    echo "project=$proj"
    echo "harness=$harness"
    echo "kind=$kind"
    echo "mode=no-mistakes"
    echo "yolo=off"
    echo "model=default"
    echo "effort=default"
    [ "$backend" = tmux ] || echo "backend=$backend"
  } > "$home/state/$id.meta"
  printf '%s\n' "fm-$id" > "$dir/fake/windows"
  printf '%s' "$wt" > "$dir/fake/cwd"
}

# run_control <case-dir> <args...>: run fm-control against the case's home with
# the stubbed provider on PATH. Echoes combined output; returns its exit code.
run_control() {
  local dir=$1; shift
  env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_CREW_STATE_BIN="$dir/fakebin/crew-state" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_SETTLE_WAIT=0.05 \
    FM_CONTROL_EXIT_WAIT=0.05 FM_CONTROL_LAUNCH_WAIT=0.05 \
    FM_FAKE_MUSE_LOG="${FM_FAKE_MUSE_LOG:-}" \
    FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK="${FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK:-}" \
    FM_FAKE_INTERRUPT_STOPS_AGENT="${FM_FAKE_INTERRUPT_STOPS_AGENT:-}" \
    FM_FAKE_DEVIN_PICKER_STUCK="${FM_FAKE_DEVIN_PICKER_STUCK:-}" \
    FM_FAKE_NEVER_DIES="${FM_FAKE_NEVER_DIES:-}" \
    FM_FAKE_PICKER_STUCK="${FM_FAKE_PICKER_STUCK:-}" \
    "$CONTROL" "$@" 2>&1
}

alive_as() {  # <case-dir> <command-name>
  printf '%s' "$2" > "$1/fake/command"
}

literals() {  # <case-dir>
  cat "$1/fake/literal"
}

# Every named key EXCEPT Enter, which is submission mechanics shared with every
# text send rather than a control-plane key.
keys_sent() {  # <case-dir>
  grep -v '^Enter$' "$1/fake/keys" || true
}

# --- 1. adapter contract across every verified harness -----------------------

test_exit_types_each_harness_verified_command() {
  local dir out rc harness expected key repeat clear
  for harness in $VERIFIED_HARNESSES; do
    dir=$(new_case "exit-$harness")
    add_task "$dir" t1 "$harness"
    if [ "$harness" = cursor ]; then
      alive_as "$dir" cursor-agent
    else
      alive_as "$dir" "$harness"
    fi
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 0 "$rc" "exit on $harness should succeed"$'\n'"$out"
    IFS=$'\t' read -r expected key repeat clear <<< "$(verified_adapter_contract "$harness")"
    [ "$(literals "$dir")" = "$expected" ] \
      || fail "exit on $harness should type exactly '$expected', got: $(literals "$dir")"
    assert_contains "$out" "stopped t1 harness=$harness" "exit should report the stop for $harness"
  done
  pass "fm-control exit: every verified harness gets its own verified exit command"
}

test_interrupt_sends_each_harness_verified_key() {
  local dir out rc harness expected key repeat clear got want
  for harness in $VERIFIED_HARNESSES; do
    dir=$(new_case "int-$harness")
    add_task "$dir" t1 "$harness"
    # Devin sends its second press only onto a running turn.
    [ "$harness" != devin ] || printf running > "$dir/fake/devin"
    if [ "$harness" = cursor ]; then
      alive_as "$dir" cursor-agent
    else
      alive_as "$dir" "$harness"
    fi
    out=$(run_control "$dir" t1 interrupt); rc=$?
    expect_code 0 "$rc" "interrupt on $harness should succeed"$'\n'"$out"
    IFS=$'\t' read -r expected key repeat clear <<< "$(verified_adapter_contract "$harness")"
    want=$(for _ in $(seq 1 "$repeat"); do printf '%s\n' "$key"; done)
    [ -z "$clear" ] || want="$want"$'\n'"$clear"
    got=$(keys_sent "$dir")
    [ "$got" = "$want" ] \
      || fail "interrupt on $harness should send $repeat x $key${clear:+ then $clear}, got: $got"
    [ -z "$(literals "$dir")" ] \
      || fail "interrupt on $harness must type no text, got: $(literals "$dir")"
  done
  pass "fm-control interrupt: every verified harness gets its own verified key and repeat count"
}

devin_as() {  # <case-dir> <screen>
  alive_as "$1" devin
  printf '%s' "$2" > "$1/fake/devin"
}

# Seconds between the first two named keys sent.
first_key_gap() {  # <case-dir>
  awk 'NR == 1 { a = $1 } NR == 2 { printf "%.3f", $1 - a; exit }' "$1/fake/key-times"
}

test_devin_interrupt_invalidates_busy() {
  local dir out gap
  dir=$(new_case devin-busy)
  add_task "$dir" t1 devin
  devin_as "$dir" running
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  out=$(run_control "$dir" t1 interrupt) || fail "Devin interrupt failed: $out"
  assert_contains "$out" 'cancel=unconfirmed' 'Devin cancellation must not claim semantic confirmation'
  assert_grep 'state=unknown source=fm-interrupt' "$dir/home/state/t1.busy-state" 'cancelled Devin turn stayed busy'
  [ "$(cat "$dir/fake/devin")" = cancelled ] || fail "the second press should have cancelled the armed turn"
  gap=$(first_key_gap "$dir")
  awk -v g="$gap" 'BEGIN{exit !(g >= 0.5)}' \
    || fail "Devin's second Escape came ${gap}s after the first; under 0.5s a turn ending between them pairs into the revert picker"
  pass "fm-control Devin interrupt: second press only after the armed hint, then busy invalidated without fabricating idle"
}

# The revert-picker hazard: on an idle Devin a fast double Escape opens the
# /revert picker, where Enter reverts file changes. A turn that ended just
# before the interrupt must get exactly one Escape and keep its busy record.
test_devin_idle_interrupt_sends_one_press() {
  local dir out before
  dir=$(new_case devin-idle)
  add_task "$dir" t1 devin
  devin_as "$dir" idle
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  before=$(cat "$dir/home/state/t1.busy-state")
  out=$(run_control "$dir" t1 interrupt) || fail "an idle Devin interrupt should still deliver: $out"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "an idle Devin must receive exactly one Escape, never the pair that opens its revert picker, got: $(keys_sent "$dir")"
  assert_contains "$out" 'cancel=not-running' 'an unarmed Devin interrupt must say no running turn was cancelled'
  [ "$(cat "$dir/home/state/t1.busy-state")" = "$before" ] \
    || fail "an interrupt that cancelled nothing must not rewrite Devin's busy record"
  [ "$(cat "$dir/fake/devin")" = idle ] || fail "the idle Devin screen changed: $(cat "$dir/fake/devin")"
  pass "fm-control Devin interrupt: an idle agent gets one Escape and reports not-running"
}

test_devin_exit_after_turn_ended_types_quit_once() {
  local dir out rc
  dir=$(new_case devin-exit-race)
  add_task "$dir" t1 devin
  devin_as "$dir" idle
  "$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 >/dev/null
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a Devin whose turn already ended should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "exit on a Devin whose turn already ended must send one Escape, got: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = /quit ] || fail "exit should type /quit once, got: $(literals "$dir")"
  pass "fm-control Devin exit: a busy record whose turn already ended never opens the revert picker"
}

test_devin_interrupt_dismisses_revert_picker() {
  local dir out
  dir=$(new_case devin-picker)
  add_task "$dir" t1 devin
  devin_as "$dir" primed
  out=$(run_control "$dir" t1 interrupt) || fail "a Devin interrupt that opened the picker should close it: $out"
  assert_contains "$out" 'cancel=not-running revert-picker=dismissed' 'the dismissed picker should be reported'
  [ "$(cat "$dir/fake/devin")" = idle ] || fail "the revert picker was left open: $(cat "$dir/fake/devin")"
  [ -z "$(literals "$dir")" ] || fail "nothing may be typed into the revert picker, got: $(literals "$dir")"
  ! grep -qx Enter "$dir/fake/keys" || fail "Enter reverts in the picker and must never be sent"
  pass "fm-control Devin interrupt: a revert picker a press opened is closed with Escape, never Enter"
}

test_devin_stuck_picker_refuses_and_exit_types_nothing() {
  local dir out rc
  dir=$(new_case devin-stuck)
  add_task "$dir" t1 devin
  devin_as "$dir" primed
  out=$(FM_FAKE_DEVIN_PICKER_STUCK=1 run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "a revert picker that will not close must fail the interrupt"$'\n'"$out"
  assert_contains "$out" 'never Enter' 'the refusal should warn against Enter'
  dir=$(new_case devin-exit-picker)
  add_task "$dir" t1 devin
  devin_as "$dir" picker
  out=$(FM_FAKE_DEVIN_PICKER_STUCK=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "exit must refuse while the revert picker is open"$'\n'"$out"
  [ -z "$(literals "$dir")" ] || fail "exit typed into the revert picker: $(literals "$dir")"
  ! grep -qx Enter "$dir/fake/keys" || fail "exit pressed Enter in the revert picker"
  pass "fm-control Devin: an open revert picker refuses every typed command"
}

# A recorded harness can carry a raw launch command's basename, so the tables
# are reached through one prefix rule rather than an exact string match.
test_harness_family_resolution() {
  local pair recorded want got
  for pair in claude:claude claude-latest:claude codex:codex codex-cli:codex \
      opencode:opencode grok:grok grok-2:grok kimi:kimi cursor:cursor \
      cursor-agent:cursor muse:muse muse-bin-0.1.0:muse pi:pi \
      pi-signed:pi-signed omp:omp devin:devin; do
    recorded=${pair%%:*}
    want=${pair#*:}
    got=$(fm_control_harness_family "$recorded") \
      || fail "'$recorded' should resolve to the $want adapter"
    [ "$got" = "$want" ] || fail "'$recorded' should resolve to $want, got '$got'"
  done
  fm_control_harness_family someagent \
    && fail "an unrecognized launch command must not be guessed into an adapter family"
  fm_control_harness_family '' \
    && fail "an empty harness must not resolve to an adapter family"
  # The signed adapter is a distinct launch profile, not a pi variant.
  [ "$(fm_control_harness_family pi-signed)" != "$(fm_control_harness_family pi)" ] \
    || fail "pi-signed must not collapse into pi"
  # omp is exact: an omp* prefix would claim unrelated commands such as ompd.
  fm_control_harness_family ompd \
    && fail "ompd must not be guessed into the omp adapter"
  fm_control_harness_family comp \
    && fail "comp must not be guessed into the omp adapter"
  pass "fm-control-lib: a recorded harness resolves to its verified adapter without guessing"
}

test_prefixed_recorded_harness_reaches_each_control_verb() {
  local dir out rc
  dir=$(new_case prefixed-interrupt)
  add_task "$dir" t1 grok-2
  alive_as "$dir" grok-2
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "interrupt should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(keys_sent "$dir")" = C-c ] \
    || fail "a grok-prefixed task should receive grok's interrupt key"
  assert_contains "$out" "harness=grok" \
    "interrupt should report the verified adapter that supplied its mechanics"

  dir=$(new_case prefixed-exit)
  add_task "$dir" t1 grok-2
  alive_as "$dir" grok-2
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit should resolve a prefixed recorded harness"$'\n'"$out"
  [ "$(literals "$dir")" = /exit ] \
    || fail "a grok-prefixed task should receive grok's exit command"
  assert_contains "$out" "stopped t1 harness=grok" \
    "exit should report the verified adapter that supplied its mechanics"
  pass "fm-control: prefixed recorded harnesses reach interrupt and exit mechanics"
}

test_opencode_interrupts_twice_and_others_once() {
  # The one adapter that differs, asserted through the delivered keys rather
  # than the table, so a regression in either shows up here.
  local dir
  dir=$(new_case int-double)
  add_task "$dir" t1 opencode
  alive_as "$dir" opencode
  run_control "$dir" t1 interrupt >/dev/null
  [ "$(keys_sent "$dir" | wc -l | tr -d ' ')" = 2 ] \
    || fail "opencode should receive a double Escape"
  dir=$(new_case int-single)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  run_control "$dir" t1 interrupt >/dev/null
  [ "$(keys_sent "$dir" | wc -l | tr -d ' ')" = 1 ] \
    || fail "claude should receive a single Escape"
  pass "fm-control interrupt: opencode needs a double Escape, claude a single one"
}

test_unverified_harness_is_refused() {
  local dir out rc
  dir=$(new_case unverified)
  add_task "$dir" t1 someagent
  alive_as "$dir" someagent
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unverified harness should refuse"
  assert_contains "$out" "no verified control mechanics" "refusal should name the missing verification"
  [ -z "$(literals "$dir")" ] || fail "an unverified harness must receive no bytes"
  pass "fm-control: a harness with no verified control mechanics is refused, not guessed at"
}

# --- 2. backend capability matrix -------------------------------------------

test_backend_key_capability_matrix() {
  local backend key
  for backend in tmux herdr zellij cmux; do
    # C-u is the composer clear muse's interrupt needs; every session provider
    # but Orca normalizes it (bin/backends/*.sh).
    for key in Escape Enter C-c C-u; do
      fm_control_backend_supports_key "$backend" "$key" \
        || fail "$backend should be able to deliver $key"
    done
  done
  fm_control_backend_supports_key orca Escape \
    && fail "orca's terminal API has no Escape and must not claim it"
  fm_control_backend_supports_key orca C-u \
    && fail "orca's terminal API has no composer clear and must not claim one"
  fm_control_backend_supports_key orca C-c || fail "orca should deliver C-c"
  fm_control_backend_supports_key orca Enter || fail "orca should deliver Enter"
  pass "fm-control-lib: the backend key matrix matches each adapter's real send-key surface"
}

# A verified adapter is not automatically verified for every task kind, and the
# check has to sit on the pre-stop side of a relaunch: muse has no primary
# supervision protocol, so bin/fm-spawn.sh refuses it for a secondmate, and
# discovering that only after the running agent was stopped would strand the
# secondmate with no agent at all.
test_harness_kind_capability() {
  local harness
  for harness in $VERIFIED_HARNESSES; do
    fm_control_harness_supports_kind "$harness" ship \
      || fail "$harness should be able to run a ship task"
    fm_control_harness_supports_kind "$harness" scout \
      || fail "$harness should be able to run a scout task"
  done
  fm_control_harness_supports_kind muse secondmate \
    && fail "muse has no primary supervision protocol and must not claim a secondmate"
  for harness in claude codex opencode pi pi-signed grok kimi omp; do
    fm_control_harness_supports_kind "$harness" secondmate \
      || fail "$harness should be able to run a secondmate"
  done
  fm_control_harness_supports_kind someagent ship \
    && fail "an unverified harness must not claim any kind"
  pass "fm-control-lib: adapter capability is per task kind, not per adapter alone"
}

test_orca_refuses_an_escape_harness_interrupt() {
  local dir out rc
  dir=$(new_case orca-escape)
  add_task "$dir" t1 claude ship orca "term-1"
  # Orca records its endpoint as terminal=, which endpoint validation requires.
  {
    cat "$dir/home/state/t1.meta"
    echo "terminal=term-1"
    echo "orca_worktree_id=wt-1::/orca/wt-1"
  } > "$dir/home/state/t1.meta.new"
  sed 's|^window=.*|window=fm-t1|' "$dir/home/state/t1.meta.new" > "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "an Escape harness on orca should refuse"
  assert_contains "$out" "cannot deliver" "refusal should name the undeliverable key"
  pass "fm-control interrupt: a backend that cannot deliver the harness's key refuses instead of sending another"
}

test_unverified_state_backends_refuse_stop_verbs() {
  local dir out rc backend
  for backend in zellij cmux; do
    dir=$(new_case "nostate-$backend")
    if [ "$backend" = zellij ]; then
      add_task "$dir" t1 claude ship zellij "sess:7"
      {
        echo "zellij_session=sess"
        echo "zellij_tab_id=1"
        echo "zellij_pane_id=7"
      } >> "$dir/home/state/t1.meta"
    else
      add_task "$dir" t1 claude ship cmux "ws1:surface1"
      {
        echo "cmux_workspace_id=ws1"
        echo "cmux_surface_id=surface1"
      } >> "$dir/home/state/t1.meta"
    fi
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 1 "$rc" "exit on $backend should refuse"$'\n'"$out"
    assert_contains "$out" "no recovery-grade agent-state classifier" \
      "the $backend refusal should name the missing stop proof"
    [ -z "$(literals "$dir")" ] || fail "$backend must receive no exit command"
    out=$(run_control "$dir" t1 stay); rc=$?
    expect_code 1 "$rc" "stay on $backend should refuse"$'\n'"$out"
    assert_contains "$out" "no recovery-grade agent-state classifier" \
      "the $backend stay refusal should name the missing liveness proof"
    [ -z "$(keys_sent "$dir")" ] || fail "$backend must receive no stay key"
    out=$(run_control "$dir" t1 relaunch --note x); rc=$?
    expect_code 1 "$rc" "relaunch on $backend should refuse"$'\n'"$out"
    assert_contains "$out" "no recovery-grade agent-state classifier" \
      "the $backend relaunch refusal should name the missing stop proof"
  done
  pass "fm-control: a backend that cannot prove an agent stopped refuses exit, stay, and relaunch"
}

test_state_verified_backends_are_exactly_tmux_and_herdr() {
  fm_control_backend_state_verified tmux || fail "tmux has a recovery-grade classifier"
  fm_control_backend_state_verified herdr || fail "herdr has a recovery-grade classifier"
  local backend
  for backend in zellij orca cmux; do
    fm_control_backend_state_verified "$backend" \
      && fail "$backend has no recovery-grade classifier and must not claim one"
  done
  pass "fm-control-lib: stop-proving verbs are gated on the backends that really classify agent state"
}

# --- 3. exact-id scoping ----------------------------------------------------

test_window_label_is_refused_with_the_exact_id() {
  local dir out rc
  dir=$(new_case label)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" fm-t1 exit); rc=$?
  expect_code 1 "$rc" "a window label should refuse"
  assert_contains "$out" "pass the exact task id 't1'" "the refusal should name the exact id"
  [ -z "$(literals "$dir")" ] || fail "a refused target must receive no bytes"
  pass "fm-control: a legacy window label is refused and the exact task id is named"
}

test_explicit_endpoint_is_refused() {
  local dir out rc
  dir=$(new_case endpoint)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" "fmses:fm-t1" exit); rc=$?
  expect_code 1 "$rc" "an explicit endpoint should refuse"
  assert_contains "$out" "exact task id only" "the refusal should name the exact-id rule"
  [ -z "$(literals "$dir")" ] || fail "a refused target must receive no bytes"
  pass "fm-control: an explicit backend endpoint is never a control target"
}

test_unknown_task_is_refused() {
  local dir out rc
  dir=$(new_case unknown)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t2 exit); rc=$?
  expect_code 1 "$rc" "an unknown task should refuse"
  assert_contains "$out" "no task 't2'" "the refusal should name the missing task"
  pass "fm-control: an unrecorded task id is refused"
}

test_record_bound_to_another_task_is_refused() {
  local dir out rc
  dir=$(new_case foreign)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  sed 's/^endpoint_task_id=t1$/endpoint_task_id=other/' "$dir/home/state/t1.meta" \
    > "$dir/home/state/t1.meta.tmp"
  mv "$dir/home/state/t1.meta.tmp" "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a record bound to another task should refuse"
  assert_contains "$out" "belongs to task other" "the refusal should name the conflicting binding"
  [ -z "$(literals "$dir")" ] || fail "a foreign record must receive no bytes"
  pass "fm-control: a record whose endpoint identity names another task is refused"
}

# A remotely placed secondmate's agent runs on another host, so none of the
# postconditions this plane verifies could be read for it here. Endpoint
# validation would refuse the record anyway - `window=remote:<id>` can never
# match a local backend's shape - but it would blame malformed metadata for a
# correctly configured route, so the placement is named instead. Interrupt,
# exit, and relaunch refuse, and none reaches a local endpoint or the transport.
# Stay is the one verb delegated to the owning host, whose control plane reads
# the picker and the agent beside the endpoint.
#
# remote_secondmate_case <name> [kind]: task t1 recorded as placed on a remote
# host, a registry route to it, and an SSH stub that appends every decoded remote
# argv, one word per line and each call closed by a line of --, and replies with
# the stdout, stderr, and exit status staged under fake/.
remote_secondmate_case() {
  local name=$1 kind=${2:-secondmate} dir
  dir=$(new_case "$name")
  add_task "$dir" t1 claude "$kind"
  alive_as "$dir" claude
  {
    grep -v '^window=' "$dir/home/state/t1.meta"
    echo "window=remote:t1"
    echo "home=$dir/wt-t1"
    echo "remote_host=example.invalid"
    echo "remote_root=/srv/fm"
    echo "remote_backend=herdr"
    echo "remote_target=fm:pane-1"
  } > "$dir/home/state/t1.meta.tmp"
  mv "$dir/home/state/t1.meta.tmp" "$dir/home/state/t1.meta"
  printf -- '- t1 - remote domain (host: example.invalid; root: /srv/fm; home: /srv/t1; scope: things; projects: p; added 2026-09-03)\n' \
    > "$dir/home/data/secondmates.md"
  printf 'stayed t1 harness=claude backend=herdr endpoint=fm-remote:w1:p1 verified=picker-closed agent=alive\n' \
    > "$dir/fake/ssh-stdout"
  printf 'host-side note\n' > "$dir/fake/ssh-stderr"
  printf '0' > "$dir/fake/ssh-exit"
  cat > "$dir/fakebin/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
cat > /dev/null
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
shift 2
argv_b64=$4
{ printf '%s' "$argv_b64" | base64 --decode 2>/dev/null || printf '%s' "$argv_b64" | base64 -D; } \
  | tr '\0' '\n' >> "$FM_FAKE_DIR/ssh-argv"
printf -- '--\n' >> "$FM_FAKE_DIR/ssh-argv"
cat "$FM_FAKE_DIR/ssh-stdout"
cat "$FM_FAKE_DIR/ssh-stderr" >&2
exit "$(cat "$FM_FAKE_DIR/ssh-exit")"
SH
  chmod +x "$dir/fakebin/fake-ssh"
  printf '%s\n' "$dir"
}

test_remote_secondmate_is_refused_by_placement() {
  local dir out rc verb
  for verb in interrupt exit relaunch; do
    dir=$(remote_secondmate_case "remote-$verb")
    if [ "$verb" = relaunch ]; then
      out=$(FM_SSH_BIN="$dir/fakebin/fake-ssh" run_control "$dir" t1 "$verb" --note "x"); rc=$?
    else
      out=$(FM_SSH_BIN="$dir/fakebin/fake-ssh" run_control "$dir" t1 "$verb"); rc=$?
    fi
    expect_code 1 "$rc" "$verb on a remotely placed secondmate should refuse"
    assert_contains "$out" "remotely placed secondmate on example.invalid" \
      "the $verb refusal should name the remote placement, not blame the record"
    assert_not_contains "$out" "malformed" \
      "a correctly configured remote route must not be reported as malformed"
    [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
      || fail "$verb on a remote secondmate must reach no local endpoint"
    [ ! -e "$dir/fake/ssh-argv" ] \
      || fail "$verb on a remote secondmate must not reach the remote host"
  done
  pass "fm-control: a remotely placed secondmate is refused by placement, not by a metadata complaint"
}

test_remote_secondmate_stay_delegates_to_the_owning_host() {
  local dir out rc
  dir=$(remote_secondmate_case remote-stay)
  cp "$dir/home/state/t1.meta" "$dir/meta.before"
  out=$(FM_SSH_BIN="$dir/fakebin/fake-ssh" run_control "$dir" t1 stay); rc=$?
  expect_code 0 "$rc" "a remote stay that the host accepted should succeed"
  assert_equals "$(printf 'fm-remote-secondmate-control.sh\nstay\nt1\n--')" "$(cat "$dir/fake/ssh-argv")" \
    "stay must run exactly one host-local 'fm-remote-secondmate-control.sh stay t1'"
  assert_contains "$out" "stayed t1 harness=claude backend=herdr endpoint=fm-remote:w1:p1 verified=picker-closed agent=alive" \
    "the host's proof line must be relayed to the caller"
  assert_contains "$out" "host-side note" "the host's stderr must be relayed to the caller"
  [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
    || fail "a delegated stay must reach no local endpoint"
  cmp -s "$dir/meta.before" "$dir/home/state/t1.meta" \
    || fail "a delegated stay must not rewrite the parent's task record"

  dir=$(remote_secondmate_case remote-stay-refused)
  printf 'error: task t1 cannot positively attribute its live Herdr agent to this task; refusing lifecycle input\n' \
    > "$dir/fake/ssh-stderr"
  : > "$dir/fake/ssh-stdout"
  printf '1' > "$dir/fake/ssh-exit"
  out=$(FM_SSH_BIN="$dir/fakebin/fake-ssh" run_control "$dir" t1 stay); rc=$?
  expect_code 1 "$rc" "a host refusal must keep its exit status"
  assert_contains "$out" "cannot positively attribute its live Herdr agent" \
    "a host refusal must keep its reason"
  assert_not_contains "$out" "stayed" "a host refusal must never read as success"
  printf '255' > "$dir/fake/ssh-exit"
  out=$(FM_SSH_BIN="$dir/fakebin/fake-ssh" run_control "$dir" t1 stay); rc=$?
  expect_code 255 "$rc" "an unavailable transport must keep its exit status, not read as a stay"
  assert_not_contains "$out" "stayed" "an unavailable transport must never read as success"
  [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
    || fail "a refused delegated stay must reach no local endpoint"
  pass "fm-control: stay on a remote secondmate runs the owning host's stay and relays its output and exit status"
}

test_remote_stay_is_refused_for_a_remote_record_that_is_not_a_secondmate() {
  local dir out rc
  dir=$(remote_secondmate_case remote-stay-ship ship)
  out=$(FM_SSH_BIN="$dir/fakebin/fake-ssh" run_control "$dir" t1 stay); rc=$?
  expect_code 1 "$rc" "stay on a remote record that is not a secondmate should refuse"
  assert_contains "$out" "remotely placed secondmate on example.invalid" \
    "the refusal should name the remote placement"
  [ ! -e "$dir/fake/ssh-argv" ] || fail "stay on a non-secondmate remote record must not reach the remote host"
  [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] \
    || fail "stay on a non-secondmate remote record must reach no local endpoint"
  pass "fm-control: stay on a remote record that is not a secondmate is refused before any transport call"
}

hold_lifecycle_lock() {  # <lock-path>
  local lifecycle_lock_path=$1
  . "$ROOT/bin/fm-wake-lib.sh"
  fm_lock_try_acquire "$lifecycle_lock_path" || return 1
  sleep 30
}

test_interrupt_and_exit_lock_before_task_state_resolution() {
  local case_dir out rc verb lifecycle_lock_path holder i
  for verb in interrupt exit stay; do
    case_dir=$(new_case "locked-$verb")
    add_task "$case_dir" t1 claude
    alive_as "$case_dir" claude
    lifecycle_lock_path="$case_dir/home/state/.control-t1.lock"
    hold_lifecycle_lock "$lifecycle_lock_path" &
    holder=$!
    i=0
    while [ ! -e "$lifecycle_lock_path" ] && [ "$i" -lt 100 ]; do
      sleep 0.1
      i=$((i + 1))
    done
    [ -e "$lifecycle_lock_path" ] || fail "could not stage the lifecycle lock for $verb"
    sed 's/^endpoint_task_id=t1$/endpoint_task_id=other/' "$case_dir/home/state/t1.meta" \
      > "$case_dir/home/state/t1.meta.tmp"
    mv "$case_dir/home/state/t1.meta.tmp" "$case_dir/home/state/t1.meta"
    out=$(run_control "$case_dir" t1 "$verb"); rc=$?
    kill "$holder" 2>/dev/null || true
    wait "$holder" 2>/dev/null || true
    expect_code 1 "$rc" "$verb should refuse a held lifecycle lock"
    assert_contains "$out" "another lifecycle action is already running" \
      "$verb should serialize before reading mutable task state"
    [ -z "$(literals "$case_dir")" ] || fail "contended $verb must type no command"
    [ -z "$(keys_sent "$case_dir")" ] || fail "contended $verb must send no control key"
  done
  pass "fm-control: interrupt and exit lock before task-state resolution"
}

# --- 4. verb allowlist ------------------------------------------------------

test_verb_allowlist_is_closed() {
  local dir out rc
  dir=$(new_case verbs)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 restart); rc=$?
  expect_code 2 "$rc" "an unknown verb should be a usage error"
  assert_contains "$out" "is not a control verb" "the refusal should say so"
  assert_contains "$out" "interrupt" "the refusal should list the allowed verbs"
  out=$(run_control "$dir" t1 --key); rc=$?
  expect_code 2 "$rc" "a raw key is not a control verb"
  out=$(run_control "$dir" t1 clear); rc=$?
  expect_code 2 "$rc" "clear is not a control verb"
  out=$(run_control "$dir" t1 "please stop what you are doing"); rc=$?
  expect_code 2 "$rc" "arbitrary text is not a control verb"
  [ -z "$(literals "$dir")" ] || fail "a refused verb must send nothing"
  [ -z "$(keys_sent "$dir")" ] || fail "a refused verb must send no keys"
  pass "fm-control: the verb list is closed - no raw keys, arbitrary text, or clear verb"
}

test_resume_is_refused_with_its_reason() {
  local dir out rc
  dir=$(new_case resume)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t1 resume); rc=$?
  expect_code 2 "$rc" "resume should be refused"
  assert_contains "$out" "not deterministic across the verified adapters" \
    "the refusal should explain why resume is excluded"
  assert_contains "$out" "relaunch" "the refusal should point at the deterministic alternative"
  pass "fm-control: resume is refused with the determinism reason and the alternative"
}

test_relaunch_only_flags_are_rejected_on_other_verbs() {
  local dir out rc
  dir=$(new_case flags)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  out=$(run_control "$dir" t1 exit --harness codex); rc=$?
  expect_code 1 "$rc" "--harness should not apply to exit"
  assert_contains "$out" "apply to 'relaunch' only" "the refusal should scope the flags"
  pass "fm-control: profile and note flags belong to relaunch only"
}

# --- 5. lifecycle states ----------------------------------------------------

test_failed_exit_send_leaves_no_deliberate_exit_marker() {
  local dir out rc gen
  dir=$(new_case exit-send-fails)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(env FM_FAKE_SEND_FAILS=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "an exit whose command could not be sent should fail: $out"
  assert_contains "$out" "could not be sent" "the failure should say the exit command was not sent"
  [ ! -e "$dir/home/state/t1.control-exit" ] \
    || fail "a failed exit send left a deliberate-exit marker: $(cat "$dir/home/state/t1.control-exit")"
  pass "fm-control exit: a failed exit send leaves no deliberate-exit marker"
}

# A live Claude pane on Herdr, answered by command rather than by call order
# so the whole public exit path (agent state, busy read, composer guard) runs.
# Lifecycle input needs positive launch attribution, so the pane's foreground
# process is a real one whose kernel environment carries the task's recorded
# incarnation, exactly as a managed launch does.
make_herdr_claude_stub() {  # <case-dir>
  local fb="$1/herdrbin" gen probe_pid
  mkdir -p "$fb" "$1/fake"
  gen="probe-$$-$RANDOM"
  FM_SPAWN_GEN=$gen python3 -c 'import time; time.sleep(600)' &
  probe_pid=$!
  fm_test_record_process "$1/fake/probe-process" "$probe_pid" \
    || fail "could not record the Herdr launch probe identity"
  fm_test_track_process "$1/fake/probe-process" "time.sleep(600)"
  printf '%s' "$probe_pid" > "$1/fake/probe-pid"
  printf 'launch_proof=env-v1\nspawn_gen=%s\n' "$gen" >> "$1/home/state/t1.meta"
  cat > "$fb/herdr" <<'SH'
#!/usr/bin/env bash
set -u
D=$FM_FAKE_DIR
case "${1:-} ${2:-}" in
  'status --json') printf '{"client":{"version":"0.7.1","protocol":14},"server":{"running":true}}\n' ;;
  'pane get') printf '{"result":{"pane":{"pane_id":"%s"}}}\n' "$3" ;;
  'agent get') printf '{"result":{"agent":{"agent":"claude","agent_status":"idle"}}}\n' ;;
  'pane process-info')
    printf '{"result":{"type":"pane_process_info","process_info":{"pane_id":"%s","shell_pid":4242,"foreground_processes":[{"pid":%s,"name":"claude","argv0":"claude","cmdline":"claude"}]}}}\n' "$4" "$(cat "$D/probe-pid")" ;;
  'pane read')
    printf '%s\n' "$*" >> "$D/reads"
    [ ! -e "$D/unreadable" ] || exit 1
    case " $* " in
      *' --format ansi '*) cat "$D/screen" ;;
      *) LC_ALL=C sed $'s/\033\\[[0-9;]*m//g' "$D/screen" ;;
    esac ;;
  'pane send-text'|'pane send-keys'|'pane run')
    printf '%s\n' "$*" >> "$D/typed"
    [ ! -f "$D/screen-after-send" ] || mv "$D/screen-after-send" "$D/screen"
    [ ! -f "$D/unreadable-after-send" ] || mv "$D/unreadable-after-send" "$D/unreadable" ;;
esac
exit 0
SH
  chmod +x "$fb/herdr"
}

# Real Claude 2.1.285 draws a recognized slash command a human left typed in
# RGB(51,102,255). The pre-send guard must see that draft and refuse by name;
# reading it as ghost text let exit reach the submit path and fail there with
# the generic transport error.
test_herdr_exit_refuses_a_colored_claude_draft_before_typing() {
  local dir out rc rule='────────────────────────'
  dir=$(new_case herdr-colored-draft)
  add_task "$dir" t1 claude ship herdr fmlab:w1:p2
  printf 'herdr_session=fmlab\nherdr_workspace_id=w1\nherdr_tab_id=w1:t2\nherdr_pane_id=w1:p2\n' \
    >> "$dir/home/state/t1.meta"
  make_herdr_claude_stub "$dir"
  printf '%s\n\xe2\x9d\xaf \033[38;2;51;102;255m/compact\033[0m\n%s\n' "$rule" "$rule" > "$dir/fake/screen"
  out=$(env PATH="$dir/herdrbin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "an exit into a colored Claude draft should refuse: $out"
  assert_contains "$out" "composer visibly holds pending text" \
    "the refusal should name the pending draft, not a transport failure"
  [ ! -e "$dir/home/state/t1.control-exit" ] \
    || fail "a refused exit left a deliberate-exit marker: $(cat "$dir/home/state/t1.control-exit")"
  [ ! -s "$dir/fake/typed" ] \
    || fail "a refused exit typed into the pane: $(cat "$dir/fake/typed")"
  pass "fm-control exit on herdr: a colored Claude draft refuses by name with no marker and nothing typed"
}

# A human types into an empty Claude composer while the typed /exit is being
# proven. Enter is never pressed, so the exit is known not to have been sent:
# it refuses at once, drops the deliberate-exit marker, and leaves the
# human's text alone.
test_herdr_exit_foreign_text_during_proof_is_a_known_send_failure() {
  local dir out rc reads rule='────────────────────────'
  dir=$(new_case herdr-foreign-proof)
  add_task "$dir" t1 claude ship herdr fmlab:w1:p2
  printf 'herdr_session=fmlab\nherdr_workspace_id=w1\nherdr_tab_id=w1:t2\nherdr_pane_id=w1:p2\n' \
    >> "$dir/home/state/t1.meta"
  make_herdr_claude_stub "$dir"
  printf '%s\n\xe2\x9d\xaf\xc2\xa0\n%s\n' "$rule" "$rule" > "$dir/fake/screen"
  printf '%s\n\xe2\x9d\xaf /exit keep my note\n%s\n' "$rule" "$rule" > "$dir/fake/screen-after-send"
  out=$(env PATH="$dir/herdrbin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "an exit whose proof met foreign text should fail: $out"
  assert_contains "$out" "could not be sent" "the refusal should say the exit command was not sent"
  [ ! -e "$dir/home/state/t1.control-exit" ] \
    || fail "a known send failure left a deliberate-exit marker: $(cat "$dir/home/state/t1.control-exit")"
  assert_no_grep 'enter' "$dir/fake/typed" "foreign text in the composer must not be submitted"
  assert_no_grep 'ctrl+u' "$dir/fake/typed" "a human's text must never be cleared"
  reads=$(grep -c -- '--format ansi' "$dir/fake/reads")
  [ "$reads" -eq 4 ] || fail "foreign text is refused on the first proof read (guard, picker check, pre-send, proof); saw $reads styled reads"
  pass "fm-control exit on herdr: foreign text during the payload proof is a known send failure with no marker, Enter or clear"
}

test_herdr_exit_unproven_timeout_removes_marker_without_clearing() {
  local dir out rc kind draft rule='────────────────────────'
  for kind in prefix unreadable; do
    dir=$(new_case "herdr-timeout-$kind")
    add_task "$dir" t1 claude ship herdr fmlab:w1:p2
    printf 'herdr_session=fmlab\nherdr_workspace_id=w1\nherdr_tab_id=w1:t2\nherdr_pane_id=w1:p2\n' \
      >> "$dir/home/state/t1.meta"
    make_herdr_claude_stub "$dir"
    printf '%s\n\xe2\x9d\xaf\xc2\xa0\n%s\n' "$rule" "$rule" > "$dir/fake/screen"
    draft=/ex
    if [ "$kind" = unreadable ]; then
      draft='keep my note'
      : > "$dir/fake/unreadable-after-send"
    fi
    printf '%s\n\xe2\x9d\xaf %s\n%s\n' "$rule" "$draft" "$rule" > "$dir/fake/screen-after-send"
    cp "$dir/fake/screen-after-send" "$dir/fake/expected-screen"
    out=$(env PATH="$dir/herdrbin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
      FM_BACKEND_HERDR_PROOF_WAIT=0 FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
      "$CONTROL" t1 exit 2>&1); rc=$?
    expect_code 1 "$rc" "an exit with an unproven $kind timeout should fail: $out"
    assert_contains "$out" "could not be sent" "the $kind timeout must report known non-delivery"
    [ ! -e "$dir/home/state/t1.control-exit" ] \
      || fail "the $kind timeout left a deliberate-exit marker"
    assert_no_grep 'send-keys' "$dir/fake/typed" "the $kind timeout must not clear or submit text"
    assert_grep ' /exit ' "$dir/fake/typed" "the exit must reach payload proof from an empty composer"
    cmp -s "$dir/fake/screen" "$dir/fake/expected-screen" \
      || fail "the $kind timeout changed the unproven draft"
  done
  pass "fm-control exit on herdr: unproven prefix and unreadable timeouts remove the marker and preserve text without keys"
}

test_already_stopped_exit_is_idempotent() {
  local dir out rc
  dir=$(new_case idempotent)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an already-stopped agent should succeed"
  assert_contains "$out" "already-stopped t1" "the outcome should say it was already stopped"
  [ -z "$(literals "$dir")" ] || fail "an already-stopped agent must not be sent an exit command"
  pass "fm-control exit: an already-stopped agent is idempotent success with no bytes sent"
}

test_missing_tmux_endpoint_is_proven_gone_for_the_recorded_task() {
  local dir out rc
  dir=$(new_case 'gone-café\lane')
  add_task "$dir" t1 claude
  : > "$dir/fake/windows"
  mkdir -p "$dir/wt-t1/sub"
  out=$(cd "$dir/wt-t1/sub" && run_control "$dir" t1 exit); rc=$?
  # The recorded window is absent from its session's inventory and no agent
  # holds the task's worktree, so the endpoint is proven gone even though
  # unrelated tmux servers keep running (the canned lsof lists some).
  expect_code 0 "$rc" "a destroyed tmux endpoint must be provable: $out"
  assert_contains "$out" "endpoint-gone t1" "exit should report the proven absence"
  [ -z "$(literals "$dir")" ] || fail "nothing may be sent into an endpoint that does not exist"
  pass "fm-control exit: a tmux endpoint gone for the recorded task is proven despite unrelated servers"
}

test_missing_tmux_endpoint_refuses_while_an_agent_holds_the_worktree() {
  local dir real shape out rc
  for shape in logical-root logical-child physical-root physical-child; do
    real=$(new_case "gone-held-$shape-café\\lane")
    dir="$real-alias"
    ln -s "$real" "$dir"
    add_task "$dir" t1 claude
    : > "$dir/fake/windows"
    case "$shape" in
      logical-root) cp "$dir/fake/cwd" "$dir/fake/holder-cwd" ;;
      logical-child) printf '%s/sub' "$(cat "$dir/fake/cwd")" > "$dir/fake/holder-cwd" ;;
      physical-root) printf '%s/wt-t1' "$real" > "$dir/fake/holder-cwd" ;;
      physical-child) printf '%s/wt-t1/sub' "$real" > "$dir/fake/holder-cwd" ;;
    esac
    out=$(run_control "$dir" t1 exit); rc=$?
    expect_code 1 "$rc" "a tmux endpoint with a $shape holder must refuse"
    assert_not_contains "$out" "endpoint-gone" "exit must not report a stop it could not prove"
    [ -z "$(literals "$dir")" ] || fail "nothing may be sent into an endpoint exit cannot trust"
  done
  pass "fm-control exit: escaped logical and physical worktree holders refuse instead of claiming a stop"
}

test_interrupt_refuses_when_no_agent_runs() {
  local dir out rc
  dir=$(new_case nointerrupt)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "interrupting a stopped agent should refuse"
  assert_contains "$out" "nothing to interrupt" "the refusal should say there is no agent"
  [ -z "$(keys_sent "$dir")" ] || fail "no key should reach a stopped agent"
  pass "fm-control interrupt: refuses when no agent is running rather than keying a shell"
}

test_ambiguous_endpoint_refuses() {
  local dir out rc
  dir=$(new_case ambiguous)
  add_task "$dir" t1 claude
  alive_as "$dir" some-unrelated-process
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unattributed endpoint should refuse"
  assert_contains "$out" "positively classified" "the refusal should name the missing attribution"
  [ -z "$(literals "$dir")" ] || fail "an unattributed endpoint must receive no bytes"
  pass "fm-control exit: an endpoint whose process cannot be attributed refuses"
}

test_busy_agent_is_interrupted_before_the_exit_command() {
  local dir out rc
  dir=$(new_case busy)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  # Arm the semantic busy contract and record a busy turn, exactly as the
  # harness's own lifecycle hook would.
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a busy agent should succeed"$'\n'"$out"
  [ "$(keys_sent "$dir")" = "Escape" ] \
    || fail "a busy agent should be interrupted once before its exit command, got: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should follow the interrupt"
  pass "fm-control exit: a busy agent receives interrupt delivery before the exit command"
}

test_omp_measurement_exit_requires_unchanged_idle_generation() {
  local dir state gen out rc
  dir=$(new_case idle-gen)
  add_task "$dir" t1 omp scout
  alive_as "$dir" omp
  state="$dir/home/state"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$state/t1.meta"

  out=$(run_control "$dir" t1 exit --require-idle-gen "$gen"); rc=$?
  expect_code 1 "$rc" "a busy measured worker must not be interrupted"
  assert_contains "$out" 'no verified idle record' "busy refusal must explain the missing idle proof"
  [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] || fail 'busy measurement received lifecycle input'
  assert_absent "$state/t1.control-exit" 'busy refusal must not mark deliberate exit'

  "$ROOT/bin/fm-busy-event.sh" apply "$state" t1 idle --gen "$gen" --source omp-ext --event agent-end \
    || fail 'could not record the fixture OMP idle event'
  out=$(run_control "$dir" t1 exit --require-idle-gen wrong-generation); rc=$?
  expect_code 1 "$rc" "a different generation's idle cannot authorize a stop"
  assert_contains "$out" 'no verified idle record' "wrong generation refusal must name the idle proof"
  cp "$state/t1.busy-state" "$dir/fake/idle-original"
  "$ROOT/bin/fm-busy-event.sh" apply "$state" t1 busy --gen "$gen" --source omp-ext --event agent-start \
    || fail 'could not record a new fixture turn'
  cp "$state/t1.busy-state" "$dir/fake/busy-on-capture"
  cp "$dir/fake/idle-original" "$state/t1.busy-state"
  out=$(run_control "$dir" t1 exit --require-idle-gen "$gen"); rc=$?
  expect_code 1 "$rc" "an intervening turn must invalidate the idle receipt"
  assert_contains "$out" 'proof changed during exit preparation' "late busy refusal must explain the changed proof"
  [ -z "$(literals "$dir")" ] && [ -z "$(keys_sent "$dir")" ] || fail 'late busy measurement received lifecycle input'
  assert_absent "$state/t1.control-exit" 'late busy refusal must not mark deliberate exit'

  dir=$(new_case idle-gen-clean)
  add_task "$dir" t1 omp scout
  alive_as "$dir" omp
  state="$dir/home/state"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$state" t1 --state idle --source omp-ext --event agent-end)
  printf 'busy_gen=%s\n' "$gen" >> "$state/t1.meta"
  out=$(run_control "$dir" t1 exit --require-idle-gen "$gen"); rc=$?
  expect_code 0 "$rc" "a generation-bound idle worker should exit normally: $out"
  [ "$(literals "$dir")" = /quit ] && [ -z "$(keys_sent "$dir")" ] \
    || fail 'guarded idle exit should send only the ordinary quit command'
  pass 'fm-control guarded OMP exit: refuses busy, changed and wrong-generation evidence without interrupting'
}

exit_picker_screen() {
  printf '%s\n' \
    'Background work is running' \
    '❯ 1. Exit and stop tasks' \
    'The following will stop when you exit:' \
    'shell · sleep 300' \
    '  2. Move to background and exit' \
    '  3. Stay' \
    'Enter to confirm · Esc to cancel'
}

test_exit_refuses_an_open_background_picker() {
  local dir out rc
  dir=$(new_case open-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/pane"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an open exit picker should refuse"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_not_contains "$out" "Esc" "the refusal must not name a dismissal key"
  [ ! -s "$dir/fake/literal" ] || fail "an open picker must not be typed into"
  [ ! -s "$dir/fake/keys" ] || fail "an open picker must receive no keys"
  pass "fm-control exit: an already-open background-task picker is not typed into"
}

test_exit_refuses_the_confirming_enter() {
  local dir out rc enters
  dir=$(new_case confirm-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/after-enter"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CREW_STATE_BIN="$dir/fakebin/crew-state" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "the confirming Enter should refuse"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_not_contains "$out" "Esc" "the refusal must not name a dismissal key"
  [ "$(literals "$dir")" = /exit ] || fail "the exit command should still be typed, got '$(literals "$dir")'"
  enters=$(grep -c '^Enter$' "$dir/fake/keys" || true)
  [ "$enters" -eq 1 ] || fail "only the submitting Enter should be sent, got $enters"
  pass "fm-control exit: the Enter that opens the background-task picker is not followed by a confirming Enter"
}

# The submit reads a cleared composer before the picker renders, so it reports
# delivery and no read inside it sees the picker. Exit's own read after the
# stop wait times out must still name the dialog.
test_exit_names_a_picker_that_renders_after_the_submit() {
  local dir out rc enters
  dir=$(new_case late-picker)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  exit_picker_screen > "$dir/fake/after-enter"
  printf '1' > "$dir/fake/after-enter-late"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CREW_STATE_BIN="$dir/fakebin/crew-state" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "a picker that renders after the submit should refuse"$'\n'"$out"
  [ "$(cat "$dir/fake/after-enter-late")" = 0 ] \
    || fail "the submit should have read the ordinary pane once after Enter"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_not_contains "$out" "did not stop within" \
    "a recognised picker must not fall back to the generic timeout message"
  enters=$(grep -c '^Enter$' "$dir/fake/keys" || true)
  [ "$enters" -eq 1 ] || fail "only the submitting Enter should be sent, got $enters"
  pass "fm-control exit: a picker that renders after the submit returned is named when the stop wait times out"
}

# --- the exit picker: answered for a finished task, closed with Stay ---------

# arm_busy_gen <case-dir> [state] [source]: arm t1's busy record, idle from
# fm-spawn unless named, and echo its generation. The exit marker binds to that
# incarnation, and a picker is answered only when the record reads idle.
arm_busy_gen() {  # <case-dir> [state] [source]
  local dir=$1 gen meta
  meta="$dir/home/state/t1.meta"
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state "${2:-idle}" --source "${3:-fm-spawn}" --event seed)
  { grep -v '^busy_gen=' "$meta" || true; printf 'busy_gen=%s\n' "$gen"; } > "$meta.new"
  mv "$meta.new" "$meta"
  printf '%s\n' "$gen"
}

# A case whose pane runs the picker model: /exit, then its submitting Enter,
# opens the recognised picker and the fake agent stays up until a key answers
# it. <state-line> is what the state reader reports, "-" for its default
# (a task that is still working). The task's busy record is armed idle.
picker_case() {  # <name> <state-line|-> [kind]
  local dir
  dir=$(new_case "$1")
  add_task "$dir" t1 claude "${3:-ship}"
  alive_as "$dir" claude
  arm_busy_gen "$dir" >/dev/null
  exit_picker_screen > "$dir/fake/picker-screen"
  printf 'closed' > "$dir/fake/picker"
  [ "$2" = - ] || printf '%s\n' "$2" > "$dir/fake/crew-state"
  printf '%s\n' "$dir"
}

test_exit_answers_a_finished_tasks_picker() {
  local dir out rc kind
  for kind in ship scout; do
    dir=$(picker_case "answer-$kind" "state: done · source: run-step · run: r1" "$kind")
    out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
    expect_code 0 "$rc" "a finished $kind parked on the picker should exit"$'\n'"$out"
    assert_contains "$out" "stopped t1 harness=claude" "exit should report the verified stop"
    assert_contains "$out" 'chose "Exit and stop tasks"' "exit should say which row it chose"
    [ "$(literals "$dir")" = /exit ] || fail "only /exit may be typed, got: $(literals "$dir")"
    [ "$(cat "$dir/fake/keys")" = $'Enter\nEnter' ] \
      || fail "a finished task takes the submitting Enter and one confirming Enter, got: $(tr '\n' ' ' < "$dir/fake/keys")"
    [ "$(cat "$dir/fake/command")" = zsh ] || fail "the agent should have stopped"
  done
  pass "fm-control exit: a finished claude ship or scout parked on the picker is stopped through Exit and stop tasks and verified"
}

test_exit_leaves_a_live_tasks_picker_alone() {
  local dir out rc line
  while IFS= read -r line; do
    dir=$(picker_case live-picker "$line")
    out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
    expect_code 1 "$rc" "'$line' is not finished, so the picker must refuse"$'\n'"$out"
    assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
      "the refusal should name the dialog for '$line'"
    assert_contains "$out" "fm-control t1 stay" "the refusal should name the supported way to close it"
    assert_not_contains "$out" "Esc" "the refusal must not name a dismissal key"
    [ "$(cat "$dir/fake/keys")" = Enter ] \
      || fail "only the submitting Enter may be sent for '$line', got: $(tr '\n' ' ' < "$dir/fake/keys")"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused exit must leave the agent running"
    [ "$(cat "$dir/fake/picker")" = open ] || fail "a refused exit must leave the picker as it was"
  done <<'EOF'
state: working · source: run-step · step: review
state: parked · source: run-step · gate: review
state: failed · source: run-step · run: r1
state: blocked · source: status-log · blocked: needs a credential
state: paused · source: status-log · waiting on CI
state: unknown · source: none · no metadata for t1
EOF
  pass "fm-control exit: a task whose own state is not done keeps the picker refusal"
}

test_exit_refuses_completion_output_from_a_failed_state_command() {
  local dir out rc
  dir=$(picker_case failed-done-state 'state: done · source: run-step · run: r1')
  printf '7\n' > "$dir/fake/crew-state-exit"
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "completion output from a failed command is not proof of done"$'\n'"$out"
  assert_contains "$out" "its current state could not be read" "the refusal should name the failed read"
  [ "$(cat "$dir/fake/keys")" = Enter ] || fail "a failed read must not send the confirming Enter"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a failed read must leave the agent running"
  [ "$(cat "$dir/fake/picker")" = open ] || fail "a failed read must leave the picker open"
  pass "fm-control exit: completion output from a failed state command keeps the picker refusal"
}

test_exit_refuses_the_picker_when_the_state_cannot_be_read() {
  local dir out rc
  dir=$(picker_case unreadable-state '')
  : > "$dir/fake/crew-state"
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unreadable state is not proof of a finished task"$'\n'"$out"
  assert_contains "$out" "its current state could not be read" "the refusal should say why"
  [ "$(cat "$dir/fake/keys")" = Enter ] || fail "only the submitting Enter may be sent"
  pass "fm-control exit: an unreadable task state keeps the picker refusal"
}

test_exit_refuses_the_picker_for_a_finished_task_with_an_active_turn() {
  local dir out rc
  dir=$(picker_case busy-finished 'state: done · source: run-step · run: r1')
  arm_busy_gen "$dir" busy >/dev/null
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a done task whose busy record shows a turn is still working"$'\n'"$out"
  assert_contains "$out" "its busy record reads 'busy fm-spawn', not idle" "the refusal should say why"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused exit must leave the agent running"
  [ "$(cat "$dir/fake/picker")" = open ] || fail "a refused exit must leave the picker as it was"
  pass "fm-control exit: a finished task whose busy record shows an active turn keeps the picker refusal"
}

test_exit_refuses_the_picker_when_the_busy_record_is_unknown() {
  local dir out rc shape reason
  for shape in no-record malformed gen-mismatch source-mismatch; do
    dir=$(picker_case "unknown-busy-$shape" 'state: done · source: run-step · run: r1')
    case "$shape" in
      no-record)
        reason=missing
        rm -f "$dir/home/state/t1.busy-state" "$dir/home/state/t1.busy-gen"
        ;;
      malformed)
        reason=malformed
        printf 'not a busy record\n' > "$dir/home/state/t1.busy-state"
        ;;
      gen-mismatch)
        reason='gen-mismatch'
        printf 'another-incarnation\n' > "$dir/home/state/t1.busy-gen"
        ;;
      source-mismatch)
        reason='source-mismatch'
        arm_busy_gen "$dir" idle not-a-claude-source >/dev/null
        ;;
    esac
    out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
    expect_code 1 "$rc" "a done task whose busy record reads unknown ($shape) must not be answered"$'\n'"$out"
    assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
      "the $shape refusal should name the dialog"
    assert_contains "$out" "its busy record reads 'unknown $reason', not idle" \
      "the $shape refusal should say why"
    assert_not_contains "$out" 'chose "Exit and stop tasks"' "no answer may be reported for $shape"
    [ "$(cat "$dir/fake/keys")" = Enter ] \
      || fail "only the submitting Enter may be sent for $shape, got: $(tr '\n' ' ' < "$dir/fake/keys")"
    [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused exit must leave the agent running"
    [ "$(cat "$dir/fake/picker")" = open ] || fail "a refused exit must leave the picker as it was"
  done
  pass "fm-control exit: a finished task whose busy record is unknown, however it came to be, keeps the picker refusal"
}

# queue_steer <case-dir> <text>: enqueue one steer for t1 through the inbox
# library's own writer and echo the record path.
queue_steer() {  # <case-dir> <text>
  # shellcheck disable=SC2016 # The child shell expands its own positional parameters.
  env FM_HOME="$1/home" FM_STATE_OVERRIDE="$1/home/state" \
    bash -c '. "$1"; fm_task_inbox_write "$2" t1 "$3"' _ \
    "$ROOT/bin/fm-task-inbox-lib.sh" "$1/home/state" "$2"
}

test_exit_refuses_the_picker_while_steering_is_unread() {
  local dir out rc first
  dir=$(picker_case unread-steering 'state: done · source: run-step · run: r1')
  first=$(queue_steer "$dir" "check the second table")
  queue_steer "$dir" "then rerun the audit" >/dev/null
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a finished task with unread steering must not be stopped"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_contains "$out" "unread steering (${first##*/})" "the refusal should name the oldest unread steer"
  assert_contains "$out" "fm-control t1 stay" "the refusal should name the supported way to close the picker"
  assert_not_contains "$out" 'chose "Exit and stop tasks"' "no answer may be reported"
  [ "$(cat "$dir/fake/keys")" = Enter ] \
    || fail "only the submitting Enter may be sent, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused exit must leave the agent running"
  [ "$(cat "$dir/fake/picker")" = open ] || fail "a refused exit must leave the picker as it was"
  [ -f "$first" ] || fail "the unread steering must stay in the inbox"
  pass "fm-control exit: a finished task with unread steering keeps the picker refusal and names stay"
}

test_exit_answers_the_picker_once_the_steering_is_handled() {
  local dir out rc rec
  dir=$(picker_case handled-steering 'state: done · source: run-step · run: r1')
  rec=$(queue_steer "$dir" "check the second table")
  mv "$rec" "$dir/home/state/t1.inbox/handled/"
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "a finished task whose steering is acknowledged should exit"$'\n'"$out"
  assert_contains "$out" 'chose "Exit and stop tasks"' "exit should say which row it chose"
  [ "$(cat "$dir/fake/keys")" = $'Enter\nEnter' ] \
    || fail "a finished task takes the submitting Enter and one confirming Enter, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  [ "$(cat "$dir/fake/command")" = zsh ] || fail "the agent should have stopped"
  pass "fm-control exit: a finished task whose steering is acknowledged is still stopped through the picker"
}

test_exit_leaves_an_open_picker_alone_while_steering_is_unread() {
  local dir out rc first
  dir=$(picker_case open-unread-steering 'state: done · source: run-step · run: r1')
  printf 'open' > "$dir/fake/picker"
  first=$(queue_steer "$dir" "check the second table")
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an already-open picker with unread steering must refuse"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_contains "$out" "unread steering (${first##*/})" "the refusal should name the unread steer"
  assert_contains "$out" "fm-control t1 stay" "the refusal should name the supported way to close the picker"
  [ ! -s "$dir/fake/keys" ] || fail "the picker must receive no key, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  [ ! -s "$dir/fake/literal" ] || fail "the picker must be typed nothing"
  [ "$(cat "$dir/fake/picker")" = open ] || fail "the picker must be left as it was"
  pass "fm-control exit: an already-open picker is not closed or answered while steering is unread"
}

test_exit_does_not_answer_a_picker_on_an_unclassified_endpoint() {
  local dir out rc shape
  for shape in ambiguous unreadable; do
    dir=$(picker_case "unclassified-$shape" 'state: done · source: run-step · run: r1')
    case "$shape" in
      ambiguous) printf 'node' > "$dir/fake/command-after-enter" ;;
      unreadable) : > "$dir/fake/command-after-enter" ;;
    esac
    out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
    expect_code 1 "$rc" "a finished task's picker on a $shape endpoint must refuse"$'\n'"$out"
    assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
      "the $shape refusal should name the dialog"
    assert_contains "$out" "$shape' rather than a positively classified live agent" \
      "the $shape refusal should name the endpoint read"
    assert_not_contains "$out" 'chose "Exit and stop tasks"' "no answer may be reported for a $shape endpoint"
    [ "$(cat "$dir/fake/keys")" = Enter ] \
      || fail "only the submitting Enter may be sent on a $shape endpoint, got: $(tr '\n' ' ' < "$dir/fake/keys")"
    [ "$(cat "$dir/fake/picker")" = open ] || fail "a refused exit must leave the picker as it was"
  done
  pass "fm-control exit: a finished task's picker is not answered while the endpoint reads ambiguous or unreadable"
}

test_exit_does_not_answer_a_late_picker_on_an_unclassified_endpoint() {
  local dir out rc
  dir=$(new_case late-unclassified)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  arm_busy_gen "$dir" >/dev/null
  printf '%s\n' 'state: done · source: run-step · run: r1' > "$dir/fake/crew-state"
  exit_picker_screen > "$dir/fake/after-enter"
  printf '1' > "$dir/fake/after-enter-late"
  printf 'node' > "$dir/fake/command-after-enter"
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a picker found after the stop wait on an ambiguous endpoint must refuse"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "the refusal should name the dialog"
  assert_contains "$out" "'ambiguous' rather than a positively classified live agent" \
    "the refusal should name the endpoint read"
  [ "$(cat "$dir/fake/keys")" = Enter ] \
    || fail "only the submitting Enter may be sent, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  pass "fm-control exit: a picker found after the stop wait is not answered while the endpoint reads ambiguous"
}

test_exit_never_answers_a_secondmates_picker() {
  local dir out rc
  dir=$(picker_case secondmate-picker 'state: done · source: status-log' secondmate)
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a persistent secondmate is never finished"$'\n'"$out"
  assert_contains "$out" "a secondmate is never finished" "the refusal should say why"
  [ "$(cat "$dir/fake/keys")" = Enter ] || fail "only the submitting Enter may be sent"
  pass "fm-control exit: a secondmate's picker is never answered, whatever its state reads"
}

test_exit_does_not_answer_the_picker_for_another_harness() {
  local dir out rc
  # opencode also exits with /exit, so the picker model reaches it unchanged.
  dir=$(new_case other-harness-picker)
  add_task "$dir" t1 opencode
  alive_as "$dir" opencode
  exit_picker_screen > "$dir/fake/picker-screen"
  printf 'closed' > "$dir/fake/picker"
  printf '%s\n' 'state: done · source: run-step · run: r1' > "$dir/fake/crew-state"
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "only the Claude adapter has a recognised picker answer"$'\n'"$out"
  [ "$(cat "$dir/fake/keys")" = Enter ] || fail "only the submitting Enter may be sent"
  pass "fm-control exit: no other adapter's picker is answered"
}

test_exit_closes_an_already_open_picker_for_a_finished_task() {
  local dir out rc
  dir=$(picker_case open-finished 'state: done · source: run-step · run: r1')
  printf 'open' > "$dir/fake/picker"
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "a finished task already parked on the picker should exit"$'\n'"$out"
  assert_contains "$out" "stopped t1 harness=claude" "exit should report the verified stop"
  assert_contains "$out" "closed it with Stay and read the composer again" \
    "exit should say it closed the picker first"
  [ "$(cat "$dir/fake/keys")" = $'Escape\nEnter\nEnter' ] \
    || fail "the picker takes Stay, then the exit takes its own Enter and the confirming Enter, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  [ "$(literals "$dir")" = /exit ] || fail "only /exit may be typed, got: $(literals "$dir")"
  pass "fm-control exit: a picker already open for a finished task is closed with Stay, the composer is proven empty, then the exit completes"
}

test_exit_keeps_text_the_open_picker_was_hiding() {
  local dir out rc
  dir=$(picker_case hidden-draft 'state: done · source: run-step · run: r1')
  printf 'open' > "$dir/fake/picker"
  printf '%s\n' '╭────────────────────╮' '│ half-typed note    │' '╰────────────────────╯' > "$dir/fake/pane"
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "text the picker was hiding must refuse the exit"$'\n'"$out"
  assert_contains "$out" "composer visibly holds pending text" "the refusal should name the pending text"
  [ "$(cat "$dir/fake/keys")" = Escape ] || fail "only Stay may be sent, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  [ ! -s "$dir/fake/literal" ] || fail "nothing may be typed over the hidden draft"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the agent must keep running"
  pass "fm-control exit: a draft the open picker was hiding is preserved and refuses the exit"
}

test_exit_keeps_an_already_open_picker_for_a_live_task() {
  local dir out rc
  dir=$(picker_case open-live -)
  printf 'open' > "$dir/fake/picker"
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a live task's open picker must refuse"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" "the refusal should name the dialog"
  [ ! -s "$dir/fake/keys" ] || fail "a live task's picker must receive no key, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  [ ! -s "$dir/fake/literal" ] || fail "a live task's picker must be typed nothing"
  [ "$(cat "$dir/fake/picker")" = open ] || fail "the picker must be left as it was"
  pass "fm-control exit: a live task's already-open picker is neither closed nor answered"
}

test_exit_never_answers_an_unrecognised_dialog() {
  local dir out rc
  dir=$(picker_case other-dialog 'state: done · source: run-step · run: r1')
  printf '%s\n' \
    'Allow external CLAUDE.md file imports?' \
    '  This project is using external files.' \
    '❯ 1. Yes, allow external imports' \
    '  2. No, disable external imports' \
    'Enter to confirm · Esc to cancel' > "$dir/fake/pane"
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "an unrecognised dialog must never be answered"$'\n'"$out"
  assert_not_contains "$out" 'chose "Exit and stop tasks"' "no dialog may be answered here"
  assert_not_contains "$out" "closed it with Stay" "no dialog may be answered here"
  [ ! -s "$dir/fake/keys" ] || fail "an unrecognised dialog must receive no key, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  [ ! -s "$dir/fake/literal" ] || fail "an unrecognised dialog must be typed nothing"
  pass "fm-control exit: a dialog the control plane does not recognise receives no key and no text"
}

test_relaunch_never_answers_the_picker() {
  local dir out rc
  dir=$(picker_case relaunch-picker 'state: done · source: run-step · run: r1')
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 relaunch --note "picker probe"); rc=$?
  expect_code 1 "$rc" "relaunch must not answer the picker"$'\n'"$out"
  assert_contains "$out" "blocked on a prompt: Claude background-task exit picker" \
    "relaunch should name the dialog"
  assert_contains "$out" "relaunch never answers it" "relaunch should say it never answers the picker"
  [ "$(cat "$dir/fake/keys")" = Enter ] \
    || fail "only the submitting Enter may be sent, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "a refused relaunch must leave the agent running"
  pass "fm-control relaunch: its own stop never answers the exit picker"
}

test_stay_closes_the_picker_and_leaves_the_agent_running() {
  local dir out rc
  dir=$(picker_case stay-live -)
  printf 'open' > "$dir/fake/picker"
  out=$(run_control "$dir" t1 stay); rc=$?
  expect_code 0 "$rc" "stay on the recognised picker should succeed"$'\n'"$out"
  assert_contains "$out" "stayed t1 harness=claude" "stay should report the outcome"
  assert_contains "$out" "verified=picker-closed agent=alive" "stay should report what it verified"
  [ "$(cat "$dir/fake/keys")" = Escape ] || fail "stay sends exactly one Escape, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  [ ! -s "$dir/fake/literal" ] || fail "stay types no text"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the agent must still be running"
  [ "$(cat "$dir/fake/picker")" = closed ] || fail "the picker should be closed"
  pass "fm-control stay: one Escape closes the recognised picker and the agent keeps running"
}

test_stay_sends_nothing_on_any_other_screen() {
  local dir out rc shape
  for shape in composer unrecognised quoted; do
    dir=$(new_case "stay-$shape")
    add_task "$dir" t1 claude
    alive_as "$dir" claude
    case "$shape" in
      composer) : ;;
      unrecognised)
        printf '%s\n' \
          'Do you trust the files in this folder?' \
          '❯ 1. Yes, proceed' \
          '  2. No, exit' \
          'Enter to confirm · Esc to cancel' > "$dir/fake/pane"
        ;;
      quoted)
        {
          exit_picker_screen
          printf '%s\n' '' '╭────╮' '│    │' '╰────╯'
        } > "$dir/fake/pane"
        ;;
    esac
    out=$(run_control "$dir" t1 stay); rc=$?
    expect_code 1 "$rc" "stay on a $shape screen must refuse"$'\n'"$out"
    assert_contains "$out" "does not show the recognised Claude background-task exit picker" \
      "the $shape refusal should say why"
    [ ! -s "$dir/fake/keys" ] || fail "stay on a $shape screen must send no key"
    [ ! -s "$dir/fake/literal" ] || fail "stay on a $shape screen must type nothing"
  done
  pass "fm-control stay: a screen that is not exactly the recognised picker receives no key"
}

test_stay_reports_a_picker_that_did_not_close() {
  local dir out rc
  dir=$(picker_case stay-stuck -)
  printf 'open' > "$dir/fake/picker"
  out=$(FM_FAKE_PICKER_STUCK=1 run_control "$dir" t1 stay); rc=$?
  expect_code 1 "$rc" "a picker that did not close must not be reported as closed"$'\n'"$out"
  assert_contains "$out" "still shows the exit picker after one Escape" "the refusal should say what it saw"
  [ "$(cat "$dir/fake/keys")" = Escape ] || fail "stay must not retry or add keys, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  pass "fm-control stay: an unconfirmed close is a refusal that names the screen and sends no second key"
}

test_stay_refuses_an_adapter_with_no_recognised_picker() {
  local dir out rc
  dir=$(new_case stay-codex)
  add_task "$dir" t1 codex
  alive_as "$dir" codex
  exit_picker_screen > "$dir/fake/pane"
  out=$(run_control "$dir" t1 stay); rc=$?
  expect_code 1 "$rc" "stay on codex must refuse"$'\n'"$out"
  assert_contains "$out" "has no recognised exit picker" "the refusal should say why"
  [ ! -s "$dir/fake/keys" ] || fail "stay on codex must send no key"
  pass "fm-control stay: an adapter with no recognised picker is refused before any key"
}

test_stay_refuses_when_no_agent_runs() {
  local dir out rc
  dir=$(new_case stay-dead)
  add_task "$dir" t1 claude
  alive_as "$dir" zsh
  exit_picker_screen > "$dir/fake/pane"
  out=$(run_control "$dir" t1 stay); rc=$?
  expect_code 1 "$rc" "stay with no agent must refuse"$'\n'"$out"
  assert_contains "$out" "there is no exit picker to close" "the refusal should say there is nothing to close"
  [ ! -s "$dir/fake/keys" ] || fail "stay with no agent must send no key"
  pass "fm-control stay: a stopped agent's leftover picker text is never keyed"
}

test_stay_takes_no_options() {
  local dir out rc
  dir=$(new_case stay-flags)
  add_task "$dir" t1 claude
  out=$(run_control "$dir" t1 stay --note x); rc=$?
  expect_code 1 "$rc" "stay takes no options"$'\n'"$out"
  assert_contains "$out" "apply to 'relaunch' only" "the refusal should scope the flags"
  pass "fm-control stay: relaunch options are refused"
}

test_stay_cancels_the_exit_a_refused_exit_left_behind() {
  local dir out rc gen
  dir=$(picker_case stay-marker -)
  gen=$(arm_busy_gen "$dir")
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "a live task's picker must refuse the exit"$'\n'"$out"
  [ "$(cat "$dir/home/state/t1.control-exit")" = "gen=$gen" ] \
    || fail "the refused exit should keep its deliberate-exit marker while the picker waits for a person"
  out=$(run_control "$dir" t1 stay); rc=$?
  expect_code 0 "$rc" "stay should close the picker the refused exit left open"$'\n'"$out"
  [ "$(cat "$dir/fake/command")" = claude ] || fail "the agent must still be running"
  [ ! -e "$dir/home/state/t1.control-exit" ] \
    || fail "stay left the cancelled exit's deliberate-exit marker: $(cat "$dir/home/state/t1.control-exit")"
  pass "fm-control stay: closing the picker a refused exit opened removes that exit's deliberate-exit marker"
}

test_stay_leaves_a_marker_from_another_generation() {
  local dir out rc
  dir=$(picker_case stay-other-gen -)
  arm_busy_gen "$dir" >/dev/null
  printf 'open' > "$dir/fake/picker"
  printf 'gen=an-earlier-incarnation\n' > "$dir/home/state/t1.control-exit"
  out=$(run_control "$dir" t1 stay); rc=$?
  expect_code 0 "$rc" "stay on the recognised picker should succeed"$'\n'"$out"
  [ "$(cat "$dir/home/state/t1.control-exit")" = 'gen=an-earlier-incarnation' ] \
    || fail "stay must not clear a marker that names another busy generation"
  pass "fm-control stay: a deliberate-exit marker from another generation is left alone"
}

test_exit_that_closes_an_open_picker_cancels_the_earlier_exit() {
  local dir out rc gen
  dir=$(picker_case open-marker 'state: done · source: run-step · run: r1')
  gen=$(arm_busy_gen "$dir")
  printf 'open' > "$dir/fake/picker"
  printf 'gen=%s\n' "$gen" > "$dir/home/state/t1.control-exit"
  printf '%s\n' '╭────────────────────╮' '│ half-typed note    │' '╰────────────────────╯' > "$dir/fake/pane"
  out=$(FM_FAKE_NEVER_DIES=1 run_control "$dir" t1 exit); rc=$?
  expect_code 1 "$rc" "text the picker was hiding must refuse the exit"$'\n'"$out"
  [ "$(cat "$dir/fake/keys")" = Escape ] || fail "only Stay may be sent, got: $(tr '\n' ' ' < "$dir/fake/keys")"
  [ ! -e "$dir/home/state/t1.control-exit" ] \
    || fail "closing the open picker left the earlier exit's marker: $(cat "$dir/home/state/t1.control-exit")"
  pass "fm-control exit: closing an already-open picker clears the marker of the exit it cancels"
}

test_idle_agent_is_not_interrupted() {
  local dir out rc gen
  dir=$(new_case idle)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1 --state idle --source fm-spawn --event seed)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting an idle agent should succeed"$'\n'"$out"
  [ -z "$(keys_sent "$dir")" ] \
    || fail "an idle agent needs no interrupt, got keys: $(keys_sent "$dir")"
  [ "$(literals "$dir")" = "/exit" ] || fail "the exit command should still be sent"
  pass "fm-control exit: an idle agent goes straight to its exit command"
}

test_exit_drops_meta_busy_gen_with_the_sidecar() {
  local dir out rc gen changed
  dir=$(new_case codex-retire)
  add_task "$dir" t1 codex
  alive_as "$dir" codex
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  grep -v '^busy_gen=' "$dir/home/state/t1.meta" > "$dir/expected.meta"
  out=$(run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exiting a codex agent should succeed"$'\n'"$out"
  [ ! -e "$dir/home/state/t1.busy-gen" ] && [ ! -e "$dir/home/state/t1.busy-state" ] \
    || fail "exit should retire the busy sidecar and record"
  changed=$(diff "$dir/expected.meta" "$dir/home/state/t1.meta") \
    || fail "exit should drop only busy_gen from the task record:"$'\n'"$changed"
  pass "fm-control exit: retiring a codex incarnation drops busy_gen with the sidecar"
}

test_interrupt_without_acknowledgement_preserves_busy_state() {
  local dir gen before after out rc
  dir=$(new_case unconfirmed)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  before=$(cat "$dir/home/state/t1.busy-state")
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "an interrupt without acknowledgement should still deliver"$'\n'"$out"
  after=$(cat "$dir/home/state/t1.busy-state")
  grep -q "^busy_gen=$gen$" "$dir/home/state/t1.meta" \
    || fail "an interrupt must leave the task record's busy_gen in place"
  [ "$after" = "$before" ] || fail "an unconfirmed interrupt must preserve adapter-owned busy state"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "the result should distinguish delivery proof from unconfirmed cancellation"
  assert_not_contains "$out" "cancel=confirmed" \
    "an adapter without acknowledgement must not report cancellation"
  pass "fm-control interrupt: unconfirmed delivery preserves observed busy state"
}

test_muse_interrupt_confirms_adapter_acknowledgement() {
  local dir root log out rc
  dir=$(new_case confirmed)
  add_task "$dir" t1 muse
  alive_as "$dir" muse
  root="$dir/muse-sessions"
  log="$root/2026/08/08/session-1/session.jsonl"
  mkdir -p "$(dirname "$log")"
  printf '%s\n' \
    "{\"schema_version\":1,\"payload_type\":\"runtime.session.metadata\",\"payload\":{\"kind\":\"metadata\",\"record\":{\"workspace_root\":\"$dir/wt-t1\"}}}" \
    '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"started","prompt":"work"}}}' > "$log"
  printf 'sessions_root=%s\nworkspace_root=%s\nbinding_id=test\n' \
    "$root" "$dir/wt-t1" > "$dir/home/state/t1.muse-session"
  out=$(FM_FAKE_MUSE_LOG="$log" run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "muse interrupt should observe its adapter acknowledgement"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=confirmed" \
    "the result should report muse's cancelled terminal acknowledgement"
  pass "fm-control interrupt: muse confirms cancellation from its session log"
}

test_interrupt_revalidates_agent_after_acknowledgement_wait() {
  local dir root log out rc
  dir=$(new_case ack-race)
  add_task "$dir" t1 muse
  alive_as "$dir" muse
  root="$dir/muse-sessions"
  log="$root/2026/08/08/session-1/session.jsonl"
  mkdir -p "$(dirname "$log")"
  printf '%s\n' \
    "{\"schema_version\":1,\"payload_type\":\"runtime.session.metadata\",\"payload\":{\"kind\":\"metadata\",\"record\":{\"workspace_root\":\"$dir/wt-t1\"}}}" \
    '{"schema_version":1,"payload_type":"runtime.session","payload":{"kind":"run","run_id":"run-1","event":{"kind":"started","prompt":"work"}}}' > "$log"
  printf 'sessions_root=%s\nworkspace_root=%s\nbinding_id=test\n' \
    "$root" "$dir/wt-t1" > "$dir/home/state/t1.muse-session"
  out=$(FM_FAKE_MUSE_LOG="$log" FM_FAKE_MUSE_DISAPPEAR_BEFORE_ACK=1 \
    run_control "$dir" t1 interrupt); rc=$?
  expect_code 1 "$rc" "interrupt should fail when the agent stops during acknowledgement polling"
  assert_contains "$out" "agent is 'dead' after its interrupt key" \
    "the final postcondition should observe the agent after acknowledgement polling"
  assert_not_contains "$out" "interrupt-delivered" \
    "a stale pre-wait liveness proof must not be published"
  pass "fm-control interrupt: postconditions are revalidated after acknowledgement polling"
}

test_exit_accepts_agent_stopped_by_busy_interrupt() {
  local dir out rc gen
  dir=$(new_case interrupt-stops)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(FM_FAKE_INTERRUPT_STOPS_AGENT=1 run_control "$dir" t1 exit); rc=$?
  expect_code 0 "$rc" "exit should accept a busy agent stopped by interrupt"$'\n'"$out"
  assert_contains "$out" "stopped t1 harness=claude" \
    "the authoritative gone-state should complete exit successfully"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "exit should deliver the busy agent's interrupt sequence"
  [ -z "$(literals "$dir")" ] \
    || fail "exit should not type a command after interrupt already stopped the agent"
  [ ! -e "$dir/home/state/t1.busy-gen" ] && [ ! -e "$dir/home/state/t1.busy-state" ] \
    || fail "exit should retire busy wiring for an agent stopped by interrupt"
  pass "fm-control exit: an interrupt-stopped agent satisfies the gone-state postcondition"
}

test_agent_that_does_not_stop_fails_closed() {
  local dir out rc gen
  dir=$(new_case stubborn)
  add_task "$dir" t1 claude
  alive_as "$dir" claude
  gen=$("$ROOT/bin/fm-busy-event.sh" arm "$dir/home/state" t1)
  printf 'busy_gen=%s\n' "$gen" >> "$dir/home/state/t1.meta"
  out=$(env FM_FAKE_NEVER_DIES=1 PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" \
    FM_FAKE_DIR="$dir/fake" FM_CREW_STATE_BIN="$dir/fakebin/crew-state" \
    FM_CONTROL_POLL=0.01 FM_CONTROL_EXIT_WAIT=0.05 \
    "$CONTROL" t1 exit 2>&1); rc=$?
  expect_code 1 "$rc" "an agent that ignores its exit command should fail closed"
  assert_contains "$out" "did not stop" "the failure should say the agent did not stop"
  assert_contains "$out" "exit-delivered t1 interrupt=delivered verified=agent-alive cancel=unconfirmed exit-command=delivered agent-state=alive exit=unconfirmed" \
    "the failure should distinguish delivered lifecycle input from the unconfirmed exit"
  assert_not_contains "$out" "nothing was changed" \
    "the failure must not deny the lifecycle input that was delivered"
  [ "$(keys_sent "$dir")" = Escape ] \
    || fail "a stubborn busy agent should receive its interrupt sequence"
  [ "$(literals "$dir")" = /exit ] \
    || fail "a stubborn busy agent should receive its exit command"
  grep -q "^busy_gen=$gen$" "$dir/home/state/t1.meta" \
    || fail "a failed exit must leave busy_gen in the task record"
  pass "fm-control exit: a stubborn agent reports delivered input and an unconfirmed exit"
}

test_grok_interrupt_without_acknowledgement_reports_unconfirmed() {
  local dir out rc
  dir=$(new_case nosettle)
  add_task "$dir" t1 grok
  alive_as "$dir" grok
  printf '╭────╮\n│    │\n╰────╯\n Ctrl+c:cancel\n' > "$dir/fake/pane"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "grok interrupt delivery should not depend on inferred cancellation"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "a rendered busy hint is not a cancellation acknowledgement"
  pass "fm-control interrupt: grok reports delivery without claiming cancellation"
}

test_grok_idle_footer_does_not_confirm_cancellation() {
  local dir out rc
  dir=$(new_case settles)
  add_task "$dir" t1 grok
  alive_as "$dir" grok
  printf '╭────╮\n│    │\n╰────╯\n Shift+Tab:mode │ Ctrl+.:shortcuts\n' > "$dir/fake/pane"
  out=$(run_control "$dir" t1 interrupt); rc=$?
  expect_code 0 "$rc" "grok interrupt delivery should succeed"$'\n'"$out"
  assert_contains "$out" "verified=agent-alive cancel=unconfirmed" \
    "an idle footer is not an explicit cancellation acknowledgement"
  [ "$(keys_sent "$dir")" = "C-c" ] || fail "grok should receive C-c, got: $(keys_sent "$dir")"
  pass "fm-control interrupt: grok's idle footer does not confirm cancellation"
}

# --- 6. marker non-regression -----------------------------------------------

test_secondmate_control_command_carries_no_marker() {
  local dir out rc typed home
  dir=$(new_case sm-marker)
  home="$dir/home"
  add_task "$dir" domain claude secondmate
  # A secondmate's worktree IS its home; give it the marker its records need.
  printf '%s\n' domain > "$dir/wt-domain/.fm-secondmate-home"
  alive_as "$dir" claude
  out=$(run_control "$dir" domain exit); rc=$?
  expect_code 0 "$rc" "exiting a secondmate's agent should succeed"$'\n'"$out"
  typed=$(literals "$dir")
  [ "$typed" = "/exit" ] \
    || fail "a secondmate control command must be the bare exit command, got: $typed"
  case "$typed" in
    *"$FM_FROMFIRST_MARK"*) fail "a control command must never carry the from-firstmate marker" ;;
  esac
  case "$typed" in
    *corr=*) fail "a control command must never carry a pending-reply correlation id" ;;
  esac
  [ -z "$(find "$home/state/pending-replies" -type f 2>/dev/null | head -n 1)" ] \
    || fail "a control command must not open a pending-reply expectation"
  pass "fm-control: a lifecycle command to a secondmate is unmarked and opens no reply expectation"
}

test_fm_send_still_marks_the_same_secondmate_task() {
  local dir log out rc
  dir=$(new_case sm-send)
  add_task "$dir" domain claude secondmate
  log="$dir/fake/sendlog"
  : > "$log"
  out=$(env PATH="$dir/fakebin:$PATH" FM_HOME="$dir/home" FM_FAKE_DIR="$dir/fake" \
    FM_SEND_SETTLE=0 FM_ROOT_OVERRIDE="$dir/home" \
    "$SEND" domain "audit the build" 2>&1); rc=$?
  expect_code 0 "$rc" "fm-send to a secondmate should still succeed"$'\n'"$out"
  # The marked steer rides fm-send's durable inbox plane; only the doorbell is
  # typed, so the marker is asserted on the recorded body.
  case "$(bash -c '. "$1"; fm_task_inbox_body "$2"' _ "$ROOT/bin/fm-task-inbox-lib.sh" \
    "$dir/home/state/domain.inbox/001.msg")" in
    "$FM_FROMFIRST_MARK"*) : ;;
    *) fail "fm-send must still mark a kind=secondmate target: $(literals "$dir")" ;;
  esac
  pass "fm-control's arrival leaves fm-send's from-firstmate marking untouched"
}

# Only an adapter whose runtime records an exact per-pane agent session has a
# relaunch resume form, and only a reference its OWN agent reported may be
# handed to it: resuming another adapter's reference would inject that agent's
# conversation into this launch. Every other pair must print nothing so the
# relaunch stays a fresh session exactly as it does today.
test_relaunch_resume_flag_is_per_adapter_and_reference_owner() {
  local got harness label want
  # (harness | registered agent label | expected flag) lines, written out
  # independently of the implementation.
  local cases='pi|pi|--session
pi-signed|pi|--session
pi||
pi-signed||
pi|codex|
pi-signed|claude|
claude|claude|
codex|codex|
opencode|opencode|
omp|omp|
grok|grok|
kimi|kimi|
cursor|cursor|
muse|muse|
rovo|rovo|
agy|agy|'
  while IFS='|' read -r harness label want; do
    [ -n "$harness" ] || continue
    got=$(fm_control_relaunch_resume_flag "$harness" "$label") \
      || fail "the resume-flag lookup must never fail; it did for '$harness'/'$label'"
    [ "$got" = "$want" ] \
      || fail "$harness with a '$label' registration should print '$want', got '$got'"
  done <<EOF
$cases
EOF
  pass "fm-control-lib: only a runtime's own recorded session has a relaunch resume form"
}

test_omp_measurement_exit_requires_unchanged_idle_generation
test_exit_refuses_completion_output_from_a_failed_state_command
test_exit_types_each_harness_verified_command
test_interrupt_sends_each_harness_verified_key
test_devin_interrupt_invalidates_busy
test_devin_idle_interrupt_sends_one_press
test_devin_exit_after_turn_ended_types_quit_once
test_devin_interrupt_dismisses_revert_picker
test_devin_stuck_picker_refuses_and_exit_types_nothing
test_opencode_interrupts_twice_and_others_once
test_unverified_harness_is_refused
test_harness_family_resolution
test_relaunch_resume_flag_is_per_adapter_and_reference_owner
test_prefixed_recorded_harness_reaches_each_control_verb
test_backend_key_capability_matrix
test_harness_kind_capability
test_orca_refuses_an_escape_harness_interrupt
test_unverified_state_backends_refuse_stop_verbs
test_state_verified_backends_are_exactly_tmux_and_herdr
test_window_label_is_refused_with_the_exact_id
test_explicit_endpoint_is_refused
test_unknown_task_is_refused
test_record_bound_to_another_task_is_refused
test_remote_secondmate_is_refused_by_placement
test_remote_secondmate_stay_delegates_to_the_owning_host
test_remote_stay_is_refused_for_a_remote_record_that_is_not_a_secondmate
test_interrupt_and_exit_lock_before_task_state_resolution
test_verb_allowlist_is_closed
test_resume_is_refused_with_its_reason
test_relaunch_only_flags_are_rejected_on_other_verbs
test_already_stopped_exit_is_idempotent
test_herdr_exit_refuses_a_colored_claude_draft_before_typing
test_herdr_exit_foreign_text_during_proof_is_a_known_send_failure
test_herdr_exit_unproven_timeout_removes_marker_without_clearing
test_failed_exit_send_leaves_no_deliberate_exit_marker
test_missing_tmux_endpoint_is_proven_gone_for_the_recorded_task
test_missing_tmux_endpoint_refuses_while_an_agent_holds_the_worktree
test_interrupt_refuses_when_no_agent_runs
test_ambiguous_endpoint_refuses
test_busy_agent_is_interrupted_before_the_exit_command
test_idle_agent_is_not_interrupted
test_exit_drops_meta_busy_gen_with_the_sidecar
test_exit_refuses_an_open_background_picker
test_exit_refuses_the_confirming_enter
test_exit_names_a_picker_that_renders_after_the_submit
test_exit_answers_a_finished_tasks_picker
test_exit_leaves_a_live_tasks_picker_alone
test_exit_refuses_the_picker_when_the_state_cannot_be_read
test_exit_refuses_the_picker_for_a_finished_task_with_an_active_turn
test_exit_refuses_the_picker_when_the_busy_record_is_unknown
test_exit_refuses_the_picker_while_steering_is_unread
test_exit_answers_the_picker_once_the_steering_is_handled
test_exit_leaves_an_open_picker_alone_while_steering_is_unread
test_exit_does_not_answer_a_picker_on_an_unclassified_endpoint
test_exit_does_not_answer_a_late_picker_on_an_unclassified_endpoint
test_exit_never_answers_a_secondmates_picker
test_exit_does_not_answer_the_picker_for_another_harness
test_exit_closes_an_already_open_picker_for_a_finished_task
test_exit_keeps_text_the_open_picker_was_hiding
test_exit_keeps_an_already_open_picker_for_a_live_task
test_exit_never_answers_an_unrecognised_dialog
test_relaunch_never_answers_the_picker
test_stay_closes_the_picker_and_leaves_the_agent_running
test_stay_sends_nothing_on_any_other_screen
test_stay_reports_a_picker_that_did_not_close
test_stay_refuses_an_adapter_with_no_recognised_picker
test_stay_refuses_when_no_agent_runs
test_stay_takes_no_options
test_stay_cancels_the_exit_a_refused_exit_left_behind
test_stay_leaves_a_marker_from_another_generation
test_exit_that_closes_an_open_picker_cancels_the_earlier_exit
test_interrupt_without_acknowledgement_preserves_busy_state
test_muse_interrupt_confirms_adapter_acknowledgement
test_interrupt_revalidates_agent_after_acknowledgement_wait
test_exit_accepts_agent_stopped_by_busy_interrupt
test_agent_that_does_not_stop_fails_closed
test_grok_interrupt_without_acknowledgement_reports_unconfirmed
test_grok_idle_footer_does_not_confirm_cancellation
test_secondmate_control_command_carries_no_marker
test_fm_send_still_marks_the_same_secondmate_task
