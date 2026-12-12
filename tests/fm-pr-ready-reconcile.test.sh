#!/usr/bin/env bash
# Automatic PR handoff: real registration, capacity release, bounded status
# reads, rotating eight-record admission, checks-green crew-state readings,
# refusal wakes, next-pass refusal retry, and a hard pass time limit in an
# isolated home.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=bin/fm-secondmate-registry-lib.sh
. "$ROOT/bin/fm-secondmate-registry-lib.sh"
# shellcheck source=bin/fm-project-capacity-lib.sh
. "$ROOT/bin/fm-project-capacity-lib.sh"
# shellcheck source=bin/fm-timeout-lib.sh
. "$ROOT/bin/fm-timeout-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-pr-ready-reconcile)
fm_git_identity fmtest fmtest@example.invalid
REAL_TAIL=$(command -v tail)
export REAL_TAIL
URL=https://github.com/example/project/pull/42

make_case() {
  CASE="$TMP_ROOT/$1"
  mkdir -p "$CASE/home/state" "$CASE/home/data" "$CASE/home/config" "$CASE/root/bin"
  FAKEBIN=$(fm_fakebin "$CASE")
  fm_git_init_commit "$CASE/project"
  fm_git_add_origin "$CASE/project" "$CASE/origin.git"
  HEAD=$(git -C "$CASE/project" rev-parse HEAD)
  git -C "$CASE/project" update-ref refs/remotes/origin/main "$HEAD"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$CASE/root/bin/fm-guard.sh"
  chmod +x "$CASE/root/bin/fm-guard.sh"
  fm_fake_exit0 "$FAKEBIN" gh-axi no-mistakes
  cat > "$FAKEBIN/gh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_READY_CASE/gh.calls"
[ ! -f "$FM_READY_CASE/unreadable-forge" ] || exit 1
case "$*" in
  *mergeStateStatus*)
    # The automatic review step's one forge read of a registered PR.
    if [ -f "$FM_READY_CASE/hang-review" ]; then
      printf '%s\n' "$$" >> "$FM_READY_CASE/review-hung.pids"
      exec sleep 600
    fi
    printf '[]\n' ;;
  *'--json isDraft'*)
    if [ -f "$FM_READY_CASE/hang-always" ] && [[ "$*" = *'/pull/42 '* ]]; then
      printf '%s\n' "$$" >> "$FM_READY_CASE/persistent-hung.pids"
      exec sleep 600
    fi
    if [ -f "$FM_READY_CASE/hang-once" ]; then
      rm -f "$FM_READY_CASE/hang-once"
      printf '%s\n' "$$" > "$FM_READY_CASE/hung.pid"
      exec sleep 600
    fi
    if [ -f "$FM_READY_CASE/draft" ]; then printf '{"isDraft":true}\n';
    else printf '{"isDraft":false}\n'; fi ;;
  *'--json headRefOid'*)
    if [ -f "$FM_READY_CASE/forge-head" ]; then cat "$FM_READY_CASE/forge-head";
    else git -C "$FM_READY_CASE/project" rev-parse HEAD; fi ;;
  *) printf '[]\n' ;;
esac
SH
  cat > "$FAKEBIN/tail" <<'SH'
#!/usr/bin/env bash
case "${@: -1}" in
  *.status)
    printf '%s\n' "$*" >> "$FM_READY_CASE/tail.calls"
    [ "$1" = -c ] && [ "$2" = 65536 ] || exit 90 ;;
esac
# Ubuntu 26.04's uutils 0.10.0 tail reads a seekable file backwards in 64 KiB
# blocks and sizes the final block as size % 65536, so `-n` on a file of exactly
# 64 KiB reads an empty block and prints nothing. Reproduce it on every host.
if [ "$1" = -n ] && [ "$#" -eq 3 ] && [ -f "$3" ] && [ "$(wc -c < "$3")" -eq 65536 ]; then
  exit 0
fi
exec "$REAL_TAIL" "$@"
SH
  cat > "$FAKEBIN/fm-crew-state" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$1" >> "$FM_READY_CASE/crew-state.calls"
[ "${2:-}" = --ready-pr ] || exit 2
if [ -f "$FM_READY_CASE/crew-state-hang.$1" ]; then
  printf '%s\n' "$$" > "$FM_READY_CASE/crew-state-hung.pid"
  exec sleep 600
fi
if [ -f "$FM_READY_CASE/crew-state-burn.$1" ]; then
  # A loaded host: the same reading, all of it CPU, and slower than any short cap.
  end=$((SECONDS + 12))
  while [ "$SECONDS" -lt "$end" ]; do :; done  # fixed-wait: pacing - the fake reading burns CPU to simulate a loaded host; nothing here decides pass/fail
fi
if [ -f "$FM_READY_CASE/crew-state.$1" ]; then cat "$FM_READY_CASE/crew-state.$1"; fi
SH
  cat > "$FAKEBIN/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows)
    for meta in "$FM_READY_CASE"/home/state/*.meta; do
      [ -f "$meta" ] || continue
      win=$(awk -F= '$1 == "window" { print $2; exit }' "$meta")
      [ -n "$win" ] && printf '%s\n' "${win#*:}"
    done
    ;;
  list-panes)
    case "$*" in
      *"#{window_name}|#{pane_id}|#{pane_pid}"*)
        for meta in "$FM_READY_CASE"/home/state/*.meta; do
          [ -f "$meta" ] || continue
          win=$(awk -F= '$1 == "window" { print $2; exit }' "$meta")
          [ -n "$win" ] && printf '%s|%%1|%s\n' "${win#*:}" "$$"
        done
        ;;
      *"#{pane_current_command}"*) printf 'codex\n' ;;
      *"#{pane_pid}"*) printf '%s\n' "$$" ;;
    esac
    ;;
  display-message)
    case "$*" in
      *"#{pane_current_command}"*) printf 'codex\n' ;;
      *"#{pane_id}"*) printf '%%1\n' ;;
      *) printf 'firstmate\n' ;;
    esac
    ;;
esac
exit 0
SH
  chmod +x "$FAKEBIN/gh" "$FAKEBIN/tail" "$FAKEBIN/fm-crew-state" "$FAKEBIN/tmux"
  : > "$CASE/gh.calls"
}

write_ship() {  # <id> [kind] [mode]
  local id=$1
  fm_write_meta "$CASE/home/state/$id.meta" "kind=${2:-ship}" "mode=${3:-no-mistakes}" \
    "window=firstmate:fm-$id" "project=$CASE/project" "worktree=$CASE/project" "branch=main"
  printf 'done [at=1792479210]: PR %s checks green at %s\n' "$URL" "$HEAD" \
    > "$CASE/home/state/$id.status"
}

run_pass() {
  FM_READY_CASE="$CASE" FM_ROOT_OVERRIDE="$CASE/root" FM_HOME="$CASE/home" \
    FM_STATE_OVERRIDE="$CASE/home/state" FM_CONFIG_OVERRIDE="$CASE/home/config" \
    FM_CREW_STATE_BIN="$FAKEBIN/fm-crew-state" \
    PATH="$FAKEBIN:$PATH" bash "$ROOT/bin/fm-pr-ready-reconcile.sh" 2>&1
}

refusal_wakes() {  # <id>
  [ -f "$CASE/home/state/.wake-queue" ] || { echo 0; return; }
  awk -F '\t' -v key="pr-ready-refused:$1" '$3 == "check" && $4 == key' \
    "$CASE/home/state/.wake-queue" | wc -l | tr -d ' '
}

start_watcher() {  # [VAR=value...]
  env FM_READY_CASE="$CASE" FM_ROOT_OVERRIDE="$CASE/root" FM_HOME="$CASE/home" \
    FM_STATE_OVERRIDE="$CASE/home/state" FM_CONFIG_OVERRIDE="$CASE/home/config" \
    FM_BACKEND=tmux FM_POLL=1 FM_SIGNAL_GRACE=0 FM_HEARTBEAT=999999 \
    FM_CHECK_INTERVAL=999999 FM_IDLE_REAP_INTERVAL=0 FM_TYPESAFE_HEALTH_INTERVAL=0 \
    FM_LAVISH_AUTO_RETIRE_INTERVAL=0 PATH="$FAKEBIN:$PATH" "$@" \
    bash "$ROOT/bin/fm-watch.sh" > "$CASE/housekeeping.out" 2>&1 &
  watch_pid=$!
  fm_test_track_watcher_state "$CASE/home/state"
}

stop_watcher() {
  kill -TERM "$watch_pid" 2>/dev/null || true
  wait "$watch_pid" 2>/dev/null || true
  out=$(cat "$CASE/housekeeping.out")
}

# Wait while the watcher's output or the state directory keeps changing.
wait_housekeeping() {  # [--while-alive PID --] COMMAND...
  local alive=()
  [ "$1" != --while-alive ] || { alive=(--while-alive "$2"); shift 3; }
  fm_test_wait_until ${alive[@]+"${alive[@]}"} --progress-file "$CASE/housekeeping.out" --progress-file "$CASE/home/state" -- "$@"
}
ready_unlocked() { grep -q '^pr=' "$CASE/home/state/ready.meta" && [ ! -d "$CASE/home/state/.pr-ready-reconcile/lock" ]; }
ready_settled() { ready_unlocked && [ -f "$CASE/home/state/ready.check.sh" ]; }

occupancy() {
  local lock
  FM_HOME="$CASE/home"
  lock=$(fm_treehouse_project_lock_path "$CASE/project")
  FM_READY_CASE="$CASE" PATH="$FAKEBIN:$PATH" fm_project_capacity_occupants "$lock" "$CASE/project" "$CASE/home/state" ignored || fail "$FM_PROJECT_CAPACITY_ERROR"
  printf '%s\n' "$FM_PROJECT_CAPACITY_OCCUPANTS"
}

assert_registered() {
  grep -qxF "pr=${2:-$URL}" "$CASE/home/state/$1.meta" || fail "$1 PR not recorded: ${out:-}"
  grep -qxF "pr_head=$HEAD" "$CASE/home/state/$1.meta" || fail "$1 head not recorded"
  # Static poll scripts are private 0600 data, not executable custom checks.
  [ -f "$CASE/home/state/$1.check.sh" ] || fail "$1 merge poll not armed"
  ( . "$ROOT/bin/fm-pr-lib.sh"
    fm_pr_poll_artifacts_valid "$CASE/home/state" "$1" "$ROOT/bin/fm-pr-poll.sh"
  ) || fail "$1 merge poll registration is invalid"
}

assert_unregistered() {
  ! grep -q '^pr=' "$CASE/home/state/$1.meta" || fail "$1 unexpectedly registered"
  [ ! -e "$CASE/home/state/$1.check.sh" ] || fail "$1 unexpectedly armed"
}

# Use the same hard-bound runner as watcher housekeeping, with a forge that
# hangs on every attempt for the first ship, not just once.
make_case persistent-hang
write_ship a-hung
write_ship b-ready
printf 'done: PR https://github.com/example/project/pull/43 checks green\n' \
  > "$CASE/home/state/b-ready.status"
: > "$CASE/hang-always"
for attempt in 1 2; do
  rc=0
  fm_run_timed 10 env FM_READY_CASE="$CASE" FM_ROOT_OVERRIDE="$CASE/root" \
    FM_HOME="$CASE/home" FM_STATE_OVERRIDE="$CASE/home/state" \
    FM_CONFIG_OVERRIDE="$CASE/home/config" PATH="$FAKEBIN:$PATH" \
    bash "$ROOT/bin/fm-pr-ready-reconcile.sh" > "$CASE/pass-$attempt.out" 2>&1 || rc=$?
  fm_timed_out "$rc" || fail "persistent hang pass $attempt did not hit its bound: $rc"
done
out=$(cat "$CASE/pass-2.out")
[ "$(wc -l < "$CASE/persistent-hung.pids")" -eq 2 ] || fail 'forge did not persistently hang in both passes'
while IFS= read -r hung_pid; do
  ! kill -0 "$hung_pid" 2>/dev/null || fail 'persistent forge process survived pass timeout'
done < "$CASE/persistent-hung.pids"
assert_unregistered a-hung
assert_registered b-ready https://github.com/example/project/pull/43
pass 'persistent early forge hang cannot starve a later healthy ship across bounded passes'

make_case age-out
write_ship ready
printf 'done: PR %s checks green\n' "$URL" > "$CASE/home/state/ready.status"
: > "$CASE/draft"
out=$(run_pass)
assert_unregistered ready
[ "$(printf '%s\n' "$out" | grep -c 'registration refused:')" -eq 1 ] || fail 'initial refusal missing'
[ "$(refusal_wakes ready)" -eq 1 ] || fail 'refusal did not queue exactly one check wake'
awk -F '\t' '$4 == "pr-ready-refused:ready"' "$CASE/home/state/.wake-queue" | grep -q "registration of $URL refused: .*draft" \
  || fail 'refusal wake does not name the PR and the draft reason'
out=$(run_pass)
[ "$(printf '%s\n' "$out" | grep -c 'registration refused:')" -eq 1 ] || fail 'a refusal was not retried on the next pass'
[ "$(refusal_wakes ready)" -eq 1 ] || fail 'the same refusal reason queued a second wake'
# The worker marks the PR ready without moving the copy: the head is unchanged.
rm "$CASE/draft"
out=$(run_pass)
[ "$HEAD" = "$(git -C "$CASE/project" rev-parse HEAD)" ] || fail 'fixture moved worker HEAD'
assert_registered ready
[ ! -e "$CASE/home/state/.pr-ready-reconcile/ready.refused" ] || fail 'registered task kept its refusal marker'
pass 'refusal queues one check wake per reason, retries on the next pass, and registers once the cause healed at the same head'

# fm-pr-check.sh runs fm-guard.sh before its gate, and the guard's banner
# changes from pass to pass; only the registrar's own refusal is the reason.
make_case guard-banner
write_ship ready ship direct-PR
git -C "$CASE/project" commit -q --allow-empty -m unpublished
cat > "$CASE/root/bin/fm-guard.sh" <<'SH'
#!/usr/bin/env bash
n=$(($(cat "$FM_READY_CASE/guard.count" 2>/dev/null || echo 0) + 1))
printf '%s\n' "$n" > "$FM_READY_CASE/guard.count"
printf 'WARNING: watcher still down (banner %s)\n' "$n" >&2
SH
out=$(run_pass)
assert_unregistered ready
[ "$(refusal_wakes ready)" -eq 1 ] || fail 'unreachable head did not queue exactly one check wake'
out=$(run_pass)
[ "$(cat "$CASE/guard.count")" -eq 2 ] || fail 'the next pass did not reach the registrar again'
[ "$(refusal_wakes ready)" -eq 1 ] || fail "a changed guard banner queued a second wake for the same refusal: $out"
! grep -q 'banner' "$CASE/home/state/.wake-queue" || fail 'guard banner leaked into the refusal wake'
printf '%s\n' "$out" | grep -q 'registration refused: error: ' || fail "refusal line does not carry the registrar error: $out"
pass 'a changing fm-guard.sh banner neither re-wakes the same refusal nor enters its reason'

# The 2026-10-20 shape: the run is green and names its PR, but the worker never
# wrote a done line, so only fm-crew-state.sh's reading says the PR is ready.
make_case crew-state-green
write_ship ready
write_ship nolog
write_ship busy
write_ship direct ship direct-PR
for id in ready busy direct; do
  printf 'working [at=1792479210]: validating with /no-mistakes\n' > "$CASE/home/state/$id.status"
done
rm "$CASE/home/state/nolog.status"
for pair in ready:180 nolog:181 direct:187; do
  printf 'https://github.com/example/project/pull/%s\n' \
    "${pair#*:}" > "$CASE/crew-state.${pair%%:*}"
done
before=$(occupancy)
out=$(run_pass)
assert_registered ready https://github.com/example/project/pull/180
assert_registered nolog https://github.com/example/project/pull/181
assert_unregistered busy
assert_unregistered direct
[ "$before" -eq "$(($(occupancy) + 2))" ] || fail 'checks-green registration did not release one place per ship'
! grep -qx direct "$CASE/crew-state.calls" || fail 'direct-PR ship consulted the no-mistakes run reading'
calls_before=$(wc -l < "$CASE/crew-state.calls")
out=$(run_pass)
[ "$calls_before" -eq "$(($(wc -l < "$CASE/crew-state.calls") - 1))" ] || fail 'second pass did not re-read only the unready ship'
pass 'a green no-mistakes run with no done line registers from its fm-crew-state.sh PR; a busy run and a direct-PR lane do not'

# A run reading that goes silent is stopped by its stall interval and reported as
# unknown, so the ready ship after it still registers in the same pass.
make_case crew-state-hang
write_ship a-slow
write_ship b-ready
printf 'working [at=1792479210]: validating with /no-mistakes\n' > "$CASE/home/state/a-slow.status"
: > "$CASE/crew-state-hang.a-slow"
rc=0
env FM_READY_CASE="$CASE" FM_ROOT_OVERRIDE="$CASE/root" \
  FM_HOME="$CASE/home" FM_STATE_OVERRIDE="$CASE/home/state" FM_PR_READY_RECONCILE_TIMEOUT=2 \
  FM_CONFIG_OVERRIDE="$CASE/home/config" FM_CREW_STATE_BIN="$FAKEBIN/fm-crew-state" \
  PATH="$FAKEBIN:$PATH" bash "$ROOT/bin/fm-pr-ready-reconcile.sh" > "$CASE/pass.out" 2>&1 || rc=$?
out=$(cat "$CASE/pass.out")
[ "$rc" -eq 0 ] || fail "pass with a hung run reading did not finish on its own: $rc $out"
[ "$(printf '%s\n' "$out" | grep -c 'a-slow: run reading made no progress for 2s, so its PR is unknown; read again next pass')" -eq 1 ] \
  || fail "hung run reading was not reported once as unknown: $out"
! kill -0 "$(cat "$CASE/crew-state-hung.pid")" 2>/dev/null || fail 'hung run reading outlived its stall interval'
assert_unregistered a-slow
assert_registered b-ready
pass 'a silent run reading is stopped as unknown and the later ready ship registers in the same pass'

# The same reading on a loaded host: slower than the stall interval by a factor of
# six, but burning CPU the whole time. Slow is not hung, so it finishes and its
# ship registers instead of being skipped on every pass forever.
make_case crew-state-slow
write_ship a-slow
printf 'working [at=1792479210]: validating with /no-mistakes\n' > "$CASE/home/state/a-slow.status"
printf 'https://github.com/example/project/pull/193\n' \
  > "$CASE/crew-state.a-slow"
: > "$CASE/crew-state-burn.a-slow"
rc=0
env FM_READY_CASE="$CASE" FM_ROOT_OVERRIDE="$CASE/root" \
  FM_HOME="$CASE/home" FM_STATE_OVERRIDE="$CASE/home/state" FM_PR_READY_RECONCILE_TIMEOUT=2 \
  FM_CONFIG_OVERRIDE="$CASE/home/config" FM_CREW_STATE_BIN="$FAKEBIN/fm-crew-state" \
  PATH="$FAKEBIN:$PATH" bash "$ROOT/bin/fm-pr-ready-reconcile.sh" > "$CASE/pass.out" 2>&1 || rc=$?
out=$(cat "$CASE/pass.out")
[ "$rc" -eq 0 ] || fail "pass over a slow, working run reading did not finish: $rc $out"
printf '%s\n' "$out" | grep -q 'run reading' && fail "a slow, working run reading was reported as stopped: $out"
assert_registered a-slow https://github.com/example/project/pull/193
pass 'a run reading that is slow but working finishes and registers its ship'

# The registrar answers 75 when the no-mistakes run did not answer: nothing was
# refused, so the pass keeps no refusal memo and queues no wake, and the very next
# pass asks again instead of waiting out the ten-minute back-off a real refusal earns.
make_case registrar-unknown
write_ship ready
cp -R "$ROOT/bin" "$CASE/bin"
cat > "$CASE/bin/fm-pr-check.sh" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_READY_CASE/pr-check.calls"
echo 'error: the no-mistakes run for this copy did not answer (no output or CPU progress), so whether its fixes are recovered is unknown, not a verdict; read it again' >&2
exit 75
SH
chmod +x "$CASE/bin/fm-pr-check.sh"
for attempt in 1 2; do
  out=$(FM_READY_CASE="$CASE" FM_ROOT_OVERRIDE="$CASE/root" FM_HOME="$CASE/home" \
    FM_STATE_OVERRIDE="$CASE/home/state" FM_CONFIG_OVERRIDE="$CASE/home/config" \
    FM_CREW_STATE_BIN="$FAKEBIN/fm-crew-state" PATH="$FAKEBIN:$PATH" \
    bash "$CASE/bin/fm-pr-ready-reconcile.sh" 2>&1)
  printf '%s\n' "$out" | grep -q 'ready: the run did not answer, so registration of .* is unknown; read again next pass' \
    || fail "pass $attempt did not report the unanswered run as unknown: $out"
  printf '%s\n' "$out" | grep -q 'registration refused' && fail "pass $attempt reported the unanswered run as a refusal: $out"
done
[ "$(wc -l < "$CASE/pr-check.calls")" -eq 2 ] || fail 'the second pass did not ask the registrar again'
[ ! -e "$CASE/home/state/.pr-ready-reconcile/ready.refused" ] || fail 'an unanswered run left a refusal memo'
[ "$(refusal_wakes ready)" -eq 0 ] || fail 'an unanswered run queued a refusal wake'
assert_unregistered ready
pass 'a registrar that reports an unanswered run is unknown: no refusal memo, no wake, asked again next pass'

# An unanswered run between two identical refusals keeps the first refusal's memo,
# so the repeat is recognised and queues no second wake for the same reason.
make_case registrar-unknown-between-refusals
write_ship ready
cp -R "$ROOT/bin" "$CASE/bin"
cat > "$CASE/bin/fm-pr-check.sh" <<'SH'
#!/usr/bin/env bash
if [ "$(cat "$FM_READY_CASE/pr-check.mode")" = unknown ]; then exit 75; fi
echo 'error: PR is still a draft' >&2
exit 1
SH
chmod +x "$CASE/bin/fm-pr-check.sh"
memo="$CASE/home/state/.pr-ready-reconcile/ready.refused"
for mode in refuse unknown refuse; do
  printf '%s\n' "$mode" > "$CASE/pr-check.mode"
  [ ! -e "$memo" ] || fm_touch_epoch "$(($(date +%s) - 3600))" "$memo"
  FM_READY_CASE="$CASE" FM_ROOT_OVERRIDE="$CASE/root" FM_HOME="$CASE/home" \
    FM_STATE_OVERRIDE="$CASE/home/state" FM_CONFIG_OVERRIDE="$CASE/home/config" \
    FM_CREW_STATE_BIN="$FAKEBIN/fm-crew-state" PATH="$FAKEBIN:$PATH" \
    bash "$CASE/bin/fm-pr-ready-reconcile.sh" > "$CASE/pass.out" 2>&1
  if [ "$mode" = unknown ]; then
    grep -qx 'error: PR is still a draft' "$memo" 2>/dev/null \
      || fail "an unanswered run dropped the earlier refusal memo: $(cat "$CASE/pass.out")"
  fi
done
[ "$(refusal_wakes ready)" -eq 1 ] || fail "a refusal repeated after an unanswered run queued $(refusal_wakes ready) wakes, want 1"
pass 'an unanswered run between two identical refusals keeps the memo, so the repeat queues no second wake'

make_case registration
write_ship ready
before=$(occupancy)
out=$(run_pass)
assert_registered ready
after=$(occupancy)
[ "$before" -eq "$((after + 1))" ] || fail "capacity did not fall by exactly one"
meta_before=$(shasum -a 256 "$CASE/home/state/ready.meta" "$CASE/home/state/ready.check.sh")
calls_before=$(grep -vc mergeStateStatus "$CASE/gh.calls" || true)
[ -z "$(run_pass)" ] || fail 'second pass was not silent'
[ "$meta_before" = "$(shasum -a 256 "$CASE/home/state/ready.meta" "$CASE/home/state/ready.check.sh")" ] || fail 'second pass changed registration'
# The automatic review step reads a registered PR (its mergeStateStatus read); registration must not.
[ "$calls_before" -eq "$(grep -vc mergeStateStatus "$CASE/gh.calls" || true)" ] || fail 'already registered PR queried again for registration'
pass 'ready PR records pr/head, arms merge poll, releases exactly one place; second pass changes nothing'

make_case eligibility
write_ship scout scout
write_ship mate secondmate
write_ship local ship local-only
write_ship direct ship direct-PR
printf 'done [at=1792479210]: PR %s\n' "$URL" > "$CASE/home/state/direct.status"
write_ship pending
printf 'working: PR %s checks green is the eventual outcome\n' "$URL" > "$CASE/home/state/pending.status"
write_ship draft-wait
printf 'paused: PR %s checks green but deliberately held draft\n' "$URL" > "$CASE/home/state/draft-wait.status"
out=$(run_pass)
assert_registered direct
for id in scout mate local pending draft-wait; do assert_unregistered "$id"; done
pass 'direct-PR ready ship registers; scouts, secondmates, local-only, progress and draft waits are skipped'

make_case newest
write_ship ready
printf 'done: PR https://github.com/example/project/pull/43 checks green at %s\nresolved [key=review]: approval recorded\n' "$HEAD" \
  >> "$CASE/home/state/ready.status"
out=$(run_pass)
grep -qx 'pr=https://github.com/example/project/pull/43' "$CASE/home/state/ready.meta" || fail 'old ready signal won'
pass 'newest ready signal wins over an older PR and survives later resolution notes'

make_case declared-pr
write_ship ready
printf 'done: PR https://github.com/example/project/pull/195 checks green; follows up https://github.com/example/project/pull/180\n' \
  > "$CASE/home/state/ready.status"
out=$(run_pass)
assert_registered ready https://github.com/example/project/pull/195
! grep -q 'pull/180' "$CASE/home/state/ready.meta" || fail 'unrelated PR recorded'
pass 'the declared PR registers even when the note names another PR after it'

make_case leading-url
write_ship ready
printf 'done: follows up https://github.com/example/project/pull/180 - PR https://github.com/example/project/pull/195 checks green\n' \
  > "$CASE/home/state/ready.status"
out=$(run_pass)
assert_unregistered ready
[ -z "$out" ] || fail "malformed note produced output: $out"
[ ! -s "$CASE/gh.calls" ] || fail 'malformed note reached the forge'
pass 'a note that does not open with PR <url> registers no PR, least of all an unrelated leading one'

for rejection in draft unreachable unreadable-forge; do
  make_case "$rejection"
  mode=direct-PR
  [ "$rejection" != unreadable-forge ] || mode=no-mistakes
  write_ship ready ship "$mode"
  [ "$rejection" != draft ] || : > "$CASE/draft"
  if [ "$rejection" != draft ]; then
    git -C "$CASE/project" commit -q --allow-empty -m unpublished
    HEAD=$(git -C "$CASE/project" rev-parse HEAD)
  fi
  [ "$rejection" != unreadable-forge ] || : > "$CASE/unreadable-forge"
  before=$(shasum -a 256 "$CASE/home/state/ready.meta")
  out=$(run_pass)
  [ "$(printf '%s\n' "$out" | grep -c 'registration refused:')" -eq 1 ] || fail "$rejection refusal not printed exactly once"
  assert_unregistered ready
  [ "$before" = "$(shasum -a 256 "$CASE/home/state/ready.meta")" ] || fail "$rejection refusal changed record"
  out=$(run_pass)
  [ "$(printf '%s\n' "$out" | grep -c 'registration refused:')" -eq 1 ] || fail "$rejection was not retried on the next pass"
  assert_unregistered ready
  [ "$before" = "$(shasum -a 256 "$CASE/home/state/ready.meta")" ] || fail "$rejection retry changed record"
  case "$rejection" in
    draft) rm "$CASE/draft" ;;
    unreadable-forge) rm "$CASE/unreadable-forge" ;;
    unreachable) git -C "$CASE/project" update-ref refs/remotes/origin/main "$HEAD" ;;
  esac
  out=$(run_pass)
  assert_registered ready
  pass "$rejection is refused without mutation, retried on the next pass, then registers at the same head once healed"
done

make_case bounded
write_ship huge
printf 'done: PR %s checks green\n' "$URL" > "$CASE/home/state/huge.status"
awk 'BEGIN { for (i=0; i<200000; i++) print "continuation prose without any event" }' >> "$CASE/home/state/huge.status"
: > "$CASE/tail.calls"
out=$(run_pass)
assert_unregistered huge
[ "$(grep -c -- '-c 65536 .*huge.status' "$CASE/tail.calls")" -ge 1 ] || fail 'first large-log pass was not tail-bounded'
printf 'done [at=1792479210]: PR %s checks green at %s\n' "$URL" "$HEAD" >> "$CASE/home/state/huge.status"
: > "$CASE/tail.calls"
out=$(run_pass)
assert_registered huge
[ "$(grep -c -- '-c 65536 .*huge.status' "$CASE/tail.calls")" -ge 1 ] || fail 'second large-log pass was not tail-bounded'
pass '200,000-line log uses only its bounded tail; old ready outside tail is ignored and new ready registers'

# Records the pass cannot act on do not use the cap: a ready ship behind sixteen
# scouts, with no cursor yet, is registered by the first pass.
make_case capped-ineligible
for id in a b c d e f g h i j k l m n o p; do write_ship "$id" scout; done
write_ship z
out=$(run_pass)
assert_registered z
pass 'sixteen records the pass cannot act on do not keep a ready ship out of the first pass'

make_case capped-candidates
for id in a b c d e f g h i j k; do write_ship "$id"; done
before=$(occupancy)
out=$(run_pass)
for id in a b c d e f g h; do assert_registered "$id"; done
for id in i j k; do assert_unregistered "$id"; done
[ "$(wc -l < "$CASE/tail.calls")" -eq 8 ] || fail 'pass read more than eight status logs'
[ "$before" -eq "$(($(occupancy) + 8))" ] || fail 'first pass did not release exactly eight places'
out=$(run_pass)
for id in a b c d e f g h i j k; do assert_registered "$id"; done
[ "$before" -eq "$(($(occupancy) + 11))" ] || fail 'capacity did not fall by one per ship'
pass 'eight-record admission cap rotates fairly so later candidates register on the next pass'

make_case unreadable
write_ship a-record
write_ship b-log
write_ship c-ready
rm "$CASE/home/state/a-record.meta" "$CASE/home/state/b-log.status"
mkdir "$CASE/home/state/a-record.meta" "$CASE/home/state/b-log.status"
out=$(run_pass)
[ "$(printf '%s\n' "$out" | grep -c 'unreadable task record; skipped')" -eq 1 ] || fail 'unreadable record not reported once'
[ "$(printf '%s\n' "$out" | grep -c 'unreadable status log; skipped')" -eq 1 ] || fail 'unreadable log not reported once'
assert_registered c-ready
pass 'unreadable task record and log each report once without stopping the pass'

# Real watcher housekeeping entry point, with fixture forge and an isolated home.
make_case housekeeping
write_ship ready
fm_fake_exit0 "$FAKEBIN" tmux
status_before=$(shasum -a 256 "$CASE/home/state/ready.status")
start_watcher
wait_housekeeping ready_settled || true
stop_watcher
assert_registered ready
[ "$status_before" = "$(shasum -a 256 "$CASE/home/state/ready.status")" ] || fail 'housekeeping edited worker status'
pass 'real watcher registers ready PR before notification exit, without supervisor action or status edits'

# A home whose records cannot need a pass starts none: the helper makes its
# directory on every run, so the directory is the evidence that one started. A
# record that then becomes eligible is registered with no supervisor action.
make_case housekeeping-idle
fm_write_meta "$CASE/home/state/looker.meta" kind=scout mode=no-mistakes \
  "project=$CASE/project" "worktree=$CASE/project" branch=main
fm_write_meta "$CASE/home/state/local.meta" kind=ship mode=local-only \
  "project=$CASE/project" "worktree=$CASE/project" branch=main
fm_fake_exit0 "$FAKEBIN" tmux
start_watcher
sleep 6
kill -0 "$watch_pid" 2>/dev/null || { stop_watcher; fail "watcher ended on an idle home: $(cat "$CASE/housekeeping.out")"; }
[ ! -e "$CASE/home/state/.pr-ready-reconcile" ] \
  || { stop_watcher; fail 'a registration pass started on a home with no record it could act on'; }
write_ship ready
# The ship's record lands before its status line, so the first pass can read it
# too soon, and the status line then ends that watcher cycle with a signal. A
# supervisor arms the watcher again; so does this loop.
rearms=0
until wait_housekeeping --while-alive "$watch_pid" -- ready_unlocked; do
  ! kill -0 "$watch_pid" 2>/dev/null && [ "$rearms" -lt 20 ] || break
  rearms=$((rearms + 1)); start_watcher
done
stop_watcher
assert_registered ready
pass 'a home with no eligible record starts no registration pass, and a ship that appears is registered on a later poll'

# A symlinked work directory still gets its pass, so the helper's refusal is seen.
make_case housekeeping-unsafe-dir
fm_write_meta "$CASE/home/state/looker.meta" kind=scout mode=no-mistakes \
  "project=$CASE/project" "worktree=$CASE/project" branch=main
mkdir -p "$CASE/elsewhere"
ln -s "$CASE/elsewhere" "$CASE/home/state/.pr-ready-reconcile"
fm_fake_exit0 "$FAKEBIN" tmux
start_watcher
wait_housekeeping grep -q 'pr-ready: unsafe reconciliation directory' "$CASE/housekeeping.out" || true
stop_watcher
grep -q 'pr-ready: unsafe reconciliation directory' "$CASE/housekeeping.out" \
  || fail "a symlinked work directory got no registration pass: $(cat "$CASE/housekeeping.out")"
pass 'a symlinked work directory still gets a registration pass that refuses it'

# A record the watcher cannot read still gets its pass, so the helper reports it.
make_case housekeeping-unreadable
fm_write_meta "$CASE/home/state/looker.meta" kind=scout mode=no-mistakes \
  "project=$CASE/project" "worktree=$CASE/project" branch=main
chmod 000 "$CASE/home/state/looker.meta"
fm_fake_exit0 "$FAKEBIN" tmux
start_watcher
wait_housekeeping grep -q 'looker: unreadable task record; skipped' "$CASE/housekeeping.out" || true
stop_watcher
chmod 600 "$CASE/home/state/looker.meta"
grep -q 'looker: unreadable task record; skipped' "$CASE/housekeeping.out" \
  || fail "an unreadable record got no registration pass: $(cat "$CASE/housekeeping.out")"
pass 'an unreadable task record still gets a registration pass that reports it'

# A forge call that never returns must die with its pass, so a re-armed
# watcher's next tick can register the ready ship instead of every ship holding
# its place behind a pass that never ends. The watcher exits on the ready wake;
# the bounded pass outlives it, exactly as in production.
make_case hung-forge
write_ship ready
fm_fake_exit0 "$FAKEBIN" tmux
: > "$CASE/hang-once"
start_watcher FM_PR_READY_RECONCILE_TIMEOUT=2
wait_housekeeping test -s "$CASE/hung.pid" || true
[ -s "$CASE/hung.pid" ] || { stop_watcher; fail 'registration pass never reached the hung forge call'; }
hung_pid=$(cat "$CASE/hung.pid")
for ((i=0; i<300; i++)); do kill -0 "$hung_pid" 2>/dev/null || break; sleep 0.1; done  # fixed-wait: product-timeout - observes the deliberately short FM_PR_READY_RECONCILE_TIMEOUT=2 kill the hung forge call, which outlives it by minutes
if kill -0 "$hung_pid" 2>/dev/null; then
  kill -KILL "$hung_pid" 2>/dev/null || true
  stop_watcher
  fail 'hung forge call outlived the pass limit'
fi
stop_watcher
assert_unregistered ready
start_watcher FM_PR_READY_RECONCILE_TIMEOUT=2
wait_housekeeping ready_settled || true
stop_watcher
assert_registered ready
pass 'hung forge call is killed at the pass limit and the next watcher tick registers the ready ship'

# A registered ship is stepped through the automatic review sequence by the same
# bounded pass: one forge read per eligible registered PR, none for a local-only
# task, and a hung read is stopped at the pass limit without starving the ship that
# still needs registering.
make_case registered-step
write_ship reg
printf 'pr=%s\npr_head=%s\n' "$URL" "$HEAD" >> "$CASE/home/state/reg.meta"
write_ship loc ship local-only
printf 'pr=%s\n' "$URL" >> "$CASE/home/state/loc.meta"
write_ship zz-new
printf 'done: PR https://github.com/example/project/pull/44 checks green\n' > "$CASE/home/state/zz-new.status"
out=$(run_pass)
[ "$(grep -c 'pr view .* --json state,isDraft,mergeable,mergeStateStatus' "$CASE/gh.calls")" -eq 1 ] \
  || fail "the pass must read the registered PR once and skip the local-only task: $(cat "$CASE/gh.calls")"
assert_registered zz-new https://github.com/example/project/pull/44
out=$(run_pass)
[ "$(grep -c 'pull/42 --json state,isDraft,mergeable,mergeStateStatus' "$CASE/gh.calls")" -eq 1 ] \
  || fail "a task not yet due was read again by the next pass (its sidecar names the next due time): $(cat "$CASE/gh.calls")"
pass 'a registered ship gets one review-step forge read per pass, a local-only task none, and a ship still to register is registered in the same pass'

make_case registered-hang
write_ship aa-reg
printf 'pr=%s\npr_head=%s\n' "$URL" "$HEAD" >> "$CASE/home/state/aa-reg.meta"
write_ship zz-new
printf 'done: PR https://github.com/example/project/pull/44 checks green\n' > "$CASE/home/state/zz-new.status"
: > "$CASE/hang-review"
rc=0
out=$(FM_PR_READY_RECONCILE_TIMEOUT=2 run_pass) || rc=$?
printf '%s\n' "$out" | grep -q 'aa-reg: the review step made no progress for 2s' || fail "a hung review step was not stopped and named: $out"
while IFS= read -r hung_pid; do
  ! kill -0 "$hung_pid" 2>/dev/null || fail 'a hung review-step forge read survived the pass limit'
done < "$CASE/review-hung.pids"
assert_registered zz-new https://github.com/example/project/pull/44
pass 'a hung review-step read is stopped at the pass limit and cannot starve a later ship'
