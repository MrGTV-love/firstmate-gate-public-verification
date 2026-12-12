#!/usr/bin/env bash
# Portable adapter, wire-capture, launch-wiring, and version-pin suite for Firstmate's zero-context skill picker:
#   - C1 wire-leak detector + all 9 mutants (incl. R2-F2, tool_result content, and multiline listings)
#   - Claude hook & omp extension boundary checks (UserPromptSubmit, SessionStart compact, before_agent_start)
#   - Interactive --exec-claude / --exec-omp wrappers and live loopback wire-capture checks
#   - C5 real disposable bin/fm-spawn.sh toggle off vs on and deterministic version-pin scan
set -eu

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=tests/fm-skill-turn-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-skill-turn-helpers.sh"

command -v node >/dev/null 2>&1 || { printf 'skip: node not found\n'; exit 0; }
command -v jq >/dev/null 2>&1 || { printf 'skip: jq not found\n'; exit 0; }
command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 not found\n'; exit 0; }

fm_skill_turn_init_fixtures fm-skill-turn-adapters

# ---------------------------------------------------------------------------
# 1. C1 Wire-leak detector & all 9 negative mutants (incl. R2-F2)
# ---------------------------------------------------------------------------
if grep -q "LEAK_DETECTOR_ALL_MUTANTS_OK" < <(python3 "$LEAK_DETECTOR"); then
  pass "C1 wire-leak detector passes clean delivery and rejects all 9 mutants (incl. R2-F2, tool_result content, and multiline listings)"
else
  fail "C1 wire-leak detector failed mutant checks"
fi


# ---------------------------------------------------------------------------
# 4. Claude hook & omp extension boundary tests
# ---------------------------------------------------------------------------
export FM_SKILL_CACHE_PATH="$TMP_ROOT/hook-index.json"
hook_slash_out=$(FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" FM_SKILL_ONLY_ROOTS=1 \
  FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
  bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit <<<"{\"session_id\":\"hook-s1\",\"cwd\":\"$REPO_DIR\",\"prompt\":\"/tdd write unit tests\"}")
if jq -e '.hookSpecificOutput.hookEventName == "UserPromptSubmit" and (.hookSpecificOutput.additionalContext | contains("# Test-Driven Development"))' <<<"$hook_slash_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh delivers exact tdd/SKILL.md body via UserPromptSubmit on /tdd"
else
  fail "bin/fm-claude-skill-hook.sh failed /tdd delivery: $hook_slash_out"
fi

leak_check_context "Claude hook /tdd" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$hook_slash_out")" "/tdd write unit tests" tdd

# Turn identity: <session-id> <event-json-fields>; prints the receipt the hook logged for the turn.
HOOK_RECEIPTS="$TMP_ROOT/hook-receipts.jsonl"
hook_turn() {
  local sid=$1 fields=$2
  jq -cn --arg sid "$sid" --arg cwd "$REPO_DIR" --argjson fields "$fields" '{session_id: $sid, cwd: $cwd} + $fields' |
    FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" FM_SKILL_ONLY_ROOTS=1 FM_SKILL_RECEIPT_LOG="$HOOK_RECEIPTS" \
      FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
      bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit
}
last_receipt() { tail -n 1 "$HOOK_RECEIPTS"; }
TRANSCRIPT="$TMP_ROOT/transcript.jsonl"
printf '%s\n' '{"type":"user"}' '{"type":"assistant"}' >"$TRANSCRIPT"
tx_event=$(jq -cn --arg tx "$TRANSCRIPT" '{transcript_path: $tx, prompt: "/tdd write unit tests"}')
hook_turn hook-ids "$tx_event" >/dev/null
tx_first=$(last_receipt)
hook_retry_out=$(hook_turn hook-ids "$tx_event")
tx_retry=$(last_receipt)
hook_turn hook-ids "$(jq -c '.prompt = "/tdd write other tests"' <<<"$tx_event")" >/dev/null
tx_other_prompt=$(last_receipt)
printf '%s\n' '{"type":"user"}' '{"type":"assistant"}' >>"$TRANSCRIPT"
hook_turn hook-ids "$tx_event" >/dev/null
tx_later=$(last_receipt)
if jq -e -n --argjson a "$tx_first" --argjson b "$tx_retry" --argjson c "$tx_other_prompt" --argjson d "$tx_later" '
    ($a.turn_id | test("^cc-tx-2-[0-9a-f]{12}$"))
    and $a.result.idempotent_replay == false
    and $b.turn_id == $a.turn_id and $b.result.idempotent_replay == true
    and ($c.turn_id | test("^cc-tx-2-[0-9a-f]{12}$")) and $c.turn_id != $a.turn_id and $c.result.idempotent_replay == false
    and ($d.turn_id | test("^cc-tx-4-[0-9a-f]{12}$")) and $d.result.idempotent_replay == false' >/dev/null &&
  jq -e '.hookSpecificOutput.additionalContext | contains("# Test-Driven Development")' <<<"$hook_retry_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh replays a retried event after its commit and separates another prompt and a later turn"
else
  fail "hook turn ids are wrong: first=$tx_first retry=$tx_retry other=$tx_other_prompt later=$tx_later"
fi

hook_turn hook-ids '{"prompt": "/tdd with no transcript"}' >/dev/null
ev_first=$(last_receipt)
hook_turn hook-ids '{"prompt": "/tdd with no transcript"}' >/dev/null
ev_retry=$(last_receipt)
hook_turn hook-ids '{"turn_id": "host-turn-7", "prompt": "/tdd with a host id"}' >/dev/null
host_first=$(last_receipt)
hook_conflict_out=$(hook_turn hook-ids '{"turn_id": "host-turn-7", "prompt": "/tdd with a changed prompt"}')
# Claude's own prompt id is the turn id, so a retry replays even after the transcript has grown
pid_event=$(jq -c '. + {prompt_id: "prompt-42", prompt: "/tdd with a prompt id"}' <<<"$tx_event")
hook_turn hook-ids "$pid_event" >/dev/null
pid_first=$(last_receipt)
printf '%s\n' '{"type":"progress"}' >>"$TRANSCRIPT"
hook_turn hook-ids "$pid_event" >/dev/null
pid_retry=$(last_receipt)
if jq -e -n --argjson a "$pid_first" --argjson b "$pid_retry" \
  '$a.turn_id == "prompt-42" and $a.result.idempotent_replay == false and $b.turn_id == "prompt-42" and $b.result.idempotent_replay == true' >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh uses Claude's prompt id as the turn id across a transcript flush"
else
  fail "hook did not use the prompt id: first=$pid_first retry=$pid_retry"
fi
if jq -e -n --argjson a "$ev_first" --argjson b "$ev_retry" --argjson h "$host_first" '
    ($a.turn_id | test("^cc-ev-[0-9a-f]{16}$")) and $b.turn_id == $a.turn_id and $b.result.idempotent_replay == true
    and $h.turn_id == "host-turn-7"' >/dev/null &&
  jq -e '.hookSpecificOutput.hookEventName == "UserPromptSubmit" and (.hookSpecificOutput.additionalContext | startswith("<skill-picker-notice status=\"conflict\">"))' <<<"$hook_conflict_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh uses the host turn id, falls back to the prompt hash, and reports a turn id conflict"
else
  fail "hook host id, fallback id, or conflict notice is wrong: ev=$ev_first retry=$ev_retry host=$host_first conflict=$hook_conflict_out"
fi

# A Claude worker's first prompt is a doorbell naming the launch-brief record, not the brief.
# Both providers are unreachable here, so the mandatory skill can only come from the brief text.
DOORBELL_STATE="$TMP_ROOT/doorbell-state"
mkdir -p "$DOORBELL_STATE"
doorbell=$(printf '%s\n' '# Task' '' '## Firstmate spec' 'Create, seed, recover, or retire a persistent secondmate home.' |
  FM_STATE_OVERRIDE="$DOORBELL_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
run_doorbell_hook() {  # <session-id> <prompt>
  jq -cn --arg sid "$1" --arg cwd "$REPO_DIR" --arg prompt "$2" '{session_id: $sid, cwd: $cwd, prompt: $prompt}' |
    env -u OPENROUTER_API_KEY FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$DOORBELL_STATE" FM_SKILL_STATE_DIR="$DOORBELL_STATE/picker" FM_SKILL_ONLY_ROOTS=1 \
      FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
      FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT=http://127.0.0.1:1/ts FM_OPENROUTER_TEST_ENDPOINT=http://127.0.0.1:1/or \
      bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit
}
hook_doorbell_out=$(run_doorbell_hook hook-doorbell "$doorbell"$'\n'': another line')
if jq -e '.hookSpecificOutput.additionalContext | contains("# Secondmate Provisioning")' <<<"$hook_doorbell_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh selects from the launch-brief record a doorbell names"
else
  fail "bin/fm-claude-skill-hook.sh did not resolve the launch-brief doorbell: $hook_doorbell_out"
fi
leak_check_context "Claude hook launch-brief doorbell" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$hook_doorbell_out")" "$doorbell" secondmate-provisioning project-management

# A doorbell naming a record outside this state's operational inbox is not opened
OTHER_STATE="$TMP_ROOT/other-state"
mkdir -p "$OTHER_STATE"
foreign_doorbell=$(printf '%s\n' '# Task' '' '## Firstmate spec' 'Create, seed, recover, or retire a persistent secondmate home.' |
  FM_STATE_OVERRIDE="$OTHER_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
hook_foreign_out=$(run_doorbell_hook hook-doorbell-foreign "$foreign_doorbell")
if jq -e '(.hookSpecificOutput.additionalContext // "") | contains("# Secondmate Provisioning") | not' <<<"$hook_foreign_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh ignores a doorbell record outside its own operational inbox"
else
  fail "bin/fm-claude-skill-hook.sh opened a foreign doorbell record: $hook_foreign_out"
fi

hook_compact_out=$(FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" \
  bash "$ROOT/bin/fm-claude-skill-hook.sh" --event compact <<<"{\"hook_event_name\":\"SessionStart\",\"source\":\"compact\",\"session_id\":\"hook-s1\",\"cwd\":\"$REPO_DIR\"}")
if [ "$hook_compact_out" = "{}" ] && [ "$(jq -r '.compaction_epoch' "$(session_file "$STATE_DIR" hook-s1)")" -eq 1 ]; then
  pass "bin/fm-claude-skill-hook.sh handles SessionStart compact and increments compaction_epoch"
else
  fail "bin/fm-claude-skill-hook.sh failed compact reset: $hook_compact_out"
fi

omp_ext_out=$(FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$STATE_DIR" FM_SKILL_ONLY_ROOTS=1 FM_SKILL_RECEIPT_LOG="$TMP_ROOT/omp-receipts.jsonl" \
  FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
  TEST_ROOT="$ROOT" TEST_REPO="$REPO_DIR" \
  node --experimental-strip-types -e '
import assert from "node:assert/strict";
import fs from "node:fs";
import ext from "./extensions/omp-zero-ctx-skill-picker.ts";
const handlers = {};
ext({ on: (ev, fn) => { handlers[ev] = fn; } });
const entries = [];
const ctx = { cwd: process.env.TEST_REPO, sessionManager: { getSessionId: () => "omp-ext-s1", getEntries: () => entries } };
const receipts = () => fs.readFileSync(process.env.FM_SKILL_RECEIPT_LOG, "utf8").trim().split("\n").map((l) => JSON.parse(l));
// Native /skill:tdd must pass through undefined so omp expands once without duplication
const nativeRes = await handlers.before_agent_start({ prompt: "/skill:tdd write tests" }, ctx);
assert.equal(nativeRes, undefined);
const expandedRes = await handlers.before_agent_start({ prompt: "[IMPORTANT: User invoked the \"tdd\" skill; follow its instructions. Full skill below.]\n\n# Test-Driven Development" }, ctx);
assert.equal(expandedRes, undefined);
// Explicit /tdd (non-native slash) delivers hidden custom message
const slashRes = await handlers.before_agent_start({ prompt: "/tdd write tests" }, ctx);
assert.equal(slashRes.message.customType, "fm-skill-delivery");
assert.equal(slashRes.message.display, false);
assert.ok(slashRes.message.content.includes("# Test-Driven Development"));
// A retry of the same event, even after its commit, replays; another prompt and a later turn do not
const retryRes = await handlers.before_agent_start({ prompt: "/tdd write tests" }, ctx);
assert.ok(retryRes.message.content.includes("# Test-Driven Development"));
await handlers.before_agent_start({ prompt: "/tdd write other tests" }, ctx);
entries.push({ id: "entry-a", message: { role: "assistant", content: "done" } });
await handlers.before_agent_start({ prompt: "/tdd write tests" }, ctx);
const [first, retry, other, later] = receipts();
assert.match(first.turn_id, /^omp-0-[0-9a-f]{12}$/);
assert.equal(first.result.idempotent_replay, false);
assert.equal(retry.turn_id, first.turn_id);
assert.equal(retry.result.idempotent_replay, true);
assert.match(other.turn_id, /^omp-0-[0-9a-f]{12}$/);
assert.notEqual(other.turn_id, first.turn_id);
assert.equal(other.result.idempotent_replay, false);
assert.match(later.turn_id, /^omp-1-entry-a-[0-9a-f]{12}$/);
assert.equal(later.result.idempotent_replay, false);
// A host event id is used as given; reusing it for a different request is reported, not hidden
await handlers.before_agent_start({ id: "omp-host-9", prompt: "/tdd host id" }, ctx);
assert.equal(receipts().at(-1).turn_id, "omp-host-9");
const conflictRes = await handlers.before_agent_start({ id: "omp-host-9", prompt: "/tdd changed" }, ctx);
assert.ok(conflictRes.message.content.startsWith("<skill-picker-notice status=\"conflict\">"));
// session_compact resets injected_skills
await handlers.session_compact({}, ctx);
console.log("OMP_EXT_BOUNDARY_OK");
console.log(JSON.stringify({ content: slashRes.message.content }));
')
if grep -q "OMP_EXT_BOUNDARY_OK" <<<"$omp_ext_out" && [ "$(jq -r '.compaction_epoch' "$(session_file "$STATE_DIR" omp-ext-s1)")" -eq 1 ]; then
  pass "extensions/omp-zero-ctx-skill-picker.ts handles before_agent_start, /skill: passthrough, retry-stable turn ids, conflict notice, and session_compact"
else
  fail "extensions/omp-zero-ctx-skill-picker.ts boundary check failed: $omp_ext_out"
fi
leak_check_context "omp extension /tdd" "$(printf '%s\n' "$omp_ext_out" | tail -n 1 | jq -r '.content')" "/tdd write tests" tdd

# ---------------------------------------------------------------------------
# 4a. Adapter inputs: conversation session ids, steering records, worker kind, large payloads
# ---------------------------------------------------------------------------
ADAPT_STATE="$TMP_ROOT/adapt-state"
ADAPT_PICKER="$TMP_ROOT/adapt-picker"
mkdir -p "$ADAPT_STATE" "$ADAPT_PICKER"
run_adapt_hook() {  # reads the hook event on stdin; extra env as arguments
  env -u OPENROUTER_API_KEY FM_HOME="$HOME_DIR" FM_STATE_OVERRIDE="$ADAPT_STATE" FM_SKILL_STATE_DIR="$ADAPT_PICKER" \
    FM_SKILL_ONLY_ROOTS=1 FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" \
    FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT=http://127.0.0.1:1/ts FM_OPENROUTER_TEST_ENDPOINT=http://127.0.0.1:1/or \
    "$@" bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit
}
delivery_mode() {  # <hook-output> <skill-name>
  jq -r --arg name "$2" '.hookSpecificOutput.additionalContext // "" | capture("<active-skill name=\"" + $name + "\" mode=\"(?<mode>[a-z]+)\">").mode' <<<"$1" 2>/dev/null || true
}

# The picker session is Claude's conversation, not the task: a fresh conversation of the same
# task gets the full body again, and the task id is used only when the event names no session.
conv_event() { jq -cn --arg sid "$1" --arg cwd "$REPO_DIR" --arg prompt "$2" '{session_id: $sid, cwd: $cwd, prompt: $prompt}'; }
conv_a1=$(conv_event conv-a "/tdd first" | run_adapt_hook FM_SKILL_PICKER_SESSION_ID=task-conv)
conv_a2=$(conv_event conv-a "/tdd second" | run_adapt_hook FM_SKILL_PICKER_SESSION_ID=task-conv)
conv_b1=$(conv_event conv-b "/tdd first" | run_adapt_hook FM_SKILL_PICKER_SESSION_ID=task-conv)
jq -cn --arg cwd "$REPO_DIR" '{cwd: $cwd, prompt: "/tdd no session"}' | run_adapt_hook FM_SKILL_PICKER_SESSION_ID=task-conv >/dev/null
if [ "$(delivery_mode "$conv_a1" tdd)" = inline ] && [ "$(delivery_mode "$conv_a2" tdd)" = continue ] &&
  [ "$(delivery_mode "$conv_b1" tdd)" = inline ] &&
  [ -f "$(session_file "$ADAPT_PICKER" conv-a)" ] && [ -f "$(session_file "$ADAPT_PICKER" conv-b)" ] &&
  [ "$(jq -r '.turns_by_id | length' "$(session_file "$ADAPT_PICKER" task-conv)")" -eq 1 ]; then
  pass "bin/fm-claude-skill-hook.sh keeps delivery history per Claude conversation and falls back to the task id"
else
  fail "hook session scoping is wrong: a1=$(delivery_mode "$conv_a1" tdd) a2=$(delivery_mode "$conv_a2" tdd) b1=$(delivery_mode "$conv_b1" tdd)"
fi

# A steer arrives as a task-inbox doorbell; selection reads the record it names and leaves it in place.
# Record contract (bin/fm-task-inbox-lib.sh): schema line, headers, "--", then the message text.
ADAPT_INBOX="$ADAPT_STATE/task-steer.inbox"
mkdir -p "$ADAPT_INBOX"
printf '%s\n' 'schema=fm-task-inbox.v1' 'at=2026-01-01T00:00:00Z' '--' '/tdd cover the retry helper' >"$ADAPT_INBOX/0001.msg"
printf '%s\n' 'schema=fm-task-inbox.v1' 'at=2026-01-01T00:00:01Z' '--' '/skill:tdd cover the retry helper' >"$ADAPT_INBOX/0002.msg"
steer_doorbell=": Firstmate instruction waiting: 'task-steer.inbox/0001.msg' in \"\$FM_TASK_INBOX\" - after earlier acks read only it, omp :raw - act, mv handled/."
steer_out=$(conv_event conv-steer "$steer_doorbell" | run_adapt_hook FM_TASK_INBOX="$ADAPT_INBOX")
if [ "$(delivery_mode "$steer_out" tdd)" = inline ] && [ -f "$ADAPT_INBOX/0001.msg" ] && [ ! -e "$ADAPT_INBOX/handled" ]; then
  pass "bin/fm-claude-skill-hook.sh selects on the steering record a task-inbox doorbell names and leaves the record"
else
  fail "hook did not select on the steering record: $steer_out"
fi
printf '%s\n' 'schema=fm-task-inbox.v1' '--' 'note the deadline' >"$ADAPT_INBOX/0003.msg"
mixed_out=$(conv_event conv-steer-mixed "/tdd cover the retry helper"$'\n'"${steer_doorbell/0001/0003}" | run_adapt_hook FM_TASK_INBOX="$ADAPT_INBOX")
if [ "$(delivery_mode "$mixed_out" tdd)" = inline ]; then
  pass "bin/fm-claude-skill-hook.sh keeps the other prompt lines when it reads a task-inbox doorbell"
else
  fail "hook dropped the prompt lines around a task-inbox doorbell: $mixed_out"
fi

# A promoted scout's brief is read as a ship brief: the current ship spec is selected on, not the
# retired scout spec. The kind is the one the task record holds now.
printf '%s\n' 'kind=ship' >"$ADAPT_STATE/task-promoted.meta"
promoted_doorbell=$(printf '%s\n' '# Task' '' "## Captain's intent" 'Look into worker handling.' '' '## Firstmate spec' 'Report how a stale: wake is handled.' '' \
  '# Current ship Firstmate spec' 'Create, seed, recover, or retire a persistent secondmate home.' |
  FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
promoted_out=$(conv_event conv-promoted "$promoted_doorbell" | run_adapt_hook FM_SKILL_PICKER_SESSION_ID=task-promoted FM_SKILL_PICKER_WORKER_KIND=scout)
if [ "$(delivery_mode "$promoted_out" secondmate-provisioning)" = inline ] && [ -z "$(delivery_mode "$promoted_out" stuck-crewmate-recovery)" ]; then
  pass "bin/fm-claude-skill-hook.sh reads a promoted worker's launch brief with its current kind"
else
  fail "hook selected on the retired scout spec: $promoted_out"
fi

# A launch brief that cannot be reduced to its task sections is never sent: the picker makes no
# provider request and still gives its local degraded notice with the mandatory skills.
FAILCLOSED_CONFIG="$TMP_ROOT/failclosed-config"
PROVIDER_HITS="$TMP_ROOT/provider-hits.log"
mkdir -p "$FAILCLOSED_CONFIG"
printf '%s\n' '# dispatch-never-send marked-sections' >"$FAILCLOSED_CONFIG/dispatch-never-send"
: >"$PROVIDER_HITS"
PROVIDER_PORT_FILE="$TMP_ROOT/provider-port" PROVIDER_HITS="$PROVIDER_HITS" node -e '
const fs = require("node:fs");
const server = require("node:http").createServer((req, res) => {
  fs.appendFileSync(process.env.PROVIDER_HITS, req.url + "\n");
  res.writeHead(503, { "Content-Type": "application/json" });
  res.end("{}");
});
server.listen(0, "127.0.0.1", () => fs.writeFileSync(process.env.PROVIDER_PORT_FILE, String(server.address().port)));
' &
provider_pid=$!
fm_test_wait_until --while-alive "$provider_pid" -- test -s "$TMP_ROOT/provider-port" || true
provider_url="http://127.0.0.1:$(cat "$TMP_ROOT/provider-port")"
broken_doorbell=$(printf '%s\n' '# Task' '' '## Firstmate spec' 'Create, seed, recover, or retire a persistent secondmate home.' \
  '<!-- dispatch-never-send:start -->' 'UNCLOSED_PRIVATE_REGION' |
  FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
broken_out=$(conv_event conv-broken "$broken_doorbell" | run_adapt_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG" \
  FM_TYPESAFE_TEST_ENDPOINT="$provider_url/ts" FM_OPENROUTER_TEST_ENDPOINT="$provider_url/or")
# The record's digest stands for the prompt in the retry check. A different unextractable brief
# on the same turn id is a conflict, not a replay of the first one.
ident_event() {  # <session-id> <turn-id> <prompt>
  jq -cn --arg sid "$1" --arg tid "$2" --arg cwd "$REPO_DIR" --arg prompt "$3" '{session_id: $sid, turn_id: $tid, cwd: $cwd, prompt: $prompt}'
}
run_ident_hook() {  # reads the event on stdin; extra env as arguments
  run_adapt_hook FM_TYPESAFE_TEST_ENDPOINT="$provider_url/ts" FM_OPENROUTER_TEST_ENDPOINT="$provider_url/or" \
    FM_SKILL_RECEIPT_LOG="$TMP_ROOT/ident-receipts.jsonl" "$@"
}
other_doorbell=$(printf '%s\n' '# Task' '' '## Firstmate spec' 'Another task text.' '<!-- dispatch-never-send:start -->' 'OTHER_UNCLOSED_REGION' |
  FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
ident_event conv-ident brief-turn-1 "$broken_doorbell" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG" >/dev/null
ident_conflict_out=$(ident_event conv-ident brief-turn-1 "$other_doorbell" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG")
# The same brief retried after its extraction starts to work replays the first result
mkdir -p "$TMP_ROOT/no-directive-config"
paired_doorbell=$(printf '%s\n' '# Task' '' '## Firstmate spec' 'Create, seed, recover, or retire a persistent secondmate home.' \
  '<!-- dispatch-never-send:start -->' 'PAIRED_PRIVATE_REGION' '<!-- dispatch-never-send:end -->' |
  FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
ident_event conv-ident-retry brief-turn-2 "$paired_doorbell" | run_ident_hook FM_CONFIG_OVERRIDE="$TMP_ROOT/no-directive-config" >/dev/null
ident_first=$(tail -n 1 "$TMP_ROOT/ident-receipts.jsonl")
ident_retry_out=$(ident_event conv-ident-retry brief-turn-2 "$paired_doorbell" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG")
ident_retry=$(tail -n 1 "$TMP_ROOT/ident-receipts.jsonl")
if jq -e '.hookSpecificOutput.additionalContext | startswith("<skill-picker-notice status=\"conflict\">")' <<<"$ident_conflict_out" >/dev/null &&
  jq -e -n --argjson a "$ident_first" --argjson b "$ident_retry" \
    '$a.result.status == "degraded_privacy" and $a.result.idempotent_replay == false and $b.turn_id == "brief-turn-2" and $b.result.idempotent_replay == true' >/dev/null &&
  jq -e '.hookSpecificOutput.additionalContext | contains("degraded_privacy: brief_extract_failed")' <<<"$ident_retry_out" >/dev/null &&
  ! grep -q 'UNCLOSED_\|PAIRED_PRIVATE_REGION\|Another task text\|persistent secondmate home' \
    "$(session_file "$ADAPT_PICKER" conv-ident)" "$(session_file "$ADAPT_PICKER" conv-ident-retry)"; then
  pass "bin/fm-claude-skill-hook.sh keeps one retry identity per launch brief: another brief conflicts and a retry replays"
else
  fail "launch brief retry identity is wrong: conflict=$ident_conflict_out first=$ident_first retry=$ident_retry"
fi

# Large (>100 KB) valid launch briefs extract cleanly under pipefail without SIGPIPE false failure
large_brief_doorbell=$(
  {
    printf '%s\n\n%s\n%s\n' '# Task' '## Firstmate spec' 'Create, seed, recover, or retire a persistent secondmate home.'
    awk 'BEGIN { for (i = 0; i < 2000; i++) printf "Detail line %04d explaining rollout verification steps cleanly.\n", i }'
  } | FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief
)
large_brief_out=$(conv_event conv-large-brief "$large_brief_doorbell" | run_adapt_hook)
if [ "$(delivery_mode "$large_brief_out" secondmate-provisioning)" = inline ] &&
  jq -e '.hookSpecificOutput.additionalContext | contains("brief_extract_failed") | not' <<<"$large_brief_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh extracts a >100 KB valid launch brief cleanly under pipefail"
else
  fail "hook failed on a >100 KB valid launch brief: $large_brief_out"
fi

# Non-launch operational records (e.g. away-supervisor wakes) pass their opened body directly
# to the picker for wake matching rather than requiring launch-brief task sections.
away_doorbell=$(printf '%s\n' 'Supervisor escalate: stale: worker is stuck and needs deep inspection' |
  FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record away-supervisor)
away_out=$(conv_event conv-away "$away_doorbell" | run_adapt_hook)
if [ "$(delivery_mode "$away_out" stuck-crewmate-recovery)" = inline ] &&
  jq -e '.hookSpecificOutput.additionalContext | contains("brief_extract_failed") | not' <<<"$away_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh routes non-launch operational records (away-supervisor) to wake matching"
else
  fail "hook misrouted away-supervisor record as launch brief: $away_out"
fi

# F1: A readable launch brief with no recognized task heading, or a promoted ship brief whose
# current specification is entirely inside a protected marked region (even with a prior active
# skill in the session), sends zero provider requests and returns brief_extract_failed.
nosection_doorbell=$(printf '%s\n' '# Notes' '' 'Plain unsectioned brief carrying NOSECTION_PRIVATE_TOKEN to Create and initialize a new Firstmate project.' |
  FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
nosection_out=$(conv_event conv-nosection "$nosection_doorbell" | run_adapt_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG" \
  FM_TYPESAFE_TEST_ENDPOINT="$provider_url/ts" FM_OPENROUTER_TEST_ENDPOINT="$provider_url/or")

printf '%s\n' 'kind=ship' >"$ADAPT_STATE/task-hidden-prom.meta"
conv_event conv-hidden-prom '/tdd seed prior active skill' | run_adapt_hook >/dev/null
hidden_prom_doorbell=$(printf '%s\n' '# Task' '' '## Firstmate spec' 'Old scout task.' '' \
  '<!-- dispatch-never-send:start -->' '# Current ship Firstmate spec' 'HIDDEN_PROMOTED_SPEC_ONLY' '<!-- dispatch-never-send:end -->' |
  FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
hidden_prom_out=$(conv_event conv-hidden-prom "$hidden_prom_doorbell" | run_adapt_hook FM_SKILL_PICKER_SESSION_ID=task-hidden-prom \
  FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG" FM_TYPESAFE_TEST_ENDPOINT="$provider_url/ts" FM_OPENROUTER_TEST_ENDPOINT="$provider_url/or")

# Also when the promoted heading itself is visible but its entire body is inside a marked region
hidden_body_doorbell=$(printf '%s\n' '# Task' '' '## Firstmate spec' 'Old scout task.' '' \
  '# Current ship Firstmate spec' '<!-- dispatch-never-send:start -->' 'HIDDEN_PROMOTED_BODY_ONLY' '<!-- dispatch-never-send:end -->' |
  FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
hidden_body_out=$(conv_event conv-hidden-prom "$hidden_body_doorbell" | run_adapt_hook FM_SKILL_PICKER_SESSION_ID=task-hidden-prom \
  FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG" FM_TYPESAFE_TEST_ENDPOINT="$provider_url/ts" FM_OPENROUTER_TEST_ENDPOINT="$provider_url/or")

# F8: A transient brief-open failure followed by a readable retry (and the reverse: readable ->
# temporarily unreadable retry) replays cleanly, while a different doorbell (even with identical
# body) OR replacing a readable record's content at the same path conflicts.
open_retry_doorbell=$(printf '%s\n' '# Task' '' '## Firstmate spec' 'Create and initialize a new Firstmate project.' |
  FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
open_retry_file=$(bash -c '. "$1"; p=""; fm_operational_doorbell_path "$2" p && printf "%s" "$p"' _ "$ROOT/bin/fm-operational-input.sh" "$open_retry_doorbell")
mv "$open_retry_file" "$open_retry_file.later"
ident_event conv-open-retry brief-turn-open "$open_retry_doorbell" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG" >/dev/null
open_first=$(tail -n 1 "$TMP_ROOT/ident-receipts.jsonl")
mv "$open_retry_file.later" "$open_retry_file"
open_retry_out=$(ident_event conv-open-retry brief-turn-open "$open_retry_doorbell" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG")
open_retry=$(tail -n 1 "$TMP_ROOT/ident-receipts.jsonl")
open_conflict_out=$(ident_event conv-open-retry brief-turn-open "$other_doorbell" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG")

broken_hits=$(wc -l <"$PROVIDER_HITS" | tr -d ' ')

replace_doorbell=$(printf '%s\n' '# Task' '' '## Firstmate spec' 'Create and initialize a new Firstmate project.' |
  FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
replace_file=$(bash -c '. "$1"; p=""; fm_operational_doorbell_path "$2" p && printf "%s" "$p"' _ "$ROOT/bin/fm-operational-input.sh" "$replace_doorbell")
ident_event conv-replace-retry brief-turn-replace "$replace_doorbell" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG" >/dev/null
mv "$replace_file" "$replace_file.gone"
ident_event conv-replace-retry brief-turn-replace "$replace_doorbell" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG" >/dev/null
rev_unopened_retry=$(tail -n 1 "$TMP_ROOT/ident-receipts.jsonl")
mv "$replace_file.gone" "$replace_file"
printf '%s\n' '# Task' '' '## Firstmate spec' 'Different replaced task text.' |
  bash "$ROOT/bin/fm-operational-input.sh" encode launch-brief >"$replace_file"
replace_conflict_out=$(ident_event conv-replace-retry brief-turn-replace "$replace_doorbell" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG")

dup_body=$(printf '%s\n' '# Task' '' '## Firstmate spec' 'Create and initialize a new Firstmate project.')
dup_a=$(printf '%s' "$dup_body" | FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
dup_b=$(printf '%s' "$dup_body" | FM_STATE_OVERRIDE="$ADAPT_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
ident_event conv-dup-doorbell brief-turn-dup "$dup_a" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG" >/dev/null
dup_conflict_out=$(ident_event conv-dup-doorbell brief-turn-dup "$dup_b" | run_ident_hook FM_CONFIG_OVERRIDE="$FAILCLOSED_CONFIG")

if jq -e -n --argjson a "$open_first" --argjson b "$open_retry" --argjson r "$rev_unopened_retry" \
    '$a.result.status == "degraded_privacy" and $a.result.idempotent_replay == false and $b.turn_id == "brief-turn-open" and $b.result.idempotent_replay == true and $r.turn_id == "brief-turn-replace" and $r.result.idempotent_replay == true' >/dev/null &&
  jq -e '.hookSpecificOutput.additionalContext | contains("degraded_privacy: brief_open_failed")' <<<"$open_retry_out" >/dev/null &&
  jq -e '.hookSpecificOutput.additionalContext | startswith("<skill-picker-notice status=\"conflict\">")' <<<"$open_conflict_out" >/dev/null &&
  jq -e '.hookSpecificOutput.additionalContext | startswith("<skill-picker-notice status=\"conflict\">")' <<<"$replace_conflict_out" >/dev/null &&
  jq -e '.hookSpecificOutput.additionalContext | startswith("<skill-picker-notice status=\"conflict\">")' <<<"$dup_conflict_out" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh replays cleanly across both open-failure directions and conflicts on different, identical-body, or replaced briefs"
else
  fail "brief retry identity is wrong: first=$open_first retry=$open_retry rev=$rev_unopened_retry open_c=$open_conflict_out repl_c=$replace_conflict_out dup_c=$dup_conflict_out"
fi

# The same server does count a turn that is allowed to ask
conv_event conv-counted "Create and initialize a new Firstmate project" | run_adapt_hook \
  FM_TYPESAFE_TEST_ENDPOINT="$provider_url/ts" FM_OPENROUTER_TEST_ENDPOINT="$provider_url/or" >/dev/null
counted_hits=$(wc -l <"$PROVIDER_HITS" | tr -d ' ')
kill "$provider_pid" 2>/dev/null || true
if [ "$broken_hits" -eq 0 ] && [ "$counted_hits" -gt 0 ] &&
  jq -e '.hookSpecificOutput.additionalContext
    | startswith("<skill-picker-notice status=\"degraded\">")
    and contains("degraded_privacy: brief_extract_failed")
    and contains("project-management") and contains("secondmate-provisioning") and contains("stuck-crewmate-recovery")
    and (contains("UNCLOSED_PRIVATE_REGION") | not)' <<<"$broken_out" >/dev/null &&
  jq -e '.hookSpecificOutput.additionalContext
    | startswith("<skill-picker-notice status=\"degraded\">")
    and contains("degraded_privacy: brief_extract_failed")
    and contains("project-management") and contains("secondmate-provisioning") and contains("stuck-crewmate-recovery")
    and (contains("NOSECTION_PRIVATE_TOKEN") | not)' <<<"$nosection_out" >/dev/null &&
  jq -e '.hookSpecificOutput.additionalContext
    | startswith("<skill-picker-notice status=\"degraded\">")
    and contains("degraded_privacy: brief_extract_failed")
    and (contains("HIDDEN_PROMOTED_SPEC_ONLY") | not)' <<<"$hidden_prom_out" >/dev/null &&
  jq -e '.hookSpecificOutput.additionalContext
    | startswith("<skill-picker-notice status=\"degraded\">")
    and contains("degraded_privacy: brief_extract_failed")
    and (contains("HIDDEN_PROMOTED_BODY_ONLY") | not)' <<<"$hidden_body_out" >/dev/null &&
  ! grep -q 'UNCLOSED_PRIVATE_REGION\|persistent secondmate home' "$(session_file "$ADAPT_PICKER" conv-broken)" &&
  ! grep -q 'NOSECTION_PRIVATE_TOKEN' "$(session_file "$ADAPT_PICKER" conv-nosection)" &&
  ! grep -q 'HIDDEN_PROMOTED_' "$(session_file "$ADAPT_PICKER" conv-hidden-prom)"; then
  pass "bin/fm-claude-skill-hook.sh sends nothing for malformed, sectionless, or hidden-body promoted launch briefs"
else
  fail "hook mishandled an unextractable launch brief: hits=$broken_hits counted=$counted_hits broken=$broken_out nosection=$nosection_out hidden=$hidden_prom_out"
fi

# A prompt larger than one process argument passes through whole, and a skill body over Claude's
# hook output limit arrives as a pointer to its file, inside the limit.
BIG_EVENT="$TMP_ROOT/big-event.json"
{
  printf '%s' '/big-skill '
  awk 'BEGIN { for (i = 0; i < 40000; i++) printf "%s", "a long prompt needs no place in any process argument list. " }'
} >"$TMP_ROOT/big-prompt.txt"
jq -cn --arg cwd "$REPO_DIR" --rawfile prompt "$TMP_ROOT/big-prompt.txt" '{session_id: "conv-big", cwd: $cwd, prompt: $prompt}' >"$BIG_EVENT"
big_out=$(run_adapt_hook FM_SKILL_RECEIPT_LOG="$TMP_ROOT/big-receipts.jsonl" <"$BIG_EVENT")
if jq -e --arg path "$(cd "$AUTH_USER_SKILLS/big-skill" && pwd -P)/SKILL.md" '.hookSpecificOutput.additionalContext
    | (length <= 9500) and contains("<active-skill name=\"big-skill\" delivery=\"read_required\" path=\"" + $path + "\">") and (contains("BIG_SKILL_TAIL_MARKER") | not)' <<<"$big_out" >/dev/null &&
  [ "$(wc -c <"$TMP_ROOT/big-prompt.txt")" -gt 2000000 ] && jq -e '.result.status == "explicit_slash"' "$TMP_ROOT/big-receipts.jsonl" >/dev/null; then
  pass "bin/fm-claude-skill-hook.sh carries a 2 MB prompt and points at an oversized skill inside Claude's hook output limit"
else
  fail "hook lost a large prompt or skill body: $(printf '%s' "$big_out" | cut -c1-200)"
fi

omp_adapt_out=$(env -u OPENROUTER_API_KEY FM_HOME="$HOME_DIR" FM_SKILL_STATE_DIR="$ADAPT_PICKER" FM_SKILL_ONLY_ROOTS=1 \
  FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" FM_TASK_INBOX="$ADAPT_INBOX" \
  FM_SKILL_RECEIPT_LOG="$TMP_ROOT/omp-adapt-receipts.jsonl" TEST_REPO="$REPO_DIR" STEER_DOORBELL="$steer_doorbell" \
  BATCHED_STATE="$(session_file "$ADAPT_PICKER" /sessions/batched.jsonl)" BRANCHED_STATE="$(session_file "$ADAPT_PICKER" /sessions/branched.jsonl)" \
  node --experimental-strip-types -e '
import assert from "node:assert/strict";
import fs from "node:fs";
import ext from "./extensions/omp-zero-ctx-skill-picker.ts";
const handlers = {};
const sent = [];
ext({ on: (ev, fn) => { handlers[ev] = fn; }, sendMessage: (message) => { sent.push(message); } });
const receipts = () => fs.readFileSync(process.env.FM_SKILL_RECEIPT_LOG, "utf8").trim().split("\n").map((l) => JSON.parse(l));
const conversation = (file, id) => ({ cwd: process.env.TEST_REPO, sessionManager: { getSessionFile: () => file, getSessionId: () => id, getEntries: () => [] } });
const stateOf = (file) => JSON.parse(fs.readFileSync(file, "utf8"));
const body = "# Test-Driven Development";
// The session is the conversation file: the same file continues, another file starts clean
const a1 = await handlers.before_agent_start({ prompt: "/tdd first" }, conversation("/sessions/a.jsonl", "shared-id"));
const a2 = await handlers.before_agent_start({ prompt: "/tdd second" }, conversation("/sessions/a.jsonl", "shared-id"));
const b1 = await handlers.before_agent_start({ prompt: "/tdd first" }, conversation("/sessions/b.jsonl", "shared-id"));
assert.ok(a1.message.content.includes(body));
assert.ok(a2.message.content.includes("mode=\"continue\""));
assert.ok(b1.message.content.includes(body));
assert.deepEqual(receipts().map((r) => r.session_id), ["/sessions/a.jsonl", "/sessions/a.jsonl", "/sessions/b.jsonl"]);
// Without a conversation identity the task id and the launch generation name the session
process.env.FM_SKILL_PICKER_SESSION_ID = "task-omp";
process.env.FM_SPAWN_GEN = "gen-1";
await handlers.before_agent_start({ prompt: "/tdd first" }, { cwd: process.env.TEST_REPO });
assert.equal(receipts().at(-1).session_id, "task-omp-gen-1");
// A task-inbox doorbell is selected on the record it names
const steer = await handlers.before_agent_start({ prompt: process.env.STEER_DOORBELL }, conversation("/sessions/steer.jsonl", "steer"));
assert.ok(steer.message.content.includes(body));
// omp expands only a /skill: command it receives itself: the picker delivers one inside a steering record
const steerSkill = await handlers.before_agent_start({ prompt: process.env.STEER_DOORBELL.replace("0001.msg", "0002.msg") }, conversation("/sessions/steer-skill.jsonl", "steer-skill"));
assert.ok(steerSkill && steerSkill.message.content.includes("<active-skill name=\"tdd\" mode=\"inline\">"), "a steered /skill:tdd was not delivered");
assert.ok(steerSkill.message.content.includes(body));
assert.equal(await handlers.before_agent_start({ prompt: "/skill:tdd typed to omp" }, conversation("/sessions/native.jsonl", "native")), undefined);
// A doorbell line is replaced in place: the other queued lines of the prompt stay in the picker input
const batched = await handlers.before_agent_start({ prompt: process.env.STEER_DOORBELL + "\nALSO_QUEUED_INSTRUCTION" }, conversation("/sessions/batched.jsonl", "batched"));
assert.ok(batched.message.content.includes(body));
const batchedUser = stateOf(process.env.BATCHED_STATE).prior_turns.at(-1).user;
assert.ok(batchedUser.startsWith("/tdd cover the retry helper") && batchedUser.includes("ALSO_QUEUED_INSTRUCTION"), batchedUser);
// The last assistant answer comes from the active branch, not from an abandoned one
const branched = { cwd: process.env.TEST_REPO, sessionManager: {
  getSessionFile: () => "/sessions/branched.jsonl",
  getBranch: () => [{ id: "b1", message: { role: "assistant", content: "ACTIVE_BRANCH_ANSWER" } }],
  getEntries: () => [{ id: "b1", message: { role: "assistant", content: "ACTIVE_BRANCH_ANSWER" } }, { id: "x9", message: { role: "assistant", content: "ABANDONED_BRANCH_ANSWER" } }],
} };
await handlers.before_agent_start({ prompt: "/tdd on a branch" }, branched);
const branchedState = JSON.stringify(stateOf(process.env.BRANCHED_STATE).prior_turns);
assert.ok(branchedState.includes("ACTIVE_BRANCH_ANSWER") && !branchedState.includes("ABANDONED_BRANCH_ANSWER"), branchedState);
// A compaction before the turn ends removes the earlier body, so a turn that was given
// a continue stub gets the full body sent again; a finished turn gets nothing
const compacting = conversation("/sessions/compacting.jsonl", "compacting");
await handlers.before_agent_start({ prompt: "/tdd one" }, compacting);
await handlers.agent_end({}, compacting);
const staged = await handlers.before_agent_start({ prompt: "/tdd two" }, compacting);
assert.ok(staged.message.content.includes("mode=\"continue\""));
assert.equal(sent.length, 0);
await handlers.session_compact({}, compacting);
assert.equal(sent.length, 1, "no delivery followed the compaction of a pending continue turn");
assert.equal(sent[0].customType, "fm-skill-delivery");
assert.equal(sent[0].display, false);
assert.ok(sent[0].content.includes("<active-skill name=\"tdd\" mode=\"inline\">") && sent[0].content.includes(body));
await handlers.agent_end({}, compacting);
await handlers.session_compact({}, compacting);
assert.equal(sent.length, 1, "a finished turn was delivered again after compaction");
// A body larger than the default child output buffer arrives whole, and the event loop keeps
// running while the picker child works
let ticks = 0;
const timer = setInterval(() => { ticks += 1; }, 5);
const big = await handlers.before_agent_start({ prompt: "/big-skill" }, conversation("/sessions/big.jsonl", "big"));
clearInterval(timer);
assert.ok(big.message.content.length > 1100000, "big body truncated: " + big.message.content.length);
assert.ok(big.message.content.includes("BIG_SKILL_TAIL_MARKER"));
assert.ok(ticks > 0, "the picker child blocked the event loop");
console.log("OMP_ADAPT_OK");
')
if [ "$omp_adapt_out" = OMP_ADAPT_OK ] && [ -f "$ADAPT_INBOX/0001.msg" ]; then
  pass "extensions/omp-zero-ctx-skill-picker.ts scopes sessions to the conversation, reads steering records in place, reads the active branch, redelivers after a pending compaction, and awaits a large result without blocking"
else
  fail "omp extension adapter inputs failed: $omp_adapt_out"
fi

# ---------------------------------------------------------------------------
# 4b. Interactive launch: opted-in sessions get the picker wiring, others run unchanged
# ---------------------------------------------------------------------------
EXEC_BIN="$TMP_ROOT/exec-bin"
EXEC_HOME="$TMP_ROOT/exec-home"
EXEC_STATE="$TMP_ROOT/exec-state"
mkdir -p "$EXEC_BIN" "$EXEC_HOME/config"
for tool in claude omp; do
  cat >"$EXEC_BIN/$tool" <<'SH'
#!/usr/bin/env bash
jq -cn '$ARGS.positional' --args -- "$@" >"$EXEC_ARGV_LOG"
prev=
for arg in "$@"; do
  if [ "$prev" = --settings ] && [ -f "$arg" ]; then
    cp "$arg" "$EXEC_ARGV_LOG.settings"
    find "$arg" -type f -perm 600 >"$EXEC_ARGV_LOG.settings-private"
  fi
  prev=$arg
done
SH
  chmod +x "$EXEC_BIN/$tool"
done
run_exec() {  # <tool> [args...]
  local tool=$1
  shift
  EXEC_ARGV_LOG="$TMP_ROOT/exec-argv.json" CLAUDE_LAUNCH_BIN="$EXEC_BIN/claude" OMP_BIN="$EXEC_BIN/omp" \
    FM_HOME="$EXEC_HOME" FM_SKILL_STATE_DIR="$EXEC_STATE" \
    bash "$ROOT/bin/fm-claude-skill-hook.sh" "--exec-$tool" "$@"
  cat "$TMP_ROOT/exec-argv.json"
}

exec_off_claude=$(run_exec claude -- --model example "first prompt")
exec_off_omp=$(run_exec omp --cwd /tmp/example)
if [ "$exec_off_claude" = '["--model","example","first prompt"]' ] && [ "$exec_off_omp" = '["--cwd","/tmp/example"]' ]; then
  pass "interactive launch without the toggle runs claude and omp with the caller's arguments unchanged"
else
  fail "interactive launch without the toggle changed the arguments: claude=$exec_off_claude omp=$exec_off_omp"
fi

: >"$EXEC_HOME/config/zero-context-skills"
printf '%s\n' '{"model":"example","env":{"EXAMPLE_TOKEN":"SETTINGS_FILE_SECRET_55"},"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"true"}]}]}}' >"$TMP_ROOT/user-settings.json"
exec_on_claude=$(run_exec claude -- --settings "$TMP_ROOT/user-settings.json" --model example "first prompt")
exec_settings=$(cat "$TMP_ROOT/exec-argv.json.settings")
exec_add_dir=$(jq -r '.[2]' <<<"$exec_on_claude")
exec_settings_path=$(jq -r '.[4]' <<<"$exec_on_claude")
# A settings file can hold credentials: claude gets the path of a private merged copy, never the
# JSON on its argument list, and both the settings copy and per-launch overflow dir are gone on exit.
if [ -s "$TMP_ROOT/exec-argv.json.settings-private" ] && [ ! -e "$exec_settings_path" ] && [ ! -e "$exec_add_dir" ] &&
  jq -e '(.[4] | startswith("/")) and (tostring | contains("SETTINGS_FILE_SECRET_55") | not)' <<<"$exec_on_claude" >/dev/null &&
  jq -e '.env.EXAMPLE_TOKEN == "SETTINGS_FILE_SECRET_55"' <<<"$exec_settings" >/dev/null; then
  pass "opted-in interactive claude launch passes a file-backed --settings and per-launch overflow dir that are removed afterward"
else
  fail "opted-in interactive claude launch exposed or kept the merged settings or overflow dir: $exec_on_claude"
fi
exec_overflow_parent=$(cd "$EXEC_STATE/skill-picker-overflow" && pwd -P)
if jq -e --arg ov "$exec_overflow_parent/run." --arg ad "$exec_add_dir" \
    '.[0] == "--disable-slash-commands" and .[1] == "--add-dir" and (.[2] | startswith($ov)) and .[3] == "--settings" and .[5:] == ["--model","example","first prompt"]' <<<"$exec_on_claude" >/dev/null &&
  jq -e --arg ad "$exec_add_dir" '.model == "example"
    and (.hooks.UserPromptSubmit | length) == 2
    and .hooks.UserPromptSubmit[0].hooks[0].command == "true"
    and (.hooks.UserPromptSubmit[1].hooks[0] | .type == "command" and (.command | contains($ad)) and (.command | endswith("fm-claude-skill-hook.sh --event submit")))
    and (.hooks.SessionStart | length) == 1
    and .hooks.SessionStart[0].matcher == "compact"
    and (.hooks.SessionStart[0].hooks[0].command | endswith("fm-claude-skill-hook.sh --event compact"))' <<<"$exec_settings" >/dev/null; then
  pass "opted-in interactive claude launch puts per-launch --add-dir before --settings so positional prompts stay intact and sessions stay isolated"
else
  fail "opted-in interactive claude launch is not wired: $exec_on_claude"
fi

# Relative FM_SKILL_STATE_DIR is canonicalized at launch so mid-session cd still targets the granted per-launch dir
rel_claude=$(cd "$TMP_ROOT" && EXEC_ARGV_LOG="$TMP_ROOT/exec-rel.json" CLAUDE_LAUNCH_BIN="$EXEC_BIN/claude" \
  FM_HOME="$EXEC_HOME" FM_SKILL_STATE_DIR="./rel-exec-state" \
  bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-claude -- "positional prompt" && cat "$TMP_ROOT/exec-rel.json")
rel_add_dir=$(jq -r '.[2]' <<<"$rel_claude")
rel_submit_cmd=$(jq -r '.[4] | fromjson | .hooks.UserPromptSubmit[0].hooks[0].command' <<<"$rel_claude")
rel_state_abs=$(cd "$TMP_ROOT/rel-exec-state" && pwd -P)
if jq -e --arg p "$rel_state_abs/skill-picker-overflow/run." \
    '.[0] == "--disable-slash-commands" and .[1] == "--add-dir" and (.[2] | startswith($p)) and .[3] == "--settings" and .[5:] == ["positional prompt"]' <<<"$rel_claude" >/dev/null &&
  [[ "$rel_submit_cmd" == *"FM_SKILL_STATE_DIR=$rel_state_abs "* ]] &&
  [[ "$rel_submit_cmd" == *"FM_SKILL_OVERFLOW_DIR=$rel_add_dir "* ]]; then
  pass "opted-in interactive claude launch canonicalizes relative FM_SKILL_STATE_DIR into the hook command and per-launch --add-dir"
else
  fail "relative FM_SKILL_STATE_DIR was not canonicalized: argv=$rel_claude cmd=$rel_submit_cmd"
fi

# Sending SIGTERM to the --exec-claude wrapper forwards termination to the child and cleans up its overflow dir
sig_child_gone() { case "$(ps -p "$1" -o stat= 2>/dev/null)" in ''|Z*) return 0 ;; esac; return 1; }  # a zombie counts as gone
SIG_CHILD_PID_FILE="$TMP_ROOT/sig-child.pid"
SIG_OV_FILE="$TMP_ROOT/sig-child.ov"
cat >"$EXEC_BIN/claude-sleep" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$$" >"$SIG_CHILD_PID_FILE"
prev=
for a in "$@"; do
  [ "$prev" != --add-dir ] || printf '%s\n' "$a" >"$SIG_OV_FILE"
  prev=$a
done
sleep 60; : >"$SIG_CHILD_PID_FILE.outlived"
SH
chmod +x "$EXEC_BIN/claude-sleep"
CLAUDE_LAUNCH_BIN="$EXEC_BIN/claude-sleep" FM_HOME="$EXEC_HOME" FM_SKILL_STATE_DIR="$EXEC_STATE" \
  SIG_CHILD_PID_FILE="$SIG_CHILD_PID_FILE" SIG_OV_FILE="$SIG_OV_FILE" \
  bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-claude -- "hold" </dev/null >/dev/null 2>&1 &
sig_wrap_pid=$!
fm_test_wait_until --while-alive "$sig_wrap_pid" -- test -s "$SIG_CHILD_PID_FILE" || true
sig_child_pid=$(cat "$SIG_CHILD_PID_FILE" 2>/dev/null || true)
sig_ov_dir=$(cat "$SIG_OV_FILE" 2>/dev/null || true)
kill -TERM "$sig_wrap_pid" 2>/dev/null || true
wait "$sig_wrap_pid" 2>/dev/null || true
[ -z "$sig_child_pid" ] || fm_test_wait_until --while-alive "$sig_child_pid" -- sig_child_gone "$sig_child_pid" || true
if [ -n "$sig_child_pid" ] && sig_child_gone "$sig_child_pid" && [ ! -e "$SIG_CHILD_PID_FILE.outlived" ] \
  && [ -n "$sig_ov_dir" ] && [ ! -e "$sig_ov_dir" ]; then
  pass "opted-in interactive claude launch forwards SIGTERM to the child process and cleans up its per-launch overflow dir"
else
  kill -9 "$sig_child_pid" 2>/dev/null || true
  fail "SIGTERM on launcher left child alive or overflow dir behind: child=$sig_child_pid ov=$sig_ov_dir"
fi

# Arguments after the child's own "--" are the caller's prompt, even when one reads like an option
exec_literal=$(run_exec claude -- --print -- --settings)
if jq -e --arg ov "$exec_overflow_parent/run." '.[0] == "--disable-slash-commands" and .[1] == "--add-dir" and (.[2] | startswith($ov)) and .[3] == "--settings" and (.[4] | fromjson | .hooks.UserPromptSubmit | length) == 1 and .[5:] == ["--print", "--", "--settings"]' <<<"$exec_literal" >/dev/null; then
  pass "opted-in interactive claude launch passes arguments after the child's -- untouched"
else
  fail "opted-in interactive claude launch read a prompt after -- as its own option: $exec_literal"
fi

# The registered commands work: the submit hook restores /<skill>, the compact hook resets the session
exec_submit_cmd=$(jq -r '.hooks.UserPromptSubmit[1].hooks[0].command' <<<"$exec_settings")
exec_compact_cmd=$(jq -r '.hooks.SessionStart[0].hooks[0].command' <<<"$exec_settings")
exec_hook_out=$(jq -cn --arg cwd "$REPO_DIR" '{session_id: "exec-s1", cwd: $cwd, prompt: "/tdd write unit tests"}' |
  FM_SKILL_ONLY_ROOTS=1 FM_SKILL_EXTRA_ROOTS="repo_agents=$AUTH_REPO_SKILLS:user_skills=$AUTH_USER_SKILLS" bash -c "$exec_submit_cmd")
jq -cn --arg cwd "$REPO_DIR" '{hook_event_name: "SessionStart", source: "compact", session_id: "exec-s1", cwd: $cwd}' |
  bash -c "$exec_compact_cmd" >/dev/null
if jq -e '.hookSpecificOutput.additionalContext | contains("# Test-Driven Development")' <<<"$exec_hook_out" >/dev/null &&
  [ "$(jq -r '.compaction_epoch' "$(session_file "$EXEC_STATE" exec-s1)")" -eq 1 ]; then
  pass "the interactive session's registered hooks deliver /tdd and reset on compact"
else
  fail "the interactive session's registered hooks did not work: $exec_hook_out"
fi
leak_check_context "interactive claude hook /tdd" "$(jq -r '.hookSpecificOutput.additionalContext' <<<"$exec_hook_out")" "/tdd write unit tests" tdd

exec_on_omp=$(run_exec omp --cwd /tmp/example)
exec_overlay=$(jq -r '.[1]' <<<"$exec_on_omp")
if jq -e --arg ext "$ROOT/extensions/omp-zero-ctx-skill-picker.ts" \
  '.[0] == "--config" and .[2] == "-e" and .[3] == $ext and .[4:] == ["--cwd","/tmp/example"]' <<<"$exec_on_omp" >/dev/null &&
  jq -e '.skills.manualSkills == ["*"] and .skills.enableSkillCommands == true' "$exec_overlay" >/dev/null &&
  [ -n "$(find "$exec_overlay" -type f -perm 600)" ]; then
  pass "opted-in interactive omp launch adds a private manual-skills overlay and the picker extension"
else
  fail "opted-in interactive omp launch is not wired: $exec_on_omp"
fi

# ---------------------------------------------------------------------------
# 4c. R2-F2 on the wire: real claude and omp launches against a loopback Anthropic API.
#     The detector reads the request body each tool really sent: system, tools, and messages.
# ---------------------------------------------------------------------------
WIRE_DIR="$TMP_ROOT/wire"
WIRE_WS="$WIRE_DIR/ws"
mkdir -p "$WIRE_DIR/cap" "$WIRE_DIR/home" "$WIRE_DIR/fm-home/config" "$WIRE_WS/.claude/skills"
cp -R "$AUTH_USER_SKILLS/tdd" "$AUTH_USER_SKILLS/quokka-one" "$AUTH_USER_SKILLS/quokka-two" "$WIRE_WS/.claude/skills/"
: >"$WIRE_DIR/fm-home/config/zero-context-skills"
cat >"$WIRE_DIR/server.mjs" <<'JS'
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';

const capDir = process.argv[2];
let count = 0;
const message = {
  id: 'msg_loopback', type: 'message', role: 'assistant', model: 'loopback',
  content: [{ type: 'text', text: 'ok' }], stop_reason: 'end_turn', stop_sequence: null,
  usage: { input_tokens: 1, output_tokens: 1 },
};
const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    let parsed = null;
    try { parsed = JSON.parse(body); } catch {}
    if (req.method !== 'POST' || !/^\/v1\/messages(\?|$)/.test(req.url) || !parsed) {
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end('{"type":"error","error":{"type":"not_found_error","message":"loopback"}}');
      return;
    }
    fs.writeFileSync(path.join(capDir, `req-${String(++count).padStart(3, '0')}.json`), body);
    if (!parsed.stream) {
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify(message));
      return;
    }
    res.writeHead(200, { 'Content-Type': 'text/event-stream' });
    const ev = (type, data) => res.write(`event: ${type}\ndata: ${JSON.stringify({ type, ...data })}\n\n`);
    ev('message_start', { message: { ...message, content: [], stop_reason: null } });
    ev('content_block_start', { index: 0, content_block: { type: 'text', text: '' } });
    ev('content_block_delta', { index: 0, delta: { type: 'text_delta', text: 'ok' } });
    ev('content_block_stop', { index: 0 });
    ev('message_delta', { delta: { stop_reason: 'end_turn', stop_sequence: null }, usage: { output_tokens: 1 } });
    ev('message_stop', {});
    res.end();
  });
});
server.listen(0, '127.0.0.1', () => fs.writeFileSync(path.join(capDir, 'port'), String(server.address().port)));
JS

# The picker's own catalog for this workspace: what must not appear on the wire.
WIRE_CATALOG="$WIRE_DIR/catalog.json"
node "$ROOT/bin/fm-skill-index.mjs" build --workspace "$WIRE_WS" --home "$WIRE_DIR/home" --no-cache --json >"$WIRE_CATALOG"

# wire_capture <label> <command...>: runs one real launch in the wire workspace and moves the
# request bodies it sent to cap/<label>/. Both skill-picker providers are unreachable.
wire_capture() {
  local label=$1
  shift
  (
    cd "$WIRE_WS" || exit 1
    env -u CLAUDECODE -u CLAUDE_CODE_ENTRYPOINT -u ANTHROPIC_AUTH_TOKEN -u CLAUDE_CODE_OAUTH_TOKEN \
      -u CLAUDE_LAUNCH_BIN -u OMP_BIN -u OPENROUTER_API_KEY -u FM_ZERO_CONTEXT_SKILLS \
      HOME="$WIRE_DIR/home" CLAUDE_CONFIG_DIR="$WIRE_DIR/claude-config" \
      ANTHROPIC_BASE_URL="http://127.0.0.1:$wire_port" ANTHROPIC_API_KEY=sk-ant-loopback-key \
      CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_AUTOUPDATER=1 \
      FM_HOME="$WIRE_DIR/fm-home" FM_SKILL_STATE_DIR="$WIRE_DIR/state" FM_SKILL_CACHE_PATH="$WIRE_DIR/index.json" \
      FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT=http://127.0.0.1:1/ts FM_OPENROUTER_TEST_ENDPOINT=http://127.0.0.1:1/or \
      perl -e 'alarm shift; exec @ARGV' 240 "$@" </dev/null >"$WIRE_DIR/$label.out" 2>&1
  ) || true
  mkdir -p "$WIRE_DIR/cap/$label"
  find "$WIRE_DIR/cap" -maxdepth 1 -name 'req-*.json' -exec mv {} "$WIRE_DIR/cap/$label/" \;
  [ -n "$(find "$WIRE_DIR/cap/$label" -name 'req-*.json')" ] ||
    fail "the real $label launch sent no request to the loopback API: $(tail -n 5 "$WIRE_DIR/$label.out")"
}

# wire_expect_leak <label>: an unstripped launch must be rejected by the detector.
wire_expect_leak() {
  local label=$1 req rejected=0
  for req in "$WIRE_DIR/cap/$label"/req-*.json; do
    python3 "$LEAK_DETECTOR" check "$WIRE_CATALOG" "$req" >/dev/null || rejected=1
  done
  if [ "$rejected" -eq 1 ]; then
    pass "C1 wire-leak detector rejects the real unstripped $label request"
  else
    fail "C1 wire-leak detector passed every real unstripped $label request"
  fi
}

# wire_expect_clean <label> [delivered-skill-name...]: every request of an opted-in launch passes.
wire_expect_clean() {
  local label=$1 req
  shift
  for req in "$WIRE_DIR/cap/$label"/req-*.json; do
    python3 "$LEAK_DETECTOR" check "$WIRE_CATALOG" "$req" "$@" >/dev/null ||
      fail "C1 wire-leak detector found a catalog leak in the real opted-in $label request: $(python3 "$LEAK_DETECTOR" check "$WIRE_CATALOG" "$req" "$@" || true)"
  done
  pass "C1 wire-leak detector passes every real opted-in $label request (system, tools, messages)"
}

# wire_expect_text <label> <text>: some request of the launch carries <text> in a message.
wire_expect_text() {
  local label=$1 text=$2
  if cat "$WIRE_DIR/cap/$label"/req-*.json | jq -e -s --arg text "$text" \
    '[.[].messages[] | .content | if type == "string" then . else (.[] | .text // "") end] | any(contains($text))' >/dev/null; then
    pass "the real opted-in $label request delivers the skill text"
  else
    fail "the real opted-in $label request does not carry the skill text"
  fi
}

node "$WIRE_DIR/server.mjs" "$WIRE_DIR/cap" &
wire_server_pid=$!
wire_stop_server() {
  [ -z "$wire_server_pid" ] || kill "$wire_server_pid" 2>/dev/null || true
  wire_server_pid=''
}
trap 'wire_stop_server; fm_test_cleanup' EXIT
wire_port=''
! fm_test_wait_until --while-alive "$wire_server_pid" -- test -s "$WIRE_DIR/cap/port" || wire_port=$(cat "$WIRE_DIR/cap/port")
[ -n "$wire_port" ] || fail "the loopback API server did not start"

if command -v claude >/dev/null 2>&1; then
  claude_print=(--print --no-session-persistence --strict-mcp-config --mcp-config '{"mcpServers":{}}' --)
  wire_capture claude-control claude "${claude_print[@]}" "say hi"
  wire_expect_leak claude-control
  # Pass the positional prompt FIRST (before --print) to prove --add-dir before --settings never consumes it
  wire_capture claude-plain bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-claude -- "say hi" --print --no-session-persistence --strict-mcp-config --mcp-config '{"mcpServers":{}}'
  wire_expect_clean claude-plain
  wire_capture claude-tdd bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-claude -- "${claude_print[@]}" "/tdd write unit tests"
  wire_expect_clean claude-tdd tdd
  wire_expect_text claude-tdd "$(cat "$WIRE_WS/.claude/skills/tdd/SKILL.md")"
else
  printf '# skip: claude is not installed; real Claude Code wire requests were not captured\n'
fi

if command -v omp >/dev/null 2>&1; then
  omp_print=(-p --no-session --no-title --no-lsp --provider anthropic)
  wire_capture omp-control omp "${omp_print[@]}" "say hi"
  wire_expect_leak omp-control
  wire_capture omp-plain bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-omp "${omp_print[@]}" "say hi"
  wire_expect_clean omp-plain
  wire_capture omp-tdd bash "$ROOT/bin/fm-claude-skill-hook.sh" --exec-omp "${omp_print[@]}" "/skill:tdd write unit tests"
  wire_expect_clean omp-tdd tdd
  wire_expect_text omp-tdd "Write a failing test first, then make it pass."
else
  printf '# skip: omp is not installed; real omp wire requests were not captured\n'
fi
wire_stop_server
trap fm_test_cleanup EXIT

# ---------------------------------------------------------------------------
# 5. C5 Real disposable bin/fm-spawn.sh toggle off vs on (Claude Code & omp)
# ---------------------------------------------------------------------------
spawn_toggle_case() {
  local name=$1 harness=$2 toggle=$3 expect=${4:-$3}
  local -a spawn_flags=("${@:5}")
  local dir="$TMP_ROOT/spawn-$name${SPAWN_DIR_SUFFIX:-}"
  local shome="$dir/home" sproj="$dir/project" spool="$dir/pool" sfake
  local launch_log="$dir/launch.log"
  sfake=$(make_spawn_fakebin "$dir/fake")
  mkdir -p "$shome/data/$name" "$shome/projects" "$shome/state" "$shome/config"
  fm_fake_exit0 "$sfake" claude
  cat >"$sfake/omp" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "--version" ]; then printf '19.4.0\n'; fi
exit 0
SH
  chmod +x "$sfake/omp"
  printf '%s\n' "$harness" >"$shome/config/crew-harness"
  if [ "$toggle" = "on" ]; then
    : >"$shome/config/zero-context-skills"
  fi
  fm_test_spawn_brief "$shome" "$name" "Write unit tests for the retry helper."
  touch "$shome/state/.last-watcher-beat"
  git init --quiet -b main "$sproj"
  mkdir -p "$sproj/.agents/skills/tdd"
  cp "$AUTH_USER_SKILLS/tdd/SKILL.md" "$sproj/.agents/skills/tdd/SKILL.md"
  git -C "$sproj" add .agents
  git -C "$sproj" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
  git -C "$sproj" worktree add --quiet --detach "$spool" HEAD

  local spawn_out
  if [ "${SPAWN_RELATIVE_CONFIG:-0}" = 1 ]; then
    # The same launch as fm_test_run_spawn, from the home directory with a relative config path
    spawn_out=$(cd "$shome" && mkdir -p user-home && FM_FAKE_LAUNCH_LOG="$launch_log" FM_ROOT_OVERRIDE='' FM_HOME="$shome" HOME="$shome/user-home" \
      CLAUDE_CONFIG_DIR='' FM_STATE_OVERRIDE="$shome/state" FM_DATA_OVERRIDE="$shome/data" FM_PROJECTS_OVERRIDE="$shome/projects" \
      FM_CONFIG_OVERRIDE=config FM_SPAWN_NO_GUARD=1 FM_FAKE_PANE_PATH="$spool" TMUX="${TMUX:-fake,1,0}" FM_GIT_HOOKS_VERDICT_POLLS=0 \
      PATH="$sfake:$PATH" "$(fm_test_spawn_script)" "$name" "$sproj" --mode no-mistakes --yolo off 2>&1) || fail "fm-spawn ($name) failed: $spawn_out"
  else
    spawn_out=$(FM_FAKE_LAUNCH_LOG="$launch_log" \
      fm_test_run_spawn "$shome" "$spool" "$sfake" "$name" "$sproj" --mode no-mistakes --yolo off ${spawn_flags[@]+"${spawn_flags[@]}"} 2>&1) || fail "fm-spawn ($name) failed: $spawn_out"
  fi

  if [ "$expect" = "raw" ]; then
    # The launch command is the generated interface the pane runs. The raw command is nested in
    # shell quoting there, so the check is: the placeholder is gone and the settings JSON follows.
    grep -Eq -- "--settings=['\\\\]*\\{\"feedbackDrafts\":\"off\"" "$launch_log" ||
      fail "raw launch ($name) did not expand --settings=__CLAUDESETTINGS__: $(grep -o -- '--settings=.\{0,160\}' "$launch_log" || true)"
    assert_not_contains "$(cat "$launch_log")" "__CLAUDESETTINGS__" "raw launch ($name) leaves no settings placeholder"
    assert_not_contains "$(cat "$launch_log")" "--disable-slash-commands" "raw launch ($name) is not opted in"
    return 0
  fi
  if [ "$harness" = "claude" ]; then
    # A managed Claude worker is never opted in: its control path needs /exit
    local lcmd settings_file
    lcmd=$(cat "$launch_log")
    settings_file="$spool/.claude/settings.local.json"
    assert_not_contains "$lcmd" "--disable-slash-commands" "claude spawn ($name) omits --disable-slash-commands"
    jq -e '[.. | strings | select(contains("fm-claude-skill-hook.sh"))] | length == 0' "$settings_file" >/dev/null ||
      fail "claude spawn ($name) registers no skill hook"
    [ ! -e "$shome/data/$name/skill-picker" ] || fail "claude spawn ($name) creates no picker state"
  else
    local lcmd omp_yml
    lcmd=$(cat "$launch_log")
    omp_yml="$shome/state/$name.omp-fallback.yml"
    if [ "$expect" = "on" ]; then
      assert_contains "$lcmd" "omp-zero-ctx-skill-picker.ts" "opted-in omp spawn ($name) loads omp-zero-ctx-skill-picker.ts"
      # The picker runs in the worktree, so it is given the absolute config directory
      grep -Eq -- "FM_CONFIG_OVERRIDE=['\\\\]*/" "$launch_log" ||
        fail "opted-in omp spawn ($name) passes a relative config directory to the picker: $(grep -o -- 'FM_CONFIG_OVERRIDE=.\{0,80\}' "$launch_log" | head -n 1)"
      jq -e '.skills.manualSkills == ["*"] and .skills.enableSkillCommands == true' "$omp_yml" >/dev/null || fail "opted-in omp spawn sets skills.manualSkills in fallback yml"
    else
      assert_not_contains "$lcmd" "omp-zero-ctx-skill-picker.ts" "default omp spawn omits omp-zero-ctx-skill-picker.ts"
      jq -e '.skills == null' "$omp_yml" >/dev/null || fail "default omp spawn leaves skills config untouched"
    fi
  fi
}

spawn_toggle_case claude-off claude off
spawn_toggle_case claude-on claude on off
spawn_toggle_case omp-off omp off
spawn_toggle_case omp-on omp on
# A relative FM_CONFIG_OVERRIDE, and a home path that holds shell pattern characters
SPAWN_RELATIVE_CONFIG=1 spawn_toggle_case omp-relcfg omp on
SPAWN_DIR_SUFFIX='[1]' spawn_toggle_case omp-glob omp on
# A raw launch command keeps its documented __CLAUDESETTINGS__ value placeholder, toggle or not
spawn_toggle_case claude-raw-off claude off raw "claude --settings=__CLAUDESETTINGS__ go"
spawn_toggle_case claude-raw-on claude on raw "claude --settings=__CLAUDESETTINGS__ go"
# The --omp-no-helpers posture makes no secondary-model request, so it is not opted in
spawn_toggle_case omp-no-helpers omp on off --omp-no-helpers
pass "C5 disposable bin/fm-spawn.sh opts in canonical omp workers only: Claude, raw, and --omp-no-helpers launches stay unchanged"

# A relaunch removes stale picker hooks from kept Claude settings, also where a worker command
# shares their hook entry, and keeps the worker commands. The relaunch fixture
# owns its own temp root and cleanup, so the case runs as its own script.
KEPT_CASE="$TMP_ROOT/kept-settings-case.sh"
cat >"$KEPT_CASE" <<'SH'
#!/usr/bin/env bash
set -u
# shellcheck source=tests/fm-control-relaunch-helpers.sh
. "$TEST_ROOT/tests/fm-control-relaunch-helpers.sh"
# shellcheck source=tests/fm-control-relaunch-slot-helpers.sh
. "$TEST_ROOT/tests/fm-control-relaunch-slot-helpers.sh"
id=adoptpicker
make_adopt_case adopt-picker "$id" src
settings="$ADOPT_DIR/wt/.claude/settings.local.json"
mkdir -p "$ADOPT_DIR/home/config"
: >"$ADOPT_DIR/home/config/zero-context-skills"
out=$(run_adopt_control "$ADOPT_DIR" "$id") || fail "the first relaunch failed: $out"
jq -e '[.. | strings | select(contains("fm-claude-skill-hook.sh"))] | length == 0' "$settings" >/dev/null ||
  fail "a Claude worker relaunch wrote picker hooks: $(cat "$settings")"
# Settings an earlier opted-in launch of this task left behind, with worker hooks in the same entries
stale="FM_SKILL_PICKER_SESSION_ID='$id' '$TEST_ROOT/bin/fm-claude-skill-hook.sh'"
edited=$(jq -c --arg stale "$stale" '.hooks.UserPromptSubmit[0].hooks += [{type: "command", command: ($stale + " --event submit")}, {type: "command", command: "worker-submit-hook"}]
  | .hooks.SessionStart = [{matcher: "compact", hooks: [{type: "command", command: ($stale + " --event compact")}, {type: "command", command: "worker-compact-hook"}]}]' "$settings")
printf '%s\n' "$edited" >"$settings"
out=$(run_adopt_control "$ADOPT_DIR" "$id") || fail "the relaunch over stale picker hooks failed: $out"
jq -e '([.. | objects | select(has("command")) | .command | select(contains("fm-claude-skill-hook.sh"))] | length == 0)
  and ([.hooks.UserPromptSubmit[].hooks[].command | select(. == "worker-submit-hook")] | length == 1)
  and ([.hooks.SessionStart[] | select(.matcher == "compact") | .hooks[].command] == ["worker-compact-hook"])
  and ([.hooks.UserPromptSubmit[].hooks[].command | select(contains("fm-busy-event.sh"))] | length == 1)' "$settings" >/dev/null ||
  fail "the relaunch kept a stale picker hook or lost a worker hook: $(cat "$settings")"
printf 'KEPT_SETTINGS_CASE_OK\n'
SH
if kept_case_out=$(TEST_ROOT="$ROOT" bash "$KEPT_CASE" 2>&1) && [ "$(printf '%s\n' "$kept_case_out" | tail -n 1)" = KEPT_SETTINGS_CASE_OK ]; then
  pass "a Claude relaunch writes no picker hooks and strips stale ones from mixed kept UserPromptSubmit and compact SessionStart entries, keeping worker hooks"
else
  fail "kept settings relaunch case failed: $kept_case_out"
fi

printf '# all fm-skill-turn-adapters tests passed\n'
