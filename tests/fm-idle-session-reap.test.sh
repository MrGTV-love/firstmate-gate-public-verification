#!/usr/bin/env bash
# tests/fm-idle-session-reap.test.sh - bin/fm-idle-session-reap.sh.
#
# Drives the real sweep script against fixture homes with a recording stand-in
# for bin/fm-teardown.sh, and asserts what it selects and what it hands to
# teardown. The contract under test: only a finished, idle, landed task is
# offered to teardown; a parked or unsure task is reported with its reason and
# never touched; teardown is asked without --force and stays the authority; a
# refusal is remembered so it is not retried every pass.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_HOME

REAP="$ROOT/bin/fm-idle-session-reap.sh"
TMP_ROOT=$(fm_test_tmproot fm-idle-session-reap)
NOW=$(date +%s)
OLD=$((NOW - 7200))

STUB="$TMP_ROOT/teardown-stub.sh"
STUB_LOG="$TMP_ROOT/teardown-calls.log"
STUB_MODE_FILE="$TMP_ROOT/teardown-mode"
export STUB_LOG STUB_MODE_FILE
export ROOT
cat > "$STUB" <<'SH'
#!/usr/bin/env bash
# Stand-in for bin/fm-teardown.sh: records how it was called, then behaves as
# the mode file says. A completed teardown removes the task's state records.
mode=$(cat "$STUB_MODE_FILE" 2>/dev/null || echo ok)
printf '%s|argc=%s|args=%s|home=%s\n' "$$" "$#" "$*" "${FM_HOME:-}" >> "$STUB_LOG"
case "$mode" in
  ok) rm -f "$FM_STATE_OVERRIDE/$1".*; exit 0 ;;
  refuse) echo "REFUSED: task $1 has work that has not landed" >&2; exit 1 ;;
  lease) echo "error: lease held" >&2; exit 6 ;;
  nm-unknown) echo "unknown: the no-mistakes run record did not answer; retry teardown" >&2; exit 75 ;;
  hang) exec sleep 30 ;;
  slow) for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "teardown step $i"; sleep 1; done; rm -f "$FM_STATE_OVERRIDE/$1".*; exit 0 ;;
  real) exec "$ROOT/bin/fm-teardown.sh" "$@" ;;
  steer-race)
    if [ "$1" = a-first ]; then
      mkdir -p "$FM_STATE_OVERRIDE/b-next.inbox"
      printf 'new instruction\n' > "$FM_STATE_OVERRIDE/b-next.inbox/007.msg"
      rm -f "$FM_STATE_OVERRIDE/$1".*
    else
      exec "$ROOT/bin/fm-teardown.sh" "$@"
    fi
    ;;
esac
SH
chmod +x "$STUB"
export FM_IDLE_REAP_TEARDOWN_BIN="$STUB"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '%s\n' "$home"
}

# mk_task <home> <id> <kind> <busy> <status-line>... [-- <extra meta line>...]
mk_task() {
  local home=$1 id=$2 kind=$3 busy=$4 line
  shift 4
  fm_write_meta "$home/state/$id.meta" "window=w:$id" "kind=$kind" "harness=claude" "backend=herdr"
  : > "$home/state/$id.status"
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    printf '%s\n' "$1" >> "$home/state/$id.status"
    shift
  done
  [ "${1:-}" != -- ] || shift
  for line in "$@"; do printf '%s\n' "$line" >> "$home/state/$id.meta"; done
  printf 'g1.1.1\n' > "$home/state/$id.busy-gen"
  case "$busy" in
    none) rm -f "$home/state/$id.busy-state" "$home/state/$id.busy-gen" ;;
    *) printf 'v1 gen=g1.1.1 seq=1 state=%s source=claude-hook event=Stop ts=%s\n' "$busy" "$NOW" > "$home/state/$id.busy-state" ;;
  esac
}

merge_marker() {  # <home> <id> <owner/repo> <number>
  printf 'fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\n%s\n%s\n' "$3" "$4" > "$1/state/$2.pr-poll-merge-notified"
  chmod 0600 "$1/state/$2.pr-poll-merge-notified"
  fm_touch_epoch "$OLD" "$1/state/$2.pr-poll-merge-notified"
}

scout_report() {  # <home> <id>
  mkdir -p "$1/data/$2"
  printf '# report\nfindings\n' > "$1/data/$2/report.md"
  fm_touch_epoch "$OLD" "$1/data/$2/report.md"
}

run_reap() {  # <home> <scan|reap>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" "$@"
}

row_class() {  # <scan-output> <id>
  local out=$1 id=$2 line
  while IFS= read -r line; do
    case "$line" in *$'\t'"$id"$'\t'*) printf '%s' "${line%%$'\t'*}"; return 0 ;; esac
  done <<EOF
$out
EOF
}

row_detail() {  # <scan-output> <id>
  local out=$1 id=$2 line
  while IFS= read -r line; do
    case "$line" in *$'\t'"$id"$'\t'*) printf '%s' "${line##*$'\t'}"; return 0 ;; esac
  done <<EOF
$out
EOF
}

expect_class() {  # <scan-output> <id> <class> <label>
  local got
  got=$(row_class "$1" "$2")
  [ "$got" = "$3" ] || fail "$4: expected class $3 for $2, got '${got:-none}' in:"$'\n'"$1"
}

calls() {
  if [ -f "$STUB_LOG" ]; then
    wc -l < "$STUB_LOG" | tr -d ' '
  else
    printf 0
  fi
}

# The task ids the stand-in teardown was asked about, one per line.
calls_ids() {
  [ -f "$STUB_LOG" ] || return 0
  sed -n 's/.*|args=\([^|]*\)|home=.*/\1/p' "$STUB_LOG"
}

calls_at_least() { [ "$(calls)" -ge "$1" ]; }

# --- selection -------------------------------------------------------------

test_selection_matrix() {
  local home out
  home=$(make_home select)
  PR=https://github.com/acme/widget/pull/41

  mk_task "$home" scout-ok scout idle "done [at=$OLD]: report written"
  scout_report "$home" scout-ok
  mk_task "$home" scout-fresh scout idle "done [at=$((NOW - 60))]: report written"
  scout_report "$home" scout-fresh
  mk_task "$home" scout-touched scout idle "done [at=$OLD]: report written"
  scout_report "$home" scout-touched
  touch "$home/data/scout-touched/report.md"
  mk_task "$home" scout-noreport scout idle "done [at=$OLD]: finished"
  mk_task "$home" scout-emptyreport scout idle "done [at=$OLD]: finished"
  mkdir -p "$home/data/scout-emptyreport" && : > "$home/data/scout-emptyreport/report.md"

  mk_task "$home" ship-merged ship idle "done [at=$OLD]: PR $PR checks green" -- "pr=$PR"
  merge_marker "$home" ship-merged acme/widget 41
  mk_task "$home" ship-otherpr ship idle "done [at=$OLD]: PR $PR checks green" -- "pr=$PR"
  merge_marker "$home" ship-otherpr acme/widget 99
  mk_task "$home" ship-open ship idle "done [at=$OLD]: PR $PR checks green" -- "pr=$PR"
  mk_task "$home" ship-nopr ship idle "done [at=$OLD]: committed on branch"

  mk_task "$home" ship-parked ship idle "done [at=$((OLD - 100))]: PR $PR" "paused [key=waiting-on-fix] [at=$OLD]: waiting for d7 to land the guard fix" -- "pr=$PR"
  merge_marker "$home" ship-parked acme/widget 41
  mk_task "$home" ship-blocked ship idle "blocked [at=$OLD]: credential missing"
  mk_task "$home" ship-decision ship idle "needs-decision [key=pick-one] [at=$OLD]: option a or b"
  mk_task "$home" ship-working ship idle "working [at=$OLD]: reading code"

  mk_task "$home" ship-busy ship busy "done [at=$OLD]: PR $PR checks green" -- "pr=$PR"
  merge_marker "$home" ship-busy acme/widget 41
  mk_task "$home" ship-unknown ship unknown "done [at=$OLD]: PR $PR checks green" -- "pr=$PR"
  merge_marker "$home" ship-unknown acme/widget 41
  mk_task "$home" ship-nobusy ship none "done [at=$OLD]: PR $PR checks green" -- "pr=$PR"
  merge_marker "$home" ship-nobusy acme/widget 41

  mk_task "$home" ship-steer ship idle "done [at=$OLD]: PR $PR checks green" -- "pr=$PR"
  merge_marker "$home" ship-steer acme/widget 41
  mkdir -p "$home/state/ship-steer.inbox" && printf 'please also update the docs\n' > "$home/state/ship-steer.inbox/007.msg"

  mk_task "$home" mate secondmate idle "done [at=$OLD]: child done"
  mk_task "$home" remote-ship ship idle "done [at=$OLD]: PR $PR" -- "pr=$PR" "remote_host=far"
  merge_marker "$home" remote-ship acme/widget 41

  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" scout-ok reap "a finished scout with a report is reap-ready"
  expect_class "$out" scout-fresh wait-grace "a scout finished a minute ago waits out the grace"
  expect_class "$out" scout-touched wait-grace "a report edited a moment ago keeps the grace running"
  expect_class "$out" scout-noreport scout-noreport "a done scout without a report is not reaped"
  expect_class "$out" scout-emptyreport scout-noreport "an empty report is not a report"
  expect_class "$out" ship-merged reap "a done ship with its PR's merge marker is reap-ready"
  expect_class "$out" ship-otherpr awaiting-merge "a marker for a different PR does not prove this PR merged"
  expect_class "$out" ship-open awaiting-merge "a done ship with no merge marker waits for its merge"
  expect_class "$out" ship-nopr awaiting-pipeline "a done ship with no PR is still awaiting its pipeline"
  expect_class "$out" ship-parked parked "a ship whose newest event is a pause is parked even with a merge marker"
  expect_class "$out" ship-blocked parked "a blocked task is parked"
  expect_class "$out" ship-decision parked "a task awaiting a decision is parked"
  expect_class "$out" ship-working idle-unreported "an idle task that last reported working is flagged, never reaped"
  expect_class "$out" ship-busy active "a busy task is never reaped"
  expect_class "$out" ship-unknown active "an unknown busy state is never read as idle"
  expect_class "$out" ship-nobusy active "a task with no busy record is never read as idle"
  expect_class "$out" ship-steer steer-pending "an unhandled steering message keeps the task alive"
  expect_class "$out" mate secondmate "a persistent secondmate is never reaped"
  expect_class "$out" remote-ship remote "a remote task is left to its own host"
  case "$(row_detail "$out" ship-parked)" in
    *"waiting for d7 to land the guard fix"*) ;;
    *) fail "a parked task reports its pause reason: $(row_detail "$out" ship-parked)" ;;
  esac
  [ "$(calls)" = 0 ] || fail "scan must not run teardown"
  [ ! -e "$home/state/idle-sessions.report" ] || fail "scan must not publish the report file"
  pass "scan selects exactly the finished, idle, landed tasks and reports parked ones with their reason"
}

test_paused_reasons_survive_busy_and_steering_gates() {
  local home out kind mode id busy reason pause_verb sequence expected rc
  for pause_verb in paused waiting; do
    home=$(make_home "paused-gates-$pause_verb")
    : > "$STUB_LOG"
    for kind in ship scout; do
      for mode in busy unknown none steer idle; do
        for sequence in latest unrelated; do
          id="$kind-$mode-$sequence"
          busy=$mode
          [ "$mode" != steer ] || busy=idle
          reason="waiting for validation approval for $id"
          if [ "$sequence" = latest ]; then
            mk_task "$home" "$id" "$kind" "$busy" "done [at=$OLD]: finished" "$pause_verb: $reason" \
              -- pr=https://github.com/acme/widget/pull/41
          else
            mk_task "$home" "$id" "$kind" "$busy" "done [at=$OLD]: finished" \
              "$pause_verb [key=validation]: $reason" "resolved [key=policy]: answered" \
              -- pr=https://github.com/acme/widget/pull/41
          fi
          if [ "$kind" = scout ]; then scout_report "$home" "$id"; else merge_marker "$home" "$id" acme/widget 41; fi
          if [ "$mode" = steer ]; then
            mkdir -p "$home/state/$id.inbox"
            printf 'new instruction\n' > "$home/state/$id.inbox/007.msg"
          fi
        done
      done
    done
    out=$(FM_CLASSIFY_PAUSED_VERB="$pause_verb" run_reap "$home" scan) || fail "paused scan failed: $out"
    for kind in ship scout; do
      for mode in busy unknown none steer idle; do
        for sequence in latest unrelated; do
          id="$kind-$mode-$sequence"
          expect_class "$out" "$id" parked "a standing $pause_verb wait outranks $mode for reporting"
          [ "$(row_detail "$out" "$id")" = "$pause_verb: waiting for validation approval for $id" ] \
            || fail "scan lost $id's $pause_verb reason after $sequence events: $out"
        done
      done
    done
    out=$(FM_CLASSIFY_PAUSED_VERB="$pause_verb" run_reap "$home" reap) || fail "paused reap failed: $out"
    for kind in ship scout; do
      for mode in busy unknown none steer idle; do
        for sequence in latest unrelated; do
          id="$kind-$mode-$sequence"
          assert_present "$home/state/$id.meta" "a paused $id remains untouched"
          [ "$(row_detail "$(cat "$home/state/idle-sessions.report")" "$id")" = "$pause_verb: waiting for validation approval for $id" ] \
            || fail "published report lost $id's $pause_verb reason"
        done
      done
      id="$kind-idle-unrelated"
      rc=0
      out=$(FM_HOME="$home" FM_CLASSIFY_PAUSED_VERB="$pause_verb" FM_IDLE_REAP_ADMISSION=1 \
        "$ROOT/bin/fm-teardown.sh" "$id" 2>&1) || rc=$?
      expect_code 1 "$rc" "automatic teardown refuses a standing $pause_verb wait"
      case "$out" in
        *"automatic reap ineligible: parked: $pause_verb: waiting for validation approval for $id"*) ;;
        *) fail "locked admission lost $id's standing wait: $out" ;;
      esac
      assert_present "$home/state/$id.meta" "locked admission preserves the waiting task"
      printf 'resolved [key=validation]: approved\n' >> "$home/state/$id.status"
    done
    [ "$(calls)" = 0 ] || fail "paused tasks must never be offered to teardown"
    out=$(FM_CLASSIFY_PAUSED_VERB="$pause_verb" run_reap "$home" scan) || fail "resolved scan failed: $out"
    for kind in ship scout; do
      expect_class "$out" "$kind-idle-unrelated" idle-unreported "a matching resolution retracts the wait without authorizing cleanup"
      for mode in busy unknown none steer idle; do
        for sequence in latest unrelated; do
          printf 'done [at=%s]: finished again\n' "$OLD" >> "$home/state/$kind-$mode-$sequence.status"
        done
      done
    done
    out=$(FM_CLASSIFY_PAUSED_VERB="$pause_verb" run_reap "$home" scan) || fail "resumed scan failed: $out"
    for kind in ship scout; do
      for mode in busy unknown none steer idle; do
        expected=active
        case "$mode" in steer) expected=steer-pending ;; idle) expected=reap ;; esac
        for sequence in latest unrelated; do
          expect_class "$out" "$kind-$mode-$sequence" "$expected" "a newer done event clears the wait but preserves $mode safety gates"
        done
      done
    done
  done
  pass "canonical declared waits retain reasons across keyed resolutions and configured verbs without weakening cleanup gates"
}

# --- reap ------------------------------------------------------------------

test_reap_asks_teardown_without_force() {
  local home out
  home=$(make_home reapcall)
  : > "$STUB_LOG"
  printf 'ok\n' > "$STUB_MODE_FILE"
  mk_task "$home" scout-one scout idle "done [at=$OLD]: report written"
  scout_report "$home" scout-one
  mk_task "$home" ship-parked ship idle "paused [at=$OLD]: waiting on captain"
  out=$(run_reap "$home" reap) || fail "reap failed: $out"
  [ "$(calls)" = 1 ] || fail "reap must run teardown once for the one reap-ready task (calls=$(calls))"
  case "$(cat "$STUB_LOG")" in
    *"|argc=1|args=scout-one|home=$home") ;;
    *) fail "teardown is asked for the task id alone, never --force: $(cat "$STUB_LOG")" ;;
  esac
  expect_class "$out" scout-one reaped "a completed teardown is reported reaped"
  expect_class "$out" ship-parked parked "a parked task stays parked and untouched"
  assert_present "$home/state/ship-parked.meta" "a parked task's records are untouched"
  assert_present "$home/state/idle-sessions.report" "reap publishes the report"
  assert_grep "paused: waiting on captain" "$home/state/idle-sessions.report" "the published report carries the pause reason"
  pass "reap hands only reap-ready tasks to teardown, by id, without --force, and publishes parked reasons"
}

test_budget_bounds_teardowns_per_pass() {
  local home out i
  home=$(make_home budget)
  : > "$STUB_LOG"
  printf 'ok\n' > "$STUB_MODE_FILE"
  for i in 1 2 3 4 5; do
    mk_task "$home" "scout-$i" scout idle "done [at=$OLD]: report written"
    scout_report "$home" "scout-$i"
  done
  out=$(FM_IDLE_REAP_BUDGET=50 run_reap "$home" reap) || fail "reap failed: $out"
  [ "$(calls)" = 3 ] || fail "fixed budget permits only three teardowns (calls=$(calls))"
  out=$(run_reap "$home" reap) || fail "second reap failed: $out"
  [ "$(calls)" = 5 ] || fail "the next pass finishes the remainder (calls=$(calls))"
  pass "the fixed three-task budget bounds each pass"
}

test_refusal_is_remembered_and_retried_on_change() {
  local home out long
  home=$(make_home refusal)
  : > "$STUB_LOG"
  printf 'refuse\n' > "$STUB_MODE_FILE"
  printf -v long '%0300d' 0
  mk_task "$home" scout-held scout idle "done [at=$OLD]: report"$'\t'"written $long"
  scout_report "$home" scout-held

  out=$(run_reap "$home" reap) || fail "reap failed: $out"
  expect_class "$out" scout-held teardown-refused "a refusal is reported, not an error"
  case "$(row_detail "$out" scout-held)" in *"has work that has not landed"*) ;; *) fail "refusal reason is kept: $(row_detail "$out" scout-held)" ;; esac
  assert_present "$home/state/.idle-reap/scout-held.refused" "the refusal is remembered"
  assert_present "$home/state/scout-held.meta" "a refused task keeps its records"
  [ "$(calls)" = 1 ] || fail "first pass asks teardown once"

  out=$(FM_IDLE_REAP_RETRY_SECS=0 run_reap "$home" reap) || fail "second reap failed: $out"
  [ "$(calls)" = 1 ] || fail "an unchanged refused task is not offered to teardown again (calls=$(calls))"
  expect_class "$out" scout-held refused "the standing refusal is reported with its reason"

  printf 'done [at=%s]: follow-up report written\n' "$OLD" >> "$home/state/scout-held.status"
  out=$(run_reap "$home" reap) || fail "third reap failed: $out"
  [ "$(calls)" = 2 ] || fail "a new status line lifts the memo and teardown is asked again (calls=$(calls))"

  # An aged memo is retried even if nothing changed.
  printf 'fm-idle-reap-refused-v1\n%s\n%s\nold reason\n' "$((NOW - 100000))" "$(tail -n 1 "$home/state/scout-held.status")" > "$home/state/.idle-reap/scout-held.refused"
  out=$(run_reap "$home" reap) || fail "fourth reap failed: $out"
  [ "$(calls)" = 3 ] || fail "a memo older than the retry interval is retried (calls=$(calls))"

  printf 'ok\n' > "$STUB_MODE_FILE"
  rm -f "$home/state/.idle-reap/scout-held.refused"
  out=$(run_reap "$home" reap) || fail "fifth reap failed: $out"
  expect_class "$out" scout-held reaped "once teardown agrees the task is reaped"
  assert_absent "$home/state/.idle-reap/scout-held.refused" "a completed teardown leaves no memo"
  pass "a teardown refusal is remembered, retried on a status change or after the retry interval, and cleared on success"
}

test_real_teardown_refusal_preserves_the_task() {
  local home out
  home=$(make_home realteardown)
  # A scout whose recorded endpoint cannot be proved its own: the real teardown
  # refuses before any destructive step, which is the contract the sweep leans on.
  mk_task "$home" scout-real scout idle "done [at=$OLD]: report written"
  scout_report "$home" scout-real
  fm_write_meta "$home/state/scout-real.meta" "window=w:x" "kind=scout" "harness=claude" "backend=tmux" \
    "worktree=$home/no-such-copy" "project=$home"
  out=$(FM_IDLE_REAP_TEARDOWN_BIN="$ROOT/bin/fm-teardown.sh" run_reap "$home" reap) || fail "reap failed: $out"
  expect_class "$out" scout-real teardown-refused "the real teardown refuses an endpoint it cannot prove"
  case "$(row_detail "$out" scout-real)" in
    REFUSED:*|error:*) ;;
    *) fail "the real refusal reason is kept verbatim: $(row_detail "$out" scout-real)" ;;
  esac
  assert_present "$home/state/scout-real.meta" "a refused teardown preserves the task record"
  assert_present "$home/state/scout-real.status" "a refused teardown preserves the status log"
  assert_present "$home/state/.idle-reap/scout-real.refused" "the real refusal is remembered"
  pass "the real fm-teardown.sh refuses without touching the task, and the sweep records why"
}

test_lease_refusal_is_transient() {
  local home out
  home=$(make_home lease)
  : > "$STUB_LOG"
  printf 'lease\n' > "$STUB_MODE_FILE"
  mk_task "$home" scout-leased scout idle "done [at=$OLD]: report written"
  scout_report "$home" scout-leased
  out=$(run_reap "$home" reap) || fail "reap failed: $out"
  expect_class "$out" scout-leased lease-skipped "a lease held by the other actor skips the task"
  assert_absent "$home/state/.idle-reap/scout-leased.refused" "a lease skip is transient and records nothing"
  out=$(run_reap "$home" reap) || fail "second reap failed: $out"
  [ "$(calls)" = 2 ] || fail "a leased task is offered again on the next pass (calls=$(calls))"
  pass "a lease refusal is skipped without a memo and retried next pass"
}

# Teardown whose no-mistakes read went silent knows nothing yet and exits 75. That
# is a retry, never a refusal: no memo, so the task is not parked for the retry
# interval, and the next sweep offers it again.
test_unknown_no_mistakes_read_is_retried_not_parked() {
  local home out
  home=$(make_home nmunknown)
  : > "$STUB_LOG"
  printf 'nm-unknown\n' > "$STUB_MODE_FILE"
  mk_task "$home" scout-nm scout idle "done [at=$OLD]: report written"
  scout_report "$home" scout-nm
  out=$(run_reap "$home" reap) || fail "reap failed: $out"
  expect_class "$out" scout-nm lock-skipped "an unknown no-mistakes read is a retry"
  assert_absent "$home/state/.idle-reap/scout-nm.refused" "an unknown no-mistakes read records no refusal memo"
  assert_present "$home/state/scout-nm.meta" "an unknown no-mistakes read preserves the task record"
  out=$(run_reap "$home" reap) || fail "second reap failed: $out"
  [ "$(calls)" = 2 ] || fail "a task whose no-mistakes read was unknown is offered again on the next pass (calls=$(calls))"
  pass "an unknown no-mistakes read is retried on the next pass, with no memo and no park"
}


# A finished, idle pool-slot scout whose tmux endpoint record validates, so the
# real teardown reaches its project-lock admission.
mk_pool_scout() {  # <home> <slot> <project>
  mk_task "$1" scout-pool scout idle "done [at=$OLD]: report written"
  fm_write_meta "$1/state/scout-pool.meta" "window=firstmate:fm-scout-pool" \
    "endpoint_task_id=scout-pool" "kind=scout" "harness=claude" "worktree=$2" "project=$3"
  scout_report "$1" scout-pool
}

# The project lock is shared with spawns and other teardowns. The sweep's
# teardown must not wait in its queue, because its fixed work bound would then
# include the wait: with the lock held, the real teardown returns at once,
# changes nothing, records no refusal, and the next sweep offers it again.
test_project_lock_contention_is_skipped_and_retried() {
  local home project slot lock holder out started i
  home=$(make_home projectlock)
  project="$home/project"
  slot="$home/pool/1/project"
  fm_git_init_commit "$project"
  mkdir -p "${slot%/*}"
  git -C "$project" worktree add --quiet --detach "$slot"
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$slot" > "$home/pool/treehouse-state.json"
  mk_pool_scout "$home" "$slot" "$project"
  lock=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$project") \
    || fail "could not resolve the project lock"
  FM_HOME="$home" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_lock_try_acquire "$2" || exit 1; : > "$3"; exec sleep 60' _ \
    "$ROOT" "$lock" "$home/lock-held" &
  holder=$!
  i=0
  while [ ! -e "$home/lock-held" ]; do
    i=$((i + 1)); [ "$i" -lt 200 ] || fail "the project lock holder never acquired"
    sleep 0.05
  done
  : > "$STUB_LOG"
  printf 'real\n' > "$STUB_MODE_FILE"
  started=$SECONDS
  out=$(run_reap "$home" reap) || fail "reap failed: $out"
  [ $((SECONDS - started)) -lt 60 ] || fail "the sweep's teardown waited in the project-lock queue"
  expect_class "$out" scout-pool lock-skipped "project-lock contention skips the task"
  assert_absent "$home/state/.idle-reap/scout-pool.refused" "a project-lock skip records no refusal"
  assert_present "$home/state/scout-pool.meta" "a project-lock skip preserves the task record"
  assert_present "$slot" "a project-lock skip preserves the pool slot"
  assert_equals "$holder" "$(cat "$lock/pid" 2>/dev/null)" "the sweep's teardown disturbed the live project holder"
  for i in "$lock.queue"/ticket-*; do
    [ ! -L "$i" ] || fail "the sweep's teardown registered in the project-lock queue"
  done
  out=$(run_reap "$home" reap) || fail "second reap failed: $out"
  [ "$(calls)" = 2 ] || fail "a lock-skipped task is offered again on the next sweep (calls=$(calls))"
  expect_class "$out" scout-pool lock-skipped "the retried teardown is skipped again while the lock is held"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  pass "a sweep teardown meeting project-lock contention returns at once, changes nothing, and is retried next sweep"
}

# A holder that has published the lock but not yet written its PID is a live
# actor, not an absent one. The holder here stops inside the real fm_lock_claim
# right after the lock link exists and its pid file is truncated, then resumes.
# The sweep's teardown must skip (busy), leave the publication and the task
# alone, record no refusal, and be offered the task again once the holder is done.
test_project_lock_fresh_publication_is_skipped_not_refused() {
  local home project slot lock holder out i
  home=$(make_home projectlockfresh)
  project="$home/project"
  slot="$home/pool/1/project"
  fm_git_init_commit "$project"
  mkdir -p "${slot%/*}"
  git -C "$project" worktree add --quiet --detach "$slot"
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$slot" > "$home/pool/treehouse-state.json"
  mk_pool_scout "$home" "$slot" "$project"
  lock=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$project") \
    || fail "could not resolve the project lock"
  FM_HOME="$home" bash -c '
    . "$1/bin/fm-wake-lib.sh"
    published=$2 resume=$3
    eval "_real_$(declare -f fm_lock_claim)"
    fm_lock_claim() {
      local n=0
      : > "$2/pid"
      : > "$published"
      while [ ! -e "$resume" ]; do
        n=$((n + 1)); [ "$n" -lt 400 ] || return 1
        sleep 0.05
      done
      _real_fm_lock_claim "$@"
    }
    fm_lock_try_acquire "$4"
  ' _ "$ROOT" "$home/publishing" "$home/resume" "$lock" &
  holder=$!
  i=0
  while [ ! -e "$home/publishing" ]; do
    i=$((i + 1)); [ "$i" -lt 200 ] || fail "the project lock holder never reached its publication"
    sleep 0.05
  done
  [ -L "$lock" ] || fail "the holder had not published the lock link"
  : > "$STUB_LOG"
  printf 'real\n' > "$STUB_MODE_FILE"
  # Keep the synchronized publication fresh through the measured loaded-host
  # teardown startup; this fixture is testing classification, not expiry.
  out=$(FM_LOCK_STALE_AFTER=120 run_reap "$home" reap) || fail "reap failed: $out"
  expect_class "$out" scout-pool lock-skipped "a lock still being published is contention, not an acquisition error"
  assert_absent "$home/state/.idle-reap/scout-pool.refused" "a fresh publication records no refusal"
  assert_present "$home/state/scout-pool.meta" "a fresh publication preserves the task record"
  assert_present "$slot" "a fresh publication preserves the pool slot"
  [ -L "$lock" ] || fail "the sweep's teardown removed the holder's fresh publication"
  : > "$home/resume"
  wait "$holder" || fail "the publishing holder did not complete its acquisition"
  assert_equals "$holder" "$(cat "$lock/pid" 2>/dev/null)" "the holder did not keep the lock it published"
  for i in "$lock.queue"/ticket-*; do
    [ ! -L "$i" ] || fail "the sweep's teardown registered in the project-lock queue"
  done
  pass "a sweep teardown meeting a freshly published project lock skips it, preserves it, and records no refusal"
}

# Only a live holder or queued waiter is contention. A project lock path the
# teardown cannot take with nobody holding it (here an old regular file in its
# place) is an acquisition error: the sweep records it as a refusal with its
# reason, not as a silent lock-skipped, and the task and slot stay intact.
test_project_lock_acquisition_error_is_not_skipped() {
  local home project slot lock out i
  home=$(make_home projectlockerror)
  project="$home/project"
  slot="$home/pool/1/project"
  fm_git_init_commit "$project"
  mkdir -p "${slot%/*}"
  git -C "$project" worktree add --quiet --detach "$slot"
  printf '{"worktrees":[{"name":"1","path":"%s"}]}\n' "$slot" > "$home/pool/treehouse-state.json"
  mk_pool_scout "$home" "$slot" "$project"
  lock=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" bash -c '. "$1/bin/fm-wake-lib.sh"; fm_treehouse_project_lock_path "$2"' _ "$ROOT" "$project") \
    || fail "could not resolve the project lock"
  printf 'not a lock\n' > "$lock"
  fm_touch_epoch "$OLD" "$lock"
  : > "$STUB_LOG"
  printf 'real\n' > "$STUB_MODE_FILE"
  out=$(run_reap "$home" reap) || fail "reap failed: $out"
  expect_class "$out" scout-pool teardown-refused "a project-lock acquisition error is a refusal, not contention"
  case "$(row_detail "$out" scout-pool)" in
    "REFUSED: cannot acquire the shared Treehouse project lock"*) ;;
    *) fail "the refusal reason does not name the acquisition error: $(row_detail "$out" scout-pool)" ;;
  esac
  assert_present "$home/state/.idle-reap/scout-pool.refused" "the acquisition error is remembered as a refusal"
  assert_present "$home/state/scout-pool.meta" "an acquisition error preserves the task record"
  assert_present "$home/state/scout-pool.status" "an acquisition error preserves the status log"
  assert_present "$slot" "an acquisition error preserves the pool slot"
  [ -f "$lock" ] && [ ! -L "$lock" ] || fail "the teardown replaced the unexplained project lock path"
  for i in "$lock.queue"/ticket-*; do
    [ ! -L "$i" ] || fail "the sweep's teardown registered in the project-lock queue"
  done
  pass "a project lock nobody holds but the teardown cannot take is recorded as a refusal, not a lock skip"
}

# An interrupted teardown's return-pending record names the current record's
# generation. Its task is selected again although the earlier teardown retired
# its busy state, but never while its worker reads busy again, and a record
# naming an older generation selects nothing.
test_return_pending_task_is_selected_unless_busy() {
  local home out
  home=$(make_home return-pending)
  mk_task "$home" closed scout none "done [at=$OLD]: report written"
  scout_report "$home" closed
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" closed active "a task without a busy state is not idle on its own"
  printf 'spawn_gen=\nslot=%s/pool/1/project\n' "$home" > "$home/state/closed.teardown-return-pending"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" closed reap "an interrupted teardown is selected again by its return-pending record"
  printf 'g1.1.1\n' > "$home/state/closed.busy-gen"
  printf 'v1 gen=g1.1.1 seq=2 state=busy source=claude-hook event=UserPromptSubmit ts=%s\n' "$NOW" \
    > "$home/state/closed.busy-state"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" closed active "a worker that reads busy again is never selected by its record"
  rm -f "$home/state/closed.busy-state" "$home/state/closed.busy-gen"
  printf 'spawn_gen=s-older\nslot=%s/pool/1/project\n' "$home" > "$home/state/closed.teardown-return-pending"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" closed active "a record from an older generation selects nothing"
  pass "a return-pending record selects its interrupted task unless the worker is busy or the record is stale"
}

test_single_flight_lock() {
  local home out pid hung
  home=$(make_home lock)
  : > "$STUB_LOG"
  printf 'hang\n' > "$STUB_MODE_FILE"
  mk_task "$home" scout-lock scout idle "done [at=$OLD]: report written"
  scout_report "$home" scout-lock
  run_reap "$home" reap >/dev/null 2>&1 &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- calls_at_least 1 || fail "first sweep never reached teardown"
  hung=$(cut -d'|' -f1 "$STUB_LOG" | head -n 1)
  out=$(run_reap "$home" reap) || fail "overlapping sweep failed: $out"
  [ "$(calls)" = 1 ] || fail "an overlapping sweep must not start another teardown (calls=$(calls))"
  [ -z "$out" ] || fail "an overlapping sweep exits quietly: $out"
  # The stub exec'd into its sleeper, so the logged pid is the hung teardown itself.
  kill "$hung" 2>/dev/null
  wait "$pid" 2>/dev/null
  pass "overlapping sweeps are single-flight"
}

test_stale_memo_is_pruned() {
  local home
  home=$(make_home prune)
  mkdir -p "$home/state/.idle-reap"
  printf 'fm-idle-reap-refused-v1\n%s\nx\ny\n' "$NOW" > "$home/state/.idle-reap/gone.refused"
  run_reap "$home" reap >/dev/null || fail "reap failed"
  assert_absent "$home/state/.idle-reap/gone.refused" "a memo for a task with no record is dropped"
  pass "refusal memos for retired tasks are pruned"
}

test_bad_usage() {
  local home out rc=0
  home=$(make_home usage)
  out=$(run_reap "$home" bogus 2>&1) || rc=$?
  expect_code 2 "$rc" "unknown subcommand"
  pass "unknown subcommands exit 2"
}

test_unknown_times_and_fixed_grace() {
  local home out
  home=$(make_home times)
  mk_task "$home" unstamped scout idle "done: legacy event"
  scout_report "$home" unstamped
  mk_task "$home" fresh scout idle "done [at=$NOW]: just finished"
  scout_report "$home" fresh
  out=$(FM_IDLE_REAP_GRACE_SECS=0 run_reap "$home" scan) || fail "scan failed"
  expect_class "$out" unstamped wait-grace "an unstamped done event cannot borrow old evidence"
  expect_class "$out" fresh wait-grace "environment cannot remove the grace"
  out=$(
    . "$ROOT/bin/fm-idle-reap-lib.sh"
    # shellcheck disable=SC2329 # bin/fm-idle-reap-lib.sh calls it.
    fm_path_mtime() { return 1; }
    fm_idle_reap_terminal_age "done [at=$OLD]: finished" "$home/data/unstamped/report.md" "$NOW"
  )
  [ "$out" = 0 ] || fail "an unreadable evidence timestamp must not borrow the status timestamp"
  pass "both terminal timestamps must be known and the grace remains fixed"
}

test_canonical_forge_markers() {
  local home out id url provider host path
  home=$(make_home forges)
  for id in github gitlab gerrit; do
    case "$id" in
      github) url=https://github.com/acme/widget/pull/41; provider=github; host=github.com; path=acme/widget ;;
      gitlab) url=https://gitlab.example.com/acme/team/widget/-/merge_requests/41; provider=gitlab; host=gitlab.example.com; path=acme/team/widget ;;
      gerrit) url=https://review.example.com/c/acme/widget/+/41; provider=gerrit; host=review.example.com; path=acme/widget ;;
    esac
    mk_task "$home" "$id" ship idle "done [at=$OLD]: merged" -- "pr=$url"
    printf 'fm-pr-poll-merge-notified-v1\n%s\n%s\n%s\n41\n' "$provider" "$host" "$path" > "$home/state/$id.pr-poll-merge-notified"
    chmod 0600 "$home/state/$id.pr-poll-merge-notified"
    fm_touch_epoch "$OLD" "$home/state/$id.pr-poll-merge-notified"
  done
  out=$(run_reap "$home" scan) || fail "scan failed"
  for id in github gitlab gerrit; do expect_class "$out" "$id" reap "canonical $id marker accepted"; done
  printf 'extra\n' >> "$home/state/gerrit.pr-poll-merge-notified"
  printf 'fm-pr-poll-merge-notified-v1\ngithub\nwrong.example.com\nacme/widget\n41\n' > "$home/state/github.pr-poll-merge-notified"
  out=$(run_reap "$home" scan) || fail "scan failed"
  expect_class "$out" gerrit awaiting-merge "trailing marker content is refused"
  expect_class "$out" github awaiting-merge "a wrong host cannot prove a merge"
  pass "canonical merge identities work across all supported forges"
}

test_semantic_idle_sources() {
  local home out ws root log
  home=$(make_home semantic)
  mk_task "$home" cursor scout none "done [at=$OLD]: report written" -- harness=cursor backend=tmux
  scout_report "$home" cursor
  ws="$home/cursor-workspace"; root="$home/cursor-projects"
  mkdir -p "$ws" "$root/project/agent-transcripts/conv"
  printf '{\n  "workspacePath": "%s",\n  "trustMethod": "cli-flag"\n}\n' "$ws" > "$root/project/.workspace-trusted"
  printf '{"role":"user"}\n{"type":"turn_ended","status":"success"}\n' > "$root/project/agent-transcripts/conv/conv.jsonl"
  printf 'projects_root=%s\nworkspace_root=%s\n' "$root" "$ws" > "$home/state/cursor.cursor-session"
  mk_task "$home" muse scout none "done [at=$OLD]: report written" -- harness=muse backend=tmux
  scout_report "$home" muse
  ws="$home/muse-workspace"; root="$home/muse-sessions"
  mkdir -p "$ws" "$root/2026/10/08/session"
  log="$root/2026/10/08/session/session.jsonl"
  printf '{"schema_version":1,"payload_type":"runtime.session.metadata","payload":{"kind":"metadata","record":{"workspace_root":"%s"}}}\n' "$ws" > "$log"
  printf '{"payload_type":"runtime.session","payload":{"kind":"run","run_id":"r1","event":{"kind":"started"}}}\n{"payload_type":"runtime.session","payload":{"kind":"run","run_id":"r1","event":{"kind":"terminal","terminal":"completed"}}}\n' >> "$log"
  printf 'sessions_root=%s\nworkspace_root=%s\n' "$root" "$ws" > "$home/state/muse.muse-session"
  mk_task "$home" mismatch scout idle "done [at=$OLD]: report written" -- harness=pi
  scout_report "$home" mismatch
  out=$(run_reap "$home" scan) || fail "scan failed"
  expect_class "$out" cursor reap "settled Cursor transcript proves idle without hook records"
  expect_class "$out" muse reap "settled Muse session proves idle without hook records"
  expect_class "$out" mismatch active "a foreign harness hook cannot prove idle"
  printf '{"role":"user"}\n' >> "$home/cursor-projects/project/agent-transcripts/conv/conv.jsonl"
  printf '{"payload_type":"runtime.session","payload":{"kind":"run","run_id":"r2","event":{"kind":"started"}}}\n' >> "$log"
  out=$(run_reap "$home" scan) || fail "scan failed"
  expect_class "$out" cursor active "a reopened Cursor turn is not reaped"
  expect_class "$out" muse active "a reopened Muse run is not reaped"
  pass "the sweep uses semantic harness classification and source trust"
}

test_captain_holds() {
  local home out rc=0
  home=$(make_home captain)
  mk_task "$home" held scout idle "done [at=$OLD]: report written"
  scout_report "$home" held
  FM_HOME="$home" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" hold held --title "Captain call" --boundary owner-rule-change --if-no 'Keep the existing owner rule' --reason "choose next action" --repo sample >/dev/null || fail "hold failed"
  out=$(TASKS_AXI_BACKEND=markdown run_reap "$home" scan) || fail "scan failed"
  expect_class "$out" held parked "durable captain hold overrides an old done event"
  out=$(FM_HOME="$home" TASKS_AXI_BACKEND=markdown FM_IDLE_REAP_ADMISSION=1 "$ROOT/bin/fm-teardown.sh" held 2>&1) || rc=$?
  expect_code 1 "$rc" "automatic teardown refuses a held task"
  case "$out" in *"automatic reap ineligible: parked: captain-held"*) ;; *) fail "hold must refuse at admission: $out" ;; esac
  assert_present "$home/state/held.meta" "held task remains"
  rm "$home/.tasks.toml"
  mkdir "$home/.tasks.toml"
  out=$(run_reap "$home" scan) || fail "scan failed"
  expect_class "$out" held parked "an inconclusive captain hold read fails closed"
  pass "durable and unreadable captain holds prevent automatic cleanup"
}

# A captain hold that declares a project frozen keeps the sweep, and the
# teardown admission it relies on, away from every finished task of that
# project, whatever the task is named. The scope is the project the hold
# declares: a plain hold of the same repo freezes nothing, and a same-prefix
# task of another project is still reaped. Answering the hold frees the task.
test_project_freeze() {
  local home out rc=0 pr=https://github.com/acme/widget/pull/41
  home=$(make_home freeze)
  mk_task "$home" vernant-merged ship idle "done [at=$OLD]: PR $pr checks green" -- "pr=$pr" "project=$home/projects/vernant"
  merge_marker "$home" vernant-merged acme/widget 41
  mk_task "$home" other-name-merged ship idle "done [at=$OLD]: PR $pr checks green" -- "pr=$pr" "project=$home/projects/vernant"
  merge_marker "$home" other-name-merged acme/widget 41
  mk_task "$home" vernant-sibling ship idle "done [at=$OLD]: PR $pr checks green" -- "pr=$pr" "project=$home/projects/sample"
  merge_marker "$home" vernant-sibling acme/widget 41
  mk_task "$home" vernant-scout scout idle "done [at=$OLD]: report written" -- "project=$home/projects/vernant"
  scout_report "$home" vernant-scout
  mk_task "$home" no-project ship idle "done [at=$OLD]: PR $pr checks green" -- "pr=$pr"
  merge_marker "$home" no-project acme/widget 41
  printf 'Frozen by the captain.\n' > "$home/release.txt"

  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-merged reap "with no hold, the finished task is reap-ready"

  FM_HOME="$home" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" hold vernant-freeze \
    --title "Vernant freeze" --boundary owner-rule-change --if-no 'Keep the existing project rule' --reason "captain froze the Vernant lanes" --repo vernant >/dev/null || fail "hold failed"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-merged reap "a hold that declares no project freezes nothing, whatever its repo"

  FM_HOME="$home" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" freeze vernant-freeze --project vernant >/dev/null \
    || fail "freeze declaration failed"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-merged parked "an open freeze parks the finished ship of its project"
  expect_class "$out" other-name-merged parked "the scope is the declared project, not a task-name prefix"
  expect_class "$out" vernant-scout parked "a finished scout of the frozen project is parked too"
  expect_class "$out" vernant-sibling reap "a same-prefix task of another project is still reaped"
  expect_class "$out" no-project reap "a task that records no project is outside every declared scope"
  case "$(row_detail "$out" vernant-merged)" in
    *"frozen by captain hold vernant-freeze"*"project vernant"*) ;;
    *) fail "the parked row must name the freezing hold and project: $(row_detail "$out" vernant-merged)" ;;
  esac

  : > "$STUB_LOG"
  printf 'ok\n' > "$STUB_MODE_FILE"
  out=$(run_reap "$home" reap) || fail "reap failed: $out"
  case "$(calls_ids)" in
    *vernant-merged*|*other-name-merged*|*vernant-scout*) fail "the sweep offered a frozen task to teardown: $(calls_ids)" ;;
  esac
  assert_present "$home/state/vernant-merged.meta" "a frozen task keeps its record"
  assert_absent "$home/state/.idle-reap/vernant-merged.refused" "a frozen task is never offered to teardown, so no refusal memo is written"
  assert_grep "frozen by captain hold vernant-freeze" "$home/state/idle-sessions.report" "the published report carries the freeze reason"
  assert_absent "$home/state/vernant-sibling.meta" "the unfrozen sibling was reaped"

  out=$(FM_HOME="$home" FM_IDLE_REAP_ADMISSION=1 "$ROOT/bin/fm-teardown.sh" vernant-merged 2>&1) || rc=$?
  expect_code 1 "$rc" "automatic teardown admission refuses a frozen task"
  case "$out" in *"automatic reap ineligible: parked: frozen by captain hold vernant-freeze"*) ;; *) fail "admission must refuse by the freeze: $out" ;; esac
  assert_present "$home/state/vernant-merged.meta" "the refused admission left the task alone"

  printf 'spawn_gen=\nslot=%s/pool/1/project\n' "$home" > "$home/state/vernant-merged.teardown-return-pending"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-merged parked "an interrupted teardown of a frozen project's task is not retried"
  rm -f "$home/state/vernant-merged.teardown-return-pending"

  FM_HOME="$home" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" answer vernant-freeze \
    --decision-file "$home/release.txt" --release >/dev/null || fail "release failed"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-merged reap "releasing the hold makes the task eligible again"
  expect_class "$out" other-name-merged reap "releasing the hold frees every task of the project"
  pass "an open project freeze parks only the declared project's finished tasks until it is released"
}

# A local secondmate home also reads its parent home's open captain holds
# through the parent binding its parent channel uses, so the parent declares a
# freeze once and the mate needs no mirror. A binding or a parent backlog that
# cannot be read parks the task with that reason, and the parent's answer frees
# it.
test_secondmate_parent_freeze() {
  local main mate pr=https://github.com/acme/widget/pull/41 out
  main=$(make_home freeze-main)
  mate=$(make_home freeze-mate)
  printf 'mate\n' > "$mate/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$main" > "$mate/.fm-secondmate-parent"
  mk_task "$mate" vernant-mate-merged ship idle "done [at=$OLD]: PR $pr checks green" -- "pr=$pr" "project=$mate/projects/vernant"
  merge_marker "$mate" vernant-mate-merged acme/widget 41
  mk_task "$mate" sample-mate-merged ship idle "done [at=$OLD]: PR $pr checks green" -- "pr=$pr" "project=$mate/projects/sample"
  merge_marker "$mate" sample-mate-merged acme/widget 41
  printf 'Frozen by the captain.\n' > "$main/release.txt"

  out=$(run_reap "$mate" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-mate-merged reap "with no parent hold, the mate's finished task is reap-ready"

  FM_HOME="$main" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" hold vernant-freeze \
    --title "Vernant freeze" --boundary owner-rule-change --if-no 'Keep the existing project rule' --reason "captain froze the Vernant lanes" --repo vernant >/dev/null \
    || fail "parent hold failed"
  FM_HOME="$main" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" freeze vernant-freeze --project vernant >/dev/null \
    || fail "parent freeze declaration failed"
  out=$(run_reap "$mate" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-mate-merged parked "the mate's reaper honors its parent's freeze"
  expect_class "$out" sample-mate-merged reap "the parent's freeze covers only its declared project"
  case "$(row_detail "$out" vernant-mate-merged)" in
    *"frozen by captain hold vernant-freeze"*"project vernant"*) ;;
    *) fail "the mate's parked row must name the parent's hold: $(row_detail "$out" vernant-mate-merged)" ;;
  esac

  mv "$main/data" "$main/data.off"
  out=$(run_reap "$mate" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-mate-merged parked "an unreadable parent backlog parks the task"
  case "$(row_detail "$out" vernant-mate-merged)" in
    *"captain freeze unreadable"*"parent home"*) ;;
    *) fail "the parked row must say the parent could not be read: $(row_detail "$out" vernant-mate-merged)" ;;
  esac
  mv "$main/data.off" "$main/data"

  mv "$mate/.fm-secondmate-parent" "$mate/.fm-secondmate-parent.off"
  out=$(run_reap "$mate" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-mate-merged parked "a missing parent binding parks the task"
  case "$(row_detail "$out" vernant-mate-merged)" in
    *"captain freeze unreadable"*"parent binding"*) ;;
    *) fail "the parked row must say the parent binding could not be read: $(row_detail "$out" vernant-mate-merged)" ;;
  esac
  mv "$mate/.fm-secondmate-parent.off" "$mate/.fm-secondmate-parent"

  FM_HOME="$main" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" answer vernant-freeze \
    --decision-file "$main/release.txt" --release >/dev/null || fail "parent release failed"
  out=$(run_reap "$mate" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-mate-merged reap "the parent's release makes the mate's task eligible again"
  pass "a secondmate home honors its parent's freeze, fails closed when the parent cannot be read, and frees the task on release"
}

# A freeze at the captain's home reaches every local home below it: a
# grandchild mate walks each local parent binding up to the root and reads
# every backlog on the way. A middle link that is missing or cannot be read, or
# a binding that loops back, parks the task and names the failed link, and the
# root's release frees it.
test_grandchild_mate_root_freeze() {
  local root mid grand pr=https://github.com/acme/widget/pull/41 out
  root=$(make_home freeze-root)
  mid=$(make_home freeze-mid)
  grand=$(make_home freeze-grand)
  printf 'mid\n' > "$mid/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$root" > "$mid/.fm-secondmate-parent"
  printf 'grand\n' > "$grand/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$mid" > "$grand/.fm-secondmate-parent"
  mk_task "$grand" vernant-grand-merged ship idle "done [at=$OLD]: PR $pr checks green" -- "pr=$pr" "project=$grand/projects/vernant"
  merge_marker "$grand" vernant-grand-merged acme/widget 41
  printf 'Frozen by the captain.\n' > "$root/release.txt"

  out=$(run_reap "$grand" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-grand-merged reap "with no freeze anywhere, the grandchild's finished task is reap-ready"

  FM_HOME="$root" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" hold vernant-freeze \
    --title "Vernant freeze" --boundary owner-rule-change --if-no 'Keep the existing project rule' --reason "captain froze the Vernant lanes" --repo vernant >/dev/null \
    || fail "root hold failed"
  FM_HOME="$root" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" freeze vernant-freeze --project vernant >/dev/null \
    || fail "root freeze declaration failed"
  out=$(run_reap "$grand" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-grand-merged parked "the grandchild's reaper honors the root's freeze"
  case "$(row_detail "$out" vernant-grand-merged)" in
    *"frozen by captain hold vernant-freeze"*"project vernant"*) ;;
    *) fail "the grandchild's parked row must name the root's hold: $(row_detail "$out" vernant-grand-merged)" ;;
  esac

  mv "$mid/.fm-secondmate-parent" "$mid/.fm-secondmate-parent.off"
  out=$(run_reap "$grand" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-grand-merged parked "a middle mate whose binding is missing parks the task"
  case "$(row_detail "$out" vernant-grand-merged)" in
    *"captain freeze unreadable"*"parent binding of"*"freeze-mid"*) ;;
    *) fail "the parked row must name the middle mate's missing binding: $(row_detail "$out" vernant-grand-merged)" ;;
  esac

  printf 'garbage\n' > "$mid/.fm-secondmate-parent"
  out=$(run_reap "$grand" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-grand-merged parked "an unreadable middle link parks the task"
  case "$(row_detail "$out" vernant-grand-merged)" in
    *"captain freeze unreadable"*"parent binding of"*"freeze-mid"*) ;;
    *) fail "the parked row must name the unreadable middle link: $(row_detail "$out" vernant-grand-merged)" ;;
  esac

  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$grand" > "$mid/.fm-secondmate-parent"
  out=$(run_reap "$grand" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-grand-merged parked "a parent chain that loops parks the task"
  case "$(row_detail "$out" vernant-grand-merged)" in
    *"captain freeze unreadable"*"loops back"*) ;;
    *) fail "the parked row must name the looping link: $(row_detail "$out" vernant-grand-merged)" ;;
  esac
  mv "$mid/.fm-secondmate-parent.off" "$mid/.fm-secondmate-parent"

  FM_HOME="$root" TASKS_AXI_BACKEND=markdown "$ROOT/bin/fm-captain-hold.sh" answer vernant-freeze \
    --decision-file "$root/release.txt" --release >/dev/null || fail "root release failed"
  out=$(run_reap "$grand" scan) || fail "scan failed: $out"
  expect_class "$out" vernant-grand-merged reap "the root's release makes the grandchild's task eligible again"
  pass "a grandchild mate honors a root freeze, fails closed on a broken or looping link, and frees the task on release"
}

test_stale_selection_is_revalidated() {
  local home out
  home=$(make_home stale)
  : > "$STUB_LOG"
  printf 'steer-race\n' > "$STUB_MODE_FILE"
  mk_task "$home" a-first scout idle "done [at=$OLD]: report written"
  scout_report "$home" a-first
  mk_task "$home" b-next scout idle "done [at=$OLD]: report written"
  scout_report "$home" b-next
  out=$(run_reap "$home" reap) || fail "reap failed: $out"
  expect_class "$out" a-first reaped "the first eligible task completes"
  expect_class "$out" b-next teardown-refused "a steer arriving during earlier teardown stops later cleanup"
  case "$(row_detail "$out" b-next)" in *"automatic reap ineligible: steer-pending"*) ;; *) fail "stale selection must refuse at admission: $out" ;; esac
  assert_present "$home/state/b-next.meta" "newly steered task remains"
  assert_present "$home/state/b-next.inbox/007.msg" "new instruction remains"
  pass "locked automatic admission rejects eligibility made stale by an earlier teardown"
}

test_admission_reads_after_metadata_lock() {
  local home out pid lock rc=0
  home=$(make_home locked)
  mk_task "$home" worker scout idle "done [at=$OLD]: report written"
  scout_report "$home" worker
  (
    . "$ROOT/bin/fm-wake-lib.sh"
    lock=$(fm_meta_lock_path "$home/state/worker.meta")
    fm_lock_try_acquire "$lock" || exit 1
    trap 'fm_lock_release "$lock"' EXIT
    FM_HOME="$home" FM_IDLE_REAP_ADMISSION=1 "$ROOT/bin/fm-teardown.sh" worker > "$home/teardown.out" 2>&1 &
    pid=$!
    fm_test_wait_until --while-alive "$pid" -- test -e "$home/state/.control-worker.lock" || { kill "$pid"; exit 1; }
    mkdir -p "$home/state/worker.inbox"
    printf 'instruction delivered while admission waits\n' > "$home/state/worker.inbox/007.msg"
    fm_lock_release "$lock"
    wait "$pid"
  ) || rc=$?
  expect_code 1 "$rc" "late instruction refuses teardown"
  # shellcheck disable=SC2031 # The parent fixture path is unchanged by the subshell.
  out=$(cat "$home/teardown.out")
  case "$out" in *"automatic reap ineligible: steer-pending"*) ;; *) fail "admission must read after acquiring metadata lock: $out" ;; esac
  # shellcheck disable=SC2031 # The parent fixture path is unchanged by the subshell.
  assert_present "$home/state/worker.meta" "task survives locked race"
  # shellcheck disable=SC2031 # The parent fixture path is unchanged by the subshell.
  assert_present "$home/state/worker.inbox/007.msg" "instruction survives locked race"
  pass "automatic admission observes inbox delivery before the metadata lock is released"
}
test_admission_rechecks_every_gate() {
  local home out gate expected rc
  for gate in kind remote busy status evidence grace refusal; do
    home=$(make_home "admission-$gate")
    mk_task "$home" worker scout idle "done [at=$OLD]: report written"
    scout_report "$home" worker
    out=$(run_reap "$home" scan) || fail "initial scan failed"
    expect_class "$out" worker reap "$gate task initially eligible"
    case "$gate" in
      kind) printf 'kind=secondmate\n' >> "$home/state/worker.meta"; expected=secondmate ;;
      remote) printf 'remote_host=elsewhere\n' >> "$home/state/worker.meta"; expected=remote ;;
      busy)
        printf 'v1 gen=g1.1.1 seq=2 state=busy source=claude-hook event=UserPromptSubmit ts=%s\n' "$NOW" > "$home/state/worker.busy-state"
        expected=active ;;
      status) printf 'paused [at=%s]: waiting\n' "$NOW" >> "$home/state/worker.status"; expected=parked ;;
      evidence) rm "$home/data/worker/report.md"; expected=scout-noreport ;;
      grace) touch "$home/data/worker/report.md"; expected=wait-grace ;;
      refusal)
        mkdir -p "$home/state/.idle-reap"
        printf 'fm-idle-reap-refused-v1\n%s\ndone [at=%s]: report written\nstill unlanded\n' "$NOW" "$OLD" > "$home/state/.idle-reap/worker.refused"
        expected=refused ;;
    esac
    rc=0
    out=$(FM_HOME="$home" FM_IDLE_REAP_ADMISSION=1 "$ROOT/bin/fm-teardown.sh" worker 2>&1) || rc=$?
    expect_code 1 "$rc" "$gate automatic admission refuses"
    case "$out" in *"automatic reap ineligible: $expected:"*) ;; *) fail "$gate was not revalidated: $out" ;; esac
    assert_present "$home/state/worker.meta" "$gate ineligible task remains"
  done
  home=$(make_home admission-ship)
  mk_task "$home" worker ship idle "done [at=$OLD]: merged" -- pr=https://github.com/acme/widget/pull/41
  merge_marker "$home" worker acme/widget 41
  out=$(run_reap "$home" scan) || fail "initial ship scan failed"
  expect_class "$out" worker reap "ship initially eligible"
  printf 'pr=https://github.com/acme/widget/pull/99\n' >> "$home/state/worker.meta"
  rc=0
  out=$(FM_HOME="$home" FM_IDLE_REAP_ADMISSION=1 "$ROOT/bin/fm-teardown.sh" worker 2>&1) || rc=$?
  expect_code 1 "$rc" "changed PR automatic admission refuses"
  case "$out" in *"automatic reap ineligible: awaiting-merge:"*) ;; *) fail "ship identity was not revalidated: $out" ;; esac
  assert_present "$home/state/worker.meta" "ship with changed PR remains"
  pass "automatic admission rechecks all selection gates for ships and scouts"
}

# A teardown is stopped by silence, never by how long it takes. The silent one
# below prints nothing and burns no CPU for far longer than its stall interval.
test_silent_teardown_is_stopped_after_its_stall_interval() {
  local home out pid
  home=$(make_home timeout)
  : > "$STUB_LOG"
  printf 'hang\n' > "$STUB_MODE_FILE"
  mk_task "$home" scout-slow scout idle "done [at=$OLD]: report written"
  scout_report "$home" scout-slow
  out=$(FM_IDLE_REAP_TEARDOWN_STALL_SECS=2 run_reap "$home" reap) || fail "reap failed: $out"
  expect_class "$out" scout-slow teardown-timeout "a silent teardown is stopped"
  pid=$(sed -n '1s/|.*//p' "$STUB_LOG")
  [ -n "$pid" ] || fail "the silent teardown never started"
  ! kill -0 "$pid" 2>/dev/null || { kill -KILL "$pid" 2>/dev/null || true; fail "the silent teardown was left running"; }
  assert_present "$home/state/.idle-reap/scout-slow.refused" "a proven hang is remembered"
  assert_present "$home/state/scout-slow.meta" "a stopped teardown does not retire the task"
  pass "a teardown that goes silent is stopped, reported, and remembered"
}

test_selection_matrix
test_paused_reasons_survive_busy_and_steering_gates
test_reap_asks_teardown_without_force
test_budget_bounds_teardowns_per_pass
test_refusal_is_remembered_and_retried_on_change
test_real_teardown_refusal_preserves_the_task
test_lease_refusal_is_transient
test_unknown_no_mistakes_read_is_retried_not_parked
test_project_lock_contention_is_skipped_and_retried
test_project_lock_fresh_publication_is_skipped_not_refused
test_project_lock_acquisition_error_is_not_skipped
test_unknown_times_and_fixed_grace
test_canonical_forge_markers
test_semantic_idle_sources
test_captain_holds
test_project_freeze
test_secondmate_parent_freeze
test_grandchild_mate_root_freeze
test_stale_selection_is_revalidated
test_admission_reads_after_metadata_lock
test_admission_rechecks_every_gate
# A teardown that goes silent after it reserved its slot keeps its return-pending
# record. The stop must then record no refusal memo, so the very next sweep selects
# the closed task again instead of parking it.
test_timeout_with_a_pending_return_is_retried_by_the_next_sweep() {
  local home out
  home=$(make_home timeout-pending)
  : > "$STUB_LOG"
  printf 'hang\n' > "$STUB_MODE_FILE"
  mk_task "$home" scout-pending scout idle "done [at=$OLD]: report written"
  scout_report "$home" scout-pending
  printf 'spawn_gen=\nslot=%s/pool/1/project\n' "$home" > "$home/state/scout-pending.teardown-return-pending"
  out=$(FM_IDLE_REAP_TEARDOWN_STALL_SECS=2 run_reap "$home" reap) \
    || fail "reap failed: $out"
  expect_class "$out" scout-pending teardown-timeout "a silent teardown is stopped"
  assert_absent "$home/state/.idle-reap/scout-pending.refused" "a stop with a pending return records no refusal memo"
  assert_present "$home/state/scout-pending.meta" "the stop retired the task"
  assert_present "$home/state/scout-pending.teardown-return-pending" "the stop dropped the pending-return record"
  out=$(run_reap "$home" scan) || fail "scan failed: $out"
  expect_class "$out" scout-pending reap "the next sweep selects the closed task again"
  pass "a stopped teardown with a pending pool return leaves the task selectable by the next sweep"
}
test_silent_teardown_is_stopped_after_its_stall_interval
test_timeout_with_a_pending_return_is_retried_by_the_next_sweep
test_return_pending_task_is_selected_unless_busy
test_single_flight_lock
test_stale_memo_is_pruned
test_bad_usage
