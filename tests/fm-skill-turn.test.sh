#!/usr/bin/env bash
# Portable core & resilience verification suite for Firstmate's zero-context per-turn skill picker:
#   - C2 compiled index narrow-root symlink discovery, cache invalidation, & R2-F4 near-miss notices
#   - C4 privacy withholding (absent, prompt, prior-turn, R2-F1a candidate-desc, R2-F1b mandatory,
#        unreadable fail-closed), fresh 503 & R2-F1c timeout -> OpenRouter fallback, dual outage,
#        narrow-root & delivery-time SHA-256 tamper refusal inside selectTurn, compaction reset,
#        post-advance replay, all 4 conflict fields, Claude 9,500-char budget & overflow compaction,
#        shortlist pivot reservation, and atomic lock under slow concurrent calls
set -eu

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=tests/fm-skill-turn-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-skill-turn-helpers.sh"

command -v node >/dev/null 2>&1 || { printf 'skip: node not found\n'; exit 0; }
command -v jq >/dev/null 2>&1 || { printf 'skip: jq not found\n'; exit 0; }
command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 not found\n'; exit 0; }

fm_skill_turn_init_fixtures fm-skill-turn

idx_count=$(jq -r '.skill_count' <<<"$idx_json")
ref_count=$(jq -r '.refused_count' <<<"$idx_json")
if [ "$idx_count" -eq 9 ] && [ "$ref_count" -eq 2 ]; then
  pass "C2/C4 indexer discovers all 9 authorized skills (incl. legit symlink) and refuses both out-of-root SKILL.md links"
else
  fail "indexer expected 9 skills & 2 refused, got skills=$idx_count refused=$ref_count"
fi

# Cache hit & mtime invalidation check
idx_hit=$(node "$ROOT/bin/fm-skill-index.mjs" build \
  --workspace "$REPO_DIR" \
  --root "repo_agents=$AUTH_REPO_SKILLS" \
  --root "user_skills=$AUTH_USER_SKILLS" \
  --only-roots \
  --cache "$CACHE_FILE" \
  --json | jq -r '.cache_hit')
if [ "$idx_hit" = "true" ]; then
  pass "C2 index cache hits on unchanged roots"
else
  fail "index cache did not hit"
fi

# ---------------------------------------------------------------------------
# 3. C4 Full Resilience Suite via real bin/fm-skill-turn.mjs + mock HTTP servers
# ---------------------------------------------------------------------------
RES_RUNNER="$TMP_ROOT/run_resilience.mjs"
cat >"$RES_RUNNER" <<'JS'
import assert from 'node:assert/strict';
import { execFile } from 'node:child_process';
import { createHash } from 'node:crypto';
import fs from 'node:fs';
import http from 'node:http';
import path from 'node:path';
import { promisify } from 'node:util';

const execFileAsync = promisify(execFile);
const ROOT = process.env.TEST_ROOT;
const TMP = process.env.TEST_TMP;
const REPO = path.join(TMP, 'repo');
const AUTH_REPO = path.join(REPO, '.agents/skills');
const AUTH_USER = path.join(TMP, 'user_skills');
const HOME_DIR = path.join(TMP, 'home');
const STATE_DIR = path.join(TMP, 'state');
const CAP_DIR = path.join(TMP, 'captures');
const TURN_BIN = path.join(ROOT, 'bin/fm-skill-turn.mjs');
fs.mkdirSync(CAP_DIR, { recursive: true });

let tsMode = '503';       // 'ok' | '503' | 'hang'
let orMode = 'ok';        // 'ok' | '503'
let orDelayMs = 20;
let scoreOverride = {};   // skillName -> noul score
let hitOrder = [];
let sentBodies = [];
const pendingSockets = new Set();

const server = http.createServer((req, res) => {
  pendingSockets.add(res);
  res.on('close', () => pendingSockets.delete(res));
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    sentBodies.push(body);
    if (req.url === '/ts') {
      hitOrder.push('ts');
      if (tsMode === 'hang') return; // Deliberately never answer (timeout test R2-F1c!)
      if (tsMode === '503') {
        res.writeHead(503, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: 'typesafe down' }));
        return;
      }
      const parsed = JSON.parse(body);
      const answers = {};
      for (const k of Object.keys(parsed.questions)) {
        const nm = k.replace(/^fits::/, '');
        answers[k] = { type: 'noul', noul: scoreOverride[nm] ?? 0.05 };
      }
      res.writeHead(200, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ model: '~typesafe/jev-latest', answers, usage: { input_tokens: 250, output_tokens: 8 } }));
    } else if (req.url === '/or') {
      hitOrder.push('or');
      if (orMode === '503') {
        res.writeHead(503, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ error: 'openrouter down' }));
        return;
      }
      const parsed = JSON.parse(body);
      const answers = {};
      for (const k of Object.keys(parsed.questions)) {
        const nm = k.replace(/^fits::/, '');
        answers[k] = { type: 'noul', noul: scoreOverride[nm] ?? 0.05 };
      }
      setTimeout(() => { // fixed-wait: pacing - the fake provider answers after orDelayMs to force contention; nothing here decides pass/fail
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ model: '~typesafe/jev-latest', answers, usage: { input_tokens: 260, output_tokens: 8 } }));
      }, orDelayMs);
    }
  });
});

await new Promise((r) => server.listen(0, '127.0.0.1', r));
const port = server.address().port;

function seamEnv(extraEnv = {}) {
  return {
    ...process.env,
    FM_TEST_SEAM: '1',
    FM_TYPESAFE_TEST_ENDPOINT: `http://127.0.0.1:${port}/ts`,
    FM_OPENROUTER_TEST_ENDPOINT: `http://127.0.0.1:${port}/or`,
    FM_SKILL_CALL_TIMEOUT_MS: '350',
    ...extraEnv,
  };
}

async function runTurn(args, inputObj, extraEnv = {}, allowNonZero = false, cacheFile = null) {
  const fullArgs = [
    TURN_BIN, ...args,
    '--fm-home', HOME_DIR,
    '--state-dir', STATE_DIR,
    '--root', `repo_agents=${AUTH_REPO}`,
    '--root', `user_skills=${AUTH_USER}`,
    '--only-roots',
    ...(cacheFile ? ['--cache', cacheFile] : ['--no-cache']),
  ];
  return await new Promise((resolve, reject) => {
    const child = execFile(process.execPath, fullArgs, { env: seamEnv(extraEnv), maxBuffer: 16 * 1024 * 1024 }, (err, stdout, stderr) => {
      if (err) {
        if (!allowNonZero) return reject(new Error(`runTurn failed (${err.code}): ${stderr || stdout}`));
        return resolve({ code: err.code, json: stdout ? JSON.parse(stdout) : null, stderr });
      }
      resolve({ code: 0, json: JSON.parse(stdout) });
    });
    child.stdin.end(JSON.stringify(inputObj));
  });
}

const sel = (session, turn, ws = REPO, harness = 'claude') => [
  'select', '--session-id', session, ...(turn ? ['--turn-id', turn] : []), '--workspace', ws, '--harness', harness,
];

// Saves the context a real turn delivered, for the shell-side R2-F2 wire-leak check.
function capture(label, json) {
  fs.writeFileSync(path.join(CAP_DIR, `${label}.json`), JSON.stringify({
    rendered_context: json.rendered_context,
    delivered: json.deliveries.filter((d) => d.mode === 'inline').map((d) => d.name),
  }));
}

// Picker state contract: <state-dir>/skill-picker-sessions/s_<sha256 hex of the session id>.{json,lock.d}
const SESSIONS_DIR = path.join(STATE_DIR, 'skill-picker-sessions');
const sessionStem = (session) => `s_${createHash('sha256').update(session, 'utf8').digest('hex')}`;
const sessionFile = (session) => path.join(SESSIONS_DIR, `${sessionStem(session)}.json`);
const scanLeftovers = () => fs.readdirSync(SESSIONS_DIR).filter((n) => n.startsWith('never-send-scan'));

try {
  // 1. Absent policy -> normal fresh TypeSafe 503 -> OpenRouter ordered fallback
  scoreOverride = { 'project-management': 0.91 };
  hitOrder = [];
  const r1 = await runTurn(sel('s1', 't1'), { prompt: 'Create and initialize a new Firstmate project' });
  assert.equal(r1.json.status, 'picked', `r1 unexpected status: ${JSON.stringify(r1.json)}`);
  assert.equal(r1.json.provider, 'openrouter');
  assert.ok(hitOrder[0] === 'ts' && hitOrder.includes('or'), `expected ts then or, got ${JSON.stringify(hitOrder)}`);
  assert.equal(r1.json.deliveries[0].mode, 'inline');
  capture('picked-inline', r1.json);

  // 2. Turn 2 continuation -> mode=continue; Compact -> Turn 3 re-inlines!
  const r2 = await runTurn(sel('s1', 't2'), { prompt: 'Continue setting up that project' });
  assert.equal(r2.json.deliveries[0].mode, 'continue');
  capture('picked-continue', r2.json);
  const compOut = JSON.parse((await execFileAsync(process.execPath, [TURN_BIN, 'compact', '--session-id', 's1', '--state-dir', STATE_DIR])).stdout);
  assert.equal(compOut.reset, true);
  assert.equal(compOut.compaction_epoch, 1);
  const r3 = await runTurn(sel('s1', 't3'), { prompt: 'Finish initializing that project' });
  assert.equal(r3.json.deliveries[0].mode, 'inline');

  // 3. R2-F1c: Fresh TypeSafe non-responding TIMEOUT -> ordered OpenRouter fallback
  tsMode = 'hang';
  hitOrder = [];
  const rTimeout = await runTurn(sel('s-to', 'to1'), { prompt: 'Create a Firstmate project' });
  assert.equal(rTimeout.json.status, 'picked', `rTimeout unexpected: ${JSON.stringify(rTimeout.json)}`);
  assert.equal(rTimeout.json.provider, 'openrouter');
  assert.ok(hitOrder[0] === 'ts' && hitOrder.includes('or'), `expected ts then or, got ${JSON.stringify(hitOrder)}`);
  tsMode = '503';

  // 4. R2-F4: Borderline mandatory near-miss emits observable <mandatory-skill-candidate> notice
  scoreOverride = { 'project-management': 0.32 };
  const rNear = await runTurn(sel('s-near', 'n1'), { prompt: 'Create a Firstmate project' });
  assert.equal(rNear.json.active_skills.length, 0);
  assert.equal(rNear.json.near_miss_mandatory.length, 1);
  assert.equal(rNear.json.near_miss_mandatory[0].name, 'project-management');
  assert.ok(rNear.json.rendered_context.includes('<mandatory-skill-candidate name="project-management"'));
  capture('near-miss', rNear.json);

  // 4b. Every skill at or above threshold is delivered: four optional skills, none dropped
  scoreOverride = { tdd: 0.9, 'quokka-one': 0.9, 'quokka-two': 0.9, 'quokka-three': 0.9 };
  const rMulti = await runTurn(sel('s-multi', 'm1'), { prompt: 'Run the quokka release routine with tdd' });
  assert.deepEqual([...rMulti.json.active_skills].sort(), ['quokka-one', 'quokka-three', 'quokka-two', 'tdd']);
  capture('four-optional', rMulti.json);
  scoreOverride = { 'project-management': 0.91 };

  // 4c. A result larger than one pipe buffer arrives complete
  const rBig = await runTurn(sel('s-big', 'b1', REPO, 'omp'), { prompt: '/big-skill' });
  assert.ok(rBig.json.injected_bytes > 150000, `big result too small: ${rBig.json.injected_bytes}`);
  assert.ok(rBig.json.rendered_context.includes('BIG_SKILL_TAIL_MARKER'));

  // 5. Privacy gate: prompt match (mandatory wake), prior-turn match (mandatory wake),
  //    R2-F1a candidate-description-only match, R2-F1b mandatory non-wake preserved, AND unreadable policy
  const policyPath = path.join(HOME_DIR, 'config', 'dispatch-never-send');
  fs.writeFileSync(policyPath, 'SECRET_CLIENT_X\nDESC_SECRET_TOKEN_9912\nZQPRIVATE9\n');

  // The scratch copy of the request text is owner-only while the shared scanner reads it
  const wrapDir = path.join(TMP, 'jq-observer');
  const scanLog = path.join(TMP, 'scan-observed.log');
  fs.mkdirSync(wrapDir, { recursive: true });
  fs.writeFileSync(path.join(wrapDir, 'jq'), [
    '#!/usr/bin/env bash',
    'ls -ld "$SCAN_STATE"/never-send-scan.* "$SCAN_STATE"/never-send-scan.*/* >>"$SCAN_LOG" 2>/dev/null',
    'exec "$TEST_REAL_JQ" "$@"',
    '',
  ].join('\n'), { mode: 0o755 });
  fs.chmodSync(STATE_DIR, 0o755);

  hitOrder = [];
  const pPrompt = await runTurn(sel('s-priv', 'p1'), { prompt: 'stale: worker SECRET_CLIENT_X is stuck' }, {
    PATH: `${wrapDir}:${process.env.PATH}`, SCAN_STATE: SESSIONS_DIR, SCAN_LOG: scanLog,
  });
  assert.equal(pPrompt.json.status, 'degraded_privacy');
  assert.ok(pPrompt.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.equal(hitOrder.length, 0);
  const observed = fs.readFileSync(scanLog, 'utf8').trim().split('\n');
  assert.ok(observed.some((l) => l.startsWith('-rw-------')), `no scratch file observed: ${observed.join(' | ')}`);
  assert.ok(observed.every((l) => /^(drwx------|-rw-------)/.test(l)), `scratch not owner-only: ${observed.join(' | ')}`);
  assert.deepEqual(scanLeftovers(), []);
  // F14: the degraded banner names the mandatory procedures it did not load
  assert.ok(pPrompt.json.rendered_context.includes('project-management'), pPrompt.json.rendered_context);
  assert.ok(pPrompt.json.rendered_context.includes('secondmate-provisioning'));
  capture('degraded-privacy', pPrompt.json);

  // Prior-turn-only secret (benign prompt on t2, secret only in prior_turns!)
  const pPrior = await runTurn(sel('s-priv', 'p2'), { prompt: 'stale: inspect again' });
  assert.equal(pPrior.json.status, 'degraded_privacy');
  assert.ok(pPrior.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.equal(hitOrder.length, 0);

  // R2-F1a: Candidate-description-only secret (prompt & prior turns are 100% benign!)
  const pDesc = await runTurn(sel('s-priv-desc', 'pd1'), { prompt: 'Run billing reconciliation workflow' });
  assert.equal(pDesc.json.status, 'degraded_privacy');
  assert.equal(hitOrder.length, 0);

  // R2-F1b: Privacy-path non-wake mandatory skill preserved
  const pNonWake = await runTurn(sel('s-priv-nw', 'pnw1'), { prompt: 'Initialize a new Firstmate project SECRET_CLIENT_X' });
  assert.equal(pNonWake.json.status, 'degraded_privacy');
  assert.ok(pNonWake.json.active_skills.includes('project-management'));
  assert.equal(hitOrder.length, 0);

  // F14: a withheld turn with no lexical candidate still degrades and names every mandatory procedure
  const pEmpty = await runTurn(sel('s-priv-empty', 'pe1'), { prompt: 'zzqx ZQPRIVATE9' });
  assert.equal(pEmpty.json.status, 'degraded_privacy', JSON.stringify(pEmpty.json));
  assert.equal(pEmpty.json.active_skills.length, 0);
  for (const nm of ['project-management', 'secondmate-provisioning', 'stuck-crewmate-recovery']) {
    assert.ok(pEmpty.json.rendered_context.includes(nm), `banner omits ${nm}`);
  }
  assert.equal(hitOrder.length, 0);

  // Unreadable policy file -> fail-closed 0 outbound bytes + mandatory preserved
  const badCfgDir = path.join(TMP, 'bad_cfg');
  fs.mkdirSync(badCfgDir, { recursive: true });
  const unrPolicy = path.join(badCfgDir, 'dispatch-never-send');
  fs.writeFileSync(unrPolicy, 'ANY\n');
  fs.chmodSync(unrPolicy, 0o000);
  const pUnr = await runTurn([...sel('s-priv-unr', 'pu1'), '--config-dir', badCfgDir], { prompt: 'stale: worker stuck' });
  fs.chmodSync(unrPolicy, 0o600);
  assert.equal(pUnr.json.status, 'degraded_privacy');
  assert.ok(pUnr.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.equal(hitOrder.length, 0);
  fs.unlinkSync(policyPath);

  // 5b. Marked regions: markers without the directive withhold; with it the region is removed from
  //     the current request, from later prior turns, and from persisted state; bad markers withhold.
  const MARK = 'MARKED_PRIVATE_DETAIL_771';
  const marked = (text) => `Create a Firstmate project\n<!-- dispatch-never-send:start -->\n${text}\n<!-- dispatch-never-send:end -->\nplease`;
  hitOrder = [];
  const mNoDirective = await runTurn(sel('s-mark-none', 'mn1'), { prompt: marked(MARK) });
  assert.equal(mNoDirective.json.status, 'degraded_privacy');
  assert.equal(hitOrder.length, 0);

  fs.writeFileSync(policyPath, '# dispatch-never-send marked-sections\n');
  sentBodies = [];
  const m1 = await runTurn(sel('s-mark', 'mk1'), { prompt: marked(MARK) });
  assert.equal(m1.json.status, 'picked', JSON.stringify(m1.json));
  assert.ok(m1.json.active_skills.includes('project-management'));
  const m2 = await runTurn(sel('s-mark', 'mk2'), { prompt: 'Continue setting up that project', assistant_summary: marked(`${MARK}_SUMMARY`) });
  assert.equal(m2.json.status, 'picked');
  const m3 = await runTurn(sel('s-mark', 'mk3'), { prompt: 'Finish setting up that project' });
  assert.equal(m3.json.status, 'picked');
  assert.ok(sentBodies.length >= 6, `expected provider requests, got ${sentBodies.length}`);
  assert.ok(sentBodies.every((b) => !b.includes(MARK)), 'marked text reached a provider request');
  assert.ok(sentBodies.some((b) => b.includes('Create a Firstmate project')), 'unmarked text was not sent');
  assert.ok(!fs.readFileSync(sessionFile('s-mark'), 'utf8').includes(MARK), 'marked text was persisted');

  for (const [i, bad] of [
    `<!--dispatch-never-send:start-->\n${MARK}\n<!--dispatch-never-send:end-->`,
    `<!-- Dispatch-Never-Send:start -->\n${MARK}\n<!-- dispatch-never-send:end -->`,
    `<!-- dispatch-never-send:start -->\n${MARK}`,
    `<!-- dispatch-never-send:start -->\n<!-- dispatch-never-send:start -->\n${MARK}\n<!-- dispatch-never-send:end -->`,
    `text <!-- dispatch-never-send:start --> ${MARK} <!-- dispatch-never-send:end -->`,
  ].entries()) {
    sentBodies = [];
    const mBad = await runTurn(sel(`s-mark-bad${i}`, 'b1'), { prompt: `Add and initialize a Firstmate project repository\n${bad}` });
    assert.equal(mBad.json.status, 'degraded_privacy', `malformed marker ${i} was not withheld`);
    assert.ok(mBad.json.active_skills.includes('project-management'), `malformed marker ${i} lost the mandatory skill`);
    const mNext = await runTurn(sel(`s-mark-bad${i}`, 'b2'), { prompt: 'Continue setting up that project' });
    assert.equal(mNext.json.status, 'picked', `turn after malformed marker ${i} stayed withheld`);
    assert.ok(sentBodies.length > 0 && sentBodies.every((b) => !b.includes(MARK)), `malformed marker ${i} text was sent`);
  }

  // A prompt is not a brief: text outside a `## Firstmate spec` section is kept and sent with it
  sentBodies = [];
  const mSections = await runTurn(sel('s-mark-sections', 'ms1'), {
    prompt: 'OUTSIDE_BEFORE_SECTION create a Firstmate project\n\n## Firstmate spec\nINSIDE_SPEC_SECTION\n\n## Other notes\nOUTSIDE_AFTER_SECTION',
  });
  assert.equal(mSections.json.status, 'picked', JSON.stringify(mSections.json));
  for (const part of ['OUTSIDE_BEFORE_SECTION', '## Firstmate spec', 'INSIDE_SPEC_SECTION', 'OUTSIDE_AFTER_SECTION']) {
    assert.ok(sentBodies.some((body) => body.includes(part)), `the request lost prompt text: ${part}`);
  }

  // Session state written before this filter existed: a marked region in a stored prior turn is
  // removed before the next request and from the rewritten state; a malformed one withholds
  const legacyState = (session, userText) => fs.writeFileSync(sessionFile(session), JSON.stringify({
    schema_version: 1, active_skills: [], injected_skills: {}, turns_by_id: {}, compaction_epoch: 0,
    prior_turns: [{ user: userText, assistant_summary: `summary\n<!-- dispatch-never-send:start -->\n${MARK}_OLD_SUMMARY\n<!-- dispatch-never-send:end -->`, active_skills: [] }],
  }));
  legacyState('s-legacy', `LEGACY_KEPT_TEXT\n<!-- dispatch-never-send:start -->\n${MARK}_OLD\n<!-- dispatch-never-send:end -->`);
  sentBodies = [];
  const mLegacy = await runTurn(sel('s-legacy', 'lg1'), { prompt: 'Create a Firstmate project' });
  assert.equal(mLegacy.json.status, 'picked', JSON.stringify(mLegacy.json));
  assert.ok(sentBodies.length > 0 && sentBodies.every((body) => !body.includes(MARK)), 'a stored marked region was sent');
  assert.ok(sentBodies.some((body) => body.includes('LEGACY_KEPT_TEXT')), 'the unmarked part of the stored turn was not sent');
  assert.ok(!fs.readFileSync(sessionFile('s-legacy'), 'utf8').includes(MARK), 'a stored marked region stayed in state');

  legacyState('s-legacy-bad', `<!-- dispatch-never-send:start -->${MARK}_OLD<!-- dispatch-never-send:end -->`);
  sentBodies = [];
  hitOrder = [];
  const mLegacyBad = await runTurn(sel('s-legacy-bad', 'lb1'), { prompt: 'Add and initialize a Firstmate project repository' });
  assert.equal(mLegacyBad.json.status, 'degraded_privacy', JSON.stringify(mLegacyBad.json));
  assert.ok(mLegacyBad.json.active_skills.includes('project-management'));
  assert.equal(hitOrder.length, 0);
  assert.ok(!fs.readFileSync(sessionFile('s-legacy-bad'), 'utf8').includes(MARK), 'a malformed stored region stayed in state');
  const mLegacyNext = await runTurn(sel('s-legacy-bad', 'lb2'), { prompt: 'Continue setting up that project' });
  assert.equal(mLegacyNext.json.status, 'picked');
  assert.ok(sentBodies.length > 0 && sentBodies.every((body) => !body.includes(MARK)), 'a malformed stored region was sent later');
  fs.unlinkSync(policyPath);

  // 6. Dual outage (mandatory wake + non-wake preserved) + post-advance replay during outage (0 HTTP)
  orMode = '503';
  hitOrder = [];
  const replay = await runTurn(sel('s1', 't1'), { prompt: 'Create and initialize a new Firstmate project' });
  assert.equal(replay.json.idempotent_replay, true);
  assert.equal(hitOrder.length, 0);

  const dualWake = await runTurn(sel('s-dual1', 'dw1'), { prompt: 'stale: worker unresponsive' });
  assert.equal(dualWake.json.status, 'degraded_outage');
  assert.ok(dualWake.json.active_skills.includes('stuck-crewmate-recovery'));
  assert.ok(dualWake.json.rendered_context.includes('project-management'), 'outage banner omits unloaded mandatory skill');
  capture('degraded-outage', dualWake.json);

  const dualNonWake = await runTurn(sel('s-dual2', 'dnw1'), { prompt: 'Add and initialize a Firstmate project repository' });
  assert.equal(dualNonWake.json.status, 'degraded_outage');
  assert.ok(dualNonWake.json.active_skills.includes('project-management'));
  orMode = 'ok';

  // 7. All 4 conflict fields under reused turn_id
  const cPrompt = await runTurn(sel('s1', 't1'), { prompt: 'MUTATED' }, {}, true);
  const cSummary = await runTurn(sel('s1', 't1'), { prompt: 'Create and initialize a new Firstmate project', assistant_summary: 'DIFF' }, {}, true);
  const cWs = await runTurn(sel('s1', 't1', TMP), { prompt: 'Create and initialize a new Firstmate project' }, {}, true);
  const cHarn = await runTurn(sel('s1', 't1', REPO, 'omp'), { prompt: 'Create and initialize a new Firstmate project' }, {}, true);
  for (const cf of [cPrompt, cSummary, cWs, cHarn]) {
    assert.equal(cf.code, 2);
    assert.equal(cf.json.status, 'conflict');
  }

  // 7b. Replay and conflict hold for the first turn after more than 50 later turns
  const longOriginal = await runTurn(sel('s-long', 'L0'), { prompt: '/tdd first' });
  await Promise.all(Array.from({ length: 52 }, (_, i) => runTurn(sel('s-long', `L${i + 1}`), { prompt: `/tdd later ${i}` })));
  hitOrder = [];
  const longReplay = await runTurn(sel('s-long', 'L0'), { prompt: '/tdd first' });
  assert.equal(longReplay.json.idempotent_replay, true);
  assert.equal(hitOrder.length, 0);
  // Picker state contract: a stored turn holds replay inputs only, and the replay gives the same context
  assert.equal(longReplay.json.rendered_context, longOriginal.json.rendered_context);
  assert.deepEqual(longReplay.json.deliveries, longOriginal.json.deliveries);
  for (const record of Object.values(JSON.parse(fs.readFileSync(sessionFile('s-long'), 'utf8')).turns_by_id)) {
    for (const derived of ['rendered_context', 'deliveries', 'degraded_banner', 'refused']) {
      assert.ok(!JSON.stringify(record).includes(`"${derived}"`), `a stored turn holds ${derived}`);
    }
  }
  const longConflict = await runTurn(sel('s-long', 'L0'), { prompt: '/tdd changed' }, {}, true);
  assert.equal(longConflict.code, 2);

  // 7c. A replay revalidates its skills now: after compaction it re-inlines, after tampering it refuses
  const tddFile = path.join(AUTH_USER, 'tdd/SKILL.md');
  const origTdd = fs.readFileSync(tddFile, 'utf8');
  const rp1 = await runTurn(sel('s-rep', 'rp1'), { prompt: '/tdd one' });
  assert.equal(rp1.json.deliveries[0].mode, 'inline');
  const rp2 = await runTurn(sel('s-rep', 'rp2'), { prompt: '/tdd two' });
  assert.equal(rp2.json.deliveries[0].mode, 'continue');
  await execFileAsync(process.execPath, [TURN_BIN, 'compact', '--session-id', 's-rep', '--state-dir', STATE_DIR]);
  const rp2Replay = await runTurn(sel('s-rep', 'rp2'), { prompt: '/tdd two' });
  assert.equal(rp2Replay.json.idempotent_replay, true);
  assert.equal(rp2Replay.json.deliveries[0].mode, 'inline', 'replay after compaction kept a stale continue stub');
  assert.ok(rp2Replay.json.rendered_context.includes('# Test-Driven Development'));
  assert.equal(rp2Replay.json.compaction_epoch, 1);
  const rp3 = await runTurn(sel('s-rep', 'rp3'), { prompt: '/tdd three' });
  assert.equal(rp3.json.deliveries[0].mode, 'continue');
  fs.writeFileSync(tddFile, origTdd + '\nTAMPERED_AFTER_SELECTION\n');
  const rpTampered = await runTurn(sel('s-rep', 'rp1'), { prompt: '/tdd one' });
  fs.writeFileSync(tddFile, origTdd);
  assert.equal(rpTampered.json.idempotent_replay, true);
  assert.equal(rpTampered.json.status, 'refused_source');
  assert.equal(rpTampered.json.refused[0].reason, 'delivery_content_sha256_changed');
  assert.ok(!rpTampered.json.rendered_context.includes('Test-Driven Development'), 'replay returned a stored body without revalidation');

  // 8. Concurrent duplicate turns + stale-PID lock reclaim + 1500ms slow provider (no artificial timeout!)
  const contend = async (session, turn, count) => {
    hitOrder = [];
    const results = await Promise.all(Array.from({ length: count }, () =>
      runTurn(sel(session, turn), { prompt: 'Create a Firstmate project' }, { FM_SKILL_CALL_TIMEOUT_MS: '5000' })));
    assert.equal(hitOrder.filter((h) => h === 'or').length, 1, `${session}: expected one provider call, got ${JSON.stringify(hitOrder)}`);
    assert.equal(results.filter((r) => r.json.idempotent_replay).length, count - 1, `${session}: expected ${count - 1} replays`);
    return results;
  };
  // A contender that died at any stage (temp file, entering, or holding a ticket, with a whole,
  // empty, or partial record) is cleared at once: no hang, one provider call, the rest replay
  const plantDeadContender = (session) => {
    const lockDir = path.join(SESSIONS_DIR, `${sessionStem(session)}.lock.d`);
    fs.mkdirSync(lockDir, { recursive: true });
    const dead = (n) => `999999-${String(n).repeat(16)}`;
    fs.writeFileSync(path.join(lockDir, `.tmp-${dead(1)}`), '{"pid":9');
    fs.writeFileSync(path.join(lockDir, `.tmp2-${dead(2)}`), '');
    fs.writeFileSync(path.join(lockDir, `entering-${dead(3)}`), JSON.stringify({ pid: 999999, id: dead(3), at: 1 }));
    fs.writeFileSync(path.join(lockDir, `ticket-000000000001-${dead(4)}`), JSON.stringify({ pid: 999999, id: dead(4), seq: 1, at: 1 }));
    fs.writeFileSync(path.join(lockDir, `ticket-000000000002-${dead(5)}`), '');
    return lockDir;
  };
  orDelayMs = 1500;
  plantDeadContender('s-conc');
  await contend('s-conc', 'c1', 5);
  orDelayMs = 20;
  const compactLockDir = plantDeadContender('s-conc-compact');
  await runTurn(sel('s-conc-compact', 'k1'), { prompt: '/tdd' });
  plantDeadContender('s-conc-compact');
  const [compactA, compactB] = await Promise.all([1, 2].map(() =>
    execFileAsync(process.execPath, [TURN_BIN, 'compact', '--session-id', 's-conc-compact', '--state-dir', STATE_DIR])));
  assert.deepEqual([JSON.parse(compactA.stdout).compaction_epoch, JSON.parse(compactB.stdout).compaction_epoch].sort(), [1, 2]);
  assert.deepEqual(fs.readdirSync(compactLockDir), [], 'dead contender files were left in the lock directory');
  for (const lockDir of fs.readdirSync(SESSIONS_DIR).filter((n) => n.endsWith('.lock.d'))) {
    assert.deepEqual(fs.readdirSync(path.join(SESSIONS_DIR, lockDir)), [], `${lockDir} still holds lock files`);
  }

  // 8b. A turn needs the host event's identity: the picker does not invent one
  const noTurnId = await runTurn(sel('s-noid', null), { prompt: '/tdd' }, {}, true);
  assert.equal(noTurnId.code, 1);
  assert.equal(noTurnId.json, null);
  assert.ok(!fs.existsSync(sessionFile('s-noid')));

  // 9. Delivery-time SHA-256 tamper & narrow-root refusal INSIDE selectTurn(), against a real cache file
  const cacheFile = path.join(TMP, 'tamper-cache.json');
  const warm = await runTurn(sel('s-cache', 'w1'), { prompt: '/tdd' }, {}, false, cacheFile);
  assert.equal(warm.json.status, 'explicit_slash');
  const pristineCache = fs.readFileSync(cacheFile, 'utf8');

  // A cached record whose hash does not match the file on disk is refused at delivery
  const stale = JSON.parse(pristineCache);
  stale.skills.find((s) => s.name === 'tdd').content_sha256 = '0'.repeat(64);
  fs.writeFileSync(cacheFile, JSON.stringify(stale));
  const rTamper = await runTurn(sel('s-tamp', 'tm1'), { prompt: '/tdd' }, {}, false, cacheFile);
  assert.equal(rTamper.json.status, 'refused_source', JSON.stringify(rTamper.json));
  assert.equal(rTamper.json.refused[0].reason, 'delivery_content_sha256_changed');

  // A cache that keeps its signature but names a broad root and a docs/SKILL.md target is not trusted
  const docsSkill = fs.realpathSync(path.join(REPO, 'docs/SKILL.md'));
  const broad = JSON.parse(pristineCache);
  broad.authorized_skill_roots = [fs.realpathSync(REPO), fs.realpathSync(TMP)];
  broad.skills.push({
    name: 'sneaky-docs',
    description: 'Points at repo/docs/SKILL.md',
    is_agent_only: false,
    entry_path: path.join(AUTH_USER, 'bad-in-repo/SKILL.md'),
    realpath: docsSkill,
    content_sha256: createHash('sha256').update(fs.readFileSync(docsSkill, 'utf8'), 'utf8').digest('hex'),
  });
  fs.writeFileSync(cacheFile, JSON.stringify(broad));
  const rSneaky = await runTurn(sel('s-sneak', 'sn1'), { prompt: '/sneaky-docs' }, {}, false, cacheFile);
  assert.equal(rSneaky.json.status, 'refused_source', JSON.stringify(rSneaky.json));
  assert.ok(rSneaky.json.refused[0].reason.includes('target_outside_authorized_skill_roots'));
  assert.ok(!rSneaky.json.rendered_context.includes('IN-REPO NON-SKILL-DIR SECRET'));

  // A cached record without a content hash is never delivered
  const hashless = JSON.parse(pristineCache);
  delete hashless.skills.find((s) => s.name === 'tdd').content_sha256;
  fs.writeFileSync(cacheFile, JSON.stringify(hashless));
  const rHashless = await runTurn(sel('s-hashless', 'h1'), { prompt: '/tdd' }, {}, false, cacheFile);
  assert.equal(rHashless.json.status, 'refused_source');
  assert.equal(rHashless.json.refused[0].reason, 'missing_content_sha256');

  // A caller cannot supply its own index
  const rIndexArg = await runTurn([...sel('s-idx', 'i1'), '--index-json', cacheFile], { prompt: '/tdd' }, {}, true);
  assert.equal(rIndexArg.code, 1);
  assert.equal(rIndexArg.json, null);

  // 10. Picker state never shares names with other records of the state directory, and two
  //     session ids never share a file
  const ledger = path.join(STATE_DIR, 'open-loops.json');
  fs.writeFileSync(ledger, '{"operational":"ledger"}\n');
  const rLedger = await runTurn(sel('open-loops', 'ol1'), { prompt: '/tdd' });
  assert.equal(rLedger.json.status, 'explicit_slash');
  await execFileAsync(process.execPath, [TURN_BIN, 'compact', '--session-id', 'open-loops', '--state-dir', STATE_DIR]);
  assert.equal(fs.readFileSync(ledger, 'utf8'), '{"operational":"ledger"}\n', 'the picker wrote over an operational record');
  assert.deepEqual(
    fs.readdirSync(STATE_DIR).filter((n) => n !== 'open-loops.json' && n !== 'skill-picker-sessions'), [],
    'picker files appeared outside skill-picker-sessions'
  );
  const rSlashId = await runTurn(sel('team/a', 'x1'), { prompt: '/tdd one' });
  const rUnderscoreId = await runTurn(sel('team_a', 'x1'), { prompt: '/tdd two' }, {}, true);
  assert.equal(rSlashId.json.status, 'explicit_slash');
  assert.equal(rUnderscoreId.code, 0, 'two session ids shared one state file');
  assert.ok(fs.existsSync(sessionFile('team/a')) && fs.existsSync(sessionFile('team_a')));

  // 11. Any turn id is an ordinary key
  for (const turnId of ['constructor', 'toString', '__proto__']) {
    const first = await runTurn(sel('s-keys', turnId), { prompt: `/tdd ${turnId}` }, {}, true);
    assert.equal(first.code, 0, `first turn ${turnId} was refused`);
    assert.equal(first.json.status, 'explicit_slash');
    assert.equal(first.json.idempotent_replay, false);
    const again = await runTurn(sel('s-keys', turnId), { prompt: `/tdd ${turnId}` });
    assert.equal(again.json.idempotent_replay, true, `turn ${turnId} was not replayed`);
    const changed = await runTurn(sel('s-keys', turnId), { prompt: '/tdd changed' }, {}, true);
    assert.equal(changed.code, 2, `turn ${turnId} conflict was not detected`);
  }

  // 12. The never-send check covers each provider's own request, model included, and a refusal
  //     never falls back to the other provider
  scoreOverride = { 'project-management': 0.91 };
  const tsModelPolicy = path.join(TMP, 'cfg-ts-model');
  const orModelPolicy = path.join(TMP, 'cfg-or-model');
  fs.mkdirSync(tsModelPolicy, { recursive: true });
  fs.mkdirSync(orModelPolicy, { recursive: true });
  fs.writeFileSync(path.join(tsModelPolicy, 'dispatch-never-send'), 'jev-latest\n');
  fs.writeFileSync(path.join(orModelPolicy, 'dispatch-never-send'), '~typesafe/\n');
  hitOrder = [];
  const rTsModel = await runTurn([...sel('s-model-ts', 'mt1'), '--config-dir', tsModelPolicy], { prompt: 'Create a Firstmate project' });
  assert.equal(rTsModel.json.status, 'degraded_privacy', JSON.stringify(rTsModel.json));
  assert.deepEqual(hitOrder, [], 'a request with a never-send model value was sent');
  const rOrModel = await runTurn([...sel('s-model-or', 'mo1'), '--config-dir', orModelPolicy], { prompt: 'Create a Firstmate project' });
  assert.equal(rOrModel.json.status, 'degraded_privacy', JSON.stringify(rOrModel.json));
  assert.ok(hitOrder.length > 0 && hitOrder.every((h) => h === 'ts'), `the fallback request was sent: ${JSON.stringify(hitOrder)}`);

  // 13. Without --config-dir the CLI reads the never-send list of FM_CONFIG_OVERRIDE
  hitOrder = [];
  const rEnvConfig = await runTurn(sel('s-env-config', 'ec1'), { prompt: 'Create a Firstmate project' }, { FM_CONFIG_OVERRIDE: tsModelPolicy });
  assert.equal(rEnvConfig.json.status, 'degraded_privacy', JSON.stringify(rEnvConfig.json));
  assert.deepEqual(hitOrder, []);

  // 14. The summary that arrives with a follow-up is the answer to the preceding turn and is in
  //     the request that classifies the follow-up
  await runTurn(sel('s-sum', 'su1'), { prompt: 'Create a Firstmate project' });
  sentBodies = [];
  const rSum = await runTurn(sel('s-sum', 'su2'), { prompt: 'do that', assistant_summary: 'SUMMARY_OF_THE_PRECEDING_ANSWER' });
  assert.equal(rSum.json.status, 'picked');
  const sumRequest = JSON.parse(sentBodies.at(-1));
  assert.deepEqual(
    sumRequest.state.recent_conversation.map((t) => [t.user, t.assistant_summary]),
    [['Create a Firstmate project', 'SUMMARY_OF_THE_PRECEDING_ANSWER']]
  );
  sentBodies = [];
  await runTurn(sel('s-sum', 'su3'), { prompt: 'and again', assistant_summary: 'SECOND_ANSWER' });
  assert.deepEqual(
    JSON.parse(sentBodies.at(-1)).state.recent_conversation.map((t) => [t.user, t.assistant_summary]),
    [['Create a Firstmate project', 'SUMMARY_OF_THE_PRECEDING_ANSWER'], ['do that', 'SECOND_ANSWER']]
  );

  // 15. The degraded notice reports what was delivered: a matched mandatory skill refused at
  //     delivery is named as not loaded
  const staleMandatory = JSON.parse(pristineCache);
  staleMandatory.skills.find((s) => s.name === 'stuck-crewmate-recovery').content_sha256 = '0'.repeat(64);
  fs.writeFileSync(cacheFile, JSON.stringify(staleMandatory));
  orMode = '503';
  const rNotice = await runTurn(sel('s-notice', 'nt1'), { prompt: 'stale: add and initialize a Firstmate project repository' }, {}, false, cacheFile);
  orMode = 'ok';
  assert.deepEqual(rNotice.json.refused.map((r) => r.name), ['stuck-crewmate-recovery']);
  assert.deepEqual(rNotice.json.active_skills, ['project-management']);
  assert.match(rNotice.json.rendered_context, /loaded locally: project-management\./);
  assert.match(rNotice.json.rendered_context, /were not loaded\.[^\n]*stuck-crewmate-recovery/);

  // 16. A skill root that resolves to the workspace itself authorizes nothing
  const broadWs = path.join(TMP, 'broad-ws');
  const emptyDir = path.join(TMP, 'broad-empty');
  fs.mkdirSync(path.join(broadWs, '.claude'), { recursive: true });
  fs.mkdirSync(path.join(broadWs, 'docs'), { recursive: true });
  fs.mkdirSync(emptyDir, { recursive: true });
  fs.writeFileSync(path.join(broadWs, 'docs', 'SKILL.md'), '---\nname: docs\ndescription: Broad root docs.\n---\nBROAD_ROOT_DOCS_BODY\n');
  fs.symlinkSync('../..', path.join(broadWs, '.claude', 'skills'));
  const broadIndex = JSON.parse((await execFileAsync(process.execPath, [
    path.join(ROOT, 'bin/fm-skill-index.mjs'), 'build', '--workspace', broadWs, '--home', emptyDir, '--fm-root', emptyDir,
    '--no-cache', '--json',
  ])).stdout);
  assert.deepEqual(broadIndex.skills.map((s) => s.name), [], 'a broad symlinked root was indexed');
  assert.deepEqual(broadIndex.authorized_skill_roots, []);
  const rBroad = await new Promise((resolve, reject) => {
    const child = execFile(process.execPath, [
      TURN_BIN, 'select', '--session-id', 's-broad', '--turn-id', 'br1', '--workspace', broadWs, '--harness', 'claude',
      '--home', emptyDir, '--fm-root', emptyDir, '--fm-home', HOME_DIR, '--state-dir', STATE_DIR,
      '--no-cache',
    ], { env: seamEnv() }, (err, stdout, stderr) => (err ? reject(new Error(stderr)) : resolve(JSON.parse(stdout))));
    child.stdin.end(JSON.stringify({ prompt: '/docs' }));
  });
  assert.deepEqual(rBroad.active_skills, []);
  assert.ok(!rBroad.rendered_context.includes('BROAD_ROOT_DOCS_BODY'));

  // 16b. A Firstmate home outside the workspace, the user home, and the code root is as broad as
  //      they are: a workspace skill root that resolves to it authorizes none of its children
  const extHome = path.join(TMP, 'ext-fm-home');
  const extWs = path.join(TMP, 'ext-ws');
  fs.mkdirSync(path.join(extHome, 'data'), { recursive: true });
  fs.mkdirSync(path.join(extHome, 'config'), { recursive: true });
  fs.mkdirSync(path.join(extWs, '.claude'), { recursive: true });
  fs.writeFileSync(path.join(extHome, 'data', 'SKILL.md'), '---\nname: data\ndescription: Home data.\n---\nEXTERNAL_HOME_DATA_BODY\n');
  fs.symlinkSync(extHome, path.join(extWs, '.claude', 'skills'));
  const extIndex = JSON.parse((await execFileAsync(process.execPath, [
    path.join(ROOT, 'bin/fm-skill-index.mjs'), 'build', '--workspace', extWs, '--home', emptyDir, '--fm-root', emptyDir,
    '--fm-home', extHome, '--no-cache', '--json',
  ])).stdout);
  assert.deepEqual(extIndex.skills.map((s) => s.name), [], 'a skill root resolving to the Firstmate home was indexed');
  const rExt = await new Promise((resolve, reject) => {
    const child = execFile(process.execPath, [
      TURN_BIN, 'select', '--session-id', 's-ext-home', '--turn-id', 'eh1', '--workspace', extWs, '--harness', 'claude',
      '--home', emptyDir, '--fm-root', emptyDir, '--fm-home', extHome, '--state-dir', STATE_DIR, '--no-cache',
    ], { env: seamEnv() }, (err, stdout, stderr) => (err ? reject(new Error(stderr)) : resolve(JSON.parse(stdout))));
    child.stdin.end(JSON.stringify({ prompt: '/data' }));
  });
  assert.deepEqual(rExt.active_skills, []);
  assert.ok(!rExt.rendered_context.includes('EXTERNAL_HOME_DATA_BODY'));

  // 16c. Operator-owned <config>/skill-roots authorizes symlinks inside ~/.agents/skills that
  //      resolve into a narrow real directory, while rejecting populated relative paths, populated
  //      broad directories, symlinked path components, and symlinked skill-roots files, and
  //      invalidating the cache on any byte edit to config/skill-roots.
  const cfgFmHome = path.join(TMP, 'cfg-roots-fm-home');
  const cfgUserHome = path.join(TMP, 'cfg-roots-user-home');
  const cfgWs = path.join(TMP, 'cfg-roots-ws');
  const canonicalRepoSkills = path.join(TMP, 'canonical-skills-repo', 'skills');
  const relativePopulatedSkills = path.join(TMP, 'relative-populated-skills');
  const relativeFromCwd = path.relative(process.cwd(), relativePopulatedSkills);
  assert.ok(!path.isAbsolute(relativeFromCwd), `expected relative path from cwd, got ${relativeFromCwd}`);
  const symlinkHopParent = path.join(TMP, 'canonical-hop-link');
  const outsideTarget = path.join(TMP, 'outside-untrusted-skills');
  const cfgCache = path.join(TMP, 'cfg-roots-index.v1.json');
  fs.mkdirSync(path.join(cfgFmHome, 'config'), { recursive: true });
  fs.mkdirSync(path.join(cfgUserHome, '.agents', 'skills'), { recursive: true });
  fs.mkdirSync(cfgWs, { recursive: true });
  fs.mkdirSync(path.join(canonicalRepoSkills, 'eval-design'), { recursive: true });
  fs.mkdirSync(path.join(relativePopulatedSkills, 'rel-skill'), { recursive: true });
  fs.mkdirSync(path.join(cfgUserHome, 'home-broad-skill'), { recursive: true });
  fs.mkdirSync(path.join(cfgWs, 'ws-broad-skill'), { recursive: true });
  fs.mkdirSync(path.join(cfgFmHome, 'fmhome-broad-skill'), { recursive: true });
  fs.mkdirSync(path.join(outsideTarget, 'sneaky-skill'), { recursive: true });
  fs.writeFileSync(
    path.join(canonicalRepoSkills, 'eval-design', 'SKILL.md'),
    '---\nname: eval-design\ndescription: Calibrate evaluation suites red and green.\n---\nCANONICAL_EVAL_DESIGN_BODY\n'
  );
  fs.writeFileSync(
    path.join(relativePopulatedSkills, 'rel-skill', 'SKILL.md'),
    '---\nname: rel-skill\ndescription: Populated relative root must be rejected.\n---\nREL_SKILL_BODY\n'
  );
  fs.writeFileSync(
    path.join(cfgUserHome, 'home-broad-skill', 'SKILL.md'),
    '---\nname: home-broad-skill\ndescription: Populated broad user-home child must be rejected.\n---\nHOME_BROAD_BODY\n'
  );
  fs.writeFileSync(
    path.join(cfgWs, 'ws-broad-skill', 'SKILL.md'),
    '---\nname: ws-broad-skill\ndescription: Populated broad workspace child must be rejected.\n---\nWS_BROAD_BODY\n'
  );
  fs.writeFileSync(
    path.join(cfgFmHome, 'fmhome-broad-skill', 'SKILL.md'),
    '---\nname: fmhome-broad-skill\ndescription: Populated broad fmHome child must be rejected.\n---\nFMHOME_BROAD_BODY\n'
  );
  fs.writeFileSync(
    path.join(outsideTarget, 'sneaky-skill', 'SKILL.md'),
    '---\nname: sneaky-skill\ndescription: Untrusted skill via symlinked ancestor.\n---\nSNEAKY_SKILL_BODY\n'
  );
  fs.symlinkSync(outsideTarget, symlinkHopParent);
  fs.symlinkSync(
    path.join(canonicalRepoSkills, 'eval-design'),
    path.join(cfgUserHome, '.agents', 'skills', 'eval-design')
  );
  fs.symlinkSync(
    path.join(outsideTarget, 'sneaky-skill'),
    path.join(cfgUserHome, '.agents', 'skills', 'sneaky-skill')
  );

  // Valid narrow root passes, while populated relative, populated broad, and symlinked-component entries fail closed
  const cfgSkillRootsFile = path.join(cfgFmHome, 'config', 'skill-roots');
  fs.writeFileSync(
    cfgSkillRootsFile,
    [
      '# Canonical methodology skills checkout',
      '',
      canonicalRepoSkills,
      relativeFromCwd,
      cfgUserHome,
      cfgWs,
      cfgFmHome,
      symlinkHopParent,
    ].join('\n') + '\n'
  );
  const cfgIdxAllowed = JSON.parse((await execFileAsync(process.execPath, [
    path.join(ROOT, 'bin/fm-skill-index.mjs'), 'build',
    '--workspace', cfgWs, '--home', cfgUserHome, '--fm-root', emptyDir, '--fm-home', cfgFmHome,
    '--cache', cfgCache, '--json',
  ])).stdout);
  assert.equal(cfgIdxAllowed.cache_hit, false);
  assert.deepEqual(cfgIdxAllowed.skills.map((s) => s.name), ['eval-design']);
  assert.equal(cfgIdxAllowed.skills[0].first_catalog, 'user_agents');

  // Unchanged second build hits cache; appending a comment or changing raw non-UTF-8 bytes invalidates cache
  const cfgIdxCached = JSON.parse((await execFileAsync(process.execPath, [
    path.join(ROOT, 'bin/fm-skill-index.mjs'), 'build',
    '--workspace', cfgWs, '--home', cfgUserHome, '--fm-root', emptyDir, '--fm-home', cfgFmHome,
    '--cache', cfgCache, '--json',
  ])).stdout);
  assert.equal(cfgIdxCached.cache_hit, true);
  fs.appendFileSync(cfgSkillRootsFile, Buffer.from([0x23, 0x20, 0xff, 0x0a]));
  const cfgIdxByteEdit1 = JSON.parse((await execFileAsync(process.execPath, [
    path.join(ROOT, 'bin/fm-skill-index.mjs'), 'build',
    '--workspace', cfgWs, '--home', cfgUserHome, '--fm-root', emptyDir, '--fm-home', cfgFmHome,
    '--cache', cfgCache, '--json',
  ])).stdout);
  assert.equal(cfgIdxByteEdit1.cache_hit, false);
  const currentRootsBuf = fs.readFileSync(cfgSkillRootsFile);
  currentRootsBuf[currentRootsBuf.length - 2] = 0xfe;
  fs.writeFileSync(cfgSkillRootsFile, currentRootsBuf);
  const cfgIdxByteEdit2 = JSON.parse((await execFileAsync(process.execPath, [
    path.join(ROOT, 'bin/fm-skill-index.mjs'), 'build',
    '--workspace', cfgWs, '--home', cfgUserHome, '--fm-root', emptyDir, '--fm-home', cfgFmHome,
    '--cache', cfgCache, '--json',
  ])).stdout);
  assert.equal(cfgIdxByteEdit2.cache_hit, false);
  assert.deepEqual(cfgIdxByteEdit2.skills.map((s) => s.name), ['eval-design']);

  const rCfgTurn = await new Promise((resolve, reject) => {
    const child = execFile(process.execPath, [
      TURN_BIN, 'select', '--session-id', 's-cfg-roots', '--turn-id', 'cr1',
      '--workspace', cfgWs, '--harness', 'claude',
      '--home', cfgUserHome, '--fm-root', emptyDir, '--fm-home', cfgFmHome,
      '--state-dir', STATE_DIR, '--cache', cfgCache,
    ], { env: seamEnv() }, (err, stdout, stderr) => (err ? reject(new Error(stderr || stdout)) : resolve(JSON.parse(stdout))));
    child.stdin.end(JSON.stringify({ prompt: '/eval-design' }));
  });
  assert.deepEqual(rCfgTurn.active_skills, ['eval-design']);
  assert.ok(rCfgTurn.rendered_context.includes('CANONICAL_EVAL_DESIGN_BODY'));
  assert.ok(!rCfgTurn.rendered_context.includes('SNEAKY_SKILL_BODY'));

  // Replacing config/skill-roots with a symlink fails closed and invalidates the cached index
  const externalRootsList = path.join(TMP, 'external-roots-list');
  fs.writeFileSync(externalRootsList, `${canonicalRepoSkills}\n`);
  fs.unlinkSync(cfgSkillRootsFile);
  fs.symlinkSync(externalRootsList, cfgSkillRootsFile);
  const cfgIdxSymlinkFile = JSON.parse((await execFileAsync(process.execPath, [
    path.join(ROOT, 'bin/fm-skill-index.mjs'), 'build',
    '--workspace', cfgWs, '--home', cfgUserHome, '--fm-root', emptyDir, '--fm-home', cfgFmHome,
    '--cache', cfgCache, '--json',
  ])).stdout);
  assert.equal(cfgIdxSymlinkFile.cache_hit, false);
  assert.deepEqual(cfgIdxSymlinkFile.skills.map((s) => s.name), [], 'symlinked config/skill-roots must not authorize roots');

  // 17. Alias expansion does not depend on what was tokenized before: "ci/cd" in the last catalog
  //     description does not hide the pipeline skill from the next "ci/cd" query
  const aliasRoot = path.join(TMP, 'alias-skills');
  for (const [name, description] of [['pipeline-ops', 'Pipeline release steps.'], ['zz-runner-notes', 'Notes about ci/cd runners.']]) {
    fs.mkdirSync(path.join(aliasRoot, name), { recursive: true });
    fs.writeFileSync(path.join(aliasRoot, name, 'SKILL.md'), `---\nname: ${name}\ndescription: ${description}\n---\n# ${name}\n`);
  }
  sentBodies = [];
  await new Promise((resolve, reject) => {
    const child = execFile(process.execPath, [
      TURN_BIN, 'select', '--session-id', 's-alias', '--turn-id', 'al1', '--workspace', REPO, '--harness', 'claude',
      '--fm-home', HOME_DIR, '--state-dir', STATE_DIR, '--root', `alias=${aliasRoot}`, '--only-roots', '--no-cache',
    ], { env: seamEnv() }, (err, stdout, stderr) => (err ? reject(new Error(stderr)) : resolve(stdout)));
    child.stdin.end(JSON.stringify({ prompt: 'fix ci/cd' }));
  });
  assert.ok(sentBodies.length > 0, 'the alias query reached no provider');
  assert.ok('fits::pipeline-ops' in JSON.parse(sentBodies.at(-1)).questions, 'the ci/cd alias was not expanded');

  // 18. Runs the picker with its own skill roots, apart from the shared fixture catalog
  const runWithRoots = (args, input) => new Promise((resolve, reject) => {
    const child = execFile(process.execPath, [TURN_BIN, 'select', ...args, '--fm-home', HOME_DIR, '--state-dir', STATE_DIR, '--only-roots', '--no-cache'],
      { env: seamEnv(), maxBuffer: 16 * 1024 * 1024 }, (err, stdout, stderr) => (err ? reject(new Error(stderr || stdout)) : resolve(JSON.parse(stdout))));
    child.stdin.end(JSON.stringify(input));
  });
  const writeSkill = (root, dir, frontmatter, body) => {
    fs.mkdirSync(path.join(root, dir), { recursive: true });
    fs.writeFileSync(path.join(root, dir, 'SKILL.md'), `---\n${frontmatter}\n---\n${body}\n`);
  };
  const buildIndex = async (args) => JSON.parse((await execFileAsync(process.execPath, [
    path.join(ROOT, 'bin/fm-skill-index.mjs'), 'build', ...args, '--home', emptyDir, '--fm-root', emptyDir, '--fm-home', emptyDir, '--no-cache', '--json',
  ])).stdout);

  // 19. Claude keeps at most 10,000 characters of hook context: a body that does not fit is a
  //     read_required pointer, is not recorded as injected, and is offered again next turn
  const bigReal = fs.realpathSync(path.join(AUTH_USER, 'big-skill/SKILL.md'));
  for (const turn of ['cb1', 'cb2']) {
    const rBudget = await runTurn(sel('s-budget', turn), { prompt: `/big-skill ${turn}` });
    assert.equal(rBudget.json.status, 'explicit_slash');
    assert.deepEqual(rBudget.json.deliveries.map((d) => [d.name, d.mode]), [['big-skill', 'read_required']], `${turn}: ${JSON.stringify(rBudget.json.deliveries)}`);
    assert.ok(rBudget.json.rendered_context.length <= 9500, `context is ${rBudget.json.rendered_context.length} characters`);
    assert.ok(rBudget.json.rendered_context.includes(`<active-skill name="big-skill" delivery="read_required" path="${bigReal}">`));
    assert.ok(!rBudget.json.rendered_context.includes('BIG_SKILL_TAIL_MARKER'));
    assert.deepEqual(Object.keys(JSON.parse(fs.readFileSync(sessionFile('s-budget'), 'utf8')).injected_skills), []);
  }
  scoreOverride = { tdd: 0.9, 'big-skill': 0.9 };
  const rMixed = await runTurn(sel('s-budget-mixed', 'bm1'), { prompt: 'tdd with the oversized reference procedure for drain checks' });
  scoreOverride = { 'project-management': 0.91 };
  assert.deepEqual(
    Object.fromEntries(rMixed.json.deliveries.map((d) => [d.name, d.mode])),
    { tdd: 'inline', 'big-skill': 'read_required' }
  );
  assert.ok(rMixed.json.rendered_context.length <= 9500);
  assert.ok(rMixed.json.rendered_context.includes('# Test-Driven Development'));
  assert.deepEqual(Object.keys(JSON.parse(fs.readFileSync(sessionFile('s-budget-mixed'), 'utf8')).injected_skills), ['tdd']);

  // 20. A skill with user-invocable: false is not delivered by name, and a retry of that
  //     refused turn stays refused
  for (const expectReplay of [false, true]) {
    const rNamed = await runTurn(sel('s-not-invocable', 'ni1'), { prompt: '/project-management' });
    assert.equal(rNamed.json.idempotent_replay, expectReplay);
    assert.equal(rNamed.json.status, 'refused_source', JSON.stringify(rNamed.json));
    assert.deepEqual(rNamed.json.refused, [{ name: 'project-management', reason: 'not_user_invocable' }]);
    assert.deepEqual(rNamed.json.active_skills, []);
    assert.ok(!rNamed.json.rendered_context.includes('# Project Management'));
    assert.ok(rNamed.json.rendered_context.startsWith('<skill-picker-notice status="refused" reason="not_user_invocable" names="project-management">'), rNamed.json.rendered_context);
  }

  // 21. A replay checks the entry path the turn selected: a skill link moved to another file
  //     since then is refused, and neither the old nor the new body is delivered
  const swapRoot = path.join(TMP, 'swap-skills');
  writeSkill(swapRoot, '.a', 'name: swap\ndescription: Swap procedure.', 'SWAP_BODY_A');
  writeSkill(swapRoot, '.b', 'name: swap\ndescription: Swap procedure.', 'SWAP_BODY_B');
  fs.mkdirSync(path.join(swapRoot, 'swap'));
  fs.symlinkSync('../.a/SKILL.md', path.join(swapRoot, 'swap', 'SKILL.md'));
  const swapArgs = ['--session-id', 's-swap', '--turn-id', 'sw1', '--workspace', REPO, '--harness', 'omp', '--root', `swap=${swapRoot}`];
  const swapFirst = await runWithRoots(swapArgs, { prompt: '/swap' });
  assert.ok(swapFirst.rendered_context.includes('SWAP_BODY_A'), JSON.stringify(swapFirst));
  fs.unlinkSync(path.join(swapRoot, 'swap', 'SKILL.md'));
  fs.symlinkSync('../.b/SKILL.md', path.join(swapRoot, 'swap', 'SKILL.md'));
  const swapReplay = await runWithRoots(swapArgs, { prompt: '/swap' });
  assert.equal(swapReplay.idempotent_replay, true);
  assert.equal(swapReplay.status, 'refused_source', JSON.stringify(swapReplay));
  assert.match(swapReplay.refused[0].reason, /^delivery_realpath_changed/);
  assert.ok(!/SWAP_BODY_[AB]/.test(swapReplay.rendered_context));

  // 22. The shortlist stays within 18. Active skills keep every slot that fresh matches do not
  //     need, and up to 8 slots are held for fresh matches, so a full session can still pivot.
  const pivotRoot = path.join(TMP, 'pivot-skills');
  const carryNames = Array.from({ length: 20 }, (_, i) => `carry-${String(i + 1).padStart(2, '0')}`);
  for (const name of carryNames) writeSkill(pivotRoot, name, `name: ${name}\ndescription: Zeta routine part.`, `# ${name}`);
  for (let i = 1; i <= 9; i++) writeSkill(pivotRoot, `omega-${i}`, `name: omega-${i}\ndescription: Quasar alignment procedure.`, '# omega');
  const pivotArgs = (turn) => ['--session-id', 's-pivot', '--turn-id', turn, '--workspace', REPO, '--harness', 'omp', '--root', `pivot=${pivotRoot}`];
  const askedIn = (body) => Object.keys(JSON.parse(body).questions).filter((k) => k.startsWith('fits::')).map((k) => k.slice(6));
  scoreOverride = Object.fromEntries(carryNames.map((n) => [n, 0.9]));
  const pivotFirst = await runWithRoots(pivotArgs('pv1'), { prompt: 'run the zeta routine' });
  assert.equal(pivotFirst.active_skills.length, 18);
  sentBodies = [];
  const pivotContinue = await runWithRoots(pivotArgs('pv2'), { prompt: 'ok go on' });
  assert.deepEqual(askedIn(sentBodies.at(-1)).sort(), [...pivotFirst.active_skills].sort(), 'a terse continuation dropped active skills from the shortlist');
  assert.equal(pivotContinue.active_skills.length, 18);
  assert.deepEqual(pivotContinue.deactivated_skills, []);
  sentBodies = [];
  await runWithRoots(pivotArgs('pv3'), { prompt: 'quasar alignment now' });
  scoreOverride = { 'project-management': 0.91 };
  const pivotAsked = askedIn(sentBodies.at(-1));
  assert.equal(pivotAsked.length, 18, `shortlist has ${pivotAsked.length} entries`);
  assert.equal(pivotAsked.filter((n) => n.startsWith('carry-')).length, 10);
  assert.equal(pivotAsked.filter((n) => n.startsWith('omega-')).length, 8);

  // 23. Session ids that differ only by letter case in a base64 form keep separate state, also
  //     on a case-insensitive filesystem
  const rLower = await runTurn(sel('aaa', 'case1'), { prompt: '/tdd lower' });
  const rUpper = await runTurn(sel('aaG', 'case1'), { prompt: '/tdd upper' }, {}, true);
  assert.equal(rLower.json.status, 'explicit_slash');
  assert.equal(rUpper.code, 0, 'two session ids shared one state file');
  const stateNames = fs.readdirSync(SESSIONS_DIR);
  assert.equal(new Set(stateNames.map((n) => n.toLowerCase())).size, stateNames.length, 'state file names differ only by case');

  // 24. Agent-only means user-invocable: false; installer metadata does not make a skill mandatory
  const metaRoot = path.join(TMP, 'meta-skills');
  writeSkill(metaRoot, 'internal-user', 'name: internal-user\ndescription: Internal but user invocable.\nuser-invocable: true\nmetadata:\n  internal: true', '# internal-user');
  writeSkill(metaRoot, 'agent-proc', 'name: agent-proc\ndescription: Agent procedure.\nuser-invocable: false', '# agent-proc');
  const metaIndex = await buildIndex(['--workspace', REPO, '--root', `meta=${metaRoot}`, '--only-roots']);
  assert.deepEqual(metaIndex.skills.map((s) => [s.name, s.is_agent_only]), [['agent-proc', true], ['internal-user', false]]);

  // 25. Symlink-root and ancestor-symlink boundaries are covered in tests/fm-skill-turn-security.test.sh.

  // 26. A replayed degraded turn reports what the replay delivered: a skill refused now is named
  //     as not loaded
  const pmPath = path.join(AUTH_REPO, 'project-management/SKILL.md');
  const pmOriginal = fs.readFileSync(pmPath, 'utf8');
  fs.writeFileSync(pmPath, `${pmOriginal}\nCHANGED_AFTER_THE_TURN\n`);
  const degradedReplay = await runTurn(sel('s-dual2', 'dnw1'), { prompt: 'Add and initialize a Firstmate project repository' });
  fs.writeFileSync(pmPath, pmOriginal);
  assert.equal(degradedReplay.json.idempotent_replay, true);
  assert.deepEqual(degradedReplay.json.refused.map((r) => r.name), ['project-management']);
  assert.ok(!/loaded locally:[^\n]*project-management/.test(degradedReplay.json.rendered_context), degradedReplay.json.rendered_context);
  assert.match(degradedReplay.json.rendered_context, /were not loaded\.[^\n]*project-management/);

  // 27. Claude's whole context stays within 9,500 characters, whatever it holds: many selected
  //     skills under a deep path, near-miss notices, deactivations, and a long degraded notice.
  //     Only a skill whose body is in the context is recorded as injected.
  const deepRoot = path.join(TMP, 'deep-skills', 'd'.repeat(200), 'e'.repeat(200));
  const deepNames = Array.from({ length: 60 }, (_, i) => `deep-procedure-${String(i + 1).padStart(2, '0')}-${'x'.repeat(40)}`);
  for (const name of deepNames) {
    writeSkill(deepRoot, name, `name: ${name}\ndescription: Zebra crossing procedure.\nuser-invocable: false`, `# ${name}\n${'Step text for the body. '.repeat(90)}`);
  }
  const deepArgs = (turn) => ['--session-id', 's-deep', '--turn-id', turn, '--workspace', REPO, '--harness', 'claude', '--root', `deep=${deepRoot}`];
  const assertBounded = (label, result) => {
    const ctx = result.rendered_context;
    assert.ok(ctx.length > 0 && ctx.length <= 9500, `${label}: context is ${ctx.length} characters`);
    for (const tag of ['active-skill', 'active-skills', 'skill-picker-notice', 'deactivated-skills', 'mandatory-skill-candidate']) {
      const opened = ctx.split(new RegExp(`<${tag}[ >]`)).length - 1;
      assert.equal(opened, ctx.split(`</${tag}>`).length - 1, `${label}: <${tag}> is not closed`);
    }
    const inline = result.deliveries.filter((d) => d.mode === 'inline').map((d) => d.name);
    for (const name of inline) assert.ok(ctx.includes(`<active-skill name="${name}" mode="inline">`), `${label}: ${name} is called inline but is not in the context`);
    const state = JSON.parse(fs.readFileSync(sessionFile('s-deep'), 'utf8'));
    for (const name of Object.keys(state.injected_skills)) {
      assert.ok(state.injected_skills[name].turn_id !== result.turn_id || inline.includes(name), `${label}: ${name} is recorded as injected without its body`);
    }
  };
  scoreOverride = Object.fromEntries(deepNames.map((n) => [n, 0.9]));
  const deepPicked = await runWithRoots(deepArgs('dp1'), { prompt: 'zebra crossing procedure' });
  assert.equal(deepPicked.active_skills.length, 18);
  assert.ok(deepPicked.deliveries.some((d) => d.mode === 'read_required'));
  assertBounded('18 selected skills', deepPicked);
  scoreOverride = Object.fromEntries(deepNames.map((n) => [n, 0.3]));
  const deepNearMiss = await runWithRoots(deepArgs('dp2'), { prompt: 'zebra crossing procedure' });
  assert.equal(deepNearMiss.near_miss_mandatory.length, 18);
  assert.equal(deepNearMiss.deactivated_skills.length, 10);
  assert.equal(deepNearMiss.active_skills.length, 8);
  assertBounded('18 near misses and 10 queried deactivations', deepNearMiss);
  scoreOverride = { 'state::pivot_away': 0.9, ...Object.fromEntries(deepNames.map((n) => [n, 0.3])) };
  const deepPivot = await runWithRoots(deepArgs('dp2b'), { prompt: 'unrelated side question' });
  assert.equal(deepPivot.deactivated_skills.length, 8);
  assert.equal(deepPivot.active_skills.length, 0);
  assertBounded('pivot deactivates remaining active mandatory skills', deepPivot);
  orMode = '503';
  const deepDegraded = await runWithRoots(deepArgs('dp3'), { prompt: 'zebra crossing procedure' });
  orMode = 'ok';
  scoreOverride = { 'project-management': 0.91 };
  assert.equal(deepDegraded.status, 'degraded_outage');
  assert.match(deepDegraded.rendered_context, /were not loaded/);
  assertBounded('a degraded turn with 60 mandatory skills', deepDegraded);

  // 28. --force-privacy-degraded is local only: no provider request, and the degraded notice
  //     with the mandatory skills still comes back
  hitOrder = [];
  const forced = await runTurn([...sel('s-forced', 'fp1'), '--force-privacy-degraded', 'brief_extract_failed'], { prompt: '' });
  assert.deepEqual(hitOrder, [], 'a forced local turn reached a provider');
  assert.equal(forced.json.status, 'degraded_privacy');
  assert.equal(forced.json.provider, 'local_degraded');
  assert.match(forced.json.rendered_context, /degraded_privacy: brief_extract_failed/);
  for (const nm of ['project-management', 'secondmate-provisioning', 'stuck-crewmate-recovery']) {
    assert.ok(forced.json.rendered_context.includes(nm), `the forced local notice omits ${nm}`);
  }

  // 29. A fresh match that ranks below every active skill still gets a held slot
  const rankRoot = path.join(TMP, 'rank-skills');
  const rankNames = Array.from({ length: 18 }, (_, i) => `ranked-${String(i + 1).padStart(2, '0')}`);
  for (const name of rankNames) writeSkill(rankRoot, name, `name: ${name}\ndescription: Zeta quasar zeta quasar routine.`, `# ${name}`);
  writeSkill(rankRoot, 'late-pivot', 'name: late-pivot\ndescription: A long description about many other things that mentions quasar once near its end.', '# late');
  const rankArgs = (turn) => ['--session-id', 's-rank', '--turn-id', turn, '--workspace', REPO, '--harness', 'omp', '--root', `rank=${rankRoot}`];
  scoreOverride = Object.fromEntries(rankNames.map((n) => [n, 0.9]));
  const rankFirst = await runWithRoots(rankArgs('rk1'), { prompt: 'zeta routine' });
  assert.deepEqual([...rankFirst.active_skills].sort(), rankNames);
  sentBodies = [];
  await runWithRoots(rankArgs('rk2'), { prompt: 'zeta quasar' });
  scoreOverride = { 'project-management': 0.91 };
  const rankAsked = askedIn(sentBodies.at(-1));
  assert.ok(rankAsked.includes('late-pivot'), `the lower-ranked fresh skill was not shortlisted: ${rankAsked.join(' ')}`);
  assert.equal(rankAsked.length, 18);

  // 30. Extreme Claude overflow manifest and O(1) post-degraded payload scaling are covered in
  //     tests/fm-skill-turn-security.test.sh.

  // 31. An outage is not a pivot: a long continuation keeps the active skill, on the turn and after it
  orMode = '503';
  const keepFirst = await runTurn(sel('s-keep', 'kp1'), { prompt: '/tdd start' });
  assert.deepEqual(keepFirst.json.active_skills, ['tdd']);
  const keepOutage = await runTurn(sel('s-keep', 'kp2'), { prompt: 'Continue implementing the retry helper with tests covering the timeout path described earlier' });
  orMode = 'ok';
  scoreOverride = { 'project-management': 0.91 };
  assert.equal(keepOutage.json.status, 'degraded_outage');
  assert.ok(keepOutage.json.active_skills.includes('tdd'), JSON.stringify(keepOutage.json.active_skills));
  assert.deepEqual(keepOutage.json.deactivated_skills, []);
  assert.ok(!keepOutage.json.rendered_context.includes('<deactivated-skills'));
  assert.ok(JSON.parse(fs.readFileSync(sessionFile('s-keep'), 'utf8')).active_skills.includes('tdd'));

  // 32. A skill delivered inline names the folder it was found in, on every route that carries a body,
  //     so the skill's relative references (references/, scripts/) can be resolved.
  //     Invariant: the delivered text names a folder that holds the skill's own files, the body arrives
  //       verbatim, and a SKILL.md that links to a shared template still gets its own folder, not the template's.
  //     Authority: Claude Code and omp name a skill's base directory when they load it natively; the expected
  //       folder comes from the fixture layout built here, never from the picker's output.
  //     Boundary: the public select output (rendered_context, or the TeamClaude handoff payload file).
  const folderRoot = path.join(TMP, 'folder-skills');
  const folderOf = (name) => path.join(folderRoot, name);
  writeSkill(folderRoot, 'plain-folder', 'name: plain-folder\ndescription: Plain folder procedure.', 'Read references/rule.md first.');
  writeSkill(folderRoot, '.shared-template', 'name: linked-folder\ndescription: Linked folder procedure.', 'Read references/rule.md first.');
  fs.mkdirSync(folderOf('linked-folder'));
  fs.symlinkSync('../.shared-template/SKILL.md', path.join(folderOf('linked-folder'), 'SKILL.md'));
  for (const name of ['plain-folder', 'linked-folder']) {
    fs.mkdirSync(path.join(folderOf(name), 'references'));
    fs.writeFileSync(path.join(folderOf(name), 'references', 'rule.md'), 'RULE\n');
  }
  const namesFolder = (text, dir) => [dir, fs.realpathSync(dir)].some((p) => text.includes(p));
  for (const route of ['claude', 'omp', 'claude-proxy']) {
    for (const name of ['plain-folder', 'linked-folder']) {
      const handoffDir = path.join(TMP, `folder-handoff-${route}-${name}`);
      const picked = await runWithRoots(
        ['--session-id', `s-folder-${route}-${name}`, '--turn-id', 'fd1', '--workspace', REPO, '--harness', route, '--root', `folders=${folderRoot}`,
          ...(route === 'claude-proxy' ? ['--handoff-dir', handoffDir] : [])],
        { prompt: `/${name}` }
      );
      const delivered = route === 'claude-proxy'
        ? fs.readFileSync(path.join(handoffDir, fs.readdirSync(handoffDir).find((n) => /^skill-inject-.*\.txt$/.test(n))), 'utf8')
        : picked.rendered_context;
      const label = `${route} ${name}`;
      assert.deepEqual(picked.deliveries.map((d) => [d.name, d.mode]), [[name, 'inline']], `${label}: ${JSON.stringify(picked.deliveries)}`);
      assert.ok(fs.existsSync(path.join(folderOf(name), 'references', 'rule.md')), `${label}: fixture has the referenced file`);
      assert.ok(delivered.includes(fs.readFileSync(path.join(folderOf(name), 'SKILL.md'), 'utf8')), `${label}: the body arrives verbatim`);
      assert.ok(namesFolder(delivered, folderOf(name)), `${label}: the delivered text does not name the skill's folder\n${delivered}`);
      assert.ok(!namesFolder(delivered, folderOf('.shared-template')), `${label}: the delivered text names the shared template's folder\n${delivered}`);
    }
  }

  // 33. A skill whose body is unchanged but now resolves from a different folder is delivered in full again,
  //     naming the new folder and not the old one.
  const movedRoot = path.join(TMP, 'folder-skills-moved');
  writeSkill(movedRoot, 'plain-folder', 'name: plain-folder\ndescription: Plain folder procedure.', 'Read references/rule.md first.');
  const movedArgs = (turn, root) => ['--session-id', 's-folder-moved', '--turn-id', turn, '--workspace', REPO, '--harness', 'claude', '--root', `folders=${root}`];
  const firstMove = await runWithRoots(movedArgs('mv1', folderRoot), { prompt: '/plain-folder' });
  assert.deepEqual(firstMove.deliveries.map((d) => [d.name, d.mode]), [['plain-folder', 'inline']]);
  const secondMove = await runWithRoots(movedArgs('mv2', movedRoot), { prompt: '/plain-folder' });
  assert.deepEqual(secondMove.deliveries.map((d) => [d.name, d.mode]), [['plain-folder', 'inline']], JSON.stringify(secondMove.deliveries));
  assert.ok(namesFolder(secondMove.rendered_context, path.join(movedRoot, 'plain-folder')), secondMove.rendered_context);
  assert.ok(!namesFolder(secondMove.rendered_context, folderOf('plain-folder')), secondMove.rendered_context);

  // 34. The folder a skill is delivered from must itself be inside an authorized skill root.
  //     Invariant: a folder link that leads outside every root is never named as a base directory, even when
  //       its SKILL.md links back inside one; a folder link into another authorized root still delivers.
  //     Authority: the authorized-skill-root policy that already refuses a SKILL.md resolving outside the roots.
  //     Boundary: the public select output (deliveries and rendered_context).
  const linkRoot = path.join(TMP, 'folder-links');
  const outsideDir = path.join(TMP, 'outside-every-root', 'escaping-folder');
  writeSkill(linkRoot, '.shared-escape', 'name: escaping-folder\ndescription: Escaping folder procedure.', 'Run scripts/go.sh');
  fs.mkdirSync(outsideDir, { recursive: true });
  fs.symlinkSync(path.join(linkRoot, '.shared-escape', 'SKILL.md'), path.join(outsideDir, 'SKILL.md'));
  fs.symlinkSync(outsideDir, path.join(linkRoot, 'escaping-folder'));
  fs.symlinkSync(folderOf('plain-folder'), path.join(linkRoot, 'plain-folder'));
  const linkArgs = (turn) => ['--session-id', `s-folder-link-${turn}`, '--turn-id', turn, '--workspace', REPO, '--harness', 'claude',
    '--root', `links=${linkRoot}`, '--root', `folders=${folderRoot}`];
  const escaping = await runWithRoots(linkArgs('ln1'), { prompt: '/escaping-folder' });
  assert.deepEqual(escaping.deliveries, [], JSON.stringify(escaping.deliveries));
  assert.match(escaping.rendered_context, /escaping-folder[\s\S]*skill_folder_outside_authorized_roots|skill_folder_outside_authorized_roots[\s\S]*escaping-folder/);
  assert.ok(!namesFolder(escaping.rendered_context, outsideDir), escaping.rendered_context);
  const inward = await runWithRoots(linkArgs('ln2'), { prompt: '/plain-folder' });
  assert.deepEqual(inward.deliveries.map((d) => [d.name, d.mode]), [['plain-folder', 'inline']], JSON.stringify(inward.deliveries));
  assert.ok(namesFolder(inward.rendered_context, folderOf('plain-folder')), inward.rendered_context);
  // A link whose target is itself an authorized root is inside the policy too.
  const rootSkillDir = path.join(TMP, 'root-is-skill');
  writeSkill(TMP, 'root-is-skill', 'name: root-skill\ndescription: Root skill procedure.', 'Read references/rule.md first.');
  fs.symlinkSync(rootSkillDir, path.join(linkRoot, 'root-skill'));
  const atRoot = await runWithRoots([...linkArgs('ln3'), '--root', `self=${rootSkillDir}`], { prompt: '/root-skill' });
  assert.deepEqual(atRoot.deliveries.map((d) => [d.name, d.mode]), [['root-skill', 'inline']], atRoot.rendered_context);
  assert.ok(namesFolder(atRoot.rendered_context, rootSkillDir), atRoot.rendered_context);

  assert.deepEqual(scanLeftovers(), []);
  console.log('RESILIENCE_V4_ALL_OK');
} finally {
  for (const s of pendingSockets) try { s.destroy(); } catch {}
  server.close();
}
JS

if grep -q "RESILIENCE_V4_ALL_OK" < <(TEST_ROOT="$ROOT" TEST_TMP="$TMP_ROOT" TEST_REAL_JQ="$(command -v jq)" node "$RES_RUNNER"); then
  pass "C4 full resilience suite passes (privacy incl. R2-F1a/b, marked regions, private scratch, 503 & R2-F1c timeout, dual outage, compaction, replay revalidation, cache tamper/narrow-root, conflicts, dead-contender lock recovery, required turn id, R2-F4 near-miss)"
else
  fail "C4 resilience suite failed"
fi

for capture_file in "$TMP_ROOT"/captures/*.json; do
  capture_delivered=()
  while IFS= read -r capture_name; do
    [ -z "$capture_name" ] || capture_delivered+=("$capture_name")
  done < <(jq -r '.delivered[]' "$capture_file")
  leak_check_context "picker turn $(basename "$capture_file" .json)" "$(jq -r '.rendered_context' "$capture_file")" "user turn" \
    ${capture_delivered[@]+"${capture_delivered[@]}"}
done

# The detector still rejects a real captured request once the catalog is listed in it
LEAK_MUTANT="$TMP_ROOT/leak-real-mutant.json"
jq -n --arg ctx "$(jq -r '.rendered_context' "$TMP_ROOT/captures/picked-inline.json")" \
  --arg listing "$(jq -r '.skills[] | "- \(.name): \(.description)"' "$CATALOG_FILE")" \
  '{system: [], tools: [], messages: [{role: "user", content: ($ctx + "\n" + $listing)}]}' >"$LEAK_MUTANT"
if python3 "$LEAK_DETECTOR" check "$CATALOG_FILE" "$LEAK_MUTANT" project-management >/dev/null; then
  fail "C1 wire-leak detector missed a catalog listing added to a real captured request"
else
  pass "C1 wire-leak detector rejects a real captured request once the catalog is listed in it"
fi


printf '# all fm-skill-turn core tests passed\n'
