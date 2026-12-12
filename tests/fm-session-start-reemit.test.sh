#!/usr/bin/env bash
# tests/fm-session-start-reemit.test.sh - compact context re-emit regressions
# for bin/fm-session-start.sh --reemit.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

SESSION_START="$ROOT/bin/fm-session-start.sh"
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-session-start-reemit)
fm_git_identity fmtest fmtest@example.invalid

new_world() {
  local name=$1 w root home fakebin
  w="$TMP_ROOT/$name"
  root="$w/root"
  home="$w/home"
  fakebin="$w/fakebin"
  mkdir -p "$home/state" "$home/data" "$home/config" "$fakebin"
  git init -q -b main "$root"
  git -C "$root" commit -q --allow-empty -m init
  printf '%s|%s|%s\n' "$root" "$home" "$fakebin"
}

make_fake_toolchain() {
  local fakebin=$1
  fm_fake_exit0 "$fakebin" tmux node chrome-devtools-axi
  fm_fake_version_tool "$fakebin" lavish-axi FM_FAKE_LAVISH_AXI_VERSION 0.1.80
  cat > "$fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' '0.1.29'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/gh-axi"
  cat > "$fakebin/gh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$fakebin/gh"
  cat > "$fakebin/treehouse" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = get ] && [ "${2:-}" = --help ]; then
  printf '%s\n' 'Usage: treehouse get [--lease]'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/treehouse"
  cat > "$fakebin/no-mistakes" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = --version ]; then
  printf '%s\n' 'no-mistakes version v1.46.0 (fake) 2026-06-27T00:02:18Z'
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/no-mistakes"
}

make_fake_ps_claude() {
  local fakebin=$1
  cat > "$fakebin/ps" <<'SH'
#!/usr/bin/env bash
set -u
harness=${FM_FAKE_HARNESS:-claude}
pid=
previous=
for argument in "$@"; do
  [ "$previous" = -p ] && pid=$argument
  previous=$argument
done
case "$*" in
  *"comm="*)
    if [ -z "${FM_FAKE_HARNESS_PID:-}" ] || [ "$pid" = "$FM_FAKE_HARNESS_PID" ]; then
      printf '/usr/local/bin/%s\n' "$harness"
    else
      printf '/bin/bash\n'
    fi
    exit 0
    ;;
  *"args="*)
    if [ -z "${FM_FAKE_HARNESS_PID:-}" ] || [ "$pid" = "$FM_FAKE_HARNESS_PID" ]; then
      printf '%s\n' "$harness"
    else
      printf 'bash\n'
    fi
    exit 0
    ;;
  *"ppid="*)
    [ -n "${FM_FAKE_HARNESS_PID:-}" ] || exit 1
    /bin/ps -o ppid= -p "$pid"
    ;;
esac
exit 1
SH
  chmod +x "$fakebin/ps"
}

run_session_start() {
  local home=$1 root=$2 path=$3
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$home" FM_ROOT_OVERRIDE="$root" PATH="$path" \
    "$SESSION_START"
}

test_reemit_fits_the_hook_output_cap_and_points_to_bulky_sections() {
  local rec root home fakebin reemit normal head2k label i
  rec=$(new_world reemit-cap)
  IFS='|' read -r root home fakebin <<FIXTURE
$rec
FIXTURE
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  awk 'BEGIN { for (i = 0; i < 400; i++) printf "preference line %04d padding padding padding\n", i }' > "$home/data/captain.md"
  awk 'BEGIN { for (i = 0; i < 400; i++) printf "learning line %04d padding padding padding\n", i }' > "$home/data/learnings.md"
  awk 'BEGIN {
    print "# Backlog\n\n## In flight\n"
    for (i = 0; i < 150; i++) printf "- [ ] in-flight-%03d example task title with padding padding\n", i
    print "\n## Queued\n"
  }' > "$home/data/backlog.md"
  for i in $(seq -w 1 20); do
    printf 'kind=ship\nwindow=fm-task-0%s\n' "$i" > "$home/state/task-0$i.meta"
    awk 'BEGIN { for (i = 0; i < 50; i++) printf "working [at=%d]: status event %03d padding padding padding\n", 1700000000 + i, i }' \
      > "$home/state/task-0$i.status"
  done
  for i in $(seq -w 1 5); do
    printf 'done: status event 001\n' > "$home/state/orphan-0$i.status"
  done
  append_wake "$home/state" signal task-001 "done: queued before the re-emit" || fail "seed wake failed"

  normal=$(FM_FAKE_HARNESS_PID=$$ run_session_start "$home" "$root" "$fakebin:$BASE_PATH")
  assert_not_contains "$normal" "RE-EMIT CUE" "a normal start printed the re-emit cue"
  assert_contains "$normal" "preference line 0399" "a normal start stopped printing captain preferences in full"
  [ "${#normal}" -gt 10000 ] || fail "the fixture did not make a full digest exceed the hook output cap"

  reemit=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)
  [ "${#reemit}" -lt 10000 ] || fail "the re-emit is ${#reemit} characters, over the 10000-character hook output cap"
  head2k=$(printf '%s' "$reemit" | head -c 2000)
  assert_contains "$head2k" "RE-EMIT CUE" "the re-emit cue is not inside the first 2000 characters"
  assert_not_contains "$reemit" "read that whole file" "the re-emit cue still asks for the whole saved output"

  for label in "$home/data/captain.md" "$home/data/learnings.md" "$home/data/backlog.md" "$home/state/<id>.status"; do
    assert_contains "$reemit" "$label" "the re-emit did not point to $label"
  done
  assert_not_contains "$reemit" "preference line 0000" "the re-emit inlined captain preferences"
  assert_not_contains "$reemit" "learning line 0000" "the re-emit inlined learnings"
  assert_not_contains "$reemit" "in-flight-000" "the re-emit inlined the backlog listing"
  assert_not_contains "$reemit" "status event 049" "the re-emit inlined a status tail"
  assert_contains "$reemit" "ABSENT" "the re-emit stopped marking absent context files"

  assert_contains "$reemit" "LOCK" "the re-emit dropped the lock result"
  assert_contains "$reemit" "done: queued before the re-emit" "the re-emit dropped the queued wake"
  assert_contains "$reemit" "WAKE_ACK_REQUIRED:" "the re-emit dropped the wake acknowledgement instruction"
  for i in $(seq -w 1 20); do
    assert_contains "$reemit" "--- task-0$i ---" "the re-emit dropped the work-under-way identity task-0$i"
  done
  for i in $(seq -w 1 5); do
    assert_contains "$reemit" "--- orphan-0$i ---" "the re-emit dropped the orphan status log orphan-0$i"
  done
  assert_not_contains "$reemit" "Follow the supervision operating instructions block above" \
    "the re-emit NEXT STEP points at a supervision block it did not print"
  assert_contains "$reemit" "Print the supervision instructions with the command" \
    "the re-emit NEXT STEP does not say to print the supervision instructions"

  pass "--reemit stays under the hook output cap, keeps the safety lines inline, and points to each bulky section"
}

test_reemit_supervision_command_runs_from_a_home_path_with_a_space() {
  local rec root home fakebin reemit cmd out
  rec=$(new_world "reemit spaced home")
  IFS='|' read -r root home fakebin <<EOF
$rec
EOF
  make_fake_toolchain "$fakebin"
  make_fake_ps_claude "$fakebin"
  reemit=$(FM_HOME="$home" FM_ROOT_OVERRIDE="$root" FM_FAKE_HARNESS_PID=$$ PATH="$fakebin:$BASE_PATH" \
    env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    "$SESSION_START" --reemit)
  cmd=$(printf '%s\n' "$reemit" | sed -n 's/^turn with work under way: //p' | head -1)
  [ -n "$cmd" ] || fail "the re-emit did not print the supervision instructions command"
  out=$(PATH="$fakebin:$BASE_PATH" bash -c "$cmd" 2>&1) \
    || fail "the re-emit supervision command failed from a home path with a space: $out"
  assert_contains "$out" "SUPERVISION OPERATING INSTRUCTIONS" \
    "the re-emit supervision command did not print the supervision instructions"

  pass "--reemit prints a supervision command that runs from a home path with a space"
}

test_reemit_fits_the_hook_output_cap_and_points_to_bulky_sections
test_reemit_supervision_command_runs_from_a_home_path_with_a_space
