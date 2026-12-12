#!/usr/bin/env bash
# Slack decision plane regressions (edge/protocol cases X1..X49).
set -euo pipefail
# shellcheck source=tests/fm-slack-watch-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-slack-watch-helpers.sh"


test_slack_watch_edge_x01() {
  # X1: a reply in a replaced hold's thread never answers the newer hold
  rehold() {  # <task-id>
    printf 'released for rework\n' > "$FM_HOME/decision.txt"
    "$CAPTAIN" answer "$1" --decision-file "$FM_HOME/decision.txt" --release >/dev/null
    FM_CAPTAIN_HOLD_NOW=2026-10-02T00:00:00Z "$CAPTAIN" hold "$1" --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "Second round" >/dev/null
  }
  new_home reaction-answer
  bind
  mirror reaction-answer >/dev/null
  rehold reaction-call
  out=$(poll reaction-answer)
  assert_eq "$(closed_count "$out")" 0 "X1 a stale reaction answered the newer hold"
  assert_open reaction-call 0 "X1 newer hold stays open"
  assert_eq "$(thread_count reaction-call)" 2 "X1 newer hold has its own thread"
  assert_eq "$(thread_field reaction-call retired)" True "X1 superseded thread retired"
  new_home reaction-answer
  bind
  mirror reaction-answer >/dev/null
  : > "$TMP/answers-fail"
  SHIM_FIXTURE=reaction-answer shim_poll FM_SHIM_ANSWERS_FAIL="$TMP/answers-fail" >/dev/null 2>&1 || true
  rm -f "$TMP/answers-fail"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 1 "X1 the tap is staged before the re-hold"
  rehold reaction-call
  out=$(poll reaction-answer)
  assert_eq "$(closed_count "$out")" 0 "X1 a staged answer reached the newer hold"
  assert_contains "$out" 'replaced hold' "X1 staged answer surfaces for firstmate"
  assert_open reaction-call 0 "X1 staged answer left the newer hold open"
  assert_contains "$(thread_texts 900.000001)" 'Answer not applied' "X1 staged answer is told it was not applied"
  new_home typed-reply
  bind
  out=$(poll typed-reply)
  assert_contains "$out" 'closed: typed-call' "X1 a live hold still takes its own thread's answer"
  printf 'ok - X1\n'
}

test_slack_watch_edge_x02() {
  # X2: an unbound source feeds nothing, from either entry point
  new_home typed-reply
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/typed-reply/transcript.json" >/dev/null
  "$CAPTAIN" unbind slack-dm >/dev/null
  assert_eq "$("$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/typed-reply/transcript.json")" "" "X2 unbound check output"
  assert_eq "$(poll typed-reply)" "" "X2 unbound poll output"
  assert_open typed-call 0 "X2 unbound source answered a call"
  bind
  out=$("$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/typed-reply/transcript.json")
  assert_contains "$out" 'closed: typed-call' "X2 rebound check answers"
  printf 'ok - X2\n'
}

test_slack_watch_edge_x03() {
  # X3: disarm is the hard off switch whatever the configuration
  new_home arming
  bind
  for broken in 'SLACK_BOT_TOKEN=' 'FM_SLACK_ALLOWED_AUTHORS=oops'; do
    "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json" >/dev/null
    armed || fail "X3 arm did not register"
    out=$(env "$broken" "$ROOT/bin/fm-slack-check.sh" disarm)
    assert_contains "$out" 'disarmed:' "X3 disarm under [$broken]"
    ! armed || fail "X3 disarm under [$broken] left the check registered"
  done
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json" >/dev/null
  rm -f "$FM_STATE_OVERRIDE/slack.check.sh"
  ln -s "$FM_HOME/data" "$FM_STATE_OVERRIDE/slack.check.sh"
  set +e
  out=$("$ROOT/bin/fm-slack-check.sh" disarm 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X3 disarm reported success for an unsafe check"
  assert_not_contains "$out" 'disarmed:' "X3 disarm claimed an unsafe removal"
  assert_contains "$out" 'slack: refused' "X3 disarm names the refusal"
  rm -f "$FM_STATE_OVERRIDE/slack.check.sh"
  printf 'ok - X3\n'
}

test_slack_watch_edge_x04() {
  # X4: a board card steers a thread only when the board is newer than the hold
  board_cards='[{"key":"with-options","close":"release","options":[{"value":"board-a","label":"Board A"},{"value":"board-b","label":"Board B"}],"recommend_value":"board-a"}]'
  text_only_case() {  # <generated>
    new_home card-payload
    bind
    write_board "$1" "$board_cards"
    mirror card-payload >/dev/null
    card=$(python3 "$HELPER" card-text "$(replay_file)" with-options)
    assert_not_contains "$card" 'Board A' "X4 [$1] a board card that is not newer steered the thread"
    assert_not_contains "$card" 'Options:' "X4 [$1] text-only card offered options"
    ts=$(thread_field with-options ts)
    assert_eq "$(python3 "$HELPER" reaction-count "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" "$ts")" 0 "X4 [$1] seeded reactions"
    reply_to "$ts" 900.000099 1
    out=$(poll card-payload)
    assert_eq "$(closed_count "$out")" 1 "X4 [$1] free text answers"
    assert_eq "$(answer_line with-options)" "1" "X4 [$1] free text recorded verbatim"
    assert_eq "$(task_state with-options)" "done" "X4 [$1] stale card chose the close mode"
  }
  text_only_case 2026-09-30T00:00Z
  text_only_case 2026-10-01T00:00Z
  new_home card-payload
  bind
  write_board 2026-10-02T00:00Z "$board_cards"
  mirror card-payload >/dev/null
  card=$(python3 "$HELPER" card-text "$(replay_file)" with-options)
  assert_contains "$card" '1. Board A (board-a)' "X4 newer board options reach the card"
  assert_contains "$card" 'Recommendation: board-a' "X4 newer board recommendation reaches the card"
  ts=$(thread_field with-options ts)
  assert_eq "$(python3 "$HELPER" reaction-count "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" "$ts")" 2 "X4 seeded reactions"
  assert_eq "$(thread_field with-options mode)" release "X4 card close mode reaches the thread"
  reply_to "$ts" 900.000099 2
  out=$(poll card-payload)
  assert_eq "$(closed_count "$out")" 1 "X4 board option answers"
  assert_eq "$(answer_line with-options)" "board-b" "X4 board option value recorded"
  assert_eq "$(label_line with-options)" "Board B" "X4 board option label recorded"
  [ "$(task_state with-options)" != "done" ] || fail "X4 a release card closed the task instead of lifting the hold"
  assert_closed with-options 1 "X4 released call is no longer open"
  printf 'ok - X4\n'
}

test_slack_watch_edge_x05() {
  # X5: a changed owner id is refused, not silently ignored
  new_home mirror
  bind
  mirror mirror >/dev/null
  sent=$(wc -l < "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl")
  set +e
  out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json" 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X5 a changed owner id was accepted"
  assert_contains "$out" 'dm_user_changed' "X5 named refusal"
  assert_eq "$(wc -l < "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl")" "$sent" "X5 nothing was sent to either owner"
  printf 'ok - X5\n'
}

test_slack_watch_edge_x06() {
  # X6: a lost thread commit does not post the card twice
  new_home mirror
  bind
  mirror mirror >/dev/null
  python3 "$HELPER" drop-threads "$(state_file)"
  mirror mirror >/dev/null
  assert_eq "$(python3 "$HELPER" root-count "$(replay_file)" open-a)" 1 "X6 card posted twice"
  assert_eq "$(thread_count open-a)" 1 "X6 thread restored from the existing card"
  printf 'ok - X6\n'
}

test_slack_watch_edge_x07() {
  # X7: Slack and the board leave the same keyed record for the same option
  new_home single-char-answer
  bind
  mirror single-char-answer >/dev/null
  poll single-char-answer >/dev/null
  (cd "$FM_HOME" && tasks-axi add board-call "Board call" --kind captain --repo sample --body-file "$FM_HOME/options.body" >/dev/null)
  FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold board-call --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "Select the release approach" >/dev/null
  cat > "$FM_HOME/board.result" <<'RESULT'
session:
  file: /review.html
  status: feedback
  session_ended: true
  ended_by: user
prompts[1]{uid,prompt,selector,tag,text}:
  "1","Wait\n\nContext data:\n{\n  \"schema\": \"fm-bearings-answer.v1\",\n  \"question\": \"board-call\",\n  \"selection\": \"wait\",\n  \"note\": \"\"\n}","section#call > form:nth-of-type(1)",choice,"Wait"
next_step: done
RESULT
  bash "$ROOT/bin/fm-procevent-lavish.sh" answers "$FM_HOME/board.result" \
    | "$CAPTAIN" answers --any-origin --source board-lavish >/dev/null
  assert_eq "$(answer_line board-call)" "$(answer_line single-call)" "X7 answer differs across surfaces"
  assert_eq "$(label_line board-call)" "$(label_line single-call)" "X7 label differs across surfaces"
  assert_eq "$(answer_line single-call)" wait "X7 recorded value"
  printf 'ok - X7\n'
}

test_slack_watch_edge_x08() {
  # X8: crash injection comes from the process environment, never from .env
  new_home typed-reply
  printf 'FM_SLACK_FAULT=after-delivery\n' >> "$FM_HOME/.env"
  set +e
  out=$(poll typed-reply); rc=$?
  set -e
  assert_eq "$rc" 0 "X8 a stray .env fault crashed the poll"
  assert_contains "$out" 'closed: typed-call' "X8 poll ran normally"
  printf 'ok - X8\n'
}

test_slack_watch_edge_x09() {
  # X9: every pending wake condition reaches the one check line
  new_home unmatched-two
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/unmatched-two/transcript.json" >/dev/null
  out=$("$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/unmatched-two/transcript.json")
  assert_eq "$(printf '%s\n' "$out" | grep -c .)" 1 "X9 one wake line"
  assert_contains "$out" 'unmatched reply 900.000002' "X9 first condition"
  assert_contains "$out" 'unmatched reply 900.000003' "X9 second condition"
  [ "${#out}" -le 480 ] || fail "X9 wake line is unbounded"
  new_home typed-reply
  bind
  set +e
  out=$("$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/partial-failure/transcript.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X9 the failed read reported success"
  assert_contains "$out" 'unmatched reply 900.000002' "X9 a failure erased an earlier line"
  assert_contains "$out" 'transport failure' "X9 failure line"
  new_home unmatched
  bind
  set +e
  first=$("$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/unmatched-retry/transcript.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X9 the failed post reported success"
  assert_not_contains "$first" 'unmatched reply' "X9 a line was said before its post succeeded"
  second=$("$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/unmatched-retry/transcript.json")
  assert_eq "$(check_count "$second")" 1 "X9 the retried notice says its line"
  printf 'ok - X9\n'
}

test_slack_watch_edge_x10() {
  # X10: a failed intake run is retried, never consumed or reported as a refusal
  new_home typed-reply
  bind
  : > "$TMP/answers-fail"
  SHIM_FIXTURE=typed-reply
  set +e
  out=$(shim_poll FM_SHIM_ANSWERS_FAIL="$TMP/answers-fail" 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X10 a failed intake run reported success"
  assert_contains "$out" 'answer_intake_failed' "X10 failure named"
  assert_contains "$out" 'simulated backlog read bound' "X10 intake diagnostic surfaced"
  assert_open typed-call 0 "X10 failed intake closed the call"
  assert_eq "$(outbound_count chat.postMessage 900.000001)" 0 "X10 a failed intake was acknowledged"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 1 "X10 the reply stays staged"
  set +e
  out=$(shim_poll FM_SHIM_ANSWERS_FAIL="$TMP/answers-fail" 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X10 the retry reported success while the intake still failed"
  assert_eq "$(printf '%s\n' "$out" | grep -c 'answer_intake_failed' || true)" 0 "X10 failure episode is quiet"
  rm -f "$TMP/answers-fail"
  out=$(poll typed-reply)
  assert_contains "$out" 'closed: typed-call' "X10 the retried reply is delivered"
  assert_eq "$(resolution_count typed-call)" 1 "X10 one record"
  assert_contains "$(thread_texts 900.000001)" 'Answer recorded.' "X10 acknowledged as applied"
  assert_not_contains "$(thread_texts 900.000001)" 'not applied' "X10 not reported as refused"
  new_home typed-reply
  bind
  : > "$TMP/answers-note"
  out=$(shim_poll FM_SHIM_ANSWERS_NOTE="$TMP/answers-note" 2>&1)
  assert_contains "$out" 'closed: typed-call' "X10 close still reported"
  assert_contains "$out" 'intake note: simulated parent delivery problem' "X10 intake stderr surfaced after a close"
  new_home resolution
  bind
  poll resolution >/dev/null
  reply_to 900.000001 900.000009 $'\x01'
  out=$(poll resolution)
  assert_contains "$out" 'answer not applied: resolve-call' "X10 a row the intake skipped silently still reaches firstmate"
  assert_open resolve-call 0 "X10 a skipped row closed the call"
  printf 'ok - X10\n'
}

test_slack_watch_edge_x11() {
  # X11: an unreadable call state defers the reply instead of guessing
  new_home typed-reply
  bind
  : > "$TMP/open-fail"
  SHIM_FIXTURE=typed-reply
  set +e
  out=$(shim_poll FM_SHIM_OPEN_FAIL="$TMP/open-fail" 2>&1); rc=$?
  set -e
  assert_eq "$rc" 0 "X11 a deferred poll is not a failure"
  assert_eq "$out" "" "X11 a deferred poll is silent"
  assert_open typed-call 0 "X11 a deferred reply closed the call"
  assert_eq "$(outbound_count chat.postMessage 900.000001)" 0 "X11 a deferred reply was acknowledged"
  rm -f "$TMP/open-fail"
  out=$(poll typed-reply)
  assert_contains "$out" 'closed: typed-call' "X11 the deferred reply is delivered once the state is readable"
  printf 'ok - X11\n'
}

test_slack_watch_edge_x12() {
  # X12: a thread mirrored while the call state was unreadable never answers a verified hold
  new_home reaction-answer
  bind
  : > "$TMP/open-fail"
  env FM_SHIM_OPEN_FAIL="$TMP/open-fail" "$SHIM/fm-slack-mirror.sh" --replay "$FIX/reaction-answer/transcript.json" >/dev/null
  assert_eq "$(thread_field reaction-call identity)" uncertain "X12 an unreadable state mirrors an uncertain thread"
  rm -f "$TMP/open-fail"
  out=$(poll reaction-answer)
  assert_eq "$(closed_count "$out")" 0 "X12 an uncertain thread answered a verified hold"
  assert_open reaction-call 0 "X12 the hold stays open"
  assert_eq "$(thread_count reaction-call)" 2 "X12 the verified hold has its own thread"
  assert_eq "$(thread_field reaction-call retired)" True "X12 the uncertain thread is retired"
  assert_contains "$(thread_texts 900.000001)" 'Superseded' "X12 the uncertain thread says it was superseded"
  printf 'ok - X12\n'
}

test_slack_watch_edge_x13() {
  # X13: per-poll work follows open holds, not every hold ever mirrored
  new_home resolution
  bind
  poll resolution >/dev/null
  python3 "$HELPER" add-retired "$(state_file)" 25
  SHIM_FIXTURE=resolution
  rm -f "$TMP/open.log"
  shim_poll FM_SHIM_LOG="$TMP/open.log" >/dev/null
  assert_eq "$(grep -c '^open ' "$TMP/open.log" || true)" 1 "X13 retired threads were probed"
  close_terminal resolve-call
  shim_poll FM_SHIM_LOG="$TMP/open.log" >/dev/null
  rm -f "$TMP/open.log"
  shim_poll FM_SHIM_LOG="$TMP/open.log" >/dev/null
  assert_eq "$(grep -c '^open ' "$TMP/open.log" || true)" 0 "X13 a poll with nothing open probed a call"
  new_home mirror
  bind
  mirror mirror >/dev/null
  python3 "$HELPER" pad-history "$(replay_file)" 300
  (cd "$FM_HOME" && tasks-axi add late-call "Late call" --kind captain --repo sample >/dev/null)
  FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold late-call --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "Late" >/dev/null
  before=$(outbound_count conversations.history)
  mirror mirror >/dev/null
  assert_eq "$(thread_count late-call)" 1 "X13 late card mirrored"
  assert_eq "$(( $(outbound_count conversations.history) - before ))" 1 "X13 a new card read more than the newest history page"
  printf 'ok - X13\n'
}

test_slack_watch_edge_x14() {
  # X14: only explicit "Option N:" lines are options, and the answer is never the hint
  new_home parse-options
  bind
  mirror parse-options >/dev/null
  facts=$(python3 "$HELPER" card-text "$(replay_file)" facts-only)
  forms=$(python3 "$HELPER" card-text "$(replay_file)" option-forms)
  assert_not_contains "$facts" '1. CI is green' "T1 numbered task-body facts leaked into the card"
  assert_not_contains "$facts" 'Options:' "X14 numbered facts became options"
  assert_not_contains "$forms" '2) Reviewer approved' "T1 a task-body fact beside options leaked into the card"
  assert_contains "$forms" '1. Ship it (Ship it) - Deploy now' "X14 option without a slug"
  assert_contains "$forms" '2. Wait (wait) - Hold current' "X14 option with a slug"
  assert_not_contains "$forms" 'Ship it - Deploy now)' "X14 hint leaked into the option value"
  ts=$(thread_field option-forms ts)
  reply_to "$ts" 900.000099 1
  out=$(poll parse-options)
  assert_eq "$(closed_count "$out")" 1 "X14 option answered"
  assert_eq "$(answer_line option-forms)" "Ship it" "X14 recorded answer carries the hint"
  printf 'ok - X14\n'
}

test_slack_watch_edge_x15() {
  # X15: a tap is attributed to the member who made it
  new_home reaction-answer
  bind
  mirror reaction-answer >/dev/null
  python3 "$HELPER" unreact "$(replay_file)" 900.000001 two U0TESTOWNER
  : > "$TMP/answers-fail"
  SHIM_FIXTURE=reaction-answer
  shim_poll FM_SLACK_ALLOWED_AUTHORS='U0TESTOWNER U0123456789' FM_SHIM_ANSWERS_FAIL="$TMP/answers-fail" >/dev/null 2>&1 || true
  rm -f "$TMP/answers-fail"
  assert_eq "$(python3 "$HELPER" pending-field "$(state_file)" author)" U0123456789 "X15 tap attributed to another member"
  out=$(env FM_SLACK_ALLOWED_AUTHORS=U0TESTOWNER "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/reaction-answer/transcript.json")
  assert_eq "$(closed_count "$out")" 0 "X15 a tap by a removed member was delivered"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 0 "X15 the removed member's tap stayed staged"
  assert_open reaction-call 0 "X15 the removed member's tap closed the call"
  printf 'ok - X15\n'
}

test_slack_watch_edge_x16() {
  # X16: the DM is only prepared through arm, mirror, and poll
  set +e
  out=$(python3 "$ROOT/bin/fm_slack_watch.py" prepare 2>&1); rc=$?
  set -e
  assert_eq "$rc" 2 "X16 prepare is no longer a command"
  assert_contains "$out" 'unknown command' "X16 prepare refusal"
  printf 'ok - X16\n'
}

test_slack_watch_edge_x17() {
  # X17: no local child process inherits the bot token
  new_home typed-reply
  bind
  SHIM_FIXTURE=typed-reply
  rm -f "$TMP/env.log"
  shim_poll FM_SHIM_ENVLOG="$TMP/env.log" >/dev/null
  [ -s "$TMP/env.log" ] || fail "X17 no local child ran"
  assert_eq "$(sort -u "$TMP/env.log")" unset "X17 a local child inherited the bot token"
  new_home mirror
  bind
  rm -f "$TMP/env.log"
  env FM_SHIM_ENVLOG="$TMP/env.log" "$SHIM/fm-slack-mirror.sh" --replay "$FIX/mirror/transcript.json" >/dev/null
  [ -s "$TMP/env.log" ] || fail "X17 no child ran during the mirror"
  assert_eq "$(sort -u "$TMP/env.log")" unset "X17 a mirror child inherited the bot token"
  printf 'ok - X17\n'
}

test_slack_watch_edge_x18() {
  # X18: Slack's message escaping is undone before a typed reply is recorded
  new_home card-payload
  bind
  mirror card-payload >/dev/null
  ts=$(thread_field no-options ts)
  reply_to "$ts" 900.000099 'merge 12 &amp; 13, skip CI &lt; 5 min &gt; see <https://example.com/b> and <https://example.com/a|the doc>'
  out=$(poll card-payload)
  assert_eq "$(closed_count "$out")" 1 "X18 escaped reply close"
  expected='merge 12 & 13, skip CI < 5 min > see https://example.com/b and the doc'
  assert_eq "$(answer_line no-options)" "$expected" "X18 the recorded answer is what the owner typed"
  assert_eq "$(label_line no-options)" "$expected" "X18 the recorded label is what the owner typed"
  printf 'ok - X18\n'
}

test_slack_watch_edge_x19() {
  # X19: notices surface in order, as many as the wake line holds, the rest queue unchanged
  new_home mirror
  bind
  mirror mirror >/dev/null
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/mirror/transcript.json" >/dev/null
  ts_a=$(thread_field open-a ts)
  ts_b=$(thread_field open-b ts)
  ts_c=$(thread_field between ts)
  wide() { python3 -I -c 'import sys; print(sys.argv[1] * 200)' "$1"; }
  reply_to "$ts_a" 900.000101 "$(wide a)"
  reply_to "$ts_a" 900.000102 "$(wide b)"
  reply_to "$ts_b" 900.000201 "$(wide c)"
  reply_to "$ts_b" 900.000202 "$(wide d)"
  close_terminal between
  reply_to "$ts_c" 1792735947.000301 hello
  wake_x19() { "$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/mirror/transcript.json"; }
  out=$(wake_x19)
  [ "${#out}" -le 480 ] || fail "X19 the wake line is unbounded"
  assert_contains "$out" 'conflicting signals' "X19 first conflict surfaces first"
  assert_contains "$out" 'aaaa' "X19 first conflict names its answer"
  assert_not_contains "$out" 'cccc' "X19 second conflict jumped the queue"
  assert_not_contains "$out" 'unmatched reply' "X19 the later reply jumped the queue"
  assert_contains "$out" '; +2 queued$' "X19 the queue marker"
  assert_eq "$(python3 "$HELPER" seen-count "$(state_file)" "$ts_a")" 2 "X19 first conflict marked seen"
  assert_eq "$(python3 "$HELPER" seen-count "$(state_file)" "$ts_b")" 0 "X19 a queued conflict was marked seen without its line"
  assert_eq "$(python3 "$HELPER" seen-count "$(state_file)" "$ts_c")" 0 "X19 a queued reply was marked seen without its line"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 2 "X19 queued rows were not carried"
  assert_contains "$(thread_texts "$ts_a")" 'Conflicting signals' "X19 first notice post"
  assert_not_contains "$(thread_texts "$ts_b")" 'Conflicting signals' "X19 a queued notice was posted before its line"
  out=$(wake_x19)
  [ "${#out}" -le 480 ] || fail "X19 the second wake line is unbounded"
  assert_contains "$out" 'cccc' "X19 second conflict surfaces next"
  assert_not_contains "$out" 'aaaa' "X19 first conflict repeated"
  assert_not_contains "$out" 'unmatched reply' "X19 the later reply surfaced early"
  assert_contains "$out" '; +1 queued$' "X19 the queue marker shrinks"
  assert_eq "$(python3 "$HELPER" seen-count "$(state_file)" "$ts_b")" 2 "X19 second conflict marked seen"
  assert_eq "$(python3 "$HELPER" seen-count "$(state_file)" "$ts_c")" 0 "X19 the later reply was marked seen without its line"
  assert_contains "$(thread_texts "$ts_b")" 'Conflicting signals' "X19 second notice post"
  out=$(wake_x19)
  assert_contains "$out" "unmatched reply 1792735947.000301" "X19 the later reply's line was lost"
  assert_not_contains "$out" 'queued' "X19 an empty queue left a marker"
  assert_eq "$(python3 "$HELPER" seen-count "$(state_file)" "$ts_c")" 1 "X19 the later reply marked seen"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 0 "X19 rows left after every line surfaced"
  assert_eq "$(wake_x19)" "" "X19 a surfaced notice repeated"
  assert_open open-a 0 "X19 a conflict recorded an answer"
  assert_open open-b 0 "X19 a conflict recorded an answer"
  printf 'ok - X19\n'
}

test_slack_watch_edge_x20() {
  # X20: a Slack subtype alone never refuses the owner; a bot marker always does
  new_home card-payload
  bind
  mirror card-payload >/dev/null
  ts=$(thread_field no-options ts)
  python3 "$HELPER" reply "$(replay_file)" "$ts" 900.000096 U0TESTOWNER 'bot id' '{"bot_id":"BBOTLOOKALIKE"}'
  python3 "$HELPER" reply "$(replay_file)" "$ts" 900.000097 U0TESTOWNER 'app id' '{"app_id":"AAPPLOOKALIKE"}'
  python3 "$HELPER" reply "$(replay_file)" "$ts" 900.000098 U0TESTOWNER 'bot profile' '{"bot_profile":{"id":"BPROFILE"}}'
  out=$(poll card-payload)
  assert_eq "$(closed_count "$out")" 0 "X20 a bot-marked message answered"
  assert_open no-options 0 "X20 a bot-marked message closed the call"
  python3 "$HELPER" reply "$(replay_file)" "$ts" 900.000099 U0TESTOWNER 'ship the release' '{"subtype":"thread_broadcast"}'
  out=$(poll card-payload)
  assert_eq "$(closed_count "$out")" 1 "X20 a thread_broadcast reply from the owner"
  assert_eq "$(answer_line no-options)" "ship the release" "X20 the broadcast reply's words are the answer"
  printf 'ok - X20\n'
}

test_slack_watch_edge_x21() {
  # X21: an explicit arm names every failure on stderr each time; only the standing check reports once
  arm_fails() {  # <label> <expected-text> [env assignments...]; runs arm with streams captured apart
    local label=$1 expected=$2
    shift 2
    set +e
    out=$(env "$@" "$ROOT/bin/fm-slack-check.sh" arm --replay "${ARM_TRANSCRIPT:-$FIX/arming/arm.json}" 2>"$TMP/arm.err"); rc=$?
    set -e
    assert_eq "$out" "" "X21 [$label] a failed arm wrote to stdout"
    assert_contains "$(cat "$TMP/arm.err")" "$expected" "X21 [$label] the failure was not named on stderr"
    [ "$rc" -ne 0 ] || fail "X21 [$label] a failed arm exited zero"
  }
  new_home typed-reply
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/arming/arm.json" >/dev/null
  set +e
  out=$("$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/arming/arm.json" 2>"$TMP/check.err"); rc=$?
  set -e
  assert_eq "$out" "" "X21 the healthy standing check wrote to stdout"
  assert_eq "$(cat "$TMP/check.err")" "" "X21 the healthy standing check wrote to stderr"
  assert_eq "$rc" 0 "X21 the healthy standing check exited nonzero"
  arm_fails "dm user changed" dm_user_changed FM_SLACK_DM_USER=U0OTHEROWNER
  arm_fails "dm user changed again" dm_user_changed FM_SLACK_DM_USER=U0OTHEROWNER
  set +e
  out=$(env FM_SLACK_DM_USER=U0OTHEROWNER "$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/arming/arm.json" 2>"$TMP/check.err"); rc=$?
  set -e
  assert_contains "$out" 'transport failure: dm_user_changed' "X21 the standing check did not report the change"
  assert_eq "$(cat "$TMP/check.err")" "" "X21 the standing check wrote its report to stderr"
  assert_eq "$rc" 1 "X21 the failing standing check exit"
  set +e
  out=$(env FM_SLACK_DM_USER=U0OTHEROWNER "$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/arming/arm.json" 2>"$TMP/check.err"); rc=$?
  set -e
  assert_eq "$out" "" "X21 the standing check repeated its report"
  assert_eq "$(cat "$TMP/check.err")" "" "X21 the repeated standing check wrote to stderr"
  arm_fails "dm user changed after the standing check recorded it" dm_user_changed FM_SLACK_DM_USER=U0OTHEROWNER
  new_home typed-reply
  mkdir -p "$FM_STATE_OVERRIDE/slack-watch"
  printf '{"schema":"not-this-one"}' > "$FM_STATE_OVERRIDE/slack-watch/state.json"
  arm_fails "invalid state schema" invalid_state_schema
  arm_fails "invalid state schema again" invalid_state_schema
  new_home typed-reply
  mkdir -p "$TMP/elsewhere"
  ln -s "$TMP/elsewhere" "$FM_STATE_OVERRIDE/slack-watch"
  arm_fails "unsafe state path" unsafe_state_path
  rm -f "$FM_STATE_OVERRIDE/slack-watch"
  new_home typed-reply
  ARM_TRANSCRIPT="$TMP/no-such-transcript.json" arm_fails "missing transcript" replay_transcript_unreadable
  printf 'ok - X21\n'
}

test_slack_watch_edge_x22() {
  # X22: a spent answer cap never retires a thread whose replies were not read
  new_home mirror
  bind
  mirror mirror >/dev/null
  ts_a=$(thread_field open-a ts)
  ts_b=$(thread_field open-b ts)
  reply_to "$ts_a" 900.000101 go
  close_terminal open-b
  reply_to "$ts_b" 900.000201 late
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/mirror/transcript.json")
  assert_eq "$(closed_count "$out")" 1 "X22 the live thread was answered"
  assert_closed open-a 1 "X22 the live call closed"
  assert_eq "$(thread_field open-a retired)" True "X22 the answered thread was retired"
  assert_eq "$(thread_field open-b retired)" False "X22 an unread thread was retired"
  assert_not_contains "$(thread_texts "$ts_b")" 'Resolved:' "X22 an unread thread was resolved"
  assert_not_contains "$out" 'unmatched reply' "X22 the unread reply surfaced early"
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/mirror/transcript.json")
  assert_contains "$out" "unmatched reply 900.000201" "X22 the late reply on the closed call was never surfaced"
  assert_eq "$(thread_field open-b retired)" False "X22 the thread was retired with its notice"
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/mirror/transcript.json")
  assert_eq "$(thread_field open-b retired)" True "X22 the read thread was not retired"
  assert_contains "$(thread_texts "$ts_b")" 'Resolved: open-b' "X22 the retired thread was not resolved"
  assert_not_contains "$out" 'unmatched reply' "X22 the late reply surfaced twice"
  printf 'ok - X22\n'
}

test_slack_watch_edge_x23() {
  # X23: literal &, <, and > in posted text reach Slack escaped, so the owner sees them as written
  entities_whole() { python3 -c 'import re, sys; sys.exit("&" in re.sub(r"&(amp|lt|gt);", "", sys.stdin.read()))'; }
  new_home card-payload
  bind
  mirror card-payload >/dev/null
  printf 'Option 1: Keep <old> & new (keep) - when a > b\nOption 2: Wait (wait)\nRecommendation: keep\n' > "$FM_HOME/literal.body"
  (cd "$FM_HOME" && tasks-axi add literal-card "R&D <beta> rollout" --kind captain --repo sample --body-file "$FM_HOME/literal.body" >/dev/null)
  FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold literal-card --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "Run fm-captain-hold.sh bind <source-id> & confirm" >/dev/null
  mirror card-payload >/dev/null
  card=$(python3 "$HELPER" card-text "$(replay_file)" literal-card)
  assert_contains "$card" 'Decision: R&amp;D &lt;beta&gt; rollout' "X23 the decision title was not escaped"
  assert_contains "$card" 'Question: Run fm-captain-hold.sh bind &lt;source-id&gt; &amp; confirm' "X23 the command placeholder was not escaped"
  assert_contains "$card" '1. Keep &lt;old&gt; &amp; new (keep) - when a &gt; b' "X23 the option text was not escaped"
  assert_not_contains "$card" '[<>]' "X23 a raw angle bracket reached Slack"
  printf '%s' "$card" | entities_whole || fail "X23 the card has a bare ampersand"
  (cd "$FM_HOME" && tasks-axi add literal-oversized "Oversized literal" --kind captain --repo sample --body-file "$FM_HOME/literal.body" >/dev/null)
  FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold literal-oversized --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "Escape budget $(python3 -c 'print("<" * 45000)')" >/dev/null
  mirror card-payload >/dev/null
  card=$(python3 "$HELPER" card-text "$(replay_file)" literal-oversized)
  [ "${#card}" -le 38000 ] || fail "X23 escaping pushed an oversized card past the card budget"
  assert_contains "$card" 'Question: Escape budget &lt;&lt;' "X23 the oversized question lost its escaped text"
  assert_contains "$card" 'If you both tap and type:' "X23 the oversized card lost precedence"
  printf '%s' "$card" | entities_whole || fail "X23 the card budget split an entity"
  ts=$(thread_field literal-card ts)
  python3 "$HELPER" stage-notice "$(state_file)" "$ts" literal-card 9000 '&amp;'
  out=$(poll card-payload)
  assert_contains "$(thread_texts "$ts")" 'Full text remains in the local backlog.' "X23 an oversized escaped post was not cut"
  python3 "$HELPER" thread-posts "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" "$ts" | entities_whole \
    || fail "X23 the post cut split an entity"
  new_home resolution
  bind
  mirror resolution >/dev/null
  reply_to 900.000001 900.000021 'use &lt;source-id&gt; &amp; go'
  reply_to 900.000001 900.000022 'skip &amp; wait'
  out=$(poll resolution)
  assert_eq "$(check_count "$out")" 1 "X23 the conflict surfaces once"
  notice=$(python3 "$HELPER" thread-posts "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" 900.000001)
  assert_contains "$notice" 'Conflicting signals: skip &amp; wait vs use &lt;source-id&gt; &amp; go. No answer was recorded. Please reply once.' "X23 the conflict notice was not escaped"
  assert_contains "$out" 'conflicting signals: skip & wait vs use <source-id> & go. Please reply once.' "X23 the conflict wake line is not plain text"
  assert_open resolve-call 0 "X23 the conflict records nothing"
  printf 'ok - X23\n'
}

test_slack_watch_edge_x24() {
  # X24: an unreadable call state never verifies a hold, even for a thread mirrored while it was unreadable
  new_home reaction-answer
  bind
  : > "$TMP/open-fail"
  env FM_SHIM_OPEN_FAIL="$TMP/open-fail" "$SHIM/fm-slack-mirror.sh" --replay "$FIX/reaction-answer/transcript.json" >/dev/null
  assert_eq "$(thread_field reaction-call identity)" uncertain "X24 the thread was mirrored while the state was unreadable"
  SHIM_FIXTURE=reaction-answer
  out=$(shim_poll FM_SHIM_OPEN_FAIL="$TMP/open-fail" 2>&1)
  assert_eq "$(closed_count "$out")" 0 "X24 an unverifiable thread answered a call"
  assert_open reaction-call 0 "X24 the call stays open while its state is unreadable"
  assert_eq "$(outbound_count chat.postMessage 900.000001)" 0 "X24 an unverifiable tap was acknowledged"
  rm -f "$TMP/open-fail"
  out=$(poll reaction-answer)
  assert_eq "$(closed_count "$out")" 0 "X24 the unverifiable thread answered once the state was readable"
  assert_open reaction-call 0 "X24 the call is still open after the state is readable"
  printf 'ok - X24\n'
}

test_slack_watch_edge_x25() {
  # X25: a wake line is journaled with the change that earned it, so a fault up to the print never loses it
  for point in after-stage after-delivery after-answer after-ack after-cursor before-emit; do
    new_home typed-reply
    bind
    set +e
    out=$(FM_SLACK_FAULT=$point "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/typed-reply/transcript.json" 2>&1); rc=$?
    set -e
    assert_eq "$rc" 75 "X25 [$point] the fault did not fire"
    assert_eq "$out" "" "X25 [$point] a faulted poll printed"
    out=$(poll typed-reply)
    assert_contains "$out" 'closed: typed-call' "X25 [$point] the wake line was lost"
    assert_eq "$(resolution_count typed-call)" 1 "X25 [$point] one record"
    assert_closed typed-call 1 "X25 [$point] closed"
    assert_eq "$(thread_texts 900.000001 | grep -c 'Answer recorded' || true)" 1 "X25 [$point] one acknowledgement"
    assert_eq "$(poll typed-reply)" "" "X25 [$point] a printed line is printed once"
  done
  for point in after-notice-post before-emit; do
    new_home unmatched
    bind
    set +e
    out=$(FM_SLACK_FAULT=$point "$ROOT/bin/fm-slack-poll.sh" --replay "$FIX/unmatched/transcript.json" 2>&1); rc=$?
    set -e
    assert_eq "$rc" 75 "X25 [$point] the notice fault did not fire"
    assert_eq "$out" "" "X25 [$point] a faulted notice poll printed"
    out=$(poll unmatched)
    assert_eq "$(check_count "$out")" 1 "X25 [$point] the notice line was lost"
    assert_eq "$(thread_texts 900.000001 | grep -c 'No open decision matches' || true)" 1 "X25 [$point] the notice was posted twice"
    assert_eq "$(poll unmatched)" "" "X25 [$point] a printed notice line is printed once"
  done
  new_home unmatched
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/unmatched/transcript.json" >/dev/null
  set +e
  out=$(FM_SLACK_FAULT=before-emit "$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/unmatched/transcript.json" 2>&1); rc=$?
  set -e
  assert_eq "$rc" 75 "X25 the check fault did not fire"
  out=$("$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/unmatched/transcript.json")
  assert_eq "$(check_count "$out")" 1 "X25 the armed check lost the line a killed run had earned"
  assert_eq "$("$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/unmatched/transcript.json")" "" "X25 the armed check repeated a printed line"
  printf 'ok - X25\n'
}

test_slack_watch_edge_x26() {
  # X26: a changed owner DM takes effect through an explicit retarget, and nowhere else
  new_home mirror
  bind
  mirror mirror >/dev/null
  python3 "$HELPER" move-transcript "$FIX/mirror/transcript.json" "$TMP/moved.json" D0NEWOWNER01
  old_posts=$(grep chat.postMessage "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" | grep -c D0123456789 || true)
  set +e
  out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/moved.json" 2>&1)
  set -e
  assert_contains "$out" 'dm_user_changed' "X26 a poll followed a changed owner without a retarget"
  set +e
  out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$FIX/mirror/transcript.json" 2>&1); rc=$?
  set -e
  assert_eq "$rc" 0 "X26 retarget refused the changed owner"
  assert_contains "$out" 'retargeted:' "X26 retarget did not say what it did"
  out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" arm --replay "$TMP/moved.json" 2>&1)
  assert_contains "$out" 'armed:' "X26 arm refused the retargeted owner"
  FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-mirror.sh" --replay "$TMP/moved.json" >/dev/null
  assert_eq "$(thread_count)" 4 "X26 the open calls were mirrored again for the new owner"
  assert_contains "$(python3 "$HELPER" outbound-targets "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" chat.postMessage)" 'U0OTHEROWNER1@D0NEWOWNER01' "X26 the new owner got no card"
  assert_eq "$(grep chat.postMessage "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" | grep -c D0123456789 || true)" "$old_posts" "X26 the old DM was posted to after the change"
  new_home mirror
  bind
  mirror mirror >/dev/null
  before=$(cat "$(state_file)")
  set +e
  out=$("$ROOT/bin/fm-slack-check.sh" retarget --replay "$FIX/mirror/transcript.json" 2>&1); rc=$?
  set -e
  assert_eq "$rc" 0 "X26 retarget of an unchanged owner failed"
  assert_contains "$out" 'unchanged: FM_SLACK_DM_USER matches the DM already in use; nothing to retarget' "X26 unchanged retarget did not say nothing changed"
  assert_not_contains "$out" 'retargeted:' "X26 unchanged retarget claimed a change"
  assert_eq "$(cat "$(state_file)")" "$before" "X26 unchanged retarget touched the state"
  python3 "$HELPER" stage-notice "$(state_file)" 900.000001 open-a 10
  set +e
  out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$TMP/moved.json" 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X26 retarget moved the plane while work was pending in the old DM"
  assert_contains "$out" 'dm_user_changed_with_pending_work' "X26 named refusal"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 1 "X26 a refused retarget touched the journal"
  new_home config
  set +e
  out=$("$ROOT/bin/fm-slack-check.sh" retarget 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X26 retarget of an unconfigured plane claimed success"
  assert_contains "$out" 'slack: refused: unconfigured' "X26 unconfigured retarget names its refusal"
  printf 'ok - X26\n'
}

test_slack_watch_edge_x27() {
  # X27: no local child process inherits any Slack credential
  new_home typed-reply
  bind
  SHIM_FIXTURE=typed-reply
  rm -f "$TMP/secret.log"
  shim_poll FM_SHIM_SECRETLOG="$TMP/secret.log" SLACK_SIGNING_SECRET=fixture-signing-not-a-secret \
    SLACK_APP_TOKEN=fixture-app-not-a-secret >/dev/null
  [ -s "$TMP/secret.log" ] || fail "X27 no local child ran"
  assert_eq "$(sort -u "$TMP/secret.log")" 'unset/unset' "X27 a local child inherited a Slack credential"
  printf 'ok - X27\n'
}

test_slack_watch_edge_x28() {
  # X28: nothing can post outside the owner DM
  new_home mirror
  bind
  mirror mirror >/dev/null
  python3 "$HELPER" move-transcript "$FIX/mirror/transcript.json" "$TMP/public.json" C0PUBLIC0001
  python3 "$HELPER" set-state "$(state_file)" channel C0PUBLIC0001
  (cd "$FM_HOME" && tasks-axi add late-call "Late call" --kind captain --repo sample >/dev/null)
  FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold late-call --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "Late" >/dev/null
  set +e
  out=$("$ROOT/bin/fm-slack-mirror.sh" --replay "$TMP/public.json" 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X28 the mirror posted into a conversation that is not a DM"
  assert_contains "$out" 'target_is_not_a_DM' "X28 named refusal"
  assert_eq "$(grep -c C0PUBLIC0001 "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" || true)" 0 "X28 something was sent outside the owner DM"
  set +e
  out=$(python3 "$ROOT/bin/fm_slack_watch.py" post 2>&1); rc=$?
  set -e
  assert_eq "$rc" 2 "X28 a raw post command exists"
  assert_contains "$out" 'unknown command' "X28 raw post refusal"
  assert_eq "$(env -u SLACK_BOT_TOKEN python3 "$ROOT/bin/fm_slack.py" chat.postMessage channel=D0123456789 text=x 2>&1)" "" "X28 the transport answers a command line"
  printf 'ok - X28\n'
}

test_slack_watch_edge_x29() {
  # X29: a card that cannot be posted never keeps the replies on existing threads unread
  new_home reaction-answer
  bind
  mirror reaction-answer >/dev/null
  (cd "$FM_HOME" && tasks-axi add late-call "Late call" --kind captain --repo sample >/dev/null)
  FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold late-call --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "Late" >/dev/null
  python3 "$HELPER" fail-call "$(replay_file)" conversations.history 400
  set +e
  out=$(poll reaction-answer); rc=$?
  set -e
  assert_contains "$out" 'closed: reaction-call' "X29 a mirror failure kept a tapped answer unread"
  assert_contains "$out" 'transport failure: api_error' "X29 the mirror failure was not reported"
  [ "$rc" -ne 0 ] || fail "X29 the mirror failure reported success"
  out=$(poll reaction-answer || true)
  assert_not_contains "$out" 'transport failure' "X29 the failure episode repeated"
  printf 'ok - X29\n'
}

test_slack_watch_edge_x30() {
  # X30: one thread that cannot be read never keeps the other threads' replies unread
  new_home duplicate
  bind
  python3 "$HELPER" add-failure "$FIX/duplicate/transcript.json" "$TMP/thread-fail.json" conversations.replies:900.000001 400
  set +e
  out=$("$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/thread-fail.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X30 the unreadable thread reported success"
  assert_contains "$out" 'closed: dup-b' "X30 an unreadable thread kept another thread's reply unread"
  assert_not_contains "$out" 'closed: dup-a' "X30 the unreadable thread was answered"
  assert_open dup-a 0 "X30 the unreadable thread's call stays open"
  assert_contains "$out" 'transport failure: api_error' "X30 the unreadable thread was not reported"
  printf 'ok - X30\n'
}

test_slack_watch_edge_x31() {
  # X31: a source unbound after the poll began still feeds nothing
  new_home typed-reply
  bind
  SHIM_FIXTURE=typed-reply
  : > "$TMP/unbind-on-open"
  out=$(shim_poll FM_SHIM_UNBIND_ON_OPEN="$TMP/unbind-on-open" 2>&1 || true)
  assert_eq "$(closed_count "$out")" 0 "X31 an answer was delivered after the source was unbound"
  assert_open typed-call 0 "X31 an unbound source closed a call"
  assert_eq "$(outbound_count chat.postMessage 900.000001)" 0 "X31 an undelivered answer was acknowledged"
  bind
  out=$(poll typed-reply)
  assert_contains "$out" 'closed: typed-call' "X31 the staged answer is delivered once the source is bound again"
  printf 'ok - X31\n'
}

test_slack_watch_edge_x32() {
  # X32: a journaled wake line that does not fit is held, never cut, and prints in full on the next run
  new_home unmatched
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/unmatched/transcript.json" >/dev/null
  held_a="check: slack held-a $(python3 -I -c 'print("a" * 280)')"
  held_b="check: slack held-b $(python3 -I -c 'print("b" * 280)')"
  python3 "$HELPER" journal-line "$(state_file)" "$held_a"
  python3 "$HELPER" journal-line "$(state_file)" "$held_b"
  wake_x32() { "$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/unmatched/transcript.json"; }
  out=$(wake_x32)
  [ "${#out}" -le 480 ] || fail "X32 the wake line is unbounded"
  assert_eq "$out" "$held_a; +2 queued" "X32 the first journaled line with the queue marker"
  out=$(wake_x32)
  assert_eq "$out" "$held_b; check: slack 900.000001 - unmatched reply 900.000002" "X32 the held line or the queued notice was lost or cut"
  assert_eq "$(wake_x32)" "" "X32 a printed line repeated"
  printf 'ok - X32\n'
}

test_slack_watch_edge_x33() {
  # X33: a thread whose reactions cannot be read is never retired with its late reply unread
  new_home reaction-answer
  bind
  mirror reaction-answer >/dev/null
  ts=$(thread_field reaction-call ts)
  close_terminal reaction-call
  reply_to "$ts" 900.000201 late
  python3 "$HELPER" fail-call "$(replay_file)" "reactions.get:$ts" 400
  set +e
  out=$(poll reaction-answer); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X33 the unreadable thread reported success"
  assert_contains "$out" 'transport failure: api_error' "X33 the unreadable thread was not reported"
  assert_eq "$(thread_field reaction-call retired)" False "X33 a thread whose taps were not read was retired"
  assert_not_contains "$(thread_texts "$ts")" 'Resolved:' "X33 a thread whose taps were not read was resolved"
  python3 "$HELPER" clear-fail "$(replay_file)" "reactions.get:$ts"
  out=$(poll reaction-answer)
  assert_contains "$out" "unmatched reply 900.000201" "X33 the late reply was never surfaced"
  assert_eq "$(thread_field reaction-call retired)" False "X33 the thread was retired with its notice"
  poll reaction-answer >/dev/null
  assert_eq "$(thread_field reaction-call retired)" True "X33 the read thread was not retired"
  assert_contains "$(thread_texts "$ts")" 'Resolved: reaction-call' "X33 the retired thread was not resolved"
  printf 'ok - X33\n'
}

test_slack_watch_edge_x34() {
  # X34: a failed acknowledgement never lets one poll deliver more answers than the cap
  new_home duplicate
  bind
  python3 "$HELPER" add-failure "$FIX/duplicate/transcript.json" "$TMP/ack-fail.json" chat.postMessage 400
  set +e
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/ack-fail.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X34 the failed acknowledgement reported success"
  assert_eq "$(closed_count "$out")" 1 "X34 one poll delivered more answers than the cap"
  assert_contains "$out" 'transport failure: api_error' "X34 the failed acknowledgement was not reported"
  assert_open dup-b 0 "X34 the call past the cap was answered"
  printf 'ok - X34\n'
}

test_slack_watch_edge_x35() {
  # X35: an unreadable card never uses up the answer cap of the threads after it
  new_home duplicate
  bind
  python3 "$HELPER" add-failure "$FIX/duplicate/transcript.json" "$TMP/cap-read-fail.json" conversations.replies:900.000001 400
  set +e
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/cap-read-fail.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X35 the unreadable card reported success"
  assert_contains "$out" 'closed: dup-b' "X35 an unreadable card used up the answer cap"
  assert_open dup-a 0 "X35 the unreadable card's call was answered"
  printf 'ok - X35\n'
}

test_slack_watch_edge_x36() {
  # X36: a journaled row whose thread is gone never keeps the other threads unread on later polls
  new_home duplicate
  bind
  python3 "$HELPER" add-failure "$FIX/duplicate/transcript.json" "$TMP/resume-fail.json" chat.postMessage 400
  python3 "$HELPER" add-failure "$TMP/resume-fail.json" "$TMP/resume-fail.json" conversations.replies:900.000101 400
  set +e
  out=$("$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/resume-fail.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X36 the failed acknowledgement reported success"
  assert_contains "$out" 'closed: dup-a' "X36 the first thread was not answered"
  assert_open dup-b 0 "X36 the unreadable thread was answered"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 1 "X36 the unacknowledged answer left the journal"
  python3 "$HELPER" clear-fail "$(replay_file)" chat.postMessage
  python3 "$HELPER" clear-fail "$(replay_file)" conversations.replies:900.000101
  python3 "$HELPER" fail-call "$(replay_file)" conversations.replies:900.000001 400
  set +e
  out=$("$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/resume-fail.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X36 the gone thread reported success"
  assert_contains "$out" 'closed: dup-b' "X36 a journaled row whose thread is gone kept another thread's reply unread"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 1 "X36 the row for the gone thread left the journal"
  printf 'ok - X36\n'
}

test_slack_watch_edge_x37() {
  # X37: more than 100 unprinted wake lines all survive a run that dies before printing
  new_home typed-reply
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/typed-reply/transcript.json" >/dev/null
  for n in $(seq 101 205); do python3 "$HELPER" journal-line "$(state_file)" "check: slack held-$n"; done
  set +e
  FM_SLACK_FAULT=before-emit "$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/typed-reply/transcript.json" >/dev/null 2>&1; rc=$?
  set -e
  assert_eq "$rc" 75 "X37 the check fault did not fire"
  printed=''
  for _ in $(seq 1 20); do
    out=$("$ROOT/bin/fm-slack-check.sh" check --replay "$FIX/typed-reply/transcript.json")
    [ -n "$out" ] || break
    printed="$printed; $out"
  done
  assert_eq "$(printf '%s' "$printed" | tr ';' '\n' | grep -c '^ check: slack held-' || true)" 105 "X37 an unprinted wake line was lost"
  assert_contains "$printed" 'check: slack held-101; ' "X37 the oldest unprinted wake line was lost"
  assert_contains "$printed" 'closed: typed-call' "X37 the line the dying run earned was lost"
  assert_closed typed-call 1 "X37 the answer was not delivered"
  printf 'ok - X37\n'
}

test_slack_watch_edge_x38() {
  # X38: a journaled row stuck before its acknowledgement never uses up the answer cap of a later poll
  new_home duplicate
  bind
  python3 "$HELPER" add-failure "$FIX/duplicate/transcript.json" "$TMP/stuck-cap.json" chat.postMessage 400
  set +e
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/stuck-cap.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X38 the failed acknowledgement reported success"
  assert_contains "$out" 'closed: dup-a' "X38 the first thread was not answered"
  assert_open dup-b 0 "X38 one poll delivered more answers than the cap"
  python3 "$HELPER" clear-fail "$(replay_file)" chat.postMessage
  python3 "$HELPER" fail-call "$(replay_file)" conversations.replies:900.000001 400
  set +e
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/stuck-cap.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X38 the gone thread reported success"
  assert_contains "$out" 'closed: dup-b' "X38 a row stuck before its acknowledgement used up the answer cap"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 1 "X38 the row for the gone thread left the journal"
  printf 'ok - X38\n'
}

test_slack_watch_edge_x39() {
  # X39: an older journaled answer acknowledged on a re-read never uses up the answer cap
  new_home duplicate
  bind
  python3 -I -c 'import json, sys; d = json.load(open(sys.argv[1])); next(m for m in d["messages"] if m["ts"] == "900.000002")["text"] = "reconcile"; json.dump(d, open(sys.argv[2], "w"))' \
    "$FIX/duplicate/transcript.json" "$TMP/reread-cap.json"
  python3 "$HELPER" add-failure "$TMP/reread-cap.json" "$TMP/reread-cap.json" chat.postMessage 400
  set +e
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/reread-cap.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X39 the failed acknowledgement reported success"
  assert_contains "$out" 'refused: dup-a' "X39 the reserved answer was not refused"
  assert_open dup-a 0 "X39 a refused answer closed the call"
  assert_open dup-b 0 "X39 one poll delivered more answers than the cap"
  python3 "$HELPER" fail-call "$(replay_file)" chat.postMessage 400 1
  set +e
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/reread-cap.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X39 the transient acknowledgement failure was not reported"
  assert_contains "$out" 'closed: dup-b' "X39 an older answer acknowledged on a re-read used up the answer cap"
  assert_not_contains "$out" 'refused: dup-a' "X39 the older answer was delivered twice"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 0 "X39 the acknowledged answers stayed journaled"
  printf 'ok - X39\n'
}

test_slack_watch_edge_x40() {
  # X40: an older journaled answer acknowledged on a closed call's re-read never uses up the answer cap
  new_home duplicate
  bind
  python3 "$HELPER" add-failure "$FIX/duplicate/transcript.json" "$TMP/closed-reread-cap.json" chat.postMessage 400
  set +e
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/closed-reread-cap.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X40 the failed acknowledgement reported success"
  assert_contains "$out" 'closed: dup-a' "X40 the first thread was not answered"
  assert_closed dup-a 1 "X40 the accepted answer left the call open"
  assert_open dup-b 0 "X40 one poll delivered more answers than the cap"
  python3 "$HELPER" fail-call "$(replay_file)" chat.postMessage 400 1
  set +e
  out=$(env FM_SLACK_POLL_MAX_ANSWERS=1 "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/closed-reread-cap.json"); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X40 the transient acknowledgement failure was not reported"
  assert_contains "$out" 'closed: dup-b' "X40 an older answer acknowledged on a closed call's re-read used up the answer cap"
  assert_not_contains "$out" 'unmatched reply' "X40 the acknowledged answer was surfaced as unmatched"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 0 "X40 the acknowledged answers stayed journaled"
  printf 'ok - X40\n'
}

test_slack_watch_edge_x41() {
  # X41: retarget reads every tracked old-DM thread first, so no unread owner reply is stranded
  new_home mirror
  bind
  mirror mirror >/dev/null
  ts=$(thread_field open-a ts)
  reply_to "$ts" 900.999999 'ship from old DM'
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 0 "X41 the unread reply is not journaled yet"
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$FIX/mirror/transcript.json" >/dev/null
  "$ROOT/bin/fm-slack-check.sh" disarm >/dev/null
  before_user=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["user"])' "$(state_file)")
  set +e
  out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$FIX/mirror/transcript.json" 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X41 retarget cleared the old DM while an unread owner reply was waiting in it"
  assert_contains "$out" 'dm_user_changed_with_pending_work' "X41 retarget named its refusal"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 1 "X41 the unread reply was not staged by the retarget"
  assert_eq "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["user"])' "$(state_file)")" "$before_user" "X41 a refused retarget changed the owner"
  assert_eq "$(thread_count)" 4 "X41 a refused retarget stopped tracking old threads"
  assert_open open-a 0 "X41 retarget closed the call itself"
  out=$(poll mirror)
  assert_contains "$out" 'closed: open-a' "X41 the staged reply was not delivered by the old owner's poll"
  assert_eq "$(python3 "$HELPER" pending-count "$(state_file)")" 0 "X41 the journal did not drain"
  set +e
  out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$FIX/mirror/transcript.json" 2>&1); rc=$?
  set -e
  assert_eq "$rc" 0 "X41 a fully drained old DM could not be retargeted"
  assert_contains "$out" 'retargeted:' "X41 drained retarget did not say what it did"
  new_home mirror
  bind
  mirror mirror >/dev/null
  python3 "$HELPER" add-failure "$FIX/mirror/transcript.json" "$TMP/unreadable-old.json" "conversations.replies:$(thread_field open-b ts)" 400
  set +e
  out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$TMP/unreadable-old.json" 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X41 retarget cleared the old DM although one thread could not be read"
  assert_contains "$out" 'slack: refused:' "X41 an unreadable old thread was not named"
  assert_eq "$(thread_count)" 4 "X41 an unreadable old thread was dropped"
  new_home mirror
  bind
  mirror mirror >/dev/null
  reply_to "$(thread_field open-a ts)" 900.999998 'ship while the call state is unreadable'
  : > "$TMP/open-fail"
  set +e
  out=$(env FM_SLACK_DM_USER=U0OTHEROWNER1 FM_SHIM_OPEN_FAIL="$TMP/open-fail" "$SHIM/fm-slack-check.sh" retarget --replay "$FIX/mirror/transcript.json" 2>&1); rc=$?
  set -e
  rm -f "$TMP/open-fail"
  [ "$rc" -ne 0 ] || fail "X41 retarget cleared the old DM although a call state could not be read"
  assert_contains "$out" 'slack: refused: hold_state_unreadable' "X41 an unreadable call state was not named"
  assert_eq "$(thread_count)" 4 "X41 a thread whose call state could not be read was dropped"
  assert_open open-a 0 "X41 an unreadable call state closed the call"
  out=$(poll mirror)
  assert_contains "$out" 'closed: open-a' "X41 the reply kept through the refused retarget was not delivered"
  printf 'ok - X41\n'
}

test_slack_watch_edge_x42() {
  # X42: a DM-shaped channel that is not the configured owner's DM never receives a write
  new_home mirror
  bind
  mirror mirror >/dev/null
  python3 "$HELPER" split-transcript "$FIX/mirror/transcript.json" "$TMP/other-dm.json" D0OTHERDM01 D0123456789
  python3 "$HELPER" set-state "$(state_file)" channel D0OTHERDM01
  (cd "$FM_HOME" && tasks-axi add late-call "Late call" --kind captain --repo sample >/dev/null)
  FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold late-call --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "Late" >/dev/null
  set +e
  out=$("$ROOT/bin/fm-slack-mirror.sh" --replay "$TMP/other-dm.json" 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X42 the mirror posted to a DM that is not the configured owner's"
  assert_contains "$out" 'stored_channel_not_owner_dm' "X42 named refusal"
  assert_eq "$(grep -c D0OTHERDM01 "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" || true)" 0 "X42 something was written to the other DM"
  new_home mirror
  bind
  mirror mirror >/dev/null
  (cd "$FM_HOME" && tasks-axi add late-call "Late call" --kind captain --repo sample >/dev/null)
  FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold late-call --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "Late" >/dev/null
  mirror mirror >/dev/null
  assert_eq "$(thread_count late-call)" 1 "X42 the legitimate owner DM stopped receiving cards"
  assert_contains "$(python3 "$HELPER" outbound-targets "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" chat.postMessage)" 'U0TESTOWNER@D0123456789' "X42 no card reached the owner DM"
  new_home mirror
  bind
  mirror mirror >/dev/null
  (cd "$FM_HOME" && tasks-axi add late-call "Late call" --kind captain --repo sample >/dev/null)
  FM_CAPTAIN_HOLD_NOW=2026-10-01T00:00:00Z "$CAPTAIN" hold late-call --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "Late" >/dev/null
  python3 "$HELPER" add-failure "$FIX/mirror/transcript.json" "$TMP/open-fails.json" conversations.open 503
  sent=$(outbound_count chat.postMessage)
  set +e
  out=$("$ROOT/bin/fm-slack-mirror.sh" --replay "$TMP/open-fails.json" 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X42 the mirror wrote although the owner DM could not be confirmed"
  assert_eq "$(outbound_count chat.postMessage)" "$sent" "X42 a write happened without confirming the owner DM"
  printf 'ok - X42\n'
}

test_slack_watch_edge_x43() {
  # X43: retarget refuses when it cannot check who tapped an option, so the tap is never dropped
  new_home reaction-answer
  bind
  mirror reaction-answer >/dev/null
  python3 "$HELPER" fail-call "$(replay_file)" users.info 400
  set +e
  out=$(FM_SLACK_DM_USER=U0OTHEROWNER1 "$ROOT/bin/fm-slack-check.sh" retarget --replay "$FIX/reaction-answer/transcript.json" 2>&1); rc=$?
  set -e
  [ "$rc" -ne 0 ] || fail "X43 retarget cleared the old DM although a tapping user could not be checked"
  assert_contains "$out" 'slack: refused: api_error' "X43 the failed user lookup was not named"
  assert_eq "$(thread_count reaction-call)" 1 "X43 the tapped thread was dropped"
  assert_open reaction-call 0 "X43 a refused retarget closed the call"
  python3 "$HELPER" clear-fail "$(replay_file)" users.info
  out=$(poll reaction-answer)
  assert_contains "$out" 'closed: reaction-call' "X43 the tap kept through the refused retarget was not delivered"
  printf 'ok - X43\n'
}

test_slack_watch_edge_x44_45() {
  # X44: rewriting an active reason edits the same card, preserving its answer bindings and taps.
  new_home card-payload
  bind
  mirror card-payload >/dev/null
  ts=$(thread_field with-options ts)
  options=$(thread_field with-options options)
  python3 "$HELPER" react "$(replay_file)" "$ts" two U0DISPLAYNAME
  reactions=$(python3 "$HELPER" reaction-state "$(replay_file)" "$ts")
  sent=$(outbound_count chat.postMessage)
  reason=$'Decision sought: Wait for approval?\nBrief: Rollout lacks approval.\nRecommendation: Wait because approval is required.\nAlternatives: Shipping now skips approval.'
  "$CAPTAIN" hold with-options --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "$reason" >/dev/null
  out=$(poll card-payload)
  assert_eq "$(outbound_count chat.update)" 1 "X44 changed reason updated once"
  assert_eq "$(outbound_count chat.update "$ts")" 1 "X44 update targeted the existing card"
  assert_eq "$(outbound_count chat.postMessage)" "$sent" "X44 edit posted another message"
  assert_eq "$(thread_field with-options ts)" "$ts" "X44 thread timestamp changed"
  assert_eq "$(thread_field with-options options)" "$options" "X44 answer options changed"
  assert_eq "$(python3 "$HELPER" reaction-state "$(replay_file)" "$ts")" "$reactions" "X44 reactions changed"
  assert_eq "$(python3 "$HELPER" root-count "$(replay_file)" with-options)" 1 "X44 duplicate root card"
  card=$(python3 "$HELPER" card-text "$(replay_file)" with-options)
  assert_contains "$card" 'Brief description of issue: Rollout lacks approval.' "X44 rewritten reason not visible"
  # Each CLI invocation starts a fresh process and reloads durable transport state.
  poll card-payload >/dev/null
  mirror card-payload >/dev/null
  assert_eq "$(outbound_count chat.update)" 1 "X44 restart re-edited an unchanged card"
  assert_eq "$(outbound_count chat.postMessage)" "$sent" "X44 restart posted another message"
  printf 'ok - X44\n'

  # X45: an option-set change cannot silently change an existing card's answer bindings.
  write_board 2026-10-02T00:00Z '[{"key":"with-options","options":[{"value":"changed","label":"Changed choice"}],"recommend_value":"changed"}]'
  "$CAPTAIN" hold with-options --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "${reason/Wait for approval/Approve the new choice}" >/dev/null
  poll card-payload >/dev/null
  assert_eq "$(outbound_count chat.update)" 1 "X45 changed options allowed an edit"
  assert_eq "$(outbound_count chat.postMessage)" "$sent" "X45 changed options posted another card"
  assert_eq "$(thread_field with-options options)" "$options" "X45 original options changed"
  assert_eq "$(python3 "$HELPER" card-text "$(replay_file)" with-options)" "$card" "X45 original card text changed"
  printf 'ok - X45\n'
}

test_slack_watch_edge_x46() {
  # X46: pre-digest cards migrate in place.
  new_home card-payload
  bind
  mirror card-payload >/dev/null
  for key in with-options no-options no-recommendation; do
    python3 "$HELPER" legacy-card "$(state_file)" "$(replay_file)" "$key"
  done
  sent=$(outbound_count chat.postMessage)
  poll card-payload >/dev/null
  assert_eq "$(outbound_count chat.update)" 3 "X46 layout migration skipped cards"
  poll card-payload >/dev/null
  assert_eq "$(outbound_count chat.update)" 3 "X46 migrated cards edited again"
  assert_eq "$(outbound_count chat.postMessage)" "$sent" "X46 layout migration posted another card"
  python3 "$HELPER" card-payload "$(replay_file)"
  printf 'ok - X46\n'
}

test_slack_watch_edge_x47() {
  # X47: retired and replaced threads are never refreshed.
  new_home card-payload
  bind
  mirror card-payload >/dev/null
  ts=$(thread_field with-options ts)
  reason=$'Decision sought: Wait for approval?\nBrief: Rollout lacks approval.\nRecommendation: Wait because approval is required.\nAlternatives: Shipping now skips approval.'
  python3 "$HELPER" retire-thread "$(state_file)" with-options
  "$CAPTAIN" hold with-options --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "$reason" >/dev/null
  poll card-payload >/dev/null
  assert_eq "$(outbound_count chat.update "$ts")" 0 "X47 retired card was edited"
  # Release an open call, then start a genuinely new hold lifecycle.
  old_ts=$(thread_field no-options ts)
  printf 'release for a new lifecycle\n' > "$FM_HOME/decision.txt"
  "$CAPTAIN" answer no-options --decision-file "$FM_HOME/decision.txt" --release >/dev/null
  FM_CAPTAIN_HOLD_NOW=2026-10-03T00:00:00Z "$CAPTAIN" hold no-options --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "$reason" >/dev/null
  poll card-payload >/dev/null
  assert_eq "$(outbound_count chat.update "$old_ts")" 0 "X47 replaced card was edited"
  assert_eq "$(python3 "$HELPER" root-count "$(replay_file)" no-options)" 2 "X47 new lifecycle did not get its own card"
  printf 'ok - X47\n'
}

test_slack_watch_edge_x48() {
  # X48: granting scopes and re-arming cannot advertise taps that an old thread ignores.
  new_home card-payload
  bind
  cp "$FIX/card-payload/transcript.json" "$TMP/scope-upgrade.json"
  python3 "$HELPER" set-scopes "$TMP/scope-upgrade.json" 'chat:write,im:write,im:history'
  "$ROOT/bin/fm-slack-mirror.sh" --replay "$TMP/scope-upgrade.json" >/dev/null
  ts=$(thread_field with-options ts)
  assert_eq "$(thread_field with-options reactions)" False "X48 initial thread unexpectedly accepted taps"
  python3 "$HELPER" set-scopes "$TMP/scope-upgrade.json" 'chat:write,im:write,im:history,reactions:read,reactions:write,users:read'
  "$ROOT/bin/fm-slack-check.sh" arm --replay "$TMP/scope-upgrade.json" >/dev/null
  sent=$(outbound_count chat.postMessage)
  "$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/scope-upgrade.json" >/dev/null
  card=$(python3 "$HELPER" card-text "$(replay_file)" with-options)
  assert_not_contains "$card" '[Tt]ap .*reaction' "X48 old text-only thread advertised newly available taps"
  assert_not_contains "$card" 'Missing reaction scope:' "X48 obsolete missing-scope warning survived re-arm"
  assert_eq "$(outbound_count chat.update "$ts")" 1 "X48 footer did not refresh on its existing root"
  assert_eq "$(outbound_count chat.postMessage)" "$sent" "X48 scope upgrade posted another card"
  assert_eq "$(thread_field with-options ts)" "$ts" "X48 scope upgrade replaced the thread"
  assert_eq "$(thread_field with-options reactions)" False "X48 scope upgrade changed recorded capability"
  assert_eq "$(python3 "$HELPER" reaction-count "$FM_STATE_OVERRIDE/slack-watch/outbound.jsonl" "$ts")" 0 "X48 refresh seeded new reactions"
  python3 "$HELPER" react "$(replay_file)" "$ts" two U0TESTOWNER
  out=$("$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/scope-upgrade.json")
  assert_eq "$(closed_count "$out")" 0 "X48 old text-only thread accepted a new tap"
  assert_open with-options 0 "X48 tap closed the text-only call"
  reply_to "$ts" 900.000099 2
  out=$("$ROOT/bin/fm-slack-poll.sh" --replay "$TMP/scope-upgrade.json")
  assert_contains "$out" 'closed: with-options' "X48 advertised typed answer did not close the call"
  assert_eq "$(answer_line with-options)" wait "X48 typed option no longer mapped to its value"
  printf 'ok - X48\n'
}

test_slack_watch_edge_x49() {
  # X49: an uneditable root is attempted once per text change and cannot starve later cards.
  new_home card-payload
  bind
  mirror card-payload >/dev/null
  ts=$(thread_field with-options ts)
  card=$(python3 "$HELPER" card-text "$(replay_file)" with-options)
  python3 "$HELPER" fail-call "$(replay_file)" "chat.update:$ts" 400 1
  reason=$'Decision sought: Wait for approval?\nBrief: Rollout lacks approval.\nRecommendation: Wait for approval.\nAlternatives: Shipping skips approval.'
  "$CAPTAIN" hold with-options --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "$reason" >/dev/null
  "$CAPTAIN" hold no-options --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "$reason" >/dev/null
  out=$(mirror card-payload) || { printf '%s\n' "$out"; fail "X49 failed edit aborted the pass"; }
  assert_contains "$out" 'card update failed:' "X49 failed edit was not reported"
  assert_eq "$(outbound_count chat.update "$ts")" 0 "X49 failed edit was reported as successful"
  assert_eq "$(outbound_count chat.update "$(thread_field no-options ts)")" 1 "X49 failed edit starved a later refresh"
  assert_eq "$(python3 "$HELPER" card-text "$(replay_file)" with-options)" "$card" "X49 failed edit changed its root"
  out=$(mirror card-payload)
  assert_not_contains "$out" 'card update failed:' "X49 unchanged failed edit was reported again"
  assert_eq "$(outbound_count chat.update "$ts")" 0 "X49 restart retried the failed text change"
  assert_eq "$(outbound_count chat.postMessage)" 3 "X49 failed edit posted another card"
  "$CAPTAIN" hold with-options --boundary owner-rule-change --if-no 'Keep the existing release rule' --reason "${reason/Wait for approval?/Approve waiting?}" >/dev/null
  mirror card-payload >/dev/null
  assert_eq "$(outbound_count chat.update "$ts")" 1 "X49 a new text change was not attempted"
  assert_eq "$(python3 "$HELPER" root-count "$(replay_file)" with-options)" 1 "X49 new attempt replaced the root"
  printf 'ok - X49\n'
}

fm_slack_edge_cases=(
  test_slack_watch_edge_x01
  test_slack_watch_edge_x02
  test_slack_watch_edge_x03
  test_slack_watch_edge_x04
  test_slack_watch_edge_x05
  test_slack_watch_edge_x06
  test_slack_watch_edge_x07
  test_slack_watch_edge_x08
  test_slack_watch_edge_x09
  test_slack_watch_edge_x10
  test_slack_watch_edge_x11
  test_slack_watch_edge_x12
  test_slack_watch_edge_x13
  test_slack_watch_edge_x14
  test_slack_watch_edge_x15
  test_slack_watch_edge_x16
  test_slack_watch_edge_x17
  test_slack_watch_edge_x18
  test_slack_watch_edge_x19
  test_slack_watch_edge_x20
  test_slack_watch_edge_x21
  test_slack_watch_edge_x22
  test_slack_watch_edge_x23
  test_slack_watch_edge_x24
  test_slack_watch_edge_x25
  test_slack_watch_edge_x26
  test_slack_watch_edge_x27
  test_slack_watch_edge_x28
  test_slack_watch_edge_x29
  test_slack_watch_edge_x30
  test_slack_watch_edge_x31
  test_slack_watch_edge_x32
  test_slack_watch_edge_x33
  test_slack_watch_edge_x34
  test_slack_watch_edge_x35
  test_slack_watch_edge_x36
  test_slack_watch_edge_x37
  test_slack_watch_edge_x38
  test_slack_watch_edge_x39
  test_slack_watch_edge_x40
  test_slack_watch_edge_x41
  test_slack_watch_edge_x42
  test_slack_watch_edge_x43
  test_slack_watch_edge_x44_45
  test_slack_watch_edge_x46
  test_slack_watch_edge_x47
  test_slack_watch_edge_x48
  test_slack_watch_edge_x49
)
fm_test_run_cases "${fm_slack_edge_cases[@]}" -- "$@"
printf 'ok - Slack watch edge checks\n'
