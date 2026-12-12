#!/usr/bin/env bash
# The per-task dispatch record bin/fm-dispatch-resolve.sh writes for fm-spawn.sh,
# driven against a local HTTP provider, without paid calls.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_MODEL_CATALOG_DIR
TMP_ROOT=$(fm_test_tmproot fm-dispatch-task-record)
server='' denied=''
trap '[ -z "$denied" ] || chmod 700 "$denied"; [ -z "$server" ] || kill "$server" 2>/dev/null; fm_test_cleanup' EXIT
HOME_DIR="$TMP_ROOT/home"
FAKEBIN=$(fm_fakebin "$TMP_ROOT")
mkdir -p "$HOME_DIR/config" "$HOME_DIR/data"
printf '%s\n' '# Projects' '- firstmate [no-mistakes] - Supervisor' '- vernant [no-mistakes] - Vernant' '- pager - Pager' '- orion-private - Synthetic privacy case' > "$HOME_DIR/data/projects.md"
RULES="$HOME_DIR/config/crew-dispatch.json"
BRIEF="$TMP_ROOT/brief.md"
SETTINGS="$TMP_ROOT/settings.json"
CALLS="$TMP_ROOT/calls.jsonl"
QUOTA="$TMP_ROOT/quota.json"
POOL="$TMP_ROOT/pool.json"
HEADERS="$TMP_ROOT/headers.jsonl"
export QUOTA_AXI_FIXTURE="$QUOTA" POOL QUOTA_AXI_CALLS="$TMP_ROOT/quota-calls"
cat > "$RULES" <<'JSON'
{"rules":[
 {"when":"Only when the captain expressly requires Claude for this task, or executing inside Claude Code is intrinsic.","use":{"harness":"claude","model":"claude-sonnet-5-5[1m]","effort":"high"}},
 {"when":"Ship task in the Vernant project that needs design.","use":{"harness":"claude","model":"opus","effort":"high"}},
 {"when":"Non-Vernant ship task that is well understood.","use":[{"harness":"claude","model":"claude-sonnet-5-5[1m]","effort":"high"},{"harness":"omp","model":"openai-codex/gpt-6.1-sol","effort":"high","provider":"codex"}]},
 {"when":"Trivial mechanical edit.","use":[{"harness":"claude","model":"claude-haiku-5-5","effort":"max"},{"harness":"omp","model":"openai-codex/gpt-6-luna","effort":"low","provider":"codex"},{"harness":"claude","model":"claude-sonnet-5-5[1m]","effort":"high"}]}
],"default":{"harness":"claude","model":"claude-sonnet-5-5[1m]","effort":"high"}}
JSON
cp "$RULES" "$TMP_ROOT/base-rules.json"
printf '%s\n' '# Task' "## Captain's intent" 'Fix a bounded bug with a known cause.' '## Firstmate spec' 'Use the existing implementation.' > "$BRIEF"
cat > "$QUOTA" <<'JSON'
{"schemaVersion":5,"providers":[{"provider":"claude","quotaSemantics":{"status":"known","effectiveAvailability":[{"scope":"all_models","status":"known","effectivePercentRemaining":80,"runway":{"status":"through_reset"},"selection":{"spendPriority":0.8}}]}}]}
JSON
printf '%s\n' '{"reports":[]}' > "$POOL"
cat > "$FAKEBIN/quota-axi" <<'SH'
#!/usr/bin/env bash
# Records each call; FAKE_QUOTA_* knobs simulate versions, delays, and failures.
[ -z "${QUOTA_AXI_CALLS:-}" ] || printf '%s\n' "$*" >> "$QUOTA_AXI_CALLS"
case "$1" in
  --version) [ "${FAKE_QUOTA_VERSION_FAIL:-0}" = 1 ] && exit 1; printf '%s\n' "${FAKE_QUOTA_VERSION:-0.1.51}" ;;
  --json)
    [ "${FAKE_QUOTA_DELAY:-0}" = 0 ] || sleep "$FAKE_QUOTA_DELAY"
    [ "${FAKE_QUOTA_FAIL:-0}" = 1 ] && exit 1
    cat "$QUOTA_AXI_FIXTURE" ;;
  *) exit 2 ;;
esac
SH
cat > "$FAKEBIN/omp" <<'SH'
#!/usr/bin/env bash
case "$1" in
  usage) cat "$POOL" ;;
  models) printf '%s\n' '{"models":[{"selector":"anthropic/claude-haiku-5-5"}]}' ;;
  *) exit 2 ;;
esac
SH
chmod +x "$FAKEBIN/quota-axi" "$FAKEBIN/omp"
cat > "$TMP_ROOT/provider.mjs" <<'JS'
import http from 'node:http';
import { createHash } from 'node:crypto';
import { readFileSync, writeFileSync, appendFileSync, copyFileSync } from 'node:fs';
const [settingsPath, callsPath, portPath, headersPath] = process.argv.slice(2);
// patch deep-merges into the answer envelope; a null value deletes the key.
const merge = (target, patch) => {
  for (const [k, v] of Object.entries(patch)) {
    if (v === null) delete target[k];
    else if (v && typeof v === 'object' && !Array.isArray(v) && target[k] && typeof target[k] === 'object') merge(target[k], v);
    else target[k] = v;
  }
  return target;
};
const server = http.createServer(async (req, res) => {
  res.on('error', () => {});
  let body = ''; for await (const chunk of req) body += chunk;
  const request = JSON.parse(body), settings = JSON.parse(readFileSync(settingsPath, 'utf8'));
  appendFileSync(callsPath, JSON.stringify(request) + '\n');
  appendFileSync(callsPath + '.sha256', createHash('sha256').update(body).digest('hex') + '\n');
  appendFileSync(headersPath, JSON.stringify(req.headers) + '\n');
  if (settings.mutate) copyFileSync(settings.mutate[0], settings.mutate[1]);
  if (settings.delay) await new Promise(resolve => setTimeout(resolve, settings.delay));
  if (settings.drop) { req.socket.destroy(); return; }
  if (settings.http && (!settings.http_if || request.questions[settings.http_if])) { res.writeHead(settings.http); res.end(settings.body ?? 'private-error-sentinel'); return; }
  if (settings.raw !== undefined) { res.setHeader('content-type', 'application/json'); res.end(settings.raw); return; }
  const answers = {};
  for (const [id, q] of Object.entries(request.questions)) {
    if (q.type === 'choice') {
      const selected = settings[id] ?? 'fast';
      answers[id] = { type: 'choice', choice: selected, confidence: settings[`${id}_confidence`] ?? settings.confidence ?? 0.95,
        probabilities: settings[`${id}_probabilities`] ?? Object.fromEntries(Object.keys(q.criteria).map(k => [k, k === selected ? 1 : 0])) };
    } else if (q.type === 'score') {
      const score = settings[id] ?? 0;
      answers[id] = { type: 'score', score, confidence: 0.95,
        probabilities: Object.fromEntries(q.criteria.map((_, i) => [i, i === Math.round(score) ? 1 : 0])),
        legend: Object.fromEntries(q.criteria.map((s, i) => [i, s])) };
    } else {
      const rule = /^judgment_r([0-9]+)$/.exec(id);
      const selected = settings.rule ?? 'rule_3';
      answers[id] = { type: 'noul', noul: rule
        ? (settings.rule_probabilities?.[`rule_${rule[1]}`] ?? (`rule_${rule[1]}` === selected ? settings.rule_confidence ?? settings.confidence ?? 1 : 0))
        : settings[id] ?? 0 };
    }
  }
  const response = { model: 'jev-1.13.0', answers, usage: { input_tokens: 100, output_tokens: 20 } };
  if (settings.patch) merge(response, settings.patch);
  res.setHeader('content-type', 'application/json');
  res.setHeader('x-typesafe-request-id', 'synthetic-resolution-id');
  res.end(JSON.stringify(response));
});
server.listen(0, '127.0.0.1', () => writeFileSync(portPath, String(server.address().port)));
JS
printf '%s\n' '{}' > "$SETTINGS"
node "$TMP_ROOT/provider.mjs" "$SETTINGS" "$CALLS" "$TMP_ROOT/port" "$HEADERS" &
server=$!
fm_test_wait_until --while-alive "$server" --progress-file "$TMP_ROOT/port" -- test -f "$TMP_ROOT/port" || fail 'local provider did not start'
FM_TYPESAFE_TEST_ENDPOINT="http://127.0.0.1:$(cat "$TMP_ROOT/port")"
export FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT
structure_rules() {
  jq 'if type == "object" and (.rules | type) == "array" and (.judgments | type) != "object" then
    .judgments = (reduce range(0; (.rules | length)) as $i ({};
      .["r\($i+1)"] = {type:"noul", instructions:"Does task exhibit property \($i+1)?",
        criteria:{"true":"The named property is present.","false":"The named property is absent."}})) |
    .rules |= to_entries | .rules |= map(.value + {match: ({projects:["firstmate","vernant","pager","orion-private"]} + (.value.match // {}) + {all:["r\(.key+1)"]})})
    else . end' "$1" > "$TMP_ROOT/structured.json" && cp "$TMP_ROOT/structured.json" "$1"
}
structure_rules "$RULES"
cp "$RULES" "$TMP_ROOT/structured-rules.json"
# Writes the fixture brief, bound to the firstmate home clone, at <target>.
bind_brief_to() {  # <target>
  mkdir -p "$(dirname "$1")"
  node -e 'const fs=require("fs"); const [source,target,location]=process.argv.slice(1); fs.writeFileSync(target,"FIRSTMATE_DISPATCH: "+JSON.stringify({project_path:location})+"\n"+fs.readFileSync(source,"utf8"))' "$BRIEF" "$1" "$HOME_DIR"
}
resolve() {  # <key> <brief> [flags...]
  local key=$1 brief=$2
  shift 2
  OUT=$(PATH="$FAKEBIN:$PATH" FM_HOME="$HOME_DIR" TYPESAFE_API_KEY="$key" FM_MODEL_PICKER_SHADOW=0 \
    bash "$ROOT/bin/fm-dispatch-resolve.sh" "$@" "$brief" 2> "$TMP_ROOT/error")
  CODE=$?
}

test_task_record_follows_every_exit_zero_outcome() {
  local brief="$HOME_DIR/data/pager-fix/brief.md" record="$HOME_DIR/data/pager-fix/dispatch-resolution.json"
  bind_brief_to "$brief"
  printf '%s\n' '{}' > "$SETTINGS"
  resolve synthetic-key "$brief"
  expect_code 0 "$CODE" "a clear resolve exits 0: $(cat "$TMP_ROOT/error")"
  assert_contains "$OUT" '  status: clear' 'the task brief resolves clear'
  assert_contains "$OUT" "  profile: --harness 'claude' --model 'claude-sonnet-5-5[1m]' --effort 'high'" 'the clear profile is printed'
  assert_equals '{"task":"pager-fix","status":"clear","profile":{"harness":"claude","model":"claude-sonnet-5-5[1m]","effort":"high"}}' \
    "$(jq -c . "$record")" 'a clear run records the task, status, and the printed profile'

  jq '.rules[2].min_confidence=0.99' "$TMP_ROOT/structured-rules.json" > "$RULES"
  printf '%s\n' '{"rule_probabilities":{"rule_1":0,"rule_2":0,"rule_3":0.8,"rule_4":0.2}}' > "$SETTINGS"
  resolve synthetic-key "$brief"
  printf '%s\n' '{}' > "$SETTINGS"
  assert_contains "$OUT" '  status: ambiguous' 'a missed floor is ambiguous'
  assert_equals 'ambiguous null' "$(jq -r '"\(.status) \(.profile)"' "$record")" \
    'a later non-clear run replaces the clear selection, so the manual intake is not bound to it'
  cp "$TMP_ROOT/structured-rules.json" "$RULES"

  resolve '' "$brief"
  assert_contains "$(cat "$TMP_ROOT/error")" 'dispatch-resolve: off (' 'the keyless run is off'
  assert_equals 'off null' "$(jq -r '"\(.status) \(.profile)"' "$record")" 'an off run records off so fm-spawn accepts the manual intake'

  rm -f "$RULES"
  resolve synthetic-key "$brief"
  assert_equals 'escalate null' "$(jq -r '"\(.status) \(.profile)"' "$record")" 'a no-rules run records its escalation'

  printf '{"broken":\n' > "$RULES"
  resolve synthetic-key "$brief"
  expect_code 2 "$CODE" 'malformed rules exit 2'
  assert_absent "$record" 'a configuration error leaves no task record to act on'
  cp "$TMP_ROOT/structured-rules.json" "$RULES"
  pass 'task record: every exit-0 outcome records its decision for data/<id>/brief.md, and exit 2 records none'
}

test_digest_mode_leaves_the_record_alone() {
  local brief="$HOME_DIR/data/digest-fix/brief.md" record="$HOME_DIR/data/digest-fix/dispatch-resolution.json"
  bind_brief_to "$brief"
  resolve synthetic-key "$brief"
  assert_equals clear "$(jq -r .status "$record")" 'the fixture resolves clear first'
  resolve '' "$brief" --print-request-digest
  expect_code 0 "$CODE" "digest mode exits 0: $(cat "$TMP_ROOT/error")"
  [[ "$OUT" =~ ^[a-f0-9]{64}$ ]] || fail "expected just a SHA-256 digest on stdout: $OUT"
  assert_equals clear "$(jq -r .status "$record")" 'a digest-only run is not a resolution and keeps the recorded decision'
  pass 'task record: --print-request-digest neither removes nor writes the record'
}

test_record_location_follows_the_configured_data_root() {
  local override="$TMP_ROOT/custom-records" outside="$TMP_ROOT/data/pager-fix/brief.md" plain="$TMP_ROOT/plain-brief.md"
  bind_brief_to "$override/pager-fix/brief.md"
  bind_brief_to "$outside"
  bind_brief_to "$plain"
  cp "$HOME_DIR/data/projects.md" "$override/projects.md"
  FM_DATA_OVERRIDE=$override resolve synthetic-key "$override/pager-fix/brief.md"
  assert_equals 'pager-fix clear claude' \
    "$(jq -r '"\(.task) \(.status) \(.profile.harness)"' "$override/pager-fix/dispatch-resolution.json")" \
    'a brief under FM_DATA_OVERRIDE records its decision beside it'
  resolve synthetic-key "$outside"
  assert_contains "$OUT" '  status: clear' 'the outside brief still resolves'
  assert_absent "$TMP_ROOT/data/pager-fix/dispatch-resolution.json" 'a data/<id>/ directory outside the configured data root writes no task record'
  resolve synthetic-key "$plain"
  assert_absent "$TMP_ROOT/dispatch-resolution.json" 'a brief outside data/<id>/ writes no task record'
  pass 'task record: the configured data root, including FM_DATA_OVERRIDE, decides where the record goes'
}

test_task_record_follows_every_exit_zero_outcome
test_digest_mode_leaves_the_record_alone
test_record_location_follows_the_configured_data_root
