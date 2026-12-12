#!/usr/bin/env bash
# Behavior tests for the primary turn-end supervision guard (docs/turnend-guard.md).
#
# Two layers:
#   PREDICATE  - bin/fm-supervision-lib.sh, the shared beacon/status computation
#                used by fm-guard.sh and by the hook's banner details.
#   HOOK       - bin/fm-turnend-guard.sh, the shared primary hook predicate that
#                scopes in-flight work to the PRIMARY checkout only and requires
#                a live, identity-matched watcher lock plus a fresh beacon.
# All hermetic over temp dirs; no real agent session is invoked.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

# shellcheck source=/dev/null
. "$ROOT/bin/fm-supervision-lib.sh"
# shellcheck source=tests/fm-timing-invariant-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-timing-invariant-helpers.sh"
# sup_verdict <state> [watch-path]: the boundary verdict, printed "live reason beacon".
sup_verdict() { FM_STATE_OVERRIDE=$1 bash -c '. "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-supervision-lib.sh"; . "$1/bin/fm-supervision-liveness-lib.sh"
  fm_supervision_liveness "$2" 300 "$3"; printf "%s %s %s" "$FM_SUP_LIVE" "$FM_SUP_REASON" "$FM_SUP_BEACON_DESC"' _ "$ROOT" "$1" "${2:-}"; }

TMP_ROOT=$(fm_test_tmproot fm-turnend-guard)
fm_git_identity fmtest fmtest@example.invalid

# The Claude repair line now carries the home's expanded Stop auto-arm command;
# REQUIRED_REASON is its stable leading instruction, and the exact expanded path
# is asserted separately by test_repair_line_names_the_exact_arm_commands.
REQUIRED_REASON='watcher supervision needs Stop-owned automatic recovery'
AWAY_REQUIRED_REASON='Away mode owns watcher supervision'

# REQUIRED_REASON is the leading instruction of the CLAUDE repair line, so the
# cases asserting it need detect_own to answer claude. CLAUDECODE=1 alone no
# longer pins that - a structural ancestor of a different harness outranks a
# marker - so those invocations also blind the ancestry walk. Only per-pid
# comm/args/ppid queries are answered here; watcher liveness still reaches the
# real ps.
BLIND_BIN=$(fm_fakebin "$TMP_ROOT/blind-ancestry")
fm_fake_blind_ancestry "$BLIND_BIN"

# --- PREDICATE: bin/fm-supervision-lib.sh -----------------------------------

test_hook_emits_one_deny_event_per_blocked_stop() {
  local dir log status lines
  dir=$(make_primary_dir "$TMP_ROOT/hook-guard-event-deny")
  : > "$dir/state/task1.meta"
  log="$dir/events.jsonl"
  printf '{"stop_hook_active":false}' \
    | FM_HOME="$dir" FM_GUARD_EVENT_LOG="$log" bash "$dir/bin/fm-turnend-guard.sh" 2>/dev/null
  status=$?
  expect_code 2 "$status" "the instrumented block must still exit 2"
  lines=$(awk 'END { print NR + 0 }' "$log")
  [ "$lines" -eq 1 ] || fail "one blocked stop must append exactly one event row, got $lines"
  assert_contains "$(cat "$log")" '"guard":"turnend-supervision-block"' "deny row lost the guard id"
  assert_contains "$(cat "$log")" '"decision":"deny"' "blocked stop did not record a deny"
  assert_contains "$(cat "$log")" '"repeat":1' "the first blocked stop must record attempt 1"
  printf '{"stop_hook_active":false}' \
    | FM_HOME="$dir" FM_GUARD_EVENT_LOG="$log" bash "$dir/bin/fm-turnend-guard.sh" 2>/dev/null
  status=$?
  expect_code 2 "$status" "the second instrumented block must still exit 2"
  lines=$(awk 'END { print NR + 0 }' "$log")
  [ "$lines" -eq 2 ] || fail "each blocked stop must append its own deny row, got $lines rows"
  pass "fm-turnend-guard: exactly one deny event per blocked stop"
}

test_hook_claude_mode_emits_allow_after_an_unhealthy_episode() {
  local dir log pid identity status lines
  dir=$(make_primary_dir "$TMP_ROOT/hook-guard-event-allow")
  : > "$dir/state/task1.meta"
  log="$dir/events.jsonl"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify the recovery watcher"
  }
  # A stop that is supervised from the very start of the episode is not a
  # recovery: with examined ordinary text it must allow and emit no event.
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf '{"stop_hook_active":false,"session_id":"sess-claude-mode","last_assistant_message":"Ordinary completed work."}' \
    | CLAUDECODE=1 FM_HOME="$dir" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 FM_GUARD_EVENT_LOG="$log" \
      bash "$dir/bin/fm-turnend-guard.sh" --claude 2>/dev/null
  status=$?
  expect_code 0 "$status" "a healthy stop from the start of an episode must allow"
  if [ -e "$log" ]; then
    lines=$(awk 'END { print NR + 0 }' "$log")
    [ "$lines" -eq 0 ] || fail "a healthy stop from the start emitted $lines event row(s)"
  fi
  # Now drop supervision: the same session blocks and opens the episode.
  rm -rf "$dir/state/.watch.lock"
  rm -f "$dir/state/.last-watcher-beat"
  printf '{"stop_hook_active":false,"session_id":"sess-claude-mode","last_assistant_message":"Ordinary completed work."}' \
    | CLAUDECODE=1 FM_HOME="$dir" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 FM_GUARD_EVENT_LOG="$log" \
      bash "$dir/bin/fm-turnend-guard.sh" --claude 2>/dev/null
  status=$?
  expect_code 2 "$status" "the first unhealthy Claude stop must block and open the episode"
  # Recovery: the same live watcher is restored, so this stop is an allow after
  # an unhealthy episode and must carry cleared-by continue.
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf '{"stop_hook_active":false,"session_id":"sess-claude-mode","last_assistant_message":"Ordinary completed work."}' \
    | CLAUDECODE=1 FM_HOME="$dir" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 FM_GUARD_EVENT_LOG="$log" \
      bash "$dir/bin/fm-turnend-guard.sh" --claude 2>/dev/null
  status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a recovered stop must allow"
  assert_contains "$(cat "$log")" '"decision":"allow"' "the recovery stop recorded no allow"
  assert_contains "$(cat "$log")" '"cleared_by":"continue"' "the recovery allow lost its cleared-by token"
  pass "fm-turnend-guard: a recovery allow carries cleared-by continue and a healthy start emits nothing"
}

# need_fixture <dir> <need>: give a primary home exactly one supervision need,
# named by the stable rule id its guard events must carry.
need_fixture() {
  local dir=$1 need=$2
  case "$need" in
    tasks-in-flight) : > "$dir/state/task1.meta" ;;
    process-event-sources)
      mkdir -p "$dir/state/procevent"
      : > "$dir/state/procevent/source-only.source" ;;
    custom-checks) register_custom_check "$dir/state" issue-comments ;;
    queued-wakes)
      printf '%s\t1\tcheck\tprocevent:lavish-final:1\tcheck: procevent lavish lavish-final 1\n' \
        "$(date +%s)" > "$dir/state/.wake-queue" ;;
    relay-polling) : > "$dir/state/x-watch.check.sh" ;;
    *) fail "need_fixture: unknown need $need" ;;
  esac
}

TURNEND_NEED_RULES='tasks-in-flight process-event-sources custom-checks queued-wakes relay-polling'

# assert_deny_rule <need>: a blocked stop whose only need is <need> writes one
# deny row whose rule names that need - never free text, a task, path or count.
assert_deny_rule() {
  local need=$1 dir log status rules
  dir=$(make_primary_dir "$TMP_ROOT/hook-deny-rule-$need")
  need_fixture "$dir" "$need"
  log="$dir/events.jsonl"
  printf '{"stop_hook_active":false}' \
    | PATH="$BLIND_BIN:$PATH" FM_HOME="$dir" FM_GUARD_EVENT_LOG="$log" bash "$dir/bin/fm-turnend-guard.sh" >/dev/null 2>&1
  status=$?
  expect_code 2 "$status" "the $need stop must still block"
  rules=$(jq -r 'select(.guard == "turnend-supervision-block" and .decision == "deny") | .rule' "$log")
  [ "$rules" = "$need" ] || fail "the $need deny row must carry rule $need, got: $(cat "$log" 2>/dev/null)"
  pass "fm-turnend-guard: a $need block records rule $need"
}

test_hook_deny_rule_tasks_in_flight() { assert_deny_rule tasks-in-flight; }
test_hook_deny_rule_process_event_sources() { assert_deny_rule process-event-sources; }
test_hook_deny_rule_custom_checks() { assert_deny_rule custom-checks; }
test_hook_deny_rule_queued_wakes() { assert_deny_rule queued-wakes; }
test_hook_deny_rule_relay_polling() { assert_deny_rule relay-polling; }

# Precedence: the rule names the same need the refusal text names, the first in
# tasks, sources, checks, queued wakes, relay order.
test_hook_deny_rule_follows_refusal_precedence() {
  local dir log out rules
  dir=$(make_primary_dir "$TMP_ROOT/hook-deny-rule-precedence")
  for need in $TURNEND_NEED_RULES; do need_fixture "$dir" "$need"; done
  log="$dir/events.jsonl"
  out=$(printf '{"stop_hook_active":false}' \
    | PATH="$BLIND_BIN:$PATH" FM_HOME="$dir" FM_GUARD_EVENT_LOG="$log" bash "$dir/bin/fm-turnend-guard.sh" 2>&1)
  assert_contains "$out" '1 task(s) in flight' "with every need present the refusal must name tasks in flight"
  rules=$(jq -r 'select(.decision == "deny") | .rule' "$log")
  [ "$rules" = tasks-in-flight ] || fail "with every need present the deny rule must be tasks-in-flight, got: $rules"
  pass "fm-turnend-guard: the deny rule follows the refusal text's need precedence"
}

# Metrics pair a recovery allow with the denies it clears only by rule
# (bin/fm-guard-metrics.sh), so the Claude path's deny, budget-exhausted warn,
# budget-unavailable warn and recovery allow all carry the same need rule.
test_hook_claude_mode_every_event_carries_the_need_rule() {
  local dir log pid identity i bad
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-event-rules")
  : > "$dir/state/task1.meta"
  log="$dir/state/guard-events.jsonl"
  for i in 1 2 3 4; do
    PATH="$BLIND_BIN:$PATH" FM_GUARD_EVENT_LOG="$log" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 run_hook_claude "$dir" true >/dev/null 2>&1
  done
  [ "$(jq -c 'select(.decision == "deny")' "$log" | wc -l | tr -d ' ')" = 3 ] || fail "expected three charged denies: $(cat "$log")"
  [ "$(jq -c 'select(.decision == "warn" and .cleared_by == "budget-exhausted")' "$log" | wc -l | tr -d ' ')" = 1 ] \
    || fail "expected one budget-exhausted warn: $(cat "$log")"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify the recovery watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  PATH="$BLIND_BIN:$PATH" FM_GUARD_EVENT_LOG="$log" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 run_hook_claude "$dir" false >/dev/null 2>&1
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ "$(jq -c 'select(.decision == "allow" and .cleared_by == "continue")' "$log" | wc -l | tr -d ' ')" = 1 ] \
    || fail "expected one recovery allow: $(cat "$log")"
  # The unwritable-budget warn takes its own home.
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-event-rules-unbudgeted")
  : > "$dir/state/task1.meta"
  mkdir "$dir/state/.turnend-claude-blocks"
  PATH="$BLIND_BIN:$PATH" FM_GUARD_EVENT_LOG="$log" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 run_hook_claude "$dir" true >/dev/null 2>&1
  [ "$(jq -c 'select(.decision == "warn" and .cleared_by == "budget-unavailable")' "$log" | wc -l | tr -d ' ')" = 1 ] \
    || fail "expected one budget-unavailable warn: $(cat "$log")"
  bad=$(jq -c 'select(.rule != "tasks-in-flight")' "$log")
  [ -z "$bad" ] || fail "every turn-end event for a tasks-in-flight home must carry rule tasks-in-flight: $bad"
  pass "fm-turnend-guard: deny, both warns and the recovery allow carry the same need rule"
}

# guard_outcome <guard-script> <home> <log> [claude]: exit code, then stdout,
# then stderr, for one stop of a home that has no live supervision.
guard_outcome() {
  local guard=$1 home=$2 log=$3 mode=${4:-} out err status
  out=$(mktemp "$TMP_ROOT/outcome.XXXXXX")
  err=$(mktemp "$TMP_ROOT/outcome.XXXXXX")
  if [ "$mode" = claude ]; then
    printf '{"stop_hook_active":true,"session_id":"sess-claude-mode"}' \
      | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" FM_GUARD_EVENT_LOG="$log" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 \
        bash "$guard" --claude >"$out" 2>"$err"
  else
    printf '{"stop_hook_active":false}' \
      | PATH="$BLIND_BIN:$PATH" FM_HOME="$home" FM_GUARD_EVENT_LOG="$log" bash "$guard" >"$out" 2>"$err"
  fi
  status=$?
  printf 'exit=%s\n--stdout--\n%s\n--stderr--\n%s\n' "$status" "$(cat "$out")" "$(cat "$err")"
  rm -f "$out" "$err"
}

# outcome_series <copy> <mode> <n>: run stops 1..n of one home copy and print
# each stop's outcome in order, with the copy's own path made neutral.
outcome_series() {
  local copy=$1 mode=$2 n=$3 home k out
  home=$(cd "$copy" && pwd)
  for k in $(seq 1 "$n"); do
    out=$(guard_outcome "$copy/bin/fm-turnend-guard.sh" "$home" "$copy/events.jsonl" "$mode")
    printf 'stop %s %s\n' "$k" "${out//$home/<home>}"
  done
}

# Telemetry only: for every need, on the default path and through the Claude
# path's three charged blocks and budget-exhausted warn, the guard's exit code,
# stdout and stderr match (a) the same stops with a broken event writer, which
# no telemetry argument can reach, and (b) while this branch still diverges from
# main, the guard as it was at the merge-base.
test_hook_event_rule_leaves_decision_and_refusal_unchanged() {
  local need mode last dir base ref want got compared=0
  base=''
  for ref in origin/main refs/remotes/origin/main main refs/heads/main; do
    git -C "$ROOT" rev-parse --verify -q "$ref^{commit}" >/dev/null || continue
    base=$(git -C "$ROOT" merge-base HEAD "$ref" 2>/dev/null) && break
  done
  [ "$base" != "$(git -C "$ROOT" rev-parse HEAD)" ] || base=''
  for need in $TURNEND_NEED_RULES; do
    for mode in default claude; do
      last=1
      [ "$mode" = default ] || last=4
      dir=$(make_primary_dir "$TMP_ROOT/hook-identical-$need-$mode")
      need_fixture "$dir" "$need"
      cp -R "$dir" "$dir.broken"
      printf '#!/usr/bin/env bash\nexit 1\n' > "$dir.broken/bin/fm-guard-event.sh"
      want=$(outcome_series "$dir" "${mode#default}" "$last")
      got=$(outcome_series "$dir.broken" "${mode#default}" "$last")
      [ "$got" = "$want" ] \
        || fail "$need/$mode: the guard's output depends on its event writer"$'\n'"with writer: $want"$'\n'"broken writer: $got"
      if [ -n "$base" ]; then
        dir=$(make_primary_dir "$TMP_ROOT/hook-identical-$need-$mode-base")
        need_fixture "$dir" "$need"
        git -C "$ROOT" show "$base:bin/fm-turnend-guard.sh" > "$dir/bin/fm-turnend-guard.sh"
        got=$(outcome_series "$dir" "${mode#default}" "$last")
        [ "$got" = "$want" ] \
          || fail "$need/$mode: the guard's output differs from the merge-base guard"$'\n'"head: $want"$'\n'"base: $got"
        compared=$((compared + 1))
      fi
    done
  done
  pass "fm-turnend-guard: the event rule leaves exit code, stdout and stderr unchanged ($compared merge-base comparisons)"
}

test_repair_line_names_the_exact_arm_commands() {
  local home render out
  home="$TMP_ROOT/repair-line-home"
  mkdir -p "$home/state" "$home/config"
  render="$ROOT/bin/fm-supervision-instructions.sh"
  out=$(FM_HOME="$home" "$render" --harness claude --repair-line)
  assert_contains "$out" "$ROOT/bin/fm-claude-stop-autoarm.sh" \
    "the Claude repair line must name this home's exact Stop auto-arm command"
  assert_contains "$out" "second manual cycle is wrong" \
    "the Claude repair line must say the Stop auto-arm owns continuity"
  assert_not_contains "$out" "inspect the hook registration" \
    "the Claude repair line is still a pointer"
  out=$(FM_HOME="$home" "$render" --harness cursor --repair-line)
  assert_contains "$out" "$ROOT/bin/fm-watch-arm.sh" \
    "the Cursor repair line must name the park command the stop-hook park itself runs"
  assert_contains "$out" "stop-hook park" "the Cursor repair line lost its park ownership"
  assert_not_contains "$out" "inspect the hook registration" \
    "the Cursor repair line is still a pointer"
  pass "fm-supervision-instructions: Claude and Cursor repair lines carry the exact arm commands"
}

test_predicate_healthy_no_inflight() {
  local state="$TMP_ROOT/pred-empty/state"
  mkdir -p "$state"
  fm_supervision_needed "$state" && fail "an empty home must not need supervision"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "expected zero in-flight, got $FM_SUP_IN_FLIGHT"
  [ "$(sup_verdict "$state")" = "live idle never" ] || fail "an empty home must read idle: $(sup_verdict "$state")"
  pass "fm_supervision_needed: false with no state/*.meta at all, so the verdict is idle"
}

test_predicate_unhealthy_no_beacon() {
  local state="$TMP_ROOT/pred-nobeat/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  fm_supervision_needed "$state" || fail "an in-flight task must need supervision"
  [ "$FM_SUP_IN_FLIGHT" -eq 1 ] || fail "expected 1 in-flight, got $FM_SUP_IN_FLIGHT"
  [ "$(sup_verdict "$state")" = "off stale-beacon never" ] || fail "no beacon ever must read off: $(sup_verdict "$state")"
  pass "fm_supervision_liveness: off with in-flight task and no beacon ever"
}

test_predicate_unhealthy_stale_beacon() {
  local state="$TMP_ROOT/pred-stale/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  touch -t 202001010000 "$state/.last-watcher-beat"
  case "$(sup_verdict "$state")" in "off stale-beacon "*s\ ago) ;; *) fail "an ancient beacon must read stale: $(sup_verdict "$state")" ;; esac
  pass "fm_supervision_liveness: off with in-flight task and a beacon far outside the grace window"
}

test_predicate_healthy_fresh_beacon() {
  local state="$TMP_ROOT/pred-fresh/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  touch "$state/.last-watcher-beat"
  case "$(sup_verdict "$state")" in "off no-watcher "*s\ ago) ;; *) fail "a fresh beacon with no holder must read no-watcher: $(sup_verdict "$state")" ;; esac
  pass "fm_supervision_liveness: a fresh beacon with no live holder is no-watcher, not supervision"
}

test_predicate_queue_pending_flag() {
  local state="$TMP_ROOT/pred-queue/state"
  mkdir -p "$state/procevent"
  fm_supervision_needed "$state" 300 && fail "an empty home must not need supervision"
  : > "$state/procevent/lavish-final.source"
  fm_supervision_needed "$state" 300 || fail "the source must need supervision before its final capture"
  printf '%s\t1\tcheck\tprocevent:lavish-final:1\tcheck: procevent lavish lavish-final 1\n' \
    "$(date +%s)" > "$state/.wake-queue"
  rm "$state/procevent/lavish-final.source"
  fm_supervision_needed "$state" 300 || fail "retiring the last source must not suppress its unread final wake"
  [ "$FM_SUP_SOURCES" -eq 0 ] || fail "the terminal source must actually be absent"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "the pending wake must not depend on a live task"
  [ "$FM_SUP_QUEUE_PENDING" = true ] || fail "the final wake must remain pending"
  : > "$state/.wake-queue"
  fm_supervision_needed "$state" 300 && fail "an acknowledged last wake must release supervision need"
  [ "$FM_SUP_QUEUE_PENDING" = false ] || fail "the cleared queue must not remain pending"
  pass "fm_supervision_needed: a final unread wake survives source retirement and releases need after acknowledgement"
}

test_predicate_x_mode_needs_supervision() {
  local state="$TMP_ROOT/pred-x-mode/state"
  mkdir -p "$state"
  : > "$state/x-watch.check.sh"
  fm_supervision_needed "$state" 300 || fail "X-mode relay poll did not register as supervision need"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "X-mode relay poll must not count as an in-flight task"
  [ "$FM_SUP_NEEDED" = true ] || fail "X-mode relay poll must set FM_SUP_NEEDED"
  pass "fm_supervision_needed: X-mode relay poll needs supervision"
}

test_predicate_source_needs_supervision() {
  local state="$TMP_ROOT/pred-source/state"
  mkdir -p "$state/procevent"
  : > "$state/procevent/source-only.source"
  fm_supervision_needed "$state" || fail "a registered source must need supervision"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "a process-event source must not count as a task"
  [ "$FM_SUP_SOURCES" -eq 1 ] || fail "expected one registered process-event source"
  pass "fm_supervision_needed: source-only home needs supervision"
}

test_predicate_standing_detector_alone_needs_no_supervision() {
  local home="$TMP_ROOT/pred-detector" state
  state="$home/state"
  mkdir -p "$state"
  register_source() {  # <adapter> <source-id>
    FM_HOME="$home" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-procevent.sh" register "$1" "$2" -- /bin/true >/dev/null \
      || fail "could not register $2 with the $1 adapter"
  }
  register_source proc proc-guard
  fm_supervision_needed "$state" 300 && fail "the standing process pile-up detector alone must not need supervision"
  [ "$FM_SUP_SOURCES" -eq 0 ] || fail "the standing detector must not count as a registered source"
  register_source lavish other
  fm_supervision_needed "$state" || fail "a real source beside the detector must still need supervision"
  [ "$FM_SUP_SOURCES" -eq 1 ] || fail "expected exactly the real source to count, got $FM_SUP_SOURCES"
  register_source lavish proc-guard
  fm_supervision_status "$state" 300
  [ "$FM_SUP_SOURCES" -eq 2 ] || fail "another adapter registered under the detector's id must count, got $FM_SUP_SOURCES"
  pass "fm_supervision_needed: only the built-in standing process pile-up detector needs no supervision"
}

# Register a custom check the way an operator does, through the real
# bin/fm-check-register.sh, so these cases bind to the shipped registration
# artifacts rather than to a hand-written imitation of them.
register_custom_check() {
  local state=$1 id=$2
  printf '#!/usr/bin/env bash\nexit 0\n' > "$state/$id.check.sh"
  chmod 700 "$state/$id.check.sh"
  FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-check-register.sh" "$id" >/dev/null \
    || fail "fm-check-register.sh could not register $id"
}

test_predicate_registered_check_needs_supervision() {
  local state="$TMP_ROOT/pred-check/state"
  mkdir -p "$state"
  register_custom_check "$state" issue-comments
  fm_supervision_needed "$state" 300 || fail "a registered custom check did not register as supervision need"
  [ "$FM_SUP_IN_FLIGHT" -eq 0 ] || fail "a registered custom check must not count as an in-flight task"
  [ "$FM_SUP_CHECKS" -eq 1 ] || fail "expected one registered custom check, got $FM_SUP_CHECKS"
  pass "fm_supervision_needed: a registered custom check needs supervision with no task in flight"
}

test_predicate_registered_check_survives_rebinding_drift() {
  local state="$TMP_ROOT/pred-check-drift/state"
  mkdir -p "$state"
  register_custom_check "$state" issue-comments
  printf '#!/usr/bin/env bash\necho drifted\n' > "$state/issue-comments.check.sh"
  fm_supervision_needed "$state" 300 \
    || fail "an edited registered check must keep supervision on so the sweep can report the rejection"
  [ "$FM_SUP_CHECKS" -eq 1 ] || fail "expected the edited check to stay counted, got $FM_SUP_CHECKS"
  pass "fm_supervision_needed: a registered check whose bytes drifted still needs supervision"
}

test_predicate_unregistered_check_needs_nothing() {
  local state="$TMP_ROOT/pred-check-unregistered/state"
  mkdir -p "$state"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$state/rogue.check.sh"
  chmod 700 "$state/rogue.check.sh"
  if fm_supervision_needed "$state" 300; then
    fail "a check with no trust binding must not arm supervision"
  fi
  [ "$FM_SUP_CHECKS" -eq 0 ] || fail "an unregistered check must not be counted, got $FM_SUP_CHECKS"
  pass "fm_supervision_needed: false for a check.sh with no registration binding"
}

test_predicate_task_pr_poll_is_not_a_custom_check() {
  local state="$TMP_ROOT/pred-pr-poll/state"
  mkdir -p "$state"
  : > "$state/task1.meta"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$state/task1.check.sh"
  chmod 700 "$state/task1.check.sh"
  : > "$state/task1.pr-poll"
  fm_supervision_needed "$state" 300 || fail "the in-flight task itself must need supervision"
  [ "$FM_SUP_IN_FLIGHT" -eq 1 ] || fail "expected the task to be the one in-flight need, got $FM_SUP_IN_FLIGHT"
  [ "$FM_SUP_CHECKS" -eq 0 ] || fail "a task PR poll must not count as a registered custom check"
  pass "fm_supervision_needed: a task PR poll without a trust binding is not a registered custom check"
}

test_predicate_relay_shim_is_not_a_custom_check() {
  local state="$TMP_ROOT/pred-relay-not-custom/state"
  mkdir -p "$state"
  : > "$state/x-watch.check.sh"
  fm_supervision_needed "$state" 300 || fail "the relay poll must still need supervision"
  [ "$FM_SUP_CHECKS" -eq 0 ] || fail "the relay shim keeps its own trust path and must not be counted as a custom check"
  pass "fm_supervision_status: the relay shim is not counted as a registered custom check"
}

# --- SHARED LIVENESS LIBRARY: bin/fm-supervision-liveness-lib.sh ------------
#
# The library is the single owner of the liveness predicate every supervision
# guard branches on. Each case calls it in a subshell with its own state and
# model, so the sourced globals never leak into the test process. <source-state>
# exists only because bin/fm-wake-lib.sh creates its state dir on load; the
# probe state can therefore be a path that does not exist.

liveness_verdict() {  # <dir> <probe-state> <source-state> [model]
  local dir=$1 probe=$2 source_state=$3 model=${4:-persistent}
  FM_HOME="$dir" FM_STATE_OVERRIDE="$source_state" FM_SUPERVISION_MODEL="$model" \
    bash -c '
      . "$1/bin/fm-supervision-lib.sh"
      . "$1/bin/fm-wake-lib.sh"
      . "$1/bin/fm-supervision-liveness-lib.sh"
      fm_supervision_liveness "$2" 300
      printf "%s %s\n" "$FM_SUP_LIVE" "$FM_SUP_REASON"
    ' _ "$dir" "$probe"
}

test_liveness_off_for_stale_beacon_without_lock_owner() {
  local dir out
  dir=$(make_primary_dir "$TMP_ROOT/liveness-stale")
  : > "$dir/state/task1.meta"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(liveness_verdict "$dir" "$dir/state" "$dir/state")
  assert_equals "off stale-beacon" "$out" "a stale beacon with no lock owner must read off, not allow"
  pass "fm-supervision-liveness-lib: off for a stale beacon with no lock owner"
}

test_liveness_live_for_fresh_beacon_with_live_owner() {
  local dir pid identity out
  dir=$(make_primary_dir "$TMP_ROOT/liveness-live")
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify the live liveness watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(liveness_verdict "$dir" "$dir/state" "$dir/state")
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  assert_equals "live watcher" "$out" "a fresh beacon with a live identity-matched owner must read live"
  pass "fm-supervision-liveness-lib: live for a fresh beacon with a live lock owner"
}

test_liveness_off_for_fresh_beacon_without_lock_owner() {
  local dir out
  dir=$(make_primary_dir "$TMP_ROOT/liveness-fresh-no-owner")
  : > "$dir/state/task1.meta"
  touch "$dir/state/.last-watcher-beat"
  out=$(liveness_verdict "$dir" "$dir/state" "$dir/state")
  assert_equals "off no-watcher" "$out" "a leftover beacon alone must never satisfy the lock-owner check"
  pass "fm-supervision-liveness-lib: off for a fresh beacon with no live lock owner"
}

test_liveness_unknown_for_unreadable_state_dir() {
  local dir out
  dir=$(make_primary_dir "$TMP_ROOT/liveness-unknown")
  out=$(liveness_verdict "$dir" "$dir/no-such-state" "$dir/state")
  assert_equals "unknown unreadable" "$out" "an unreadable state dir must read unknown, never an empty home"
  pass "fm-supervision-liveness-lib: unknown for an unreadable state directory"
}

test_liveness_away_daemon_owns_between_watcher_cycles() {
  local dir pid out
  dir=$(make_away_home_between_cycles "$TMP_ROOT/liveness-away-daemon")
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify the live away-mode daemon"
  }
  out=$(liveness_verdict "$dir" "$dir/state" "$dir/state")
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  assert_equals "live away-daemon" "$out" "a live identity-matched away daemon with a fresh beacon is the away-mode owner proof"
  pass "fm-supervision-liveness-lib: the away/quiet-daemon ownership proof lives in the shared predicate"
}

# --- HOOK: bin/fm-turnend-guard.sh ------------------------------------------
#
# Each scenario gets its own directory carrying a copy of the two guard scripts
# under bin/, so the hook (invoked by absolute path) resolves its own FM_ROOT to
# that scenario dir regardless of the test's cwd.

install_guard_scripts() {
  local dir=$1
  mkdir -p "$dir/bin"
  cp "$ROOT/bin/fm-turnend-guard.sh" "$dir/bin/fm-turnend-guard.sh"
  cp "$ROOT/bin/fm-turnend-guard-grok.sh" "$dir/bin/fm-turnend-guard-grok.sh"
  cp "$ROOT/bin/fm-operational-input.sh" "$dir/bin/fm-operational-input.sh"
  cp "$ROOT/bin/fm-supervision-instructions.sh" "$dir/bin/fm-supervision-instructions.sh"
  cp "$ROOT/bin/fm-harness.sh" "$dir/bin/fm-harness.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-supervision-liveness-lib.sh" "$dir/bin/fm-supervision-liveness-lib.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-guard-event.sh" "$dir/bin/fm-guard-event.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-secondmate-parent-lib.sh" "$dir/bin/fm-secondmate-parent-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$ROOT/bin/fm-omp-process-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  # Launch probe sibling of fm-cursor-lib.sh; keep it next to the copy so a
  # fixture that ever verifies an executable does not source a missing file.
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-dsh-lib.sh" "$dir/bin/fm-dsh-lib.sh"
  mkdir -p "$dir/docs"
  cp -R "$ROOT/docs/supervision-protocols" "$dir/docs/supervision-protocols"
  chmod +x "$dir/bin/fm-turnend-guard.sh" "$dir/bin/fm-turnend-guard-grok.sh" "$dir/bin/fm-operational-input.sh" "$dir/bin/fm-supervision-instructions.sh" "$dir/bin/fm-harness.sh"
}

mark_codex_hook_root() {
  local dir=$1
  mkdir -p "$dir/.codex"
  printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"fm-turnend-guard.sh"}]}]}}\n' > "$dir/.codex/hooks.json"
}

# A primary-shaped checkout: plain (non-worktree) git repo, AGENTS.md, bin/,
# state/ - everything the hook's scoping check requires to treat it as primary.
make_primary_dir() {
  local dir=$1
  mkdir -p "$dir/state"
  git init -q "$dir"
  git -C "$dir" commit -q --allow-empty -m init
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# Same shape as primary, plus the .fm-secondmate-home marker bin/fm-home-seed.sh
# writes at seed time (regardless of treehouse-lease or git-clone acquisition).
make_secondmate_dir() {
  local dir=$1
  make_primary_dir "$dir" >/dev/null
  printf 'sm-test-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

# A genuine linked `git worktree` of a base repo - the shape bin/fm-spawn.sh
# always hands crewmate/scout tasks working on firstmate itself. git-dir and
# git-common-dir differ here, unlike a plain checkout.
make_crewmate_worktree_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/turnend-guard-test-branch
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# A secondmate home's OWN child crew/scout worktree: a genuine linked git
# worktree of the secondmate home, so git-dir != git-common-dir exactly as for a
# main-home child worktree. A child worktree never carries the gitignored
# .fm-secondmate-home marker, so the marker force-include never fires for it and
# it stays exempt through the linked-worktree git-dir test.
make_secondmate_child_worktree_dir() {
  local home=$1 dir=$2
  git -C "$home" worktree add --quiet -b fm/turnend-secondmate-child "$dir"
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf '%s\n' "$dir"
}

# A treehouse-leased secondmate HOME: a genuine linked `git worktree` (git-dir !=
# git-common-dir, exactly like a default treehouse-leased home) that DOES carry a
# valid .fm-secondmate-home marker. This is the production topology the plain
# git-init secondmate fixture cannot represent; the guard must force-INCLUDE it
# as a guarded primary via the marker, not exempt it as a linked worktree.
make_secondmate_linked_home_dir() {
  local base=$1 dir=$2
  fm_git_worktree "$base" "$dir" fm/turnend-secondmate-linked-home
  mkdir -p "$dir/state"
  : > "$dir/AGENTS.md"
  install_guard_scripts "$dir"
  printf 'sm-linked-1\n' > "$dir/.fm-secondmate-home"
  printf '%s\n' "$dir"
}

run_hook() {
  local dir=$1 stop_active=$2 home
  home=$(cd "$dir" && pwd)
  printf '{"stop_hook_active":%s}' "$stop_active" | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1
}

nonexistent_pid() {
  local pid=999999
  while kill -0 "$pid" 2>/dev/null; do
    pid=$((pid + 1))
  done
  printf '%s\n' "$pid"
}

watcher_identity() {
  local dir=$1 pid=$2
  FM_STATE_OVERRIDE="$dir/state" bash -c '. "$1"; fm_pid_identity "$2"' _ "$dir/bin/fm-wake-lib.sh" "$pid"
}

record_watcher_lock() {
  local dir=$1 pid=$2 identity=$3 root bin_dir
  root=$(cd "$dir" && pwd)
  bin_dir=$(cd "$dir/bin" && pwd)
  mkdir -p "$dir/state/.watch.lock"
  printf '%s\n' "$pid" > "$dir/state/.watch.lock/pid"
  printf '%s\n' "$root" > "$dir/state/.watch.lock/fm-home"
  printf '%s\n' "$bin_dir/fm-watch.sh" > "$dir/state/.watch.lock/watcher-path"
  printf '%s\n' "$identity" > "$dir/state/.watch.lock/pid-identity"
}

test_hook_silent_when_no_work_in_flight() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-idle")
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must exit 0 with no in-flight work"
  [ -z "$out" ] || fail "hook produced output with no in-flight work: $out"
  pass "fm-turnend-guard: silent no-op with nothing in flight"
}

test_hook_blocks_when_fresh_beacon_has_no_live_lock() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fresh-no-lock")
  : > "$dir/state/task1.meta"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when a fresh beacon has no live watcher lock"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks when a fresh beacon has no live watcher lock"
}

test_hook_blocks_source_only_home() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-source-only")
  mkdir -p "$dir/state/procevent"
  : > "$dir/state/procevent/source-only.source"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "non-Claude hook must block when a source-only home has no watcher"
  assert_contains "$out" "1 process-event source(s) registered" "block reason must identify the source-only supervision need"
  pass "fm-turnend-guard: non-Claude path blocks a source-only home"
}

test_hook_blocks_when_dead_lock_has_fresh_beacon() {
  local dir dead out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-dead-lock-fresh")
  dead=$(nonexistent_pid)
  : > "$dir/state/task1.meta"
  record_watcher_lock "$dir" "$dead" "dead watcher identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when the watcher lock pid is dead despite a fresh beacon"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks on a dead watcher lock even when the beacon is fresh"
}

test_hook_silent_with_live_lock_and_fresh_beacon() {
  local dir pid identity out status ready hold signal current alive
  dir=$(make_primary_dir "$TMP_ROOT/hook-live-lock-fresh")
  : > "$dir/state/task1.meta"
  ready="$dir/holder-ready"
  hold="$dir/holder-hold"
  mkfifo "$ready" "$hold" || fail "could not create live watcher holder FIFOs"
  exec 3<>"$ready"
  # Signal only after bash has exec'd and opened its bounded, builtin-only wait.
  bash -c '
    exec 4<>"$1"
    printf "ready\n" >&3
    exec 3>&-
    IFS= read -r -t 60 -u 4 _  # fixed-wait: pacing - the holder leak cap; the test releases it, so nothing here decides pass/fail
  ' _ "$hold" &
  pid=$!
  signal=''
  until IFS= read -r -t 1 -u 3 signal; do kill -0 "$pid" 2>/dev/null || break; done  # fixed-wait: pacing - a one-second read slice repeated while the holder lives; not a deadline
  if [ "$signal" != ready ]; then
    printf 'live watcher holder readiness failed: pid=%s ready=%s hold=%s\n' "$pid" "$ready" "$hold" >&2
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    exec 3>&-
    rm -f "$ready" "$hold"
    fail "live watcher holder did not become ready"
  fi
  exec 3>&-
  identity=$(watcher_identity "$dir" "$pid") || {
    printf 'could not identify ready live watcher holder: pid=%s home=%s\n' "$pid" "$dir" >&2
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -f "$ready" "$hold"
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  if [ "$status" -ne 0 ] || [ -n "$out" ]; then
    current=$(watcher_identity "$dir" "$pid" 2>&1) || true
    alive=false
    kill -0 "$pid" 2>/dev/null && alive=true
    {
      printf 'live watcher hook failure: status=%s pid=%s alive=%s\n' "$status" "$pid" "$alive"
      printf 'hook output:\n%s\nrecorded identity: %s\ncurrent identity: %s\n' "$out" "$identity" "$current"
      printf 'home=%s state=%s lock=%s watcher=%s beacon=%s verdict=%s\n' \
        "$dir" "$dir/state" "$dir/state/.watch.lock" "$dir/bin/fm-watch.sh" \
        "$dir/state/.last-watcher-beat" "$(FM_HOME=$dir sup_verdict "$dir/state" "$dir/bin/fm-watch.sh")"
      printf 'hook env: FM_HOME=%s CLAUDECODE=1 PATH=%s\n' "$dir" "$BLIND_BIN:$PATH"
      printf 'identity env: FM_STATE_OVERRIDE=%s\n' "$dir/state"
    } >&2
  fi
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -f "$ready" "$hold"
  expect_code 0 "$status" "hook must exit 0 with a live identity-matched watcher lock and fresh beacon"
  [ -z "$out" ] || fail "hook produced output despite a live fresh watcher lock: $out"
  pass "fm-turnend-guard: silent no-op with a live watcher lock and fresh beacon"
}

test_hook_non_claude_health_ignores_claude_budget_contention() {
  local dir home pid identity holder harness payload out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-non-claude-budget-contention")
  home=$(cd "$dir" && pwd)
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify non-Claude contention watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  printf 'session=claude-episode\ncount=3\nepoch=9\n' > "$dir/state/.turnend-claude-blocks"
  printf 'notice-state\n' > "$dir/state/.claude-autoarm-failure-notified"
  printf 'alarm-state\n' > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.turnend-claude-blocks.lock"
  printf '%s\n' "$holder" > "$dir/state/.turnend-claude-blocks.lock/pid"
  while IFS='|' read -r harness payload; do
    out=$(printf '%s' "$payload" | FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
    expect_code 0 "$status" "$harness healthy path must ignore Claude budget-lock contention"
    [ -z "$out" ] || fail "$harness healthy path produced output: $out"
    [ "$(cat "$dir/state/.turnend-claude-blocks")" = $'session=claude-episode\ncount=3\nepoch=9' ] \
      || fail "$harness healthy path mutated the Claude block budget"
    [ "$(cat "$dir/state/.claude-autoarm-failure-notified")" = notice-state ] \
      || fail "$harness healthy path mutated the Claude failure notice"
    [ "$(cat "$dir/state/.claude-autoarm-failure-alarmed")" = alarm-state ] \
      || fail "$harness healthy path mutated the Claude attended alarm"
    [ "$(cat "$dir/state/.turnend-claude-blocks.lock/pid")" = "$holder" ] \
      || fail "$harness healthy path replaced the Claude budget-lock owner"
  done <<EOF
default|{"stop_hook_active":false}
Codex|{"cwd":"$dir","stop_hook_active":false}
OpenCode|{"stop_hook_active":false}
Pi|{"stop_hook_active":false}
pi-signed|{"stop_hook_active":false}
omp|{"stop_hook_active":false}
Grok|{"sessionId":"grok-session","stopHookActive":false}
Kimi|{"stop_hook_active":false}
EOF
  kill "$holder" "$pid" 2>/dev/null || true
  wait "$holder" "$pid" 2>/dev/null || true
  pass "fm-turnend-guard: healthy non-Claude harness paths ignore Claude episode contention"
}

test_hook_blocks_with_live_lock_and_stale_beacon() {
  local dir pid identity out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-live-lock-stale")
  : > "$dir/state/task1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "hook must block when a live watcher lock has an ancient beacon"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks on a live watcher lock with an ancient beacon"
}

test_hook_blocks_when_unhealthy_in_primary() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-block")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block (exit 2) when in-flight work has no live watcher"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks with the exact required reason in the primary when unhealthy"
}

test_hook_blocks_from_fm_home_state() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fm-home")
  home="$TMP_ROOT/hook-fm-home-op"
  mkdir -p "$home/state"
  : > "$home/state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 2 "$status" "hook must inspect the active FM_HOME state dir"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: blocks from active FM_HOME state, not only repo-root state"
}

test_hook_x_mode_reason_sources_cadence() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-x-mode")
  home=$(cd "$dir" && pwd)
  mkdir -p "$dir/config"
  : > "$dir/config/x-mode.env"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must block when in-flight X-mode work has no live watcher"
  assert_contains "$out" "source '$home/config/x-mode.env' first" "block reason must source the effective X-mode cadence"
  pass "fm-turnend-guard: X-mode repair reason sources the cadence config"
}

test_hook_x_mode_only_blocks_in_default_mode() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-x-mode-only")
  : > "$dir/state/x-watch.check.sh"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "default hook mode must block an X-mode-only blind turn"
  assert_contains "$out" "X-mode relay polling needs supervision" "X-mode-only blind stop must identify its supervision need"
  pass "fm-turnend-guard: X-mode-only supervision remains guarded in default mode"
}

test_hook_registered_check_only_blocks_with_check_banner() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-check-only")
  register_custom_check "$dir/state" issue-comments
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "default hook mode must block a registered-check-only blind turn"
  assert_contains "$out" "1 registered custom check(s), but no live watcher" "check-only blind stop must identify its supervision need"
  assert_not_contains "$out" "X-mode relay polling needs supervision" "check-only blind stop must not be misreported as relay polling"
  pass "fm-turnend-guard: registered-check-only supervision is named in the block banner"
}

test_hook_queue_only_blocks_with_queue_banner() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-queue-only")
  printf '%s\t1\tcheck\tprocevent:lavish-final:1\tcheck: procevent lavish lavish-final 1\n' \
    "$(date +%s)" > "$dir/state/.wake-queue"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "default hook mode must block a queue-only blind turn"
  assert_contains "$out" "●  Unread wake(s) queued, but no live watcher holds this home lock" \
    "queue-only blind stop must identify its supervision need"
  assert_not_contains "$out" "X-mode relay polling needs supervision" "queue-only blind stop must not be misreported as relay polling"
  pass "fm-turnend-guard: an unread-wake-only supervision need is named in the block banner"
}

test_hook_ignores_repo_state_when_fm_home_set() {
  local dir home out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-fm-home-ignore-root")
  home="$TMP_ROOT/hook-fm-home-quiet"
  mkdir -p "$home/state"
  : > "$dir/state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 0 "$status" "hook must ignore repo-root state when FM_HOME selects another state dir"
  [ -z "$out" ] || fail "hook produced output from stale repo-root state despite FM_HOME: $out"
  pass "fm-turnend-guard: ignores stale repo-root state when FM_HOME is set"
}

test_hook_uses_state_override() {
  local dir home state out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-state-override")
  home="$TMP_ROOT/hook-state-override-home"
  state="$TMP_ROOT/hook-state-override-active"
  mkdir -p "$home/state" "$state"
  : > "$state/task1.meta"
  out=$(printf '{"stop_hook_active":false}' | PATH="$BLIND_BIN:$PATH" CLAUDECODE=1 FM_HOME="$home" FM_STATE_OVERRIDE="$state" bash "$dir/bin/fm-turnend-guard.sh" 2>&1); status=$?
  expect_code 2 "$status" "hook must let FM_STATE_OVERRIDE win over FM_HOME/state"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: uses FM_STATE_OVERRIDE ahead of FM_HOME/state"
}

test_hook_loop_guard_allows_retry() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-loopguard")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" true); status=$?
  expect_code 0 "$status" "hook must allow the stop when stop_hook_active is already true"
  [ -z "$out" ] || fail "hook produced output on the loop-guarded retry: $out"
  pass "fm-turnend-guard: stop_hook_active=true always allows the stop (never blocks twice in one turn)"
}

# A secondmate's OWN home runs a primary firstmate session and must be guarded
# exactly like the main primary. This was the guard's proven blind spot: the
# .fm-secondmate-home marker used to early-exit here, so an overnight secondmate
# could end a turn with an unsupervised child and sit blind. Removing that marker
# check makes the guard fire.
test_hook_blocks_in_secondmate_own_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must guard a secondmate's own home like the main primary when unhealthy"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks a blind turn end in a secondmate's own home (.fm-secondmate-home no longer excludes it)"
}

# Idle-by-default: an empty-queue secondmate has no in-flight meta, so the guard
# exits at the in-flight gate - never forcing a busy continuation loop.
test_hook_silent_in_idle_secondmate_home() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-idle")
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must stay silent in an idle, empty-queue secondmate home"
  [ -z "$out" ] || fail "idle secondmate home produced guard output: $out"
  pass "fm-turnend-guard: idle-by-default - silent in a secondmate home with nothing in flight"
}

# The stop_hook_active loop guard bounds the secondmate to one forced
# continuation per turn, exactly as it does for the main primary - no wedged,
# un-endable session.
test_hook_secondmate_loop_guard_allows_retry() {
  local dir out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-loopguard")
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" true); status=$?
  expect_code 0 "$status" "hook must allow the stop in a secondmate home when stop_hook_active is already true"
  [ -z "$out" ] || fail "secondmate loop-guarded retry produced output: $out"
  pass "fm-turnend-guard: stop_hook_active=true allows the stop in a secondmate home (never blocks twice in one turn)"
}

# The guard's half of the deferred-death recovery loop in a secondmate home,
# proven deterministically without a live model or any daemon: silent while the
# watcher is live (the secondmate ends its turn and relies on the background
# re-invoke), then blocks to force the re-arm once the watcher has exited and a
# second child event lands. The live half - that Claude Code autonomously
# re-invokes the model when the background watcher exits (Mechanism A) - is a
# harness property recorded empirically in docs/turnend-guard.md; it needs a live
# session and cannot be a hermetic CI assertion.
test_hook_secondmate_reinvoke_recovery_loop() {
  local dir pid identity out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-secondmate-reinvoke")
  : > "$dir/state/child1.meta"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "secondmate turn must end silently while its watcher is live (Stop #1)"
  [ -z "$out" ] || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "guard nagged a healthy secondmate at Stop #1: $out"
  }
  # The watcher exits on the wake (its normal lifecycle) and a SECOND child event
  # lands. On the re-invoked recovery turn the secondmate must re-arm; if it did
  # not, the guard blocks that turn's end and forces the re-arm (Stop #2).
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  : > "$dir/state/child2.meta"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "secondmate recovery turn must not end blind after the watcher exits (Stop #2)"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: secondmate deferred-death recovery - silent while watched, forces re-arm once the watcher exits"
}

# The marker force-include must guard only the secondmate's OWN home, never its
# children: a secondmate's linked crew/scout worktree carries no marker, so it
# stays exempt by the same git-dir/git-common-dir test that exempts the main
# home's children.
test_hook_silent_in_secondmate_child_worktree() {
  local home dir out status
  home=$(make_secondmate_dir "$TMP_ROOT/hook-sm-child-home")
  dir="$TMP_ROOT/hook-sm-child-wt"
  make_secondmate_child_worktree_dir "$home" "$dir" >/dev/null
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must stay exempt in a secondmate's own child crew/scout worktree"
  [ -z "$out" ] || fail "hook produced output inside a secondmate's child worktree: $out"
  pass "fm-turnend-guard: inert in a secondmate's own child worktree (linked git worktree) even when unhealthy"
}

# THE regression the plain git-init fixtures masked: a treehouse-leased secondmate
# home is a genuine LINKED worktree (git-dir != git-common-dir), which the
# remove-only form wrongly exempted. With the marker force-include, its own
# primary session is GUARDED. The test asserts the fixture really is a linked
# worktree so it can never silently regress back into a plain-checkout shape.
test_hook_blocks_in_treehouse_leased_secondmate_home() {
  local base dir gd gcd out status
  base="$TMP_ROOT/hook-sm-leased-base"
  dir="$TMP_ROOT/hook-sm-leased-home"
  make_secondmate_linked_home_dir "$base" "$dir" >/dev/null
  gd=$(git -C "$dir" rev-parse --git-dir)
  gcd=$(git -C "$dir" rev-parse --git-common-dir)
  [ "$gd" != "$gcd" ] || fail "leased-home fixture must be a linked worktree (git-dir != git-common-dir), got equal: $gd"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "hook must GUARD a treehouse-leased (linked) secondmate home via its marker when unhealthy"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  assert_contains "$out" "TURN WOULD END BLIND" "block banner must read as an alarm"
  pass "fm-turnend-guard: blocks a blind turn end in a treehouse-leased LINKED secondmate home (marker force-include)"
}

# Anti-spoof: a linked worktree with an INVALID (empty) marker must NOT be
# force-included. Marker validation rejects it, so it falls through to the
# linked-worktree exemption and stays exempt - a stray/empty marker file can
# never spoof a child worktree into being guarded.
test_hook_exempts_linked_worktree_with_stray_marker() {
  local base dir out status
  base="$TMP_ROOT/hook-stray-marker-base"
  dir="$TMP_ROOT/hook-stray-marker-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/.fm-secondmate-home"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "an empty/invalid marker must not spoof force-inclusion in a linked worktree"
  [ -z "$out" ] || fail "stray empty marker wrongly force-included a linked worktree: $out"
  pass "fm-turnend-guard: an invalid (empty) marker cannot spoof inclusion; linked worktree stays exempt"
}

# Anti-spoof under any locale: a NON-ASCII marker id must be REJECTED by the
# ASCII-only (C-collation) allowlist, so it can never force-include a linked
# worktree even where the ambient locale's collation would treat it as a letter.
# Rejection -> git-dir exemption -> the linked worktree stays exempt.
test_hook_exempts_linked_worktree_with_non_ascii_marker() {
  local base dir out status
  base="$TMP_ROOT/hook-nonascii-marker-base"
  dir="$TMP_ROOT/hook-nonascii-marker-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  printf 'caf\xc3\xa9\n' > "$dir/.fm-secondmate-home"
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "a non-ASCII marker id must not spoof force-inclusion in a linked worktree"
  [ -z "$out" ] || fail "non-ASCII marker wrongly force-included a linked worktree: $out"
  pass "fm-turnend-guard: a non-ASCII marker cannot spoof inclusion; linked worktree stays exempt"
}

test_hook_silent_in_crewmate_worktree() {
  local base dir out status
  base="$TMP_ROOT/hook-crew-base"
  dir="$TMP_ROOT/hook-crew-wt"
  make_crewmate_worktree_dir "$base" "$dir" >/dev/null
  : > "$dir/state/task1.meta"
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "hook must never block inside a crewmate task worktree"
  [ -z "$out" ] || fail "hook produced output inside a crewmate task worktree: $out"
  pass "fm-turnend-guard: inert in a crewmate/scout task worktree (linked git worktree) even when unhealthy"
}

test_hook_silent_without_jq() {
  local dir out status fakebin tool tool_path
  dir=$(make_primary_dir "$TMP_ROOT/hook-nojq")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/hook-nojq-fake")
  for tool in bash sh git cat printf date uname stat mkdir dirname; do
    tool_path=$(command -v "$tool") || fail "test host must provide $tool"
    ln -s "$tool_path" "$fakebin/$tool"
  done
  out=$(printf '{"stop_hook_active":false}' | PATH="$fakebin" bash "$dir/bin/fm-turnend-guard.sh" 2>&1)
  status=$?
  expect_code 0 "$status" "hook must fail open (exit 0) when jq is unavailable"
  [ -z "$out" ] || fail "hook produced output without jq: $out"
  pass "fm-turnend-guard: fails open (never blocks) when jq is missing"
}

test_hook_silent_without_stdin() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-nostdin")
  : > "$dir/state/task1.meta"
  out=$(bash "$dir/bin/fm-turnend-guard.sh" < /dev/null 2>&1); status=$?
  expect_code 0 "$status" "hook must exit 0 on empty/absent stdin"
  [ -z "$out" ] || fail "hook produced output on empty stdin: $out"
  pass "fm-turnend-guard: silent no-op on empty stdin"
}

test_hook_runs_fast() {
  local dir home
  dir=$(make_primary_dir "$TMP_ROOT/hook-timing")
  home=$(cd "$dir" && pwd)
  : > "$dir/state/task1.meta"
  fm_assert_stubbed_hook "$dir" "$home" "$TMP_ROOT/hook-timing" false 2 sleep tmux herdr gh gh-axi curl ssh no-mistakes
  assert_contains "$FM_HOOK_OUT" "$REQUIRED_REASON" "unhealthy default hook path lost its required block reason"
  fm_assert_stubbed_hook "$dir" "$home" "$TMP_ROOT/hook-timing-fast" true 0 sleep git ps tmux herdr gh gh-axi curl ssh no-mistakes
  [ -z "$FM_HOOK_OUT" ] || fail "stop_hook_active fast path produced unexpected output: $FM_HOOK_OUT"
  pass "fm-turnend-guard: blocks without sleep or slow fleet probes, and stop_hook_active exits before git/ps probes"
}

test_grok_adapter_forces_one_resume_when_unhealthy() {
  local dir fakebin log out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-adapter-block")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-adapter-fakebin")
  log="$TMP_ROOT/grok-adapter-call.log"
  cat > "$fakebin/grok" <<EOF
#!/usr/bin/env bash
{
  printf 'active=%s\n' "\${GROK_TURNEND_GUARD_ACTIVE:-}"
  printf 'home=%s\n' "\${GROK_HOME:-}"
  printf 'args:'
  for arg in "\$@"; do
    printf ' <%s>' "\$arg"
  done
  printf '\n'
} >> "$log"
EOF
  chmod +x "$fakebin/grok"
  out=$(printf '{"sessionId":"session-test","hookEventName":"stop"}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "grok adapter must fail open after queuing a forced resume"
  [ -z "$out" ] || fail "grok adapter printed output: $out"
  assert_contains "$(cat "$log")" 'active=1' "grok adapter must mark its forced resume as loop-guarded"
  assert_contains "$(cat "$log")" '<--resume>' "grok adapter must resume the current session"
  assert_contains "$(cat "$log")" '<session-test>' "grok adapter must pass the hook session id"
  assert_not_contains "$(cat "$log")" '<--permission-mode>' "grok adapter must not add a stronger permission mode"
  assert_not_contains "$(cat "$log")" '<bypassPermissions>' "grok adapter must not bypass permissions on forced resume"
  assert_contains "$(cat "$log")" 'FIRSTMATE_OP: v1 turn-end-guard: TURN WOULD END BLIND' "grok adapter must retain the typed guard kind"
  pass "fm-turnend-guard-grok: forces one explicitly marked same-session resume when the shared predicate blocks"
}

test_grok_adapter_loop_guard_skips_resume() {
  local dir fakebin log out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-adapter-loop")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-adapter-loop-fakebin")
  log="$TMP_ROOT/grok-adapter-loop-call.log"
  cat > "$fakebin/grok" <<EOF
#!/usr/bin/env bash
printf 'called\n' >> "$log"
EOF
  chmod +x "$fakebin/grok"
  out=$(printf '{"sessionId":"session-test","hookEventName":"stop"}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" GROK_TURNEND_GUARD_ACTIVE=1 bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "grok adapter must allow its own forced resume turn to end"
  [ -z "$out" ] || fail "grok adapter printed output while loop-guarded: $out"
  [ ! -e "$log" ] || fail "grok adapter spawned another resume while loop-guarded: $(cat "$log")"
  pass "fm-turnend-guard-grok: legacy environment loop guard prevents a nested resume loop"
}

test_grok_adapter_native_false_blocks_without_resume() {
  local dir fakebin log out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-native-false")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-native-false-bin")
  log="$TMP_ROOT/grok-native-false.log"
  printf '#!/usr/bin/env bash\nprintf called >> %q\n' "$log" > "$fakebin/grok"
  chmod +x "$fakebin/grok"
  out=$(printf '%s' '{"sessionId":"native","stopHookActive":false}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 2 "$status" "native stopHookActive=false must return the shared blocking status"
  assert_contains "$out" 'TURN WOULD END BLIND' "native block must pass shared guard feedback to Grok"
  [ ! -e "$log" ] || fail "native path started grok --resume"
  pass "fm-turnend-guard-grok: native false delegates blocking feedback with zero resume processes"
}

test_grok_adapter_native_true_allows_without_resume() {
  local dir fakebin log out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-native-true")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-native-true-bin")
  log="$TMP_ROOT/grok-native-true.log"
  printf '#!/usr/bin/env bash\nprintf called >> %q\n' "$log" > "$fakebin/grok"
  chmod +x "$fakebin/grok"
  out=$(printf '%s' '{"sessionId":"native","stopHookActive":true}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "native stopHookActive=true must allow the bounded continuation to stop"
  [ -z "$out" ] || fail "native true produced output: $out"
  [ ! -e "$log" ] || fail "native true started grok --resume"
  pass "fm-turnend-guard-grok: native true remains bounded and starts no resume process"
}

test_grok_adapter_snake_case_native_and_camel_precedence() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-native-spellings")
  : > "$dir/state/task1.meta"
  out=$(printf '%s' '{"sessionId":"native","stop_hook_active":false}' | GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 2 "$status" "typed snake_case false must select native blocking"
  assert_contains "$out" 'TURN WOULD END BLIND' "snake_case native block lost feedback"
  out=$(printf '%s' '{"sessionId":"native","stopHookActive":true,"stop_hook_active":false}' | GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "camelCase true must win over snake_case false"
  out=$(printf '%s' '{"sessionId":"native","stopHookActive":false,"stop_hook_active":true}' | GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 2 "$status" "camelCase false must win over snake_case true"
  pass "fm-turnend-guard-grok: both spellings are typed and camelCase has deterministic precedence"
}

test_grok_adapter_invalid_inputs_start_neither_path() {
  local dir fakebin log payload out status
  dir=$(make_primary_dir "$TMP_ROOT/grok-invalid-inputs")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-invalid-bin")
  log="$TMP_ROOT/grok-invalid.log"
  printf '#!/usr/bin/env bash\nprintf called >> %q\n' "$log" > "$fakebin/grok"
  chmod +x "$fakebin/grok"
  for payload in \
    ' ' \
    '{' \
    '{"sessionId":"x","stopHookActive":"false"}' \
    '{"sessionId":"x","stop_hook_active":1}' \
    '{"sessionId":"x"}{"sessionId":"y"}' \
    '{"sessionId":"x","stopHookActive":false}{"sessionId":"y","stopHookActive":false}' \
    '{"sessionId":"x","stopHookActive":"bad","stopHookActive":false}' \
    '{"sessionId":"x","stop_hook_active":false,"stop_hook_active":false}' \
    '{"sessionId":"x","sessionId":"y"}'
  do
    out=$(printf '%s' "$payload" | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
    expect_code 0 "$status" "invalid Grok payload must conservatively allow without choosing a path"
    [ -z "$out" ] || fail "invalid Grok payload produced output: $out"
  done
  [ ! -e "$log" ] || fail "invalid Grok payload started a resume process"
  out=$(printf '%s' '{"sessionId":"x","stopHookActive":false}' | PATH="$fakebin:$PATH" GROK_WORKSPACE_ROOT="$TMP_ROOT/missing-grok-root" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "missing shared-guard prerequisite must conservatively allow"
  [ -z "$out" ] || fail "missing prerequisite produced output: $out"
  [ ! -e "$log" ] || fail "missing prerequisite started a resume process"
  pass "fm-turnend-guard-grok: malformed, invalidly typed, and missing-prerequisite payloads start neither path"
}

test_grok_adapter_missing_jq_and_no_supervision_allow() {
  local dir fakebin log out status tool tool_path
  dir=$(make_primary_dir "$TMP_ROOT/grok-nojq")
  : > "$dir/state/task1.meta"
  fakebin=$(fm_fakebin "$TMP_ROOT/grok-nojq-bin")
  log="$TMP_ROOT/grok-nojq.log"
  for tool in bash cat printf; do
    tool_path=$(command -v "$tool") || fail "test host must provide $tool"
    ln -s "$tool_path" "$fakebin/$tool"
  done
  printf '#!/usr/bin/env bash\nprintf called >> %q\n' "$log" > "$fakebin/grok"
  chmod +x "$fakebin/grok"
  out=$(printf '%s' '{"sessionId":"x","stopHookActive":false}' | PATH="$fakebin" GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "missing jq must conservatively allow"
  [ -z "$out" ] || fail "missing jq produced output: $out"
  [ ! -e "$log" ] || fail "missing jq started a resume process"

  dir=$(make_primary_dir "$TMP_ROOT/grok-native-no-work")
  out=$(printf '%s' '{"sessionId":"x","stopHookActive":false}' | GROK_WORKSPACE_ROOT="$dir" bash "$dir/bin/fm-turnend-guard-grok.sh" 2>&1); status=$?
  expect_code 0 "$status" "healthy no-supervision-needed native stop must allow"
  [ -z "$out" ] || fail "no-supervision-needed native stop produced output: $out"
  pass "fm-turnend-guard-grok: missing jq and no-supervision-needed stops stay silent and bounded"
}

# Grok loads Claude-compatible settings, so a TRACKED .claude/settings.json entry
# that also has a .grok/hooks/ counterpart must refuse to run under Grok, or the
# home gets a duplicate path. The regression this pins: the guard once tested
# GROK_AGENT alone, which a grok 1.0.0 HOOK process does not carry, so the
# Claude-only Stop auto-arm ran synchronously under Grok, foregrounded the
# watcher, and wedged the Grok turn for its declared 28800-second timeout.
# Every tracked Claude entry must be inert under Grok's compatibility loading;
# docs/turnend-guard.md owns the supervision and mirror applicability boundary.
claude_config_hook_behavior() {
  local mode=$1 dir task home
  command -v jq >/dev/null 2>&1 || fail "test host must provide jq"
  command -v node >/dev/null 2>&1 || fail "test host must provide node"
  dir=$(make_primary_dir "$TMP_ROOT/claude-config-$mode")
  task=$(make_crewmate_worktree_dir "$dir" "$TMP_ROOT/claude-config-$mode-task")
  cp -R "$ROOT/bin/." "$dir/bin/"
  cp -R "$ROOT/bin/." "$task/bin/"
  mkdir -p "$dir/config" "$task/config" "$dir/pane-home" "$task/pane-home" "$dir/fakebin"
  ln -s /bin/bash "$dir/fakebin/claude"
  for home in "$dir" "$task"; do
    cat > "$home/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: FAILED - no live watcher with a fresh beacon\n'
exit 1
SH
    chmod +x "$home/bin/fm-watch-arm.sh"
  done
  "$dir/fakebin/claude" -c "node - \"\$@\" \"\$\$\"; status=\$?; exit \"\$status\"" _ \
    "$mode" "$ROOT/.claude/settings.json" "$dir" "$task" <<'JS' \
    || fail "tracked Claude configuration failed its $mode behavioral contract"
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const [mode, settingsPath, primary, task, owner] = process.argv.slice(2);
const settings = JSON.parse(fs.readFileSync(settingsPath, 'utf8'));
const contracts = {
  'fm-sessionstart-run.sh': ['SessionStart'],
  'fm-arm-pretool-check.sh': ['PreToolUse'],
  'fm-host-mirror.sh': ['UserPromptSubmit', 'Stop'],
  'fm-turnend-guard.sh': ['Stop'], 'fm-stow-guard.sh': ['Stop'],
  'fm-claude-stop-autoarm.sh': ['Stop', 'StopFailure'],
  'fm-claude-hold-release.sh': ['UserPromptSubmit', 'StopFailure'],
  'fm-procevent-posttool-check.sh': ['PostToolUse'],
};
const registrations = Object.entries(settings.hooks).flatMap(([event, groups]) =>
  groups.flatMap(group => {
    const matcher = new RegExp(!group.matcher || group.matcher === '*' ? '.*' : group.matcher);
    return group.hooks.map(hook => {
      assert.equal(hook.type, 'command', `unknown hook type in ${event}`);
      assert.equal(typeof hook.command, 'string');
      const targets = Object.keys(contracts).filter(name => hook.command.includes(`/bin/${name}`));
      assert.equal(targets.length, 1, `unknown hook behavioral contract: ${hook.command}`);
      const target = targets[0];
      assert.ok(contracts[target].includes(event), `${target} registered for unexpected ${event}`);
      return { event, matcher, command: hook.command, target };
    });
  }));
for (const [target, events] of Object.entries(contracts)) {
  for (const event of events) assert.ok(registrations.some(r => r.target === target && r.event === event),
    `${event} lost the ${target} behavioral contract`);
}
const statePath = (home, name) => path.join(home, 'state', name);
const rows = (home, name) => fs.existsSync(statePath(home, name))
  ? fs.readFileSync(statePath(home, name), 'utf8').trim().split('\n').filter(Boolean).map(JSON.parse) : [];
function reset(home, target, ordinary = false) {
  fs.rmSync(path.join(home, 'state'), { recursive: true, force: true });
  fs.mkdirSync(path.join(home, 'state'));
  fs.rmSync(path.join(home, 'config', 'supervision-host'), { force: true });
  if (['fm-host-mirror.sh', 'fm-claude-stop-autoarm.sh', 'fm-claude-hold-release.sh', 'fm-procevent-posttool-check.sh'].includes(target)) {
    fs.writeFileSync(statePath(home, '.lock'), `${owner}\n`);
  }
  if (target === 'fm-claude-hold-release.sh') fs.writeFileSync(statePath(home, '.main-eligible-rows.held'), '1 1 1\n');
  if (target === 'fm-host-mirror.sh') fs.writeFileSync(path.join(home, 'config', 'supervision-host'), '');
  if (!ordinary && ['fm-turnend-guard.sh', 'fm-claude-stop-autoarm.sh'].includes(target)) {
    fs.writeFileSync(statePath(home, 'task1.meta'), '');
  }
  if (target === 'fm-procevent-posttool-check.sh') {
    const inbox = statePath(home, 'procevent-inbox');
    fs.mkdirSync(inbox);
    fs.writeFileSync(path.join(inbox, 'lavish-config-consumer.1.result'),
      'session:\n  status: feedback\nprompts[1]{tag,prompt}:\n  message,config consumer answer\n');
    fs.writeFileSync(path.join(inbox, 'lavish-config-consumer.1.adapter'), 'lavish\n');
  }
}
function snapshot(home) {
  function entries(directory, prefix = '') {
    return fs.readdirSync(directory, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name))
      .flatMap(entry => {
        const name = path.join(prefix, entry.name);
        const filename = path.join(directory, entry.name);
        return entry.isDirectory() ? entries(filename, name) : [[name, fs.readFileSync(filename, 'utf8')]];
      });
  }
  return entries(path.join(home, 'state'));
}
function invoke(registration, home, context, payload) {
  const env = {
    PATH: process.env.PATH,
    HOME: path.join(home, 'pane-home'), XDG_CONFIG_HOME: path.join(home, 'pane-home', '.config'),
    XDG_STATE_HOME: path.join(home, 'pane-home', '.state'),
    FM_HOME: home, FM_CONFIG_OVERRIDE: path.join(home, 'config'), FM_STATE_OVERRIDE: path.join(home, 'state'),
    CLAUDE_PROJECT_DIR: home, CLAUDECODE: '1', FM_GATE_REFUSE_BYPASS: '1', FM_TEST_SEAM: '1',
    FM_CLAUDE_AUTOARM_SYNC_WAIT_MS: '100', FM_CLAUDE_AUTOARM_ATTEMPTS: '1',
    FM_GUARD_EVENT_LOG: process.env.FM_GUARD_EVENT_LOG,
  };
  if (home === task || context === 'task-marker') env.FM_TASK_ID = 'config-consumer-task';
  if (context === 'modern') Object.assign(env, {
    GROK_HOOK_EVENT: registration.event, GROK_HOOK_NAME: 'project/settings:configured',
    GROK_SESSION_ID: 'config-consumer-grok', GROK_WORKSPACE_ROOT: home,
  });
  if (context === 'legacy') env.GROK_AGENT = '1';
  if (context === 'session-metadata') env.GROK_SESSION_ID = 'native-session-metadata';
  const label = `${registration.event}/${registration.target}/home=${home}/context=${context}/command=${registration.command}`;
  let result;
  try {
    // Inert hooks exit without reading stdin, and a pipe write to an exited child fails with EPIPE
    // on a loaded host, so the payload is a file the child may leave unread.
    const stdinPath = path.join(home, 'pane-home', 'hook-input.json');
    fs.writeFileSync(stdinPath, JSON.stringify(payload));
    const stdinFd = fs.openSync(stdinPath, 'r');
    try {
      result = spawnSync('/bin/bash', ['-c', registration.command], {
        cwd: home, env, stdio: [stdinFd, 'pipe', 'pipe'], encoding: 'utf8', timeout: 15000,
      });
    } finally {
      fs.closeSync(stdinFd);
    }
    assert.ifError(result.error);
    assert.equal(result.signal, null, `${label}: did not settle`);
    return result;
  } catch (error) {
    const output = result ? JSON.stringify({
      status: result.status, signal: result.signal, stdout: result.stdout, stderr: result.stderr,
    }) : 'child did not start';
    throw new Error(`${label}: ${error.message}\n${output}`, { cause: error });
  }
}
function silent(result, label) {
  assert.equal(result.status, 0, `${label}: ${result.stderr}`);
  assert.equal(result.stdout, '', `${label}: unexpected stdout`);
  assert.equal(result.stderr, '', `${label}: unexpected stderr`);
}
function deny(result, label) {
  assert.equal(result.status, 2, `${label}: violation allowed`);
  assert.equal(result.stdout, '', `${label}: unexpected stdout`);
  const output = JSON.parse(result.stderr);
  assert.equal(output.hookSpecificOutput.hookEventName, 'PreToolUse');
  assert.equal(output.hookSpecificOutput.permissionDecision, 'deny');
  assert.ok(output.systemMessage, `${label}: deny has no reason`);
}
function payloadFor(registration, tool = 'Bash', ordinary = false) {
  const payload = { hook_event_name: registration.event, source: 'resume', stop_hook_active: false,
    prompt_id: 'config-consumer', prompt: 'Please watch the fleet.',
    last_assistant_message: 'The fleet is being watched.', tool_name: tool,
    tool_input: tool === 'Read' ? { file_path: 'README.md' } : { command: 'cat README.md' } };
  if (!ordinary && registration.target === 'fm-arm-pretool-check.sh') payload.tool_input.command = 'bin/fm-watch-arm.sh &';
  return payload;
}
if (mode === 'contexts') {
  for (const registration of registrations) {
    const tools = ['Bash'];
    for (const tool of tools) {
      if (registration.event === 'PreToolUse') assert.ok(registration.matcher.test(tool), `${registration.target} lost ${tool}`);
      for (const home of [primary, task]) {
        for (const context of ['native', 'modern', 'legacy', 'session-metadata']) {
          reset(home, registration.target);
          const before = snapshot(home);
          const result = invoke(registration, home, context, payloadFor(registration, tool));
          const label = `${registration.event}/${registration.target}/${tool}/${home === task ? 'task' : 'primary'}/${context}`;
          if (context === 'modern' || context === 'legacy') {
            silent(result, label);
            assert.deepEqual(snapshot(home), before, `${label}: excluded hook changed state`);
          } else if (home === task && registration.target !== 'fm-arm-pretool-check.sh') {
            silent(result, label);
            assert.deepEqual(snapshot(home), before, `${label}: primary hook changed task state`);
          } else {
            switch (registration.target) {
              case 'fm-sessionstart-run.sh':
                assert.equal(result.status, 0, label);
                assert.equal(result.stderr, '', label);
                assert.ok(result.stdout.includes('bin/fm-session-start.sh'), `${label}: no startup instruction`);
                break;
              case 'fm-arm-pretool-check.sh': deny(result, label); break;
              case 'fm-stow-guard.sh': silent(result, label); break; // opt-in: no config/stow-guard here
              case 'fm-host-mirror.sh':
                silent(result, label);
                assert.deepEqual(rows(home, '.host-mirror.jsonl').map(row => [row.tag, row.text]),
                  [[registration.event === 'Stop' ? 'main' : 'captain',
                    registration.event === 'Stop' ? 'The fleet is being watched.' : 'Please watch the fleet.']], label);
                break;
              case 'fm-turnend-guard.sh':
                assert.equal(result.status, 2, label);
                assert.ok(result.stderr.includes('TURN WOULD END BLIND'), `${label}: no supervision refusal`);
                assert.ok(fs.existsSync(statePath(home, '.turnend-claude-blocks')), `${label}: no block receipt`);
                break;
              case 'fm-claude-stop-autoarm.sh':
                assert.equal(result.status, 2, label);
                assert.ok(result.stderr.includes('watcher auto-arm FAILED'), `${label}: no bounded arm failure`);
                assert.match(fs.readFileSync(statePath(home, '.claude-autoarm-epoch'), 'utf8'), /(?:^| )outcome=failed(?: |$)/, label);
                assert.ok(fs.existsSync(statePath(home, '.claude-autoarm-failure-notified')), `${label}: no failure receipt`);
                break;
              case 'fm-claude-hold-release.sh':
                silent(result, label);
                assert.ok(!fs.existsSync(statePath(home, '.main-eligible-rows.held')), `${label}: the ended turn's hold survived`);
                break;
              case 'fm-procevent-posttool-check.sh': {
                assert.equal(result.status, 0, label);
                assert.equal(result.stderr, '', label);
                const output = JSON.parse(result.stdout);
                assert.equal(output.hookSpecificOutput.hookEventName, 'PostToolUse', label);
                assert.deepEqual(snapshot(home), before, `${label}: notification changed pending state`);
                const commands = [...output.hookSpecificOutput.additionalContext.matchAll(/`([^`]+)`/g)]
                  .map(match => match[1]);
                assert.equal(commands.length, 3, `${label}: missing executable recovery commands`);
                const otherBefore = snapshot(task);
                const runCommand = command => {
                  const recovery = spawnSync('/bin/bash', ['-c', command], {
                    cwd: task,
                    env: {
                      PATH: process.env.PATH, HOME: path.join(home, 'pane-home'),
                      XDG_CONFIG_HOME: path.join(home, 'pane-home', '.config'),
                      XDG_STATE_HOME: path.join(home, 'pane-home', '.state'),
                      FM_HOME: task, FM_STATE_OVERRIDE: statePath(task, ''), FM_ROOT_OVERRIDE: task,
                      FM_GATE_REFUSE_BYPASS: '1', FM_TEST_SEAM: '1',
                      FM_PROCEVENT_CLAIM_ROOT: path.join(home, 'pane-home', 'claims'),
                      FM_GUARD_EVENT_LOG: process.env.FM_GUARD_EVENT_LOG,
                    },
                    encoding: 'utf8', timeout: 15000,
                  });
                  assert.ifError(recovery.error);
                  assert.equal(recovery.signal, null, `${label}: recovery command did not settle`);
                  assert.equal(recovery.status, 0, `${label}: ${recovery.stderr}`);
                  return recovery;
                };
                runCommand(commands[0]);
                assert.equal(fs.readFileSync(statePath(home, '.wake-queue'), 'utf8'), '',
                  `${label}: drain did not inspect the unpublished capture's home`);
                assert.ok(runCommand(commands[1]).stdout.includes('config consumer answer'),
                  `${label}: direct recovery did not read the captured answer`);
                const inbox = statePath(home, 'procevent-inbox');
                const handled = path.join(inbox, 'lavish-config-consumer.1.handled');
                assert.ok(!fs.existsSync(handled), `${label}: drain or read acknowledged before handling`);
                runCommand(commands[2]);
                assert.ok(fs.lstatSync(handled).isFile(), `${label}: acknowledgement missed the captured round`);
                assert.deepEqual(fs.readdirSync(inbox).filter(name => name.endsWith('.handled')),
                  ['lavish-config-consumer.1.handled'], `${label}: acknowledgement changed another round`);
                assert.deepEqual(snapshot(task), otherBefore, `${label}: recovery changed another home's state`);
                const acknowledged = snapshot(home);
                silent(invoke(registration, home, context, payloadFor(registration, tool)), `${label}/handled`);
                assert.deepEqual(snapshot(home), acknowledged, `${label}: handled notification changed state`);
                break;
              }
              default: assert.fail(`unhandled hook: ${registration.target}`);
            }
          }
        }
      }
    }
    if (['fm-arm-pretool-check.sh', 'fm-turnend-guard.sh', 'fm-claude-stop-autoarm.sh'].includes(registration.target)) {
      reset(primary, registration.target, true);
      const before = snapshot(primary);
      silent(invoke(registration, primary, 'native', payloadFor(registration, 'Bash', true)), `${registration.target}/ordinary`);
      assert.deepEqual(snapshot(primary), before, `${registration.target}: ordinary hook changed state`);
    }
  }
} else if (mode === 'large-exclusions') {
  const registration = registrations.find(r => r.target === 'fm-turnend-guard.sh');
  // Larger than the stdin pipe buffer: an excluded hook exits without reading it.
  const payload = { ...payloadFor(registration), prompt: 'x'.repeat(1024 * 1024) };
  for (const home of [primary, task]) {
    for (const context of ['modern', 'legacy']) {
      reset(home, registration.target);
      const before = snapshot(home);
      const label = `${registration.event}/${registration.target}/${home}/${context}/large-payload`;
      silent(invoke(registration, home, context, payload), label);
      assert.deepEqual(snapshot(home), before, `${label}: excluded hook changed state`);
      console.log(`large-payload Grok exclusion: ${label}`);
    }
  }
} else if (mode === 'tools') {
  assert.deepEqual(settings.permissions?.deny ?? [], [], 'tracked permissions deny helper/session tools');
  const pretool = registrations.filter(r => r.event === 'PreToolUse');
  const helpers = ['Agent', 'Monitor', 'TaskCreate', 'ScheduleWakeup', 'SendMessage', 'Workflow'];
  const tools = ['Bash', 'Read', ...helpers, 'Edit', 'Write', 'Glob', 'Grep', 'WebFetch', 'WebSearch',
    'Skill', 'NotebookEdit', 'MultiEdit', 'ExitPlanMode', 'EnterPlanMode', 'Task', 'TaskOutput', 'TaskStop'];
  for (const registration of pretool) {
    assert.deepEqual(tools.filter(tool => registration.matcher.test(tool)), ['Bash'],
      `${registration.target}: matcher intercepts a tool outside its exact surface`);
  }
  for (const tool of helpers) assert.ok(!pretool.some(r => r.matcher.test(tool)), `${tool} intercepted`);
  for (const [tool, command] of [['Bash', 'cat README.md'], ['Read', null],
    ['Bash', 'bin/fm-watch-arm.sh &'], ['Bash', 'cd projects/example']]) {
    reset(primary, '', true);
    const deniers = [];
    for (const registration of pretool.filter(r => r.matcher.test(tool))) {
      const payload = payloadFor(registration, tool, true);
      if (command !== null) payload.tool_input.command = command;
      const result = invoke(registration, primary, 'native', payload);
      const expectedDeny = command === 'bin/fm-watch-arm.sh &' && registration.target === 'fm-arm-pretool-check.sh';
      if (expectedDeny) {
        deny(result, `${registration.target}/${command}`);
        deniers.push(registration.target);
      } else silent(result, `${registration.target}/${command}`);
    }
    assert.deepEqual(deniers, command === 'bin/fm-watch-arm.sh &' ? ['fm-arm-pretool-check.sh'] : [],
      `${tool}/${command}: missing, duplicated, or crossed Bash authorization`);
  }
} else assert.fail(`unknown config consumer mode: ${mode}`);
JS
}

test_tracked_claude_entries_inert_under_grok() {
  claude_config_hook_behavior contexts
  pass "tracked Claude hooks: real native receipts, task applicability, modern and legacy Grok exclusion"
}

test_claude_large_payload_grok_exclusions() {
  claude_config_hook_behavior large-exclusions
  pass "tracked Claude fm-turnend-guard.sh Stop hook: larger-than-pipe-buffer payload preserves modern and legacy Grok exclusions"
}

test_claude_helper_tools_are_not_intercepted() {
  claude_config_hook_behavior tools
  pass "Claude tools: helpers excluded, exact Bash/Read surface, watcher-arm denial retained and directory changes allowed"
}

test_codex_hook_uses_process_pwd_when_payload_cwd_is_outside_root() {
  local settings command dir expected_root outside payload out status
  settings="$ROOT/.codex/hooks.json"
  [ -f "$settings" ] || fail "tracked .codex/hooks.json is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from .codex/hooks.json"
  dir=$(make_primary_dir "$TMP_ROOT/codex-hook-root")
  mark_codex_hook_root "$dir"
  expected_root=$(cd "$dir" && pwd -P)
  outside="$TMP_ROOT/codex-hook-outside"
  mkdir -p "$outside"
  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf 'guard=%s\n' "$0"
cat
EOF
  chmod +x "$dir/bin/fm-turnend-guard.sh"
  payload=$(jq -cn --arg cwd "$outside" '{cwd:$cwd,stop_hook_active:false}')
  out=$(printf '%s' "$payload" | (cd "$dir" && bash -c "$command") 2>&1); status=$?
  expect_code 0 "$status" "codex hook must execute successfully when payload cwd is outside the firstmate root"
  assert_contains "$out" "guard=$expected_root/bin/fm-turnend-guard.sh" "codex hook must use the hook process root"
  assert_contains "$out" "$payload" "codex hook must pass the original payload to the guard"
  pass ".codex/hooks.json: Stop hook uses hook process root when payload cwd is outside"
}

test_codex_hook_ignores_nested_git_root_guard() {
  local settings command dir nested subdir expected_root payload out status
  settings="$ROOT/.codex/hooks.json"
  [ -f "$settings" ] || fail "tracked .codex/hooks.json is missing"
  command=$(jq -r '.hooks.Stop[0].hooks[0].command // empty' "$settings")
  [ -n "$command" ] || fail "Stop hook command is missing from .codex/hooks.json"
  dir=$(make_primary_dir "$TMP_ROOT/codex-hook-outer")
  mark_codex_hook_root "$dir"
  expected_root=$(cd "$dir" && pwd -P)
  nested="$dir/projects/other"
  mkdir -p "$nested"
  git init -q "$nested"
  git -C "$nested" commit -q --allow-empty -m init
  mkdir -p "$nested/bin" "$nested/.codex"
  : > "$nested/AGENTS.md"
  printf '{"hooks":{"Stop":[{"hooks":[{"type":"command","command":"fm-turnend-guard.sh"}]}]}}\n' > "$nested/.codex/hooks.json"
  cat > "$nested/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf 'nested guard executed\n'
exit 99
EOF
  chmod +x "$nested/bin/fm-turnend-guard.sh"
  cat > "$dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
printf 'guard=%s\n' "$0"
cat
EOF
  chmod +x "$dir/bin/fm-turnend-guard.sh"
  subdir="$nested/deep/path"
  mkdir -p "$subdir"
  payload=$(jq -cn --arg cwd "$subdir" '{cwd:$cwd,stop_hook_active:false}')
  out=$(printf '%s' "$payload" | (cd "$dir" && bash -c "$command") 2>&1); status=$?
  expect_code 0 "$status" "codex hook must not execute a nested project guard"
  assert_contains "$out" "guard=$expected_root/bin/fm-turnend-guard.sh" "codex hook must keep using the outer firstmate guard"
  assert_not_contains "$out" "nested guard executed" "codex hook must not execute nested project code"
  pass ".codex/hooks.json: Stop hook ignores nested git root guard scripts"
}

test_opencode_plugin_anchors_guard_to_worktree() {
  local plugin parent worktree_dir wrong_dir out status
  plugin="$ROOT/.opencode/plugins/fm-primary-turnend-guard.js"
  [ -f "$plugin" ] || fail "tracked OpenCode primary plugin is missing"
  parent="$TMP_ROOT/opencode-plugin-parent"
  git init -q "$parent"
  worktree_dir="$parent/nested/opencode-plugin-worktree"
  wrong_dir="$TMP_ROOT/opencode-plugin-cwd/subdir"
  mkdir -p "$worktree_dir/bin" "$wrong_dir"
  cat > "$worktree_dir/bin/fm-turnend-guard.sh" <<'EOF'
#!/usr/bin/env bash
cat >/dev/null
printf 'guard-fired\n' >&2
exit 2
EOF
  chmod +x "$worktree_dir/bin/fm-turnend-guard.sh"
  # Runtime module-format warnings are host noise; this assertion owns plugin output only.
  out=$(NODE_NO_WARNINGS=1 PLUGIN="$plugin" DIRECTORY="$wrong_dir" WORKTREE="$worktree_dir" node 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

const mod = await import(pathToFileURL(process.env.PLUGIN).href);
let promptBody = "";
const client = {
  session: {
    promptAsync: async (request) => {
      promptBody = request.body.parts[0].text;
    },
  },
};
const hooks = await mod.FmPrimaryTurnendGuard({
  client,
  directory: process.env.DIRECTORY,
  worktree: process.env.WORKTREE,
});
await hooks.event({ event: { type: "session.idle", properties: { sessionID: "session-test" } } });
if (!promptBody.startsWith("\u2063FIRSTMATE_OP: v1 turn-end-guard: ")) {
  console.error(`untyped operational prompt: ${promptBody}`);
  process.exit(1);
}
if (!promptBody.includes("guard-fired")) {
  console.error(`missing prompt body: ${promptBody}`);
  process.exit(1);
}
if (!promptBody.includes("watcher cycle is missing, failed, or unhealthy")) {
  console.error(`missing recovery-only preamble: ${promptBody}`);
  process.exit(1);
}
if (promptBody.includes("Resume supervision according to the session-start operating block")) {
  console.error(`ordinary continuity leaked into guard follow-up: ${promptBody}`);
  process.exit(1);
}
EOF
)
  status=$?
  expect_code 0 "$status" "OpenCode plugin must run the guard from worktree even when directory is elsewhere"
  [ -z "$out" ] || fail "OpenCode plugin worktree-root test printed output: $out"
  pass ".opencode primary plugin: guard path is anchored to worktree, not directory"
}

test_pi_extension_injects_once_per_logical_agent_run() {
  local repo home ext log out status
  repo="$TMP_ROOT/pi-logical-run-root"
  home="$TMP_ROOT/pi-logical-run-home"
  ext="$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  log="$TMP_ROOT/pi-logical-run-guard.log"
  mkdir -p "$repo/.pi/extensions/lib" "$repo/bin" "$home/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$ext"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf 'guard\n' >> "${FM_GUARD_LOG:?}"
printf 'logical-run guard fired\n' >&2
exit 2
SH
  cat > "$repo/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$repo/bin/fm-turnend-guard.sh" "$repo/bin/fm-arm-pretool-check.sh"
  out=$(PLUGIN="$ext" FM_HOME="$home" FM_GUARD_LOG="$log" node --input-type=module 2>&1 <<'EOF'
import { readFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const handlers = new Map();
let prompts = 0;
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  async sendUserMessage(message, options) {
    prompts += 1;
    if (!message.startsWith("\u2063FIRSTMATE_OP: v1 turn-end-guard: ")) throw new Error(`untyped operational prompt: ${message}`);
    if (!message.includes("TURN WOULD END BLIND")) throw new Error(`unexpected prompt: ${message}`);
    if (!message.includes("watcher cycle is missing, failed, or unhealthy")) throw new Error(`guard prompt omitted recovery-only state: ${message}`);
    if (message.includes("Resume supervision according to the session-start operating block")) throw new Error(`guard prompt used ordinary continuity: ${message}`);
    if (options?.deliverAs !== "followUp") throw new Error("guard prompt was not a follow-up");
    await handlers.get("agent_settled")?.({ type: "agent_settled" }, {});
  },
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
if (handlers.has("turn_end")) throw new Error("guard still treats internal Pi turns as logical runs");
const settled = handlers.get("agent_settled");
if (!settled) throw new Error("agent_settled handler was not registered");

await settled({ type: "agent_settled" }, {});
if (prompts !== 1) throw new Error(`no-tool run injected ${prompts} follow-ups`);

for (let i = 0; i < 3; i += 1) {
  await handlers.get("turn_end")?.({ type: "turn_end", turnIndex: i }, {});
}
await settled({ type: "agent_settled" }, {});
if (prompts !== 2) throw new Error(`multi-tool run produced ${prompts - 1} follow-ups`);

const guardRuns = readFileSync(process.env.FM_GUARD_LOG, "utf8").trim().split("\n").length;
if (guardRuns !== 2) throw new Error(`guard predicate ran ${guardRuns} times for two logical runs`);
EOF
)
  status=$?
  expect_code 0 "$status" "Pi guard must inject once for no-tool and multi-tool logical runs"
  [ -z "$out" ] || fail "Pi logical-run guard test printed output: $out"
  pass ".pi primary extension: no-tool and multi-tool runs each inject exactly one guard follow-up"
}

test_pi_extension_retries_after_followup_delivery_failure() {
  local repo home ext out status
  repo="$TMP_ROOT/pi-delivery-failure-root"
  home="$TMP_ROOT/pi-delivery-failure-home"
  ext="$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  mkdir -p "$repo/.pi/extensions/lib" "$repo/bin" "$home/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$ext"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  cat > "$repo/bin/fm-turnend-guard.sh" <<'SH'
#!/usr/bin/env bash
cat >/dev/null
printf 'delivery failure guard\n' >&2
exit 2
SH
  cat > "$repo/bin/fm-arm-pretool-check.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$repo/bin/fm-turnend-guard.sh" "$repo/bin/fm-arm-pretool-check.sh"
  out=$(PLUGIN="$ext" FM_HOME="$home" node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";

const handlers = new Map();
let attempts = 0;
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  async sendUserMessage() {
    attempts += 1;
    if (attempts === 1) throw new Error("synthetic delivery failure");
    await handlers.get("agent_settled")?.({ type: "agent_settled" }, {});
  },
};
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default(pi);
const settled = handlers.get("agent_settled");
await settled({ type: "agent_settled" }, {});
await settled({ type: "agent_settled" }, {});
if (attempts !== 2) throw new Error(`expected delivery retry, saw ${attempts} attempts`);
EOF
)
  status=$?
  expect_code 0 "$status" "Pi guard latch must reset after follow-up delivery failure"
  [ -z "$out" ] || fail "Pi delivery-failure guard test printed output: $out"
  pass ".pi primary extension: delivery failure resets the logical-run latch"
}

# A Pi command started from inside the live session, such as the `pi --help`
# capability probe, auto-loads this extension too and passes the ancestor walk
# in lockOwnership. Its pid dies at once, so the marker must stay on the live
# session above it, while a dead or foreign marker pid is still replaced.
test_pi_extension_keeps_marker_of_live_ancestor_session() {
  local repo home ext marker_case out status
  repo="$TMP_ROOT/pi-marker-guard-root"
  home="$TMP_ROOT/pi-marker-guard-home"
  ext="$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  mkdir -p "$repo/.pi/extensions/lib" "$repo/bin" "$home/state"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$ext"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  for marker_case in nested dead foreign fresh; do
    rm -f "$home/state/.pi-turnend-extension-loaded"
    out=$(PLUGIN="$ext" FM_HOME="$home" MARKER_CASE="$marker_case" node --input-type=module 2>&1 <<'EOF'
import { spawn, spawnSync } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, readFileSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";

const marker = `${process.env.FM_HOME}/state/.pi-turnend-extension-loaded`;
const version = `sha256:${createHash("sha256").update(readFileSync(process.env.PLUGIN)).digest("hex")}`;
// The lock names the parent of this process: a live strict ancestor, exactly where
// the real session sits above a nested `pi --help`.
writeFileSync(`${process.env.FM_HOME}/state/.lock`, `${process.ppid}\n`);

const handlers = new Map();
const pi = {
  on(event, handler) {
    handlers.set(event, handler);
  },
  async sendUserMessage() {},
};
async function load() {
  const mod = await import(pathToFileURL(process.env.PLUGIN).href);
  mod.default(pi);
}
function expectBoundToThisProcess(label) {
  const content = readFileSync(marker, "utf8");
  if (content !== `${version}\n${process.pid}\n`) {
    throw new Error(`${label}: marker was not bound to this process: ${JSON.stringify(content)}`);
  }
}
function pidAlive(pid) {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

switch (process.env.MARKER_CASE) {
  case "nested": {
    const before = `${version}\n${process.ppid}\n`;
    writeFileSync(marker, before);
    await load();
    // "reload" exercises the session_start write path without a startup digest.
    await handlers.get("session_start")?.({ type: "session_start", reason: "reload" }, {});
    const after = readFileSync(marker, "utf8");
    if (after !== before) throw new Error(`nested load replaced the marker of the live session: ${JSON.stringify(after)}`);
    break;
  }
  case "dead": {
    const dead = spawnSync(process.execPath, ["-e", "0"], { stdio: "ignore" }).pid;
    if (!dead || pidAlive(dead)) throw new Error(`could not produce a dead pid (got ${dead})`);
    writeFileSync(marker, `${version}\n${dead}\n`);
    await load();
    expectBoundToThisProcess("marker on a dead pid");
    break;
  }
  case "foreign": {
    const foreign = spawn(process.execPath, ["-e", "setInterval(() => {}, 1000)"], { stdio: "ignore" });
    try {
      writeFileSync(marker, `${version}\n${foreign.pid}\n`);
      await load();
      expectBoundToThisProcess("marker on a live non-ancestor pid");
    } finally {
      foreign.kill("SIGTERM");
    }
    break;
  }
  case "fresh": {
    if (existsSync(marker)) throw new Error("fresh case started with a marker present");
    await load();
    expectBoundToThisProcess("fresh load");
    break;
  }
  default:
    throw new Error(`unknown marker case: ${process.env.MARKER_CASE}`);
}
EOF
)
    status=$?
    [ "$status" = 0 ] || fail "Pi turn-end marker guard failed for the '$marker_case' case (exit $status): $out"
    [ -z "$out" ] || fail "Pi turn-end marker guard '$marker_case' case printed output: $out"
  done
  pass ".pi primary extension: a nested load keeps the live session's turn-end marker"
}

# --- --claude cooperative mode -----------------------------------------------
# In --claude mode the guard ignores stop_hook_active (Claude marks every stop
# after ANY stop-hook continuation true, including asyncRewake rewake turns) and
# cooperates with the Stop-owned auto-arm instead: allow on health, live owner
# claim, or a fresh rewake epoch; bounded re-block only when none materialize.

run_hook_claude() {
  local dir=$1 stop_active=$2 home
  home=$(cd "$dir" && pwd)
  printf '{"stop_hook_active":%s,"session_id":"sess-claude-mode"}' "$stop_active" | CLAUDECODE=1 FM_HOME="$home" bash "$dir/bin/fm-turnend-guard.sh" --claude 2>&1
}

seed_claude_failure() {
  local dir=$1 outcome=${2:-failed-suppressed}
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=%s updated_at=1\n' "$outcome" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
}

seed_claude_budget() {
  local dir=$1 count=$2 epoch=${3:-2}
  printf 'session=sess-claude-mode\ncount=%s\nepoch=%s\n' "$count" "$epoch" > "$dir/state/.turnend-claude-blocks"
}

record_autoarm_owner() {
  local dir=$1 pid=$2
  mkdir -p "$dir/state/.claude-autoarm.lock"
  printf '%s\n' "$pid" > "$dir/state/.claude-autoarm.lock/pid"
  printf 'autoarm\n' > "$dir/state/.claude-autoarm.lock/role"
}

install_integrated_autoarm() {
  local dir=$1
  cp "$ROOT/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-claude-stop-autoarm.sh"
  cp "$ROOT/bin/fm-primary-scope-lib.sh" "$dir/bin/fm-primary-scope-lib.sh"
  cp "$ROOT/bin/fm-supervision-lib.sh" "$dir/bin/fm-supervision-lib.sh"
  cp "$ROOT/bin/fm-supervision-liveness-lib.sh" "$dir/bin/fm-supervision-liveness-lib.sh"
  cp "$ROOT/bin/fm-wake-lib.sh" "$dir/bin/fm-wake-lib.sh"
  cp "$ROOT/bin/fm-guard-event.sh" "$dir/bin/fm-guard-event.sh"
  cp "$ROOT/bin/fm-path-lib.sh" "$dir/bin/fm-path-lib.sh"
  cp "$ROOT/bin/fm-secondmate-parent-lib.sh" "$dir/bin/fm-secondmate-parent-lib.sh"
  cp "$ROOT/bin/fm-hook-host-lib.sh" "$dir/bin/fm-hook-host-lib.sh"
  cp "$ROOT/bin/fm-session-lock-lib.sh" "$ROOT/bin/fm-omp-process-lib.sh" "$dir/bin/"
  cp "$ROOT/bin/fm-cursor-lib.sh" "$dir/bin/fm-cursor-lib.sh"
  # Launch probe sibling of fm-cursor-lib.sh; keep it next to the copy so a
  # fixture that ever verifies an executable does not source a missing file.
  cp "$ROOT/bin/fm-timeout-lib.sh" "$dir/bin/fm-timeout-lib.sh"
  cp "$ROOT/bin/fm-dsh-lib.sh" "$dir/bin/fm-dsh-lib.sh"
  cp "$ROOT/bin/fm-lock.sh" "$dir/bin/fm-lock.sh"
  cp "$ROOT/bin/fm-supervision-engine-lib.sh" "$dir/bin/fm-supervision-engine-lib.sh"
  chmod +x "$dir/bin/fm-claude-stop-autoarm.sh" "$dir/bin/fm-lock.sh"
  ln -s /bin/bash "$dir/fake-claude"
  # These cases drive the watcher arm, so the home opts out of the supervision
  # host a Claude home otherwise runs by default.
  mkdir -p "$dir/config"
  : > "$dir/config/supervision-host-off"
}

run_integrated_autoarm() {
  local dir=$1 home
  home=$(cd "$dir" && pwd)
  # shellcheck disable=SC2016 # the fake harness expands FM_HOME inside its child shell.
  printf '{"session_id":"sess-claude-mode","stop_hook_active":false}\n' \
    | FM_HOME="$home" "$dir/fake-claude" -c '
        printf "%s\n" "$$" > "$FM_HOME/state/.lock"
        "$FM_HOME/bin/fm-claude-stop-autoarm.sh"
      ' 2>&1
}

# The same real hook, fired from a harness-named process that does NOT write
# state/.lock: whoever already holds that lock decides whether this firing is
# the owning session's or a competing one.
run_integrated_autoarm_unowned() {
  local dir=$1 home
  home=$(cd "$dir" && pwd)
  # shellcheck disable=SC2016 # the fake harness expands FM_HOME inside its child shell.
  printf '{"session_id":"sess-claude-mode","stop_hook_active":false}\n' \
    | FM_HOME="$home" "$dir/fake-claude" -c '"$FM_HOME/bin/fm-claude-stop-autoarm.sh"' 2>&1
}

write_integrated_failed_arm() {
  local dir=$1
  cat > "$dir/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
printf 'watcher: FAILED - persistent fixture failure\n'
exit 1
SH
  chmod +x "$dir/bin/fm-watch-arm.sh"
}

# The 2026-07-21 incident regression: after a spent forced continuation the old
# one-shot loop guard ALLOWED a blind stop (stop_hook_active=true) while the
# watcher was already dead. In --claude mode the guard must re-block instead.
test_hook_claude_mode_reblocks_stop_hook_active_when_unhealthy() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-reblock")
  : > "$dir/state/task1.meta"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "--claude mode must re-block a stop_hook_active=true stop while unhealthy with no auto-arm claim"
  assert_contains "$out" "TURN WOULD END BLIND" "--claude re-block must carry the blind-turn banner"
  assert_contains "$out" "Stop-owned auto-arm did not claim" "--claude re-block must explain the missing auto-arm claim"
  pass "fm-turnend-guard --claude: re-blocks a loop-guarded stop while unhealthy and unclaimed (incident regression)"
}

test_hook_claude_mode_reblocks_x_mode_without_tasks() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-x-mode")
  : > "$dir/state/x-watch.check.sh"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "--claude mode must re-block an X-mode-only stop when no auto-arm claims recovery"
  assert_contains "$out" "X-mode relay polling needs supervision" "--claude X-mode re-block must name the active supervision need"
  [ -f "$dir/state/.turnend-claude-blocks" ] || fail "--claude X-mode re-block must consume the shared block budget"
  pass "fm-turnend-guard --claude: X-mode-only homes re-block when auto-arm recovery is absent"
}

test_hook_claude_mode_allows_when_autoarm_owner_alive() {
  local dir pid out out2 status status2 count count2
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-owner")
  : > "$dir/state/task1.meta"
  seed_claude_failure "$dir"
  seed_claude_budget "$dir" 3
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  out=$(run_hook_claude "$dir" false); status=$?
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  out2=$(run_hook_claude "$dir" false); status2=$?
  count2=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude mode must allow when the auto-arm owner process is alive"
  expect_code 0 "$status2" "--claude mode must keep allowing the same live auto-arm epoch"
  [ -z "$out" ] || fail "--claude owner-claimed allow produced output: $out"
  [ -z "$out2" ] || fail "repeated same-owner allow produced output: $out2"
  [ "$count" = 4 ] || fail "new live auto-arm epoch did not advance failure progression from 3 to 4: $count"
  [ "$count2" = 4 ] || fail "repeated observation advanced the same auto-arm epoch twice: $count2"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "live auto-arm owner cleared the failure episode"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "live automatic continuation emitted the attended fail-open alarm"
  pass "fm-turnend-guard --claude: a live arming epoch advances once and repeated observation is idempotent"
}

test_hook_claude_mode_repeated_failed_to_arming_interleavings_reach_fail_open() {
  local dir out status pid i count epoch
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-arming-interleavings")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=failed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "the first verified failed epoch must own its automatic handoff"

  epoch=3
  for i in 1 2 3 4; do
    epoch=$((epoch + 1))
    sleep 60 &
    pid=$!
    record_autoarm_owner "$dir" "$pid"
    printf 'epoch=%s owner_pid=%s outcome=arming updated_at=%s\n' "$epoch" "$pid" "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
    out=$(run_hook_claude "$dir" true); status=$?
    expect_code 0 "$status" "active arming epoch $i must own its Stop while advancing the failure budget"
    count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
    [ "$count" = "$i" ] || fail "arming epoch $i produced non-monotonic count $count"
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    rm -rf "$dir/state/.claude-autoarm.lock"
    epoch=$((epoch + 1))
    printf 'epoch=%s owner_pid=999 outcome=failed-suppressed updated_at=%s\n' "$epoch" "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  done

  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "repeated failed-to-arming interleavings must reach terminal fail-open"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "arming interleavings stalled before the bounded fail-open"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "arming interleavings did not consume the one-time alarm"
  pass "fm-turnend-guard --claude: repeated failed-to-arming races make bounded monotonic progress"
}

test_hook_claude_mode_terminal_boundary_excludes_starting_owner() {
  local dir fakebin ready release once guard_out guard_status auto_out auto_status guard_pid
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-terminal-boundary")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=failed-suppressed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  seed_claude_budget "$dir" 4 3
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"
  fakebin="$dir/fakebin"
  ready="$dir/terminal-ready"
  release="$dir/terminal-release"
  once="$dir/terminal-once"
  guard_out="$dir/guard.out"
  guard_status="$dir/guard.status"
  mkdir -p "$fakebin"
  mkfifo "$ready" "$release"
  cat > "$fakebin/cat" <<'SH'
#!/usr/bin/env bash
if [ "$1" = "$FM_TERMINAL_ROLE_PATH" ] \
  && [ "$(/bin/cat "$1" 2>/dev/null || true)" = terminal-check ] \
  && (set -C; : > "$FM_TERMINAL_ONCE") 2>/dev/null; then
  # Opening a FIFO blocks with no timeout of its own, so a SIGALRM bound keeps a
  # stub whose test died from waiting on the other end forever.
  perl -e 'alarm shift; open(my $f, ">", shift) or exit 1; print $f "ready\n"' \
    "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" "$FM_TERMINAL_READY"
  perl -e 'alarm shift; open(my $f, "<", shift) or exit 1; <$f>' \
    "${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}" "$FM_TERMINAL_RELEASE"
fi
exec /bin/cat "$@"
SH
  chmod +x "$fakebin/cat"
  (
    printf '{"stop_hook_active":true,"session_id":"sess-claude-mode"}' \
      | PATH="$fakebin:$PATH" \
        FM_TERMINAL_ROLE_PATH="$dir/state/.claude-autoarm.lock/role" \
        FM_TERMINAL_READY="$ready" \
        FM_TERMINAL_RELEASE="$release" \
        FM_TERMINAL_ONCE="$once" \
        FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 \
        CLAUDECODE=1 FM_HOME="$dir" bash "$dir/bin/fm-turnend-guard.sh" --claude \
          > "$guard_out" 2>&1
    printf '%s\n' "$?" > "$guard_status"
  ) &
  guard_pid=$!
  IFS= read -r _ < "$ready"
  auto_out=$(run_integrated_autoarm "$dir"); auto_status=$?
  printf 'release\n' > "$release"
  wait "$guard_pid"
  expect_code 0 "$auto_status" "an owner starting inside the terminal window must lose the existing owner boundary"
  [ -z "$auto_out" ] || fail "excluded terminal-window owner produced output: $auto_out"
  assert_absent "$dir/state/arm-ran" "excluded terminal-window owner started an arm cycle"
  expect_code 0 "$(cat "$guard_status")" "terminal boundary guard must complete without deadlock"
  assert_contains "$(cat "$guard_out")" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "terminal boundary did not produce the one-time alarm"
  assert_absent "$dir/state/.claude-autoarm.lock" "terminal boundary left its owner lock behind"
  pass "fm-turnend-guard --claude: terminal owner boundary excludes a concurrent start without deadlock"
}

test_hook_claude_mode_allows_on_fresh_rewake_epoch() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-epoch")
  : > "$dir/state/task1.meta"
  printf 'epoch=3 owner_pid=999 outcome=rewake updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "--claude mode must allow the stop whose rewake the auto-arm already owns"
  [ -z "$out" ] || fail "--claude rewake-epoch allow produced output: $out"
  pass "fm-turnend-guard --claude: fresh rewake epoch prevents a duplicate continuation for the same event"
}

# The 2026-08-14 lapse: a cycle armed, delivered one rewake, exited, and left its
# owner lock behind holding a live pid. Both Stop participants read that lock as
# "recovery is already under way", so with work in flight and a beacon 40 minutes
# cold every turn ended blind and nothing re-armed. A stale ledger outcome for
# the lock's own pid is the proof that no decision is in flight any more.
test_hook_claude_mode_blocks_on_abandoned_autoarm_claim() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-abandoned-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  printf 'epoch=464 owner_pid=%s outcome=rewake updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "an owner lock left behind by a finished claim must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "abandoned-claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "abandoned-claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: an abandoned auto-arm claim no longer allows a blind stop (incident regression)"
}

# The ledger-blind variant of the same lapse: a session teardown killed the claim's
# process group before it could record any outcome, so its entry still reads
# "arming" - in flight however old, by contract - while the recorded pid now belongs
# to an unrelated live process. The identity the claim wrote into its own lock is
# the only thing that separates that from a real arm still running.
test_hook_claude_mode_blocks_on_pid_reused_arming_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-reused-pid-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  # The claim recorded ITS OWN identity; this test shell now stands in for the
  # unrelated process that inherited the number.
  identity=$(fm_test_pid_identity "$$") || fail "could not compute a claim pid-identity"
  printf '%s\n' "$identity" > "$dir/state/.claude-autoarm.lock/pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a claim whose recorded identity no longer matches its live pid must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "reused-pid claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "reused-pid claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: a claim whose pid was reused stops counting as recovery even while its entry reads arming"
}

# The legacy stuck-arming shape (the 2026-08-26 flap): a live identity-matched
# lock-holding owner frozen at arming past grace with a beacon just as stale
# must not count as recovery under way.
test_hook_claude_mode_blocks_on_stuck_arming_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-stuck-arming-claim")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  identity=$(fm_test_pid_identity "$pid") || fail "could not compute a claim pid-identity"
  printf '%s\n' "$identity" > "$dir/state/.claude-autoarm.lock/pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live owner stuck arming past grace with a stale beacon must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "stuck-arming claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "stuck-arming claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: a hung owner frozen at arming with no watcher beat no longer allows a blind stop"
}

# The generation model's ownership proof: a live open ledger claim (two-line
# entry, identity-matched owner descending from the session-lock pid, watcher
# still beating) owns recovery with no owner lock held at all.
test_hook_claude_mode_allows_on_open_generation_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-open-generation")
  : > "$dir/state/task1.meta"
  printf '%s\n' "$$" > "$dir/state/.lock"
  sleep 60 &
  pid=$!
  identity=$(fm_test_pid_identity "$pid") || fail "could not compute a claim pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n%s\n' "$pid" "$identity" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  : > "$dir/state/.last-watcher-beat"
  [ ! -e "$dir/state/.claude-autoarm.lock" ] || fail "this case must start with no owner lock at all"
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude mode must allow when a live open generation claim owns recovery"
  [ -z "$out" ] || fail "open-generation-claim allow produced output: $out"
  pass "fm-turnend-guard --claude: a live open generation claim owns recovery with no lock held"
}

# The same claim gone stuck (entry and beacon both past grace) stops counting
# as recovery even though its owner is alive and identity-matched.
test_hook_claude_mode_blocks_on_stuck_generation_claim() {
  local dir out status pid identity
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-stuck-generation")
  : > "$dir/state/task1.meta"
  : > "$dir/state/task2.meta"
  sleep 60 &
  pid=$!
  identity=$(fm_test_pid_identity "$pid") || fail "could not compute a claim pid-identity"
  printf 'epoch=464 owner_pid=%s outcome=arming updated_at=1\n%s\n' "$pid" "$identity" \
    > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a stuck generation claim must not pass for recovery under way"
  assert_contains "$out" "TURN WOULD END BLIND" "stuck-generation-claim block must carry the blind-turn banner"
  assert_contains "$out" "2 task(s) in flight" "stuck-generation-claim block must name the unsupervised work"
  pass "fm-turnend-guard --claude: a stuck generation claim no longer allows a blind stop"
}

# The same abandoned claim on the terminal path: stepping aside for it allowed the
# stop silently AND spent no attended alarm, so a genuinely broken automatic
# mechanism stayed invisible. The guard must clear the claim and finish instead.
test_hook_claude_mode_terminal_fail_open_clears_abandoned_claim() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-abandoned-terminal")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  seed_claude_budget "$dir" 4 3
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  printf 'epoch=3 owner_pid=%s outcome=failed-suppressed updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the verified attended fail-open still ends the turn once it is spent"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "an abandoned claim suppressed the episode's attended alarm"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "abandoned-claim terminal path did not consume the one-time alarm"
  assert_absent "$dir/state/.claude-autoarm.lock" "abandoned-claim terminal path left the stale claim in place"
  assert_absent "$dir/state/.claude-autoarm.lock.steal" "abandoned-claim reclaim left its serialization mutex behind"
  pass "fm-turnend-guard --claude: the terminal path clears an abandoned claim instead of stepping aside silently"
}

test_hook_claude_mode_terminal_fail_open_names_queue_only_need() {
  local dir out status pid
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-queue-terminal")
  printf '%s\t1\tcheck\tprocevent:lavish-final:1\tcheck: procevent lavish lavish-final 1\n' \
    "$(date +%s)" > "$dir/state/.wake-queue"
  : > "$dir/state/.claude-autoarm-failure-notified"
  seed_claude_budget "$dir" 4 3
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  printf 'epoch=3 owner_pid=%s outcome=failed-suppressed updated_at=1\n' "$pid" > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the verified attended fail-open ends a queue-only turn once it is spent"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN: unread wake(s) queued,' \
    "the queue-only fail-open alarm must name its supervision need"
  assert_not_contains "$out" "X-mode relay polling active" "the queue-only fail-open alarm must not be misreported as relay polling"
  pass "fm-turnend-guard --claude: the terminal fail-open names an unread-wake-only need"
}

test_hook_claude_mode_preserves_fresh_failed_progression() {
  local dir out status count
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-failed-epoch")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.claude-autoarm-failure-notified"
  printf 'epoch=3 owner_pid=999 outcome=failed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "the first fresh failed epoch must count as its automatic continuation"
  [ -z "$out" ] || fail "fresh failed-epoch allow produced output: $out"
  assert_present "$dir/state/.turnend-claude-blocks" "fresh failed epoch did not preserve bounded progression"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 0 ] || fail "the owned first failed epoch must not consume a blocked-stop count, got $count"
  printf 'epoch=4 owner_pid=999 outcome=failed-suppressed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "a later fresh failed epoch must consume the bounded progression"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "fresh failure progression emitted the attended fail-open alarm too early"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 1 ] || fail "the later failed epoch must advance the blocked-stop count, got $count"
  pass "fm-turnend-guard --claude: fresh failed epochs preserve and advance monotonic fail-open progression"
}

test_hook_claude_mode_observed_failed_suppressed_charges_every_block() {
  local dir out status i expected budget count
  for budget in missing previous-session; do
    dir=$(make_primary_dir "$TMP_ROOT/hook-claude-observed-suppressed-$budget")
    : > "$dir/state/task1.meta"
    : > "$dir/state/.claude-autoarm-failure-notified"
    [ "$budget" = missing ] || printf 'session=sess-previous\ncount=2\nepoch=4\n' > "$dir/state/.turnend-claude-blocks"
    for i in 1 2 3 4; do
      printf 'epoch=4 owner_pid=999 outcome=failed-suppressed updated_at=%s\n' "$(date +%s)" > "$dir/state/.claude-autoarm-epoch"
      out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); status=$?
      expected=2
      [ "$i" -le 3 ] || expected=0
      expect_code "$expected" "$status" "$budget budget: fresh failed-suppressed stop $i must stay within three charged blocks"
      count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
      if [ "$i" -le 3 ]; then
        [ "$count" = "$i" ] || fail "$budget budget: blocked stop $i must be charged, got count $count"
      else
        assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "$budget budget: the fourth stop must allow loudly"
      fi
    done
  done
  pass "fm-turnend-guard --claude: an observed fresh failed-suppressed epoch charges every block"
}

test_hook_claude_mode_integrated_monotonic_fail_open() {
  local dir out status guard_out guard_status i pid identity count
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-integrated-fail-open")
  : > "$dir/state/task1.meta"
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"

  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 2 "$status" "the first exhausted auto-arm cycle must emit its one failure notice"
  assert_contains "$out" "automatic supervision mechanism is broken" "the first integrated failure notice is missing"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 0 "$guard_status" "the first failed epoch must own its Stop handoff"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 0 ] || fail "the first owned failure epoch must preserve a zero blocked-stop count, got $count"

  for i in 1 2 3 4; do
    out=$(run_integrated_autoarm "$dir"); status=$?
    expect_code 2 "$status" "failed epoch $i must retain the automatic retry handoff"
    [ -z "$out" ] || fail "failed epoch $i repeated the operator notice: $out"
    guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
    if [ "$i" -lt 4 ]; then
      expect_code 2 "$guard_status" "failed epoch $i must consume a bounded blind-stop block"
      assert_not_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "fail-open fired before the bounded progression ended"
    else
      expect_code 0 "$guard_status" "the bounded failure progression must reach the attended fail-open"
      assert_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the integrated fail-open alarm is missing"
      assert_present "$dir/state/.claude-autoarm-failure-alarmed" "the integrated fail-open did not consume its episode alarm"
    fi
  done

  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 0 "$status" "the auto-arm must not re-trigger continuation after the final fail-open"
  [ -z "$out" ] || fail "post-fail-open auto-arm produced continuation output: $out"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 0 "$guard_status" "a later unhealthy Claude Stop-hook stop must stay inside the exhausted block budget"
  assert_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "a still-unsupervised stop must remain loud"

  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify the positive recovery watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_integrated_autoarm "$dir"); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  expect_code 0 "$status" "positive watcher recovery must make the auto-arm silent"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "positive recovery left the failure notice marker"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "positive recovery left the attended alarm marker"
  assert_absent "$dir/state/.turnend-claude-blocks" "positive recovery left the bounded block budget"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); guard_status=$?
  expect_code 2 "$guard_status" "a guard after one-shot recovery must start a fresh failure budget"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 1 ] || fail "the independent post-recovery failure must start at count 1, got $count"

  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 2 "$status" "a later failure after positive recovery must start a new episode"
  assert_contains "$out" "automatic supervision mechanism is broken" "the new failure episode notice was suppressed"
  pass "fm-turnend-guard --claude: integrated fresh failures reach one bounded fail-open, stop continuation, and reset on recovery"
}

# The auto-arm's ledger epoch advances only when the hook reaches its
# generation claim. An unowned hook with no session lock stays inert, so the
# ledger stays at the exhausted-failure epoch the hook wrote before it went
# quiet. The block budget used to advance only on an epoch change, so this
# shape re-blocked without limit and the attended fail-open never fired: the
# budget must count consecutive re-blocks against an unchanged epoch instead.
test_hook_claude_mode_frozen_epoch_reaches_bounded_fail_open() {
  local dir out status guard_out guard_status i pid identity count epoch_line
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-frozen-epoch")
  : > "$dir/state/task1.meta"
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"

  out=$(run_integrated_autoarm "$dir"); status=$?
  expect_code 2 "$status" "the exhausted auto-arm cycle must emit its one failure notice before going quiet"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 0 "$guard_status" "the first failed epoch must own its Stop handoff"
  epoch_line=$(sed -n '1p' "$dir/state/.claude-autoarm-epoch")

  # Remove the dead lock left by the fixture arm so this case isolates the
  # frozen-ledger accounting path rather than the live foreign-owner escape.
  rm -f "$dir/state/.lock"
  for i in 1 2 3 4; do
    out=$(run_integrated_autoarm_unowned "$dir"); status=$?
    expect_code 0 "$status" "an auto-arm outside the lock owner's ancestry must stay inert at stop $i"
    [ -z "$out" ] || fail "inert auto-arm produced output at stop $i: $out"
    [ "$(sed -n '1p' "$dir/state/.claude-autoarm-epoch")" = "$epoch_line" ] \
      || fail "the ledger epoch advanced at stop $i, so this case no longer drives a frozen epoch"
    guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
    if [ "$i" -lt 4 ]; then
      expect_code 2 "$guard_status" "frozen-epoch stop $i must still re-block within the budget"
      assert_contains "$guard_out" "TURN WOULD END BLIND" "frozen-epoch re-block $i lost the blind-turn banner"
      assert_not_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "fail-open fired before the frozen-epoch budget was spent"
      assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "frozen-epoch re-block $i consumed the attended alarm early"
    else
      expect_code 0 "$guard_status" "the frozen-epoch progression must reach the attended fail-open"
      assert_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "the frozen-epoch fail-open alarm is missing"
      assert_present "$dir/state/.claude-autoarm-failure-alarmed" "the frozen-epoch fail-open did not consume its episode alarm"
    fi
  done

  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 0 "$guard_status" "a frozen-epoch stop must not restart an exhausted block budget"
  assert_contains "$guard_out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "a frozen-epoch unsupervised stop must remain loud"

  # The other direction: the bound must not outlive the failure. A verified
  # healthy watcher still lets the stop through and clears the whole episode.
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify the frozen-epoch recovery watcher"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  guard_out=$(run_hook_claude "$dir" true); guard_status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  expect_code 0 "$guard_status" "a healthy watcher must still allow the stop after a frozen-epoch alarm"
  [ -z "$guard_out" ] || fail "healthy allow after the frozen-epoch alarm produced output: $guard_out"
  assert_absent "$dir/state/.turnend-claude-blocks" "positive recovery left the frozen-epoch block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "positive recovery left the failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "positive recovery left the attended alarm"
  guard_out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); guard_status=$?
  expect_code 2 "$guard_status" "a later unhealthy stop must re-block from a fresh budget"
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" = 1 ] || fail "the post-recovery episode must restart its budget at 1, got $count"
  pass "fm-turnend-guard --claude: an inert auto-arm's frozen epoch reaches one bounded fail-open and resets on recovery"
}

# A frozen ledger without a failure notice must reach the same bounded exit.
test_hook_claude_mode_frozen_unverified_epoch_obeys_budget() {
  local dir out status i count
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-frozen-unverified")
  : > "$dir/state/task1.meta"
  printf 'epoch=7 owner_pid=999 outcome=clean updated_at=1\n' > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  for i in 1 2 3 4 5; do
    out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
    if [ "$i" -le 3 ]; then
      expect_code 2 "$status" "frozen unverified stop $i must block within budget"
    else
      expect_code 0 "$status" "frozen unverified stop $i must not exceed budget"
      assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "unverified budget exhaustion must stay loud"
    fi
    [ "$(sed -n '1p' "$dir/state/.claude-autoarm-epoch")" = 'epoch=7 owner_pid=999 outcome=clean updated_at=1' ] \
      || fail "the guard rewrote the frozen ledger at stop $i"
  done
  count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
  [ "$count" -gt 3 ] 2>/dev/null || fail "the block budget must run out against a frozen epoch, but the recorded count is ${count:-absent}"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "unverified budget exhaustion must not record the attended alarm"
  pass "fm-turnend-guard --claude: a frozen unverified epoch obeys the same block budget"
}

test_hook_claude_mode_recovery_contention_allows_live_supervision() {
  local dir pid identity holder out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-recovery-contention")
  : > "$dir/state/task1.meta"
  seed_claude_budget "$dir" 3
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify recovery-contention watcher"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  sleep 60 &
  holder=$!
  mkdir -p "$dir/state/.turnend-claude-blocks.lock"
  printf '%s\n' "$holder" > "$dir/state/.turnend-claude-blocks.lock/pid"
  out=$(run_hook_claude "$dir" false); status=$?
  expect_code 0 "$status" "a healthy guard must allow even when episode bookkeeping is busy"
  [ -z "$out" ] || fail "guard recovery contention produced output: $out"
  assert_present "$dir/state/.turnend-claude-blocks" "guard contention partially cleared the block budget"
  assert_present "$dir/state/.claude-autoarm-failure-notified" "guard contention partially cleared the failure notice"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "guard contention partially cleared the attended alarm"
  kill "$holder" 2>/dev/null || true
  wait "$holder" 2>/dev/null || true
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "the healthy guard must allow after completing the episode reset"
  assert_absent "$dir/state/.turnend-claude-blocks" "successful guard reset left the block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "successful guard reset left the failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "successful guard reset left the attended alarm"
  pass "fm-turnend-guard --claude: reset contention preserves all episode state until retry"
}

test_hook_claude_mode_unwritable_reset_never_blocks_live_supervision() {
  local dir pid identity out status phase wait_ms fakebin
  sleep 60 &
  pid=$!
  for phase in initial during-wait after-wait; do
    dir=$(make_primary_dir "$TMP_ROOT/hook-claude-reset-$phase")
    : > "$dir/state/task1.meta"
    seed_claude_budget "$dir" 3
    # A directory at a bookkeeping-file path deterministically fails reset,
    # without depending on privileges or a permission-bit interpretation.
    mkdir "$dir/state/.claude-autoarm-failure-notified"
    identity=$(watcher_identity "$dir" "$pid") || fail "could not identify reset watcher"
    record_watcher_lock "$dir" "$pid" "$identity"
    touch "$dir/state/.last-watcher-beat"
    wait_ms=0
    fakebin="$dir/fakebin"
    mkdir "$fakebin"
    if [ "$phase" != initial ]; then
      mv "$dir/state/.watch.lock" "$dir/state/ready-watch-lock"
      cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
if [ -d "$FM_HOME/state/ready-watch-lock" ]; then
  mv "$FM_HOME/state/ready-watch-lock" "$FM_HOME/state/.watch.lock"
  touch "$FM_HOME/state/.last-watcher-beat"
fi
exec /bin/sleep "$@"
SH
      chmod +x "$fakebin/sleep"
      wait_ms=100
      [ "$phase" != during-wait ] || wait_ms=200
    fi
    out=$(PATH="$fakebin:$PATH" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS="$wait_ms" run_hook_claude "$dir" true); status=$?
    expect_code 0 "$status" "$phase live supervision must allow even when reset fails"
    [ -z "$out" ] || fail "$phase healthy stop produced a false alarm: $out"
    assert_present "$dir/state/.claude-autoarm-failure-notified" "$phase unexpectedly removed the reset obstruction"
  done
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  pass "fm-turnend-guard --claude: all three live-supervision exits ignore failed bookkeeping resets"
}

test_hook_claude_mode_concurrent_recovery_resets_are_idempotent() {
  local dir pid identity auto_pid guard_pid auto_status guard_status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-concurrent-recovery")
  : > "$dir/state/task1.meta"
  install_integrated_autoarm "$dir"
  write_integrated_failed_arm "$dir"
  seed_claude_budget "$dir" 3
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || fail "could not identify concurrent recovery watcher"
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  (run_integrated_autoarm "$dir" > "$dir/auto.out"; printf '%s\n' "$?" > "$dir/auto.status") &
  auto_pid=$!
  (FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false > "$dir/guard.out"; printf '%s\n' "$?" > "$dir/guard.status") &
  guard_pid=$!
  wait "$auto_pid"
  wait "$guard_pid"
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  auto_status=$(cat "$dir/auto.status")
  guard_status=$(cat "$dir/guard.status")
  case "$auto_status:$guard_status" in
    0:0|2:0) : ;;
    *) fail "concurrent reset callers returned unsafe statuses auto=$auto_status guard=$guard_status" ;;
  esac
  assert_absent "$dir/state/.turnend-claude-blocks" "concurrent recovery left the block budget"
  assert_absent "$dir/state/.claude-autoarm-failure-notified" "concurrent recovery left the failure notice"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "concurrent recovery left the attended alarm"
  assert_absent "$dir/state/.claude-autoarm.lock" "concurrent recovery left the owner lock"
  assert_absent "$dir/state/.turnend-claude-blocks.lock" "concurrent recovery left the budget lock"
  pass "fm-turnend-guard --claude: concurrent auto-arm and guard resets are idempotent and deadlock-free"
}

test_hook_claude_mode_stale_rewake_epoch_blocks() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-stale-epoch")
  : > "$dir/state/task1.meta"
  printf 'epoch=3 owner_pid=999 outcome=rewake updated_at=1\n' > "$dir/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$dir/state/.claude-autoarm-epoch"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "--claude mode must not treat an ancient rewake epoch as this event's recovery"
  pass "fm-turnend-guard --claude: stale rewake epoch does not allow a blind stop"
}

test_hook_claude_stop_path_absent_recovery_obeys_budget() {
  local dir out status i expected scenario count lock fakebin events
  for scenario in absent clean stale-rewake failed-notice away alarmed owner-lock budget-lock budget-write budget-dir-symlink budget-symlink budget-dangling-symlink budget-rename alarm-write; do
    dir=$(make_primary_dir "$TMP_ROOT/hook-claude-budget-$scenario")
    : > "$dir/state/task1.meta"
    fakebin="$dir/fakebin"
    mkdir "$fakebin"
    case "$scenario" in
      clean|stale-rewake)
        printf 'epoch=7 owner_pid=999 outcome=%s updated_at=1\n' "${scenario/stale-/}" > "$dir/state/.claude-autoarm-epoch"
        touch -t 202001010000 "$dir/state/.claude-autoarm-epoch" ;;
      failed-notice) seed_claude_failure "$dir" ;;
      away) : > "$dir/state/.afk" ;;
      alarmed) : > "$dir/state/.claude-autoarm-failure-alarmed" ;;
      owner-lock|budget-lock)
        lock=.claude-autoarm.lock
        [ "$scenario" != budget-lock ] || lock=.turnend-claude-blocks.lock
        mkdir -p "$dir/state/$lock"
        printf '%s\n' "$$" > "$dir/state/$lock/pid" ;;
      budget-write) mkdir "$dir/state/.turnend-claude-blocks" ;;
      budget-dir-symlink)
        mkdir "$dir/budget-dir"
        ln -s "$dir/budget-dir" "$dir/state/.turnend-claude-blocks" ;;
      budget-symlink)
        printf 'untouched\n' > "$dir/budget-target"
        ln -s "$dir/budget-target" "$dir/state/.turnend-claude-blocks" ;;
      budget-dangling-symlink) ln -s "$dir/budget-missing" "$dir/state/.turnend-claude-blocks" ;;
      budget-rename)
        cat > "$fakebin/mv" <<'SH'
#!/usr/bin/env bash
case "$*" in *'.turnend-claude-blocks'*) exit 1 ;; esac
exec /bin/mv "$@"
SH
        chmod +x "$fakebin/mv" ;;
      alarm-write) mkdir "$dir/state/.claude-autoarm-failure-alarmed" ;;
    esac
    for i in 1 2 3 4 5 6; do
      out=$(PATH="$fakebin:$BLIND_BIN:$PATH" FM_GUARD_EVENT_LOG="$dir/state/guard-events.jsonl" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=0 run_hook_claude "$dir" true); status=$?
      case "$scenario" in
        budget-lock|budget-write|budget-dir-symlink|budget-rename)
          expect_code 0 "$status" "$scenario stop $i must not block without a writable budget"
          assert_not_contains "$out" 'TURN WOULD END BLIND' "$scenario stop $i blocked without a writable budget"
          assert_contains "$out" 'block budget cannot be locked or written' "$scenario stop $i omitted the unwritable-budget warning"
          [ "$(grep -o 'bin/fm-claude-stop-autoarm.sh' <<<"$out" | wc -l | tr -d ' ')" = 1 ] \
            || fail "$scenario stop $i must print the repair command exactly once: $out"
          events="$dir/state/guard-events.jsonl"
          [ "$(jq -c 'select(.guard == "turnend-supervision-block" and .decision == "warn" and .cleared_by == "budget-unavailable")' "$events" | wc -l | tr -d ' ')" = "$i" ] \
            || fail "$scenario stop $i did not record one reasoned warn event per stop: $(cat "$events" 2>/dev/null)"
          [ -z "$(jq -c 'select(.decision == "deny")' "$events")" ] || fail "$scenario stop $i recorded a deny"
          continue ;;
      esac
      expected=2
      [ "$i" -le 3 ] || expected=0
      expect_code "$expected" "$status" "$scenario stop $i must stay within three charged blocks"
      if [ "$expected" -eq 0 ]; then
        assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "$scenario stop $i concealed missing supervision"
        assert_contains "$out" 'Keep this session attended' "$scenario stop $i omitted attended recovery"
        [ "$(jq -c 'select(.guard == "turnend-supervision-block" and .decision == "warn" and .cleared_by == "budget-exhausted")' "$dir/state/guard-events.jsonl" | wc -l | tr -d ' ')" = "$((i - 3))" ] \
          || fail "$scenario stop $i did not record one budget-exhausted warn per past-budget stop: $(cat "$dir/state/guard-events.jsonl" 2>/dev/null)"
        [ -z "$(jq -c 'select(.decision == "allow")' "$dir/state/guard-events.jsonl")" ] \
          || fail "$scenario stop $i logged budget exhaustion as a cleared allow"
      fi
    done
    case "$scenario" in
      budget-lock|budget-rename) assert_absent "$dir/state/.turnend-claude-blocks" "$scenario invented a budget ledger" ;;
      budget-write|budget-dir-symlink) [ -d "$dir/state/.turnend-claude-blocks" ] || fail "$scenario replaced the unwritable budget path" ;;
      *)
        count=$(sed -n '2s/^count=//p' "$dir/state/.turnend-claude-blocks")
        [ "$count" -gt 3 ] || fail "$scenario must exhaust the budget, got count $count"
        case "$scenario" in
          failed-notice|alarmed|alarm-write) ;;
          *) assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "$scenario recorded the attended alarm without a verified failure episode" ;;
        esac
        [ ! -L "$dir/state/.turnend-claude-blocks" ] || fail "$scenario left the budget path a symlink"
        [ "$scenario" != budget-symlink ] || [ "$(cat "$dir/budget-target")" = untouched ] \
          || fail "budget-symlink wrote through the link" ;;
    esac
  done
  pass "fm-turnend-guard --claude Stop-hook path: absent recovery never exceeds three charged blocks, a writable symlinked budget still counts, and an unwritable budget allows with one repair warning and a warn event"
}

test_hook_claude_mode_verified_failure_stays_loud_after_budget() {
  local dir out out2 status status2
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-verified-alarm")
  : > "$dir/state/task1.meta"
  seed_claude_failure "$dir"
  seed_claude_budget "$dir" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "verified failure with exhausted budget must take the bounded attended fail-open"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "bounded fail-open alarm was not unmistakable"
  assert_contains "$out" 'Keep this session attended' "bounded fail-open alarm omitted the attended-session action"
  assert_contains "$out" 'diagnose the automatic Stop-hook and watcher startup' "bounded fail-open alarm omitted automatic-mechanism diagnosis"
  assert_not_contains "$out" 'fm-watch-arm.sh' "bounded fail-open alarm assigned a manual watcher launch"
  assert_present "$dir/state/.claude-autoarm-failure-alarmed" "bounded fail-open did not consume the episode alarm"
  out2=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); status2=$?
  expect_code 0 "$status2" "a consumed attended alarm must not restart the block budget"
  assert_contains "$out2" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "unsupervised stops after the attended alarm must remain loud"
  pass "fm-turnend-guard --claude: exhausted budgets stay loud and attended without renewed blocks"
}

test_hook_claude_mode_budget_does_not_require_failure_bookkeeping() {
  local no_notice notice_only out status
  no_notice=$(make_primary_dir "$TMP_ROOT/hook-claude-alarm-no-notice")
  : > "$no_notice/state/task1.meta"
  printf 'epoch=3 owner_pid=999 outcome=failed-suppressed updated_at=1\n' > "$no_notice/state/.claude-autoarm-epoch"
  touch -t 202001010000 "$no_notice/state/.claude-autoarm-epoch"
  seed_claude_budget "$no_notice" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$no_notice" true); status=$?
  expect_code 0 "$status" "an exhausted budget must allow loudly even without a failure notice"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "an exhausted budget without a failure notice must stay loud"
  assert_absent "$no_notice/state/.claude-autoarm-failure-alarmed" "a failure epoch without the notice must not record the attended alarm"

  notice_only=$(make_primary_dir "$TMP_ROOT/hook-claude-alarm-no-epoch")
  : > "$notice_only/state/task1.meta"
  : > "$notice_only/state/.claude-autoarm-failure-notified"
  seed_claude_budget "$notice_only" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$notice_only" true); status=$?
  expect_code 0 "$status" "an exhausted budget must allow loudly even without a failure epoch"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "an exhausted budget without a failure epoch must stay loud"
  assert_absent "$notice_only/state/.claude-autoarm-failure-alarmed" "a notice without a failure epoch must not record the attended alarm"
  pass "fm-turnend-guard --claude: missing failure bookkeeping cannot extend the block budget"
}

test_hook_claude_mode_away_mode_never_uses_stop_autoarm_fail_open() {
  local dir out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-alarm-afk")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.afk"
  seed_claude_failure "$dir"
  seed_claude_budget "$dir" 3
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" true); status=$?
  expect_code 0 "$status" "Claude Stop-hook away mode must remain inside the same block budget"
  assert_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "away-mode budget exhaustion must remain loud"
  assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "away mode consumed the Stop-autoarm attended alarm"
  pass "fm-turnend-guard --claude: away ownership stays loud inside the budget and excludes the Stop-autoarm alarm"
}

# The need goes away after the Stop reaches each recovery check: a fake sleep
# fires it inside the wait, and a fake ln fires it at the terminal check's
# owner-lock acquisition. The idle verdict allows, and the episode stays open.
test_hook_claude_mode_idle_verdict_keeps_failure_episode() {
  local dir out status case_name wait_ms fakebin
  for case_name in post-wait in-wait terminal; do
    dir=$(make_primary_dir "$TMP_ROOT/hook-claude-idle-$case_name")
    : > "$dir/state/task1.meta"
    seed_claude_failure "$dir"
    seed_claude_budget "$dir" 3
    fakebin="$dir/fakebin"
    mkdir "$fakebin"
    wait_ms=100
    case "$case_name" in
      in-wait) wait_ms=200 ;;
    esac
    case "$case_name" in
      terminal)
        wait_ms=0
        cat > "$fakebin/ln" <<SH
#!/usr/bin/env bash
case "\$*" in *.claude-autoarm.lock*) /bin/rm -f "$dir/state/task1.meta" ;; esac
exec /bin/ln "\$@"
SH
        chmod +x "$fakebin/ln" ;;
      *)
        cat > "$fakebin/sleep" <<SH
#!/usr/bin/env bash
/bin/rm -f "$dir/state/task1.meta"
SH
        chmod +x "$fakebin/sleep" ;;
    esac
    out=$(PATH="$fakebin:$BLIND_BIN:$PATH" FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=$wait_ms run_hook_claude "$dir" true); status=$?
    expect_code 0 "$status" "$case_name idle verdict must allow the stop"
    [ ! -e "$dir/state/task1.meta" ] || fail "$case_name fixture never reached the recovery check"
    assert_not_contains "$out" 'FIRSTMATE SUPERVISION IS GENUINELY DOWN' "$case_name idle verdict took the exhausted exit"
    assert_present "$dir/state/.claude-autoarm-failure-notified" "$case_name idle verdict cleared the failure notice"
    assert_present "$dir/state/.turnend-claude-blocks" "$case_name idle verdict cleared the block budget"
    assert_absent "$dir/state/.claude-autoarm-failure-alarmed" "$case_name idle verdict recorded the attended alarm"
  done
  pass "fm-turnend-guard --claude: an idle verdict allows and keeps the failure episode open"
}

test_hook_claude_mode_allow_resets_budget() {
  local dir pid identity out status
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-reset")
  : > "$dir/state/task1.meta"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "first --claude block must exit 2"
  [ -f "$dir/state/.turnend-claude-blocks" ] || fail "--claude block must record the consecutive-block budget"
  : > "$dir/state/.claude-autoarm-failure-notified"
  : > "$dir/state/.claude-autoarm-failure-alarmed"
  sleep 60 &
  pid=$!
  identity=$(watcher_identity "$dir" "$pid") || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live watcher holder"
  }
  record_watcher_lock "$dir" "$pid" "$identity"
  touch "$dir/state/.last-watcher-beat"
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  rm -rf "$dir/state/.watch.lock"
  expect_code 0 "$status" "--claude must allow once the watcher is healthy again"
  [ ! -f "$dir/state/.turnend-claude-blocks" ] || fail "--claude allow must reset the consecutive-block budget"
  [ ! -f "$dir/state/.claude-autoarm-failure-notified" ] || fail "positive watcher recovery must reset the failure notice"
  [ ! -f "$dir/state/.claude-autoarm-failure-alarmed" ] || fail "positive watcher recovery must reset the attended alarm"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  expect_code 2 "$status" "a later unhealthy chain must re-block from a fresh budget"
  pass "fm-turnend-guard --claude: positive watcher recovery resets failure episode state"
}

test_hook_claude_mode_waits_for_late_claim() {
  local dir helper out status holder
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-wait")
  : > "$dir/state/task1.meta"
  (
    sleep 0.4
    sleep 60 &
    record_autoarm_owner "$dir" $!
    printf '%s\n' $! > "$dir/holder.pid"
    wait
  ) &
  helper=$!
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=3000 run_hook_claude "$dir" false); status=$?
  holder=$(cat "$dir/holder.pid" 2>/dev/null || true)
  kill "$holder" 2>/dev/null || true
  kill "$helper" 2>/dev/null || true
  wait "$helper" 2>/dev/null || true
  expect_code 0 "$status" "--claude must wait briefly for a late auto-arm claim instead of forcing a continuation"
  [ -z "$out" ] || fail "--claude late-claim wait produced output: $out"
  pass "fm-turnend-guard --claude: bounded claim wait avoids a token-consuming forced continuation"
}

# The default wait must cover the measured claim latency (docs/turnend-guard.md
# "The wait's measured basis"): a claim published by the real claim path 2.5
# seconds into the wait - past the old 800 ms default, inside the measured
# window - lets the stop end without a block or a consumed continuation.
test_hook_claude_mode_default_wait_covers_measured_claim_latency() {
  local dir helper out status holder
  dir=$(make_primary_dir "$TMP_ROOT/hook-claude-default-wait")
  : > "$dir/state/task1.meta"
  (
    sleep 2.5
    FM_HOME="$dir" FM_STATE_OVERRIDE="$dir/state" bash -c '
      . "$1/bin/fm-wake-lib.sh"
      printf "%s\n" "$$" > "$1/holder.pid"
      fm_autoarm_claim_next "$1/state" 300 || exit 1
      sleep 60 &
      spid=$!
      trap "kill \"\$spid\" 2>/dev/null; exit 0" TERM
      wait
      exit 0
    ' _ "$dir"
  ) &
  helper=$!
  # shellcheck disable=SC2016 # the child shell expands its own argument.
  out=$(env -u FM_CLAUDE_AUTOARM_SYNC_WAIT_MS bash -c '
    printf "{\"stop_hook_active\":false,\"session_id\":\"sess-claude-mode\"}" \
      | CLAUDECODE=1 FM_HOME="$1" bash "$1/bin/fm-turnend-guard.sh" --claude 2>&1
  ' _ "$dir"); status=$?
  holder=$(cat "$dir/holder.pid" 2>/dev/null || true)
  [ -z "$holder" ] || kill "$holder" 2>/dev/null || true
  kill "$helper" 2>/dev/null || true
  wait "$helper" 2>/dev/null || true
  expect_code 0 "$status" "the default wait must outlast a claim published 2.5s into it"
  [ -z "$out" ] || fail "default-wait late claim produced output: $out"
  assert_absent "$dir/state/.turnend-claude-blocks" "a covered late claim must not consume a block"
  pass "fm-turnend-guard --claude: default wait covers a claim 2.5s after the wait starts"
}

test_hook_claude_mode_secondmate_reblocks_like_primary() {
  local dir pid out status
  dir=$(make_secondmate_dir "$TMP_ROOT/hook-claude-sm-reblock")
  : > "$dir/state/task1.meta"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=200 run_hook_claude "$dir" true); status=$?
  expect_code 2 "$status" "--claude mode must re-block in a marked secondmate home exactly like the main primary"
  assert_contains "$out" "TURN WOULD END BLIND" "--claude secondmate re-block must carry the blind-turn banner"
  sleep 60 &
  pid=$!
  record_autoarm_owner "$dir" "$pid"
  out=$(run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude mode must allow a claimed secondmate home"
  pass "fm-turnend-guard --claude: secondmate home re-blocks unclaimed and allows auto-arm-claimed stops"
}

# --- AWAY MODE: the daemon owns supervision ----------------------------------
#
# While state/.afk exists, bin/fm-supervise-daemon.sh owns supervision and runs
# bin/fm-watch.sh ONE-SHOT: the watcher exits on every wake and the daemon
# starts its replacement, so a turn boundary regularly lands in a hand-off with
# no watcher process holding the lock and nothing wrong. The guard must accept a
# live identity-matched daemon there, and must keep blocking on every genuine
# lapse - no daemon, a dead or pid-reused daemon, a stale beacon - and must not
# accept a daemon at all when away mode is off.

# Record a live away-mode daemon holding this home, the way the daemon does at
# startup: its singleton lock names the daemon pid plus the process identity it
# computed for itself (watcher_identity is that same fm_pid_identity read).
record_daemon_lock() {  # <dir> <pid> [identity]
  local dir=$1 pid=$2 identity=${3:-} lockdir
  if [ -z "$identity" ]; then
    identity=$(watcher_identity "$dir" "$pid") || return 1
  fi
  lockdir="$dir/state/.supervise-daemon.lock"
  mkdir -p "$lockdir"
  printf '%s\n' "$pid" > "$lockdir/pid"
  printf '%s\n' "$identity" > "$lockdir/pid-identity"
}

# An away-mode home mid-watcher-cycle: away flag, work in flight, a fresh beacon
# from the watcher that just exited, and NO watcher lock at all.
make_away_home_between_cycles() {  # <dir-path>
  local dir=$1
  dir=$(make_primary_dir "$dir")
  : > "$dir/state/task1.meta"
  : > "$dir/state/.afk"
  touch "$dir/state/.last-watcher-beat"
  printf '%s\n' "$dir"
}

test_hook_away_daemon_allows_between_watcher_cycles() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-daemon-live")
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  expect_code 0 "$status" "away mode with a live daemon must not block between watcher cycles"
  [ -z "$out" ] || fail "away-mode daemon ownership still produced a block banner: $out"
  out=$(FM_CLAUDE_AUTOARM_SYNC_WAIT_MS=100 run_hook_claude "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "--claude away mode with a live daemon must not block between watcher cycles"
  [ -z "$out" ] || fail "--claude away-mode daemon ownership still produced a block banner: $out"
  pass "fm-turnend-guard: a live away-mode daemon satisfies supervision with no watcher holding the lock"
}

test_hook_away_daemon_allows_over_dead_watcher_lock() {
  local dir pid dead out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-daemon-dead-watcher")
  dead=$(nonexistent_pid)
  record_watcher_lock "$dir" "$dead" "dead watcher identity"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live away-mode daemon must outweigh a watcher lock its exited child left behind"
  [ -z "$out" ] || fail "away-mode daemon ownership still produced a block banner: $out"
  pass "fm-turnend-guard: away-mode daemon ownership survives a leftover dead watcher lock"
}

test_hook_away_mode_blocks_without_any_supervisor() {
  local dir out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-no-supervisor")
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "away mode with no daemon and no watcher must still block"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away mode with no daemon and no watcher still blocks"
}

test_hook_away_mode_blocks_on_dead_daemon() {
  local dir dead out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-dead-daemon")
  dead=$(nonexistent_pid)
  record_daemon_lock "$dir" "$dead" "dead daemon identity"
  out=$(run_hook "$dir" false); status=$?
  expect_code 2 "$status" "a daemon lock left by a dead daemon must not satisfy supervision"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away mode blocks on a dead away-mode daemon"
}

test_hook_away_mode_blocks_on_pid_reused_daemon() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-reused-daemon")
  sleep 60 &
  pid=$!
  # Same pid, an identity from some earlier process: exactly what a recycled pid
  # looks like, and the reason a bare kill -0 is not ownership evidence.
  record_daemon_lock "$dir" "$pid" "some other process identity"
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live pid whose recorded identity does not match must not satisfy supervision"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away mode blocks on a pid-reused away-mode daemon lock"
}

test_hook_away_mode_blocks_on_stale_beacon() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-stale-beacon")
  touch -t 202001010000 "$dir/state/.last-watcher-beat"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a live daemon that stopped restarting its watcher must block once the beacon goes stale"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: away-mode daemon ownership never substitutes for a fresh beacon"
}

test_hook_daemon_lock_is_ignored_without_away_mode() {
  local dir pid out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-no-afk-daemon-lock")
  rm -f "$dir/state/.afk"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live daemon holder"
  }
  out=$(run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "with away mode off the strict watcher predicate must be unchanged"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: a daemon lock proves nothing while away mode is off"
}

# --- AWAY MODE: beacon grace derives from the poll cadence -------------------
#
# The daemon starts a fresh one-shot watcher only after it finishes handling
# the previous wake, and that handling can legitimately outrun a flat 300s
# window under load (a slow registered check, a busy supervisor pane) with the
# daemon perfectly healthy throughout (fm-turnend-guard-afk-race). The guard
# must accept a live daemon there once FM_POLL justifies the wider window, but
# must still block a dead daemon or a beacon older than that wider grace.

test_hook_away_daemon_allows_beacon_within_poll_derived_grace() {
  local dir pid out status beat
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-poll-grace-healthy")
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  # 400s is past the 300s grace floor, but not past the poll-derived
  # grace (max(300, FM_POLL + 60) = 660 at FM_POLL=600) - a live daemon that
  # simply has not finished restarting its watcher yet.
  beat=$(( $(date +%s) - 400 ))
  fm_touch_epoch "$beat" "$dir/state/.last-watcher-beat"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 0 "$status" "a live daemon with a beacon within the poll-derived grace must not block"
  [ -z "$out" ] || fail "away-mode daemon within poll-derived grace still produced a block banner: $out"
  pass "fm-turnend-guard: away-mode beacon freshness uses the poll-derived grace, not the 300s floor"
}

test_hook_away_daemon_blocks_dead_daemon_despite_poll_derived_grace() {
  local dir dead out status
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-poll-grace-dead-daemon")
  dead=$(nonexistent_pid)
  record_daemon_lock "$dir" "$dead" "dead daemon identity"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  expect_code 2 "$status" "a wider poll-derived grace must not paper over a dead daemon"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: a dead away-mode daemon still blocks under the poll-derived grace"
}

test_hook_away_daemon_blocks_beacon_older_than_poll_derived_grace() {
  local dir pid out status beat
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-afk-poll-grace-stale")
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live away-mode daemon holder"
  }
  # 700s exceeds even the wider poll-derived grace (660 at FM_POLL=600), so a
  # live daemon that has genuinely stopped restarting its watcher still blocks.
  beat=$(( $(date +%s) - 700 ))
  fm_touch_epoch "$beat" "$dir/state/.last-watcher-beat"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "a beacon older than the poll-derived grace must still block"
  assert_contains "$out" "$AWAY_REQUIRED_REASON" "away-mode block must point at the daemon, not normal supervision"
  pass "fm-turnend-guard: the poll-derived grace is bounded, not unlimited"
}

test_hook_no_afk_daemon_lock_blocks_within_poll_derived_grace() {
  local dir pid out status beat
  dir=$(make_away_home_between_cycles "$TMP_ROOT/hook-no-afk-poll-grace")
  rm -f "$dir/state/.afk"
  sleep 60 &
  pid=$!
  record_daemon_lock "$dir" "$pid" || {
    kill "$pid" 2>/dev/null || true
    wait "$pid" 2>/dev/null || true
    fail "could not identify live daemon holder"
  }
  # 400s is within the poll-derived grace (660 at FM_POLL=600), but away mode
  # is off here, so the daemon lock proves no owner and no watcher holds the
  # lock: the wider grace must not turn that into supervision.
  beat=$(( $(date +%s) - 400 ))
  fm_touch_epoch "$beat" "$dir/state/.last-watcher-beat"
  out=$(FM_GUARD_GRACE='' FM_POLL=600 run_hook "$dir" false); status=$?
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  expect_code 2 "$status" "without .afk, a wider poll-derived grace must not make a daemon lock an owner"
  assert_contains "$out" "$REQUIRED_REASON" "block reason must contain the exact required instruction"
  pass "fm-turnend-guard: with away mode off, a daemon lock blocks even inside the poll-derived grace"
}

fm_test_only

test_predicate_healthy_no_inflight
test_predicate_unhealthy_no_beacon
test_predicate_unhealthy_stale_beacon
test_predicate_healthy_fresh_beacon
test_predicate_queue_pending_flag
test_predicate_x_mode_needs_supervision
test_predicate_source_needs_supervision
test_predicate_standing_detector_alone_needs_no_supervision
test_predicate_registered_check_needs_supervision
test_predicate_registered_check_survives_rebinding_drift
test_predicate_unregistered_check_needs_nothing
test_predicate_task_pr_poll_is_not_a_custom_check
test_predicate_relay_shim_is_not_a_custom_check
# The shared-library, telemetry, and repair-line cases run before the
# harness-extension cases: several extension cases need a Node build with
# TypeScript support, which a plain test runner may not have.
test_liveness_off_for_stale_beacon_without_lock_owner
test_liveness_live_for_fresh_beacon_with_live_owner
test_liveness_off_for_fresh_beacon_without_lock_owner
test_liveness_unknown_for_unreadable_state_dir
test_liveness_away_daemon_owns_between_watcher_cycles
test_hook_emits_one_deny_event_per_blocked_stop
test_hook_claude_mode_emits_allow_after_an_unhealthy_episode
test_hook_deny_rule_tasks_in_flight
test_hook_deny_rule_process_event_sources
test_hook_deny_rule_custom_checks
test_hook_deny_rule_queued_wakes
test_hook_deny_rule_relay_polling
test_hook_deny_rule_follows_refusal_precedence
test_hook_claude_mode_every_event_carries_the_need_rule
test_hook_event_rule_leaves_decision_and_refusal_unchanged
test_repair_line_names_the_exact_arm_commands
test_hook_silent_when_no_work_in_flight
test_hook_blocks_when_fresh_beacon_has_no_live_lock
test_hook_blocks_source_only_home
test_hook_blocks_when_dead_lock_has_fresh_beacon
test_hook_silent_with_live_lock_and_fresh_beacon
test_hook_non_claude_health_ignores_claude_budget_contention
test_hook_blocks_with_live_lock_and_stale_beacon
test_hook_blocks_when_unhealthy_in_primary
test_hook_blocks_from_fm_home_state
test_hook_x_mode_reason_sources_cadence
test_hook_x_mode_only_blocks_in_default_mode
test_hook_registered_check_only_blocks_with_check_banner
test_hook_queue_only_blocks_with_queue_banner
test_hook_ignores_repo_state_when_fm_home_set
test_hook_uses_state_override
test_hook_loop_guard_allows_retry
test_hook_blocks_in_secondmate_own_home
test_hook_silent_in_idle_secondmate_home
test_hook_secondmate_loop_guard_allows_retry
test_hook_secondmate_reinvoke_recovery_loop
test_hook_silent_in_secondmate_child_worktree
test_hook_blocks_in_treehouse_leased_secondmate_home
test_hook_exempts_linked_worktree_with_stray_marker
test_hook_exempts_linked_worktree_with_non_ascii_marker
test_hook_silent_in_crewmate_worktree
test_hook_silent_without_jq
test_hook_silent_without_stdin
test_hook_runs_fast
test_grok_adapter_forces_one_resume_when_unhealthy
test_grok_adapter_loop_guard_skips_resume
test_grok_adapter_native_false_blocks_without_resume
test_grok_adapter_native_true_allows_without_resume
test_grok_adapter_snake_case_native_and_camel_precedence
test_grok_adapter_invalid_inputs_start_neither_path
test_grok_adapter_missing_jq_and_no_supervision_allow
test_claude_large_payload_grok_exclusions
test_tracked_claude_entries_inert_under_grok
test_claude_helper_tools_are_not_intercepted
test_codex_hook_uses_process_pwd_when_payload_cwd_is_outside_root
test_codex_hook_ignores_nested_git_root_guard
test_opencode_plugin_anchors_guard_to_worktree
test_pi_extension_injects_once_per_logical_agent_run
test_pi_extension_retries_after_followup_delivery_failure
test_pi_extension_keeps_marker_of_live_ancestor_session
test_hook_claude_mode_reblocks_stop_hook_active_when_unhealthy
test_hook_claude_mode_reblocks_x_mode_without_tasks
test_hook_claude_mode_allows_when_autoarm_owner_alive
test_hook_claude_mode_repeated_failed_to_arming_interleavings_reach_fail_open
test_hook_claude_mode_terminal_boundary_excludes_starting_owner
test_hook_claude_mode_allows_on_fresh_rewake_epoch
test_hook_claude_mode_blocks_on_abandoned_autoarm_claim
test_hook_claude_mode_blocks_on_pid_reused_arming_claim
test_hook_claude_mode_blocks_on_stuck_arming_claim
test_hook_claude_mode_allows_on_open_generation_claim
test_hook_claude_mode_blocks_on_stuck_generation_claim
test_hook_claude_mode_terminal_fail_open_clears_abandoned_claim
test_hook_claude_mode_terminal_fail_open_names_queue_only_need
test_hook_claude_mode_preserves_fresh_failed_progression
test_hook_claude_mode_observed_failed_suppressed_charges_every_block
test_hook_claude_mode_integrated_monotonic_fail_open
test_hook_claude_mode_frozen_epoch_reaches_bounded_fail_open
test_hook_claude_mode_frozen_unverified_epoch_obeys_budget
test_hook_claude_mode_recovery_contention_allows_live_supervision
test_hook_claude_mode_unwritable_reset_never_blocks_live_supervision
test_hook_claude_mode_concurrent_recovery_resets_are_idempotent
test_hook_claude_mode_stale_rewake_epoch_blocks
test_hook_claude_stop_path_absent_recovery_obeys_budget
test_hook_claude_mode_verified_failure_stays_loud_after_budget
test_hook_claude_mode_budget_does_not_require_failure_bookkeeping
test_hook_claude_mode_away_mode_never_uses_stop_autoarm_fail_open
test_hook_claude_mode_idle_verdict_keeps_failure_episode
test_hook_claude_mode_allow_resets_budget
test_hook_claude_mode_waits_for_late_claim
test_hook_claude_mode_default_wait_covers_measured_claim_latency
test_hook_claude_mode_secondmate_reblocks_like_primary
test_hook_away_daemon_allows_between_watcher_cycles
test_hook_away_daemon_allows_over_dead_watcher_lock
test_hook_away_mode_blocks_without_any_supervisor
test_hook_away_mode_blocks_on_dead_daemon
test_hook_away_mode_blocks_on_pid_reused_daemon
test_hook_away_mode_blocks_on_stale_beacon
test_hook_daemon_lock_is_ignored_without_away_mode
test_hook_away_daemon_allows_beacon_within_poll_derived_grace
test_hook_away_daemon_blocks_dead_daemon_despite_poll_derived_grace
test_hook_away_daemon_blocks_beacon_older_than_poll_derived_grace
test_hook_no_afk_daemon_lock_blocks_within_poll_derived_grace
