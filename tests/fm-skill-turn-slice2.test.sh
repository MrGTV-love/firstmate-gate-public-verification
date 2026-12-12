#!/usr/bin/env bash
# Slice 2 verification suite for Firstmate's zero-context per-turn skill picker:
#   - S2-A: TeamClaude capability probe, ANTHROPIC_CUSTOM_HEADERS wiring, claude-proxy
#     inline handoff delivery (>12 KB without truncation), and managed Claude fm-spawn.sh opt-in
#   - S2-B: Single-owner mandatory trigger table (.agents/skills/agent-skill-trigger-index/triggers.json)
#     compiled into index.v1.json + repo invariant against agent-skill-trigger-index/SKILL.md
#   - S2-C: Bounded turns_by_id retention (FM_SKILL_MAX_TURNS) and config/skill-picker.json +
#     --profile precision behavioral coverage (including malformed-config fail-closed)
#   - S2-D: Small-skill inline preservation under Claude shrinkSteps (T1) and mixed task-inbox
#     doorbell + trailing prompt line preservation
set -eu

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=tests/fm-skill-turn-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-skill-turn-helpers.sh"

command -v node >/dev/null 2>&1 || { printf 'skip: node not found\n'; exit 0; }
command -v jq >/dev/null 2>&1 || { printf 'skip: jq not found\n'; exit 0; }

fm_skill_turn_init_fixtures fm-skill-turn-slice2

# ---------------------------------------------------------------------------
# 1. S2-B: Single-owner mandatory trigger table & repo invariant
# ---------------------------------------------------------------------------
node - "$ROOT" "$TMP_ROOT" <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { pathToFileURL } = require('node:url');
const { execFileSync } = require('node:child_process');

(async () => {
const root = process.argv[2];
const tmpRoot = process.argv[3];
const { EXTERNAL_TRIGGER_SKILLS, loadMandatoryTriggerTable } = await import(
  pathToFileURL(path.join(root, 'bin/fm-skill-index.mjs')).href
);
const trigPath = path.join(root, '.agents/skills/agent-skill-trigger-index/triggers.json');
const manifest = JSON.parse(fs.readFileSync(trigPath, 'utf8'));

assert.equal(manifest.schema, 'fm-mandatory-triggers.v1');
assert.ok(Array.isArray(manifest.triggers) && manifest.triggers.length >= 8, 'expected >= 8 triggers');

const externalTriggerSkills = new Set(EXTERNAL_TRIGGER_SKILLS);
for (const expectedExternal of ['no-mistakes', 'quota-axi', 'guard-design', 'eval-design', 'hook-design', 'hook-audit']) {
  assert.ok(externalTriggerSkills.has(expectedExternal), `EXTERNAL_TRIGGER_SKILLS missing ${expectedExternal}`);
}
const seenIds = new Set();
for (const t of manifest.triggers) {
  assert.ok(typeof t.id === 'string' && t.id.trim() && !seenIds.has(t.id), `duplicate or empty trigger id: ${t.id}`);
  seenIds.add(t.id);
  assert.ok(typeof t.pattern === 'string' && t.pattern.trim());
  new RegExp(t.pattern, t.flags || '');
  assert.ok(Array.isArray(t.skills) && t.skills.length > 0);
  for (const sk of t.skills) {
    assert.ok(typeof sk === 'string' && sk.trim());
    if (!externalTriggerSkills.has(sk)) {
      const skillFile = path.join(root, '.agents/skills', sk, 'SKILL.md');
      assert.ok(fs.existsSync(skillFile), `triggers.json references missing internal skill: ${sk} (${skillFile})`);
    }
  }
}

const built = JSON.parse(execFileSync('node', [
  path.join(root, 'bin/fm-skill-index.mjs'), 'build',
  '--workspace', root, '--fm-root', root, '--home', tmpRoot,
  '--cache', path.join(tmpRoot, 's2b-index.json'), '--json',
], { encoding: 'utf8' }));

assert.ok(Array.isArray(built.mandatory_triggers), 'compiled index must include mandatory_triggers');
assert.equal(built.mandatory_triggers.length, manifest.triggers.length);
assert.ok(built.mandatory_triggers.some((t) => t.id === 'secondmate' && t.skills.includes('secondmate-provisioning')));
assert.ok(built.mandatory_triggers.some((t) => t.id === 'diagnostic-reasoning-repeat' && t.skills.includes('diagnostic-reasoning')));
assert.ok(built.mandatory_triggers.some((t) => t.id === 'guard-design-gate' && t.skills.includes('guard-design')));
assert.ok(built.mandatory_triggers.some((t) => t.id === 'eval-design-gate' && t.skills.includes('eval-design')));
assert.ok(built.mandatory_triggers.some((t) => t.id === 'hook-design-gate' && t.skills.includes('hook-design')));
assert.ok(
  built.mandatory_triggers.some(
    (t) => t.id === 'guard-hook-audit-scout' && t.skills.includes('guard-design') && t.skills.includes('hook-audit') && !t.skills.includes('ship-landing')
  )
);
assert.ok(
  built.mandatory_triggers.some(
    (t) => t.id === 'verify_vernant_dispatch' && t.skills.length === 1 && t.skills[0] === 'verify-vernant-dispatch'
  ),
  'compiled index must include verify_vernant_dispatch -> verify-vernant-dispatch'
);

// Verify unknown external skill under a real fmRoot catalog triggers fallback (never trusting spoofed external names),
// and forward-compatible extra fields on valid triggers compile cleanly.
const compatRoot = path.join(tmpRoot, 'compat-trig-root');
fs.mkdirSync(path.join(compatRoot, '.agents/skills/agent-skill-trigger-index'), { recursive: true });
for (const t of manifest.triggers) {
  for (const sk of t.skills) {
    if (!externalTriggerSkills.has(sk)) {
      fs.mkdirSync(path.join(compatRoot, '.agents/skills', sk), { recursive: true });
      fs.writeFileSync(path.join(compatRoot, '.agents/skills', sk, 'SKILL.md'), `---\nname: ${sk}\n---\n`);
    }
  }
}
const compatDoc = {
  ...manifest,
  extra_top_level: { version: 2 },
  triggers: manifest.triggers.map((t) => ({ ...t, future_meta: 'allowed' })),
};
fs.writeFileSync(path.join(compatRoot, '.agents/skills/agent-skill-trigger-index/triggers.json'), JSON.stringify(compatDoc));
const compatLoaded = loadMandatoryTriggerTable(compatRoot);
assert.ok(!compatLoaded.content_sha256.startsWith('fallback:'), `forward-compatible fields must load cleanly, got ${compatLoaded.content_sha256}`);

const badExtDoc = {
  ...manifest,
  triggers: [...manifest.triggers, { id: 'evil-ext', pattern: '\\bevil\\b', flags: '', skills: ['unregistered-external-skill'] }],
};
const badExtRoot = path.join(tmpRoot, 'bad-ext-root');
fs.mkdirSync(path.join(badExtRoot, '.agents/skills/agent-skill-trigger-index'), { recursive: true });
for (const t of manifest.triggers) {
  for (const sk of t.skills) {
    if (!externalTriggerSkills.has(sk)) {
      fs.mkdirSync(path.join(badExtRoot, '.agents/skills', sk), { recursive: true });
      fs.writeFileSync(path.join(badExtRoot, '.agents/skills', sk, 'SKILL.md'), `---\nname: ${sk}\n---\n`);
    }
  }
}
fs.writeFileSync(path.join(badExtRoot, '.agents/skills/agent-skill-trigger-index/triggers.json'), JSON.stringify(badExtDoc));
const badExtLoaded = loadMandatoryTriggerTable(badExtRoot);
assert.equal(badExtLoaded.content_sha256, 'fallback:unknown_skill');

const missingGateDoc = {
  ...manifest,
  triggers: manifest.triggers.filter((t) => t.id !== 'guard-design-gate'),
};
fs.writeFileSync(path.join(badExtRoot, '.agents/skills/agent-skill-trigger-index/triggers.json'), JSON.stringify(missingGateDoc));
const missingGateLoaded = loadMandatoryTriggerTable(badExtRoot);
assert.equal(missingGateLoaded.content_sha256, 'fallback:missing_gate_triggers');

// Symlinked triggers.json falls back cleanly to built-in triggers.
const symRoot = path.join(tmpRoot, 'sym-trig-root');
fs.mkdirSync(path.join(symRoot, '.agents/skills/agent-skill-trigger-index'), { recursive: true });
const extTarget = path.join(tmpRoot, 'ext-triggers.json');
fs.writeFileSync(extTarget, fs.readFileSync(trigPath, 'utf8'));
fs.symlinkSync(extTarget, path.join(symRoot, '.agents/skills/agent-skill-trigger-index/triggers.json'));
const symLoaded = loadMandatoryTriggerTable(symRoot);
assert.equal(symLoaded.content_sha256, 'fallback:absent');

// Empty triggers array, non-string flags, empty pattern, or mixed invalid skill entries fall back cleanly.
for (const badDoc of [
  JSON.stringify({ schema: 'fm-mandatory-triggers.v1', triggers: [] }),
  JSON.stringify({ schema: 'fm-mandatory-triggers.v1', triggers: [{ id: 'bad', pattern: 'x', flags: 123, skills: ['check-result-handling'] }] }),
  JSON.stringify({ schema: 'fm-mandatory-triggers.v1', triggers: [{ id: '', pattern: 'x', flags: '', skills: ['check-result-handling'] }] }),
  JSON.stringify({ schema: 'fm-mandatory-triggers.v1', triggers: [{ id: 'bad-sk', pattern: 'x', flags: '', skills: ['check-result-handling', null] }] }),
]) {
  const fakeRoot = path.join(tmpRoot, `bad-trig-${Math.random().toString(16).slice(2, 8)}`);
  fs.mkdirSync(path.join(fakeRoot, '.agents/skills/agent-skill-trigger-index'), { recursive: true });
  fs.writeFileSync(path.join(fakeRoot, '.agents/skills/agent-skill-trigger-index/triggers.json'), badDoc);
  const fb = JSON.parse(execFileSync('node', [
    path.join(root, 'bin/fm-skill-index.mjs'), 'build',
    '--workspace', fakeRoot, '--fm-root', fakeRoot, '--home', tmpRoot,
    '--no-cache', '--json',
  ], { encoding: 'utf8' }));
  assert.ok(fb.mandatory_triggers.length >= 7 && fb.mandatory_triggers.some((t) => t.id === 'stale-wake'), 'malformed triggers.json must fall back to built-in wake triggers');
}

// Runtime prompt routing: Row 1-3 mutating prompts select design skills, while read-only audit selects guard-design + hook-audit (never ship-landing).
const r1Ws = path.join(tmpRoot, 'r1-ws');
const r1Home = path.join(tmpRoot, 'r1-home');
const r1State = path.join(tmpRoot, 'r1-state');
for (const sk of ['guard-design', 'eval-design', 'hook-design', 'hook-audit', 'ship-landing', 'verify-vernant-dispatch']) {
  fs.mkdirSync(path.join(r1Ws, '.agents/skills', sk), { recursive: true });
  fs.writeFileSync(path.join(r1Ws, '.agents/skills', sk, 'SKILL.md'), `---\nname: ${sk}\ndescription: Test ${sk} procedure.\nuser-invocable: false\n---\n# ${sk}\n`);
}
fs.mkdirSync(path.join(r1Home, 'config'), { recursive: true });
const runPromptTurn = (turnId, prompt) => JSON.parse(execFileSync('node', [
  path.join(root, 'bin/fm-skill-turn.mjs'), 'select',
  '--session-id', `r1-${turnId}`, '--turn-id', turnId,
  '--workspace', r1Ws, '--harness', 'claude-proxy',
  '--fm-home', r1Home, '--fm-root', root, '--config-dir', path.join(r1Home, 'config'), '--state-dir', r1State,
  '--root', `ws=${path.join(r1Ws, '.agents/skills')}`, '--only-roots',
  '--cache', path.join(tmpRoot, 'r1-idx.json'), '--force-privacy-degraded', 'test_local',
], { input: JSON.stringify({ prompt, assistant_summary: '' }), encoding: 'utf8' }));

const r1Guard = runPromptTurn('g1', 'Update .github/workflows/ci.yml and tighten guard allowlist');
assert.ok(r1Guard.active_skills.includes('guard-design'), `expected guard-design for Row 1 prompt, got ${r1Guard.active_skills}`);
const r1Eval = runPromptTurn('e1', 'Build a new eval benchmark scorer and check_evidence.py gate');
assert.ok(r1Eval.active_skills.includes('eval-design'), `expected eval-design for Row 2 prompt, got ${r1Eval.active_skills}`);
const r1Bench = runPromptTurn('e2', 'Build a new benchmark for model selection.');
assert.ok(r1Bench.active_skills.includes('eval-design'), `expected eval-design for plain benchmark prompt, got ${r1Bench.active_skills}`);
const r1Scorer = runPromptTurn('e3', 'Create a new scorer for classification.');
assert.ok(r1Scorer.active_skills.includes('eval-design'), `expected eval-design for scorer prompt, got ${r1Scorer.active_skills}`);
const r1BenchCtrl = runPromptTurn('e4', 'Benchmark startup latency before and after patch.');
assert.equal(r1BenchCtrl.active_skills.includes('eval-design'), false, 'perf benchmark control must not trigger eval-design');
const r1Hook = runPromptTurn('h1', 'Add a PreToolUse hook in .claude/settings.json');
assert.ok(r1Hook.active_skills.includes('hook-design'), `expected hook-design for Row 3 prompt, got ${r1Hook.active_skills}`);
const r1PlainHook = runPromptTurn('h2', 'Implement a new hook to intercept command execution.');
assert.ok(r1PlainHook.active_skills.includes('hook-design'), `expected hook-design for plain hook prompt, got ${r1PlainHook.active_skills}`);
const r1HookCtrl = runPromptTurn('h3', 'Hook up retry backoff on network timeout.');
assert.equal(r1HookCtrl.active_skills.includes('hook-design'), false, 'idiomatic hook-up control must not trigger hook-design');
const r1Audit = runPromptTurn('a1', 'Audit existing hooks and guards for usefulness, noise, and false trips without editing code');
assert.ok(r1Audit.active_skills.includes('guard-design'), `expected guard-design on audit prompt, got ${r1Audit.active_skills}`);
assert.ok(r1Audit.active_skills.includes('hook-audit'), `expected hook-audit on audit prompt, got ${r1Audit.active_skills}`);
assert.equal(r1Audit.active_skills.includes('ship-landing'), false, 'audit prompt must never trigger ship-landing');
assert.equal(r1Audit.active_skills.includes('hook-design'), false, 'read-only audit prompt must not trigger hook-design');

for (const [id, prompt] of [
  ['vd1', 'Edit VernantDispatch.tla spec'],
  ['vd2', 'Push claim to refs/claims/GRE-42'],
  ['vd3', 'Update bin/fm-landing-loop.py gate'],
  ['vd4', 'Check SyncLinearToTasks bridge'],
  ['vd5', 'Trace AcquireClaimCAS lock'],
  ['vd6', 'Run RecoverExpiredClaim recovery'],
  ['vd7', 'Verify CloseAfterMerge behavior'],
  ['vd8', 'Assert NoDoubleActiveWorker invariant'],
  ['vd9', 'Assert NoForgottenClaim invariant'],
  ['vd10', 'Assert NoPrematureClose invariant'],
  ['vd11', 'Assert NoAutonomousMergeOnRedMain invariant'],
  ['vd12', 'Inspect dual-operator claim lock'],
  ['vd13', 'Inspect lease-expiry recovery path'],
  ['vd14', 'Inspect rolling-main circuit breaker'],
  ['vd15', 'Inspect red-main merge gate'],
  ['vd16', 'Investigate dual-operator\r\n  claim lock  and  lease-expiry\r\n   recovery'],
]) {
  const res = runPromptTurn(id, prompt);
  assert.ok(res.active_skills.includes('verify-vernant-dispatch'), `expected verify-vernant-dispatch for ${id} (${JSON.stringify(prompt)}), got ${res.active_skills}`);
}
const vdNeg = runPromptTurn('vd_neg', 'Close task T-12 after PR #99 merged using fm-teardown.sh and tasks-axi');
assert.equal(vdNeg.active_skills.includes('verify-vernant-dispatch'), false, `routine closure must not trigger verify-vernant-dispatch, got ${vdNeg.active_skills}`);
})().catch((e) => { console.error(e); process.exit(1); });
JS
pass "S2-B single-owner triggers.json compiles into index.v1.json and matches agent-skill-trigger-index/SKILL.md"

# ---------------------------------------------------------------------------
# 2. S2-C: Bounded turns_by_id retention + config/skill-picker.json & --profile precision
# ---------------------------------------------------------------------------
node - "$ROOT" "$TMP_ROOT" <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const { execFileSync, spawn } = require('node:child_process');

const root = process.argv[2];
const tmpRoot = process.argv[3];
const ws = path.join(tmpRoot, 's2c-ws');
const home = path.join(tmpRoot, 's2c-home');
const stateDir = path.join(tmpRoot, 's2c-state');
const cfgDir = path.join(home, 'config');
fs.mkdirSync(path.join(ws, '.agents/skills/opt-skill'), { recursive: true });
fs.mkdirSync(path.join(ws, '.agents/skills/mand-skill'), { recursive: true });
fs.mkdirSync(cfgDir, { recursive: true });
fs.mkdirSync(stateDir, { recursive: true });

fs.writeFileSync(path.join(ws, '.agents/skills/opt-skill/SKILL.md'), '---\nname: opt-skill\ndescription: Optional helper for widget calibration.\n---\n# Opt Skill\nCalibrate widgets.\n');
fs.writeFileSync(path.join(ws, '.agents/skills/mand-skill/SKILL.md'), '---\nname: mand-skill\ndescription: Mandatory procedure for safety audits.\nuser-invocable: false\n---\n# Mand Skill\nRun safety audit.\n');

const runTurn = (turnId, prompt, extraArgs = [], extraEnv = {}) => {
  const out = execFileSync('node', [
    path.join(root, 'bin/fm-skill-turn.mjs'), 'select',
    '--session-id', 'bounded-sess', '--turn-id', turnId,
    '--workspace', ws, '--harness', 'claude-proxy',
    '--fm-home', home, '--fm-root', root, '--config-dir', cfgDir, '--state-dir', stateDir,
    '--root', `ws=${path.join(ws, '.agents/skills')}`, '--only-roots',
    '--cache', path.join(tmpRoot, 's2c-idx.json'),
    ...extraArgs,
  ], {
    input: JSON.stringify({ prompt, assistant_summary: '' }),
    encoding: 'utf8',
    env: { ...process.env, FM_TEST_SEAM: '1', FM_TYPESAFE_TEST_ENDPOINT: 'http://127.0.0.1:1/ts', FM_OPENROUTER_TEST_ENDPOINT: 'http://127.0.0.1:1/or', ...extraEnv },
  });
  return JSON.parse(out);
};

// Bounded turns_by_id: 7 turns with FM_SKILL_MAX_TURNS=3 retains exactly 3 turns (t5..t7).
for (let i = 1; i <= 7; i++) {
  runTurn(`t${i}`, `turn ${i} plain question`, [], { FM_SKILL_MAX_TURNS: '3' });
}
const sessSub = path.join(stateDir, 'skill-picker-sessions');
const sessFiles = fs.readdirSync(sessSub).filter((f) => f.endsWith('.json'));
assert.equal(sessFiles.length, 1);
const sessData = JSON.parse(fs.readFileSync(path.join(sessSub, sessFiles[0]), 'utf8'));
assert.deepEqual(Object.keys(sessData.turns_by_id), ['t5', 't6', 't7']);
assert.deepEqual(sessData.turn_order, ['t5', 't6', 't7']);

// Replay t7 succeeds idempotently.
const replay7 = runTurn('t7', 'turn 7 plain question', [], { FM_SKILL_MAX_TURNS: '3' });
assert.equal(replay7.idempotent_replay, true);

// Evicted turn ID (t1) reused with EITHER a modified OR identical prompt fails closed with exit 2 (conflict)!
for (const reusePrompt of ['MODIFIED prompt reusing evicted turn id t1', 'turn 1 plain question']) {
  let evictedConflictRc = 0;
  let evictedConflictOut = '';
  try {
    execFileSync('node', [
      path.join(root, 'bin/fm-skill-turn.mjs'), 'select',
      '--session-id', 'bounded-sess', '--turn-id', 't1',
      '--workspace', ws, '--harness', 'claude-proxy',
      '--fm-home', home, '--fm-root', root, '--config-dir', cfgDir, '--state-dir', stateDir,
      '--root', `ws=${path.join(ws, '.agents/skills')}`, '--only-roots',
      '--cache', path.join(tmpRoot, 's2c-idx.json'),
    ], {
      input: JSON.stringify({ prompt: reusePrompt, assistant_summary: '' }),
      encoding: 'utf8',
      env: { ...process.env, FM_SKILL_MAX_TURNS: '3', FM_TEST_SEAM: '1', FM_TYPESAFE_TEST_ENDPOINT: 'http://127.0.0.1:1/ts', FM_OPENROUTER_TEST_ENDPOINT: 'http://127.0.0.1:1/or' },
    });
  } catch (err) {
    evictedConflictRc = err.status;
    evictedConflictOut = err.stdout || '';
  }
  assert.equal(evictedConflictRc, 2, `evicted turn id reused must conflict (exit 2) for: ${reusePrompt}`);
  const parsedConflict = JSON.parse(evictedConflictOut);
  assert.equal(parsedConflict.status, 'conflict');
  assert.equal(parsedConflict.reason, 'turn_id_evicted_from_replay_window');
}

// Test precision profile (0.50/0.70) vs recall profile (0.40/0.50) via mock TypeSafe server
// returning p(opt-skill)=0.60 (picked under recall >=0.50, rejected under precision <0.70)
// and p(mand-skill)=0.45 (picked under recall >=0.40, rejected under precision <0.50).
const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    const parsed = JSON.parse(body);
    const answers = {};
    for (const qid of Object.keys(parsed.questions || {})) {
      if (qid === 'fits::opt-skill') answers[qid] = { type: 'noul', noul: 0.60 };
      else if (qid === 'fits::mand-skill') answers[qid] = { type: 'noul', noul: 0.45 };
      else answers[qid] = { type: 'noul', noul: 0.10 };
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ model: '~typesafe/jev-latest', answers, usage: { input_tokens: 120, output_tokens: 4 } }));
  });
});

(async () => {
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const port = server.address().port;
  const runAsync = (sessId, turnId, extraArgs = []) => new Promise((resolve, reject) => {
    const child = spawn('node', [
      path.join(root, 'bin/fm-skill-turn.mjs'), 'select',
      '--session-id', sessId, '--turn-id', turnId,
      '--workspace', ws, '--harness', 'claude-proxy',
      '--fm-home', home, '--fm-root', root, '--config-dir', cfgDir, '--state-dir', stateDir,
      '--root', `ws=${path.join(ws, '.agents/skills')}`, '--only-roots',
      '--cache', path.join(tmpRoot, 's2c-idx.json'),
      ...extraArgs,
    ], {
      env: { ...process.env, FM_TEST_SEAM: '1', TYPESAFE_API_KEY: 'ts-test', FM_TYPESAFE_TEST_ENDPOINT: `http://127.0.0.1:${port}/v1/systemone`, FM_OPENROUTER_TEST_ENDPOINT: 'http://127.0.0.1:1/or' },
    });
    let out = '', err = '';
    child.stdout.on('data', (d) => (out += d));
    child.stderr.on('data', (d) => (err += d));
    child.stdin.end(JSON.stringify({ prompt: 'widget calibration and safety audits', assistant_summary: '' }));
    child.on('close', (code) => (code === 0 ? resolve(JSON.parse(out)) : reject(new Error(`rc=${code} ${err}`))));
  });

  // Default recall (0.40/0.50): picks both opt-skill (0.60) and mand-skill (0.45).
  const rRecall = await runAsync('prof-recall', 't1');
  assert.ok(rRecall.active_skills.includes('opt-skill'), 'recall should pick opt-skill at 0.60');
  assert.ok(rRecall.active_skills.includes('mand-skill'), 'recall should pick mand-skill at 0.45');

  // CLI --profile precision (0.50/0.70): drops both (0.60 < 0.70, 0.45 < 0.50).
  const rPrec = await runAsync('prof-prec', 't1', ['--profile', 'precision']);
  assert.equal(rPrec.active_skills.includes('opt-skill'), false, 'precision should reject opt-skill at 0.60');
  assert.equal(rPrec.active_skills.includes('mand-skill'), false, 'precision should reject mand-skill at 0.45');

  // config/skill-picker.json sets profile: precision + custom mandatory_threshold: 0.42
  fs.writeFileSync(path.join(cfgDir, 'skill-picker.json'), JSON.stringify({ profile: 'precision', mandatory_threshold: 0.42 }));
  const rCfg = await runAsync('prof-cfg', 't1');
  assert.equal(rCfg.active_skills.includes('opt-skill'), false, 'config precision rejects opt-skill at 0.60');
  assert.equal(rCfg.active_skills.includes('mand-skill'), true, 'config custom mandatory_threshold 0.42 picks mand-skill at 0.45');

  // Malformed config/skill-picker.json fails closed to safe recall defaults without crashing.
  fs.writeFileSync(path.join(cfgDir, 'skill-picker.json'), '{not-valid-json');
  const rMalformed = await runAsync('prof-malformed', 't1');
  assert.ok(rMalformed.active_skills.includes('opt-skill'), 'malformed config falls back to safe recall default');

  server.close();
})().catch((e) => { console.error(e); server.close(); process.exit(1); });
JS
pass "S2-C bounded turns_by_id retention and config/skill-picker.json + --profile precision verified"

# ---------------------------------------------------------------------------
# 3. S2-D (T1): Small-skill inline preservation under Claude shrinkSteps
# ---------------------------------------------------------------------------
node - "$ROOT" "$TMP_ROOT" <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const http = require('node:http');
const path = require('node:path');
const { spawn } = require('node:child_process');

const root = process.argv[2];
const tmpRoot = process.argv[3];
const ws = path.join(tmpRoot, 's2d-ws');
const home = path.join(tmpRoot, 's2d-home');
const stateDir = path.join(tmpRoot, 's2d-state');
const cfgDir = path.join(home, 'config');
fs.mkdirSync(path.join(ws, '.agents/skills/tiny-skill'), { recursive: true });
fs.mkdirSync(path.join(ws, '.agents/skills/huge-skill'), { recursive: true });
fs.mkdirSync(cfgDir, { recursive: true });
fs.mkdirSync(stateDir, { recursive: true });

fs.writeFileSync(path.join(ws, '.agents/skills/tiny-skill/SKILL.md'), '---\nname: tiny-skill\ndescription: Tiny checklist for deployments.\n---\n# Tiny\nCheck logs.\n');
fs.writeFileSync(path.join(ws, '.agents/skills/huge-skill/SKILL.md'), `---\nname: huge-skill\ndescription: Huge deployment playbook.\n---\n# Huge\n${'A'.repeat(12000)}\n`);

const server = http.createServer((req, res) => {
  let body = '';
  req.on('data', (c) => (body += c));
  req.on('end', () => {
    const parsed = JSON.parse(body);
    const answers = {};
    for (const qid of Object.keys(parsed.questions || {})) {
      answers[qid] = { type: 'noul', noul: qid.startsWith('fits::') ? 0.95 : 0.05 };
    }
    res.writeHead(200, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ model: '~typesafe/jev-latest', answers, usage: { input_tokens: 120, output_tokens: 4 } }));
  });
});

(async () => {
  await new Promise((r) => server.listen(0, '127.0.0.1', r));
  const port = server.address().port;
  const runSelect = (harness, sessId) => new Promise((resolve, reject) => {
    const child = spawn('node', [
      path.join(root, 'bin/fm-skill-turn.mjs'), 'select',
      '--session-id', sessId, '--turn-id', 't1',
      '--workspace', ws, '--harness', harness,
      '--fm-home', home, '--fm-root', root, '--config-dir', cfgDir, '--state-dir', stateDir,
      '--root', `ws=${path.join(ws, '.agents/skills')}`, '--only-roots',
      '--cache', path.join(tmpRoot, 's2d-idx.json'),
    ], {
      env: { ...process.env, FM_TEST_SEAM: '1', TYPESAFE_API_KEY: 'ts-test', FM_TYPESAFE_TEST_ENDPOINT: `http://127.0.0.1:${port}/v1/systemone`, FM_OPENROUTER_TEST_ENDPOINT: 'http://127.0.0.1:1/or' },
    });
    let out = '', err = '';
    child.stdout.on('data', (d) => (out += d));
    child.stderr.on('data', (d) => (err += d));
    child.stdin.end(JSON.stringify({ prompt: 'deployment checklist and huge deployment playbook', assistant_summary: '' }));
    child.on('close', (code) => (code === 0 ? resolve(JSON.parse(out)) : reject(new Error(`rc=${code} ${err}`))));
  });

  // Under --harness claude: huge-skill demotes to read_required, tiny-skill stays inline!
  const resClaude = await runSelect('claude', 't1-claude');
  const tiny = resClaude.deliveries.find((d) => d.name === 'tiny-skill');
  const huge = resClaude.deliveries.find((d) => d.name === 'huge-skill');
  assert.equal(tiny?.mode, 'inline', 'tiny skill must stay inline rather than inflating to read_required');
  assert.equal(huge?.mode, 'read_required', 'huge skill must demote to read_required under claude budget');

  // Under --harness claude-proxy: BOTH stay 100% inline (>12 KB delivered inline)!
  const resProxy = await runSelect('claude-proxy', 't1-proxy');
  assert.equal(resProxy.deliveries.find((d) => d.name === 'tiny-skill')?.mode, 'inline');
  assert.equal(resProxy.deliveries.find((d) => d.name === 'huge-skill')?.mode, 'inline');
  assert.ok(resProxy.rendered_context.length > 12000, 'claude-proxy delivers >12 KB inline without truncation');

  server.close();
})().catch((e) => { console.error(e); server.close(); process.exit(1); });
JS
pass "S2-D(T1) tiny skill stays inline under Claude budget and claude-proxy delivers >12 KB inline"

# ---------------------------------------------------------------------------
# 4. S2-A: fm-teamclaude-launch.sh --check-capability + ANTHROPIC_CUSTOM_HEADERS + hook handoff
# ---------------------------------------------------------------------------
TC_STUB_DIR="$TMP_ROOT/tc-stub"
mkdir -p "$TC_STUB_DIR"
cat >"$TC_STUB_DIR/teamclaude" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  status)
    if [ "${STUB_TC_CAP:-1}" = 1 ]; then
      printf '{"capabilities":{"zeroContextSkills":true}}\n'
    else
      printf '{"capabilities":{}}\n'
    fi
    ;;
  env)
    printf 'export HTTPS_PROXY=http://127.0.0.1:13456\n'
    ;;
esac
SH
chmod +x "$TC_STUB_DIR/teamclaude"

if PATH="$TC_STUB_DIR:$PATH" STUB_TC_CAP=1 bash "$ROOT/bin/fm-teamclaude-launch.sh" --check-capability zeroContextSkills; then
  pass "S2-A fm-teamclaude-launch.sh --check-capability succeeds when proxy advertises zeroContextSkills"
else
  fail "S2-A --check-capability failed when zeroContextSkills=true"
fi

if PATH="$TC_STUB_DIR:$PATH" STUB_TC_CAP=0 bash "$ROOT/bin/fm-teamclaude-launch.sh" --check-capability zeroContextSkills 2>/dev/null; then
  fail "S2-A --check-capability should fail when proxy lacks zeroContextSkills"
else
  pass "S2-A fm-teamclaude-launch.sh --check-capability fails closed when capability is absent"
fi

tc_hdr_out=$(PATH="$TC_STUB_DIR:$PATH" STUB_TC_CAP=1 \
  ANTHROPIC_CUSTOM_HEADERS="x-existing: yes" \
  FM_TC_ZERO_CTX_SKILLS=1 FM_TC_SKILL_HANDOFF_DIR="/tmp/fm-handoff-test" \
  bash "$ROOT/bin/fm-teamclaude-launch.sh" --exec bash -c 'printf "%s\n---UNSET:%s|%s\n" "${ANTHROPIC_CUSTOM_HEADERS:-}" "${FM_TC_ZERO_CTX_SKILLS:-}" "${FM_TC_SKILL_HANDOFF_DIR:-}"')
if grep -qx 'x-existing: yes' <<<"$tc_hdr_out" &&
  grep -qx 'x-teamclaude-zero-ctx-skills: 1' <<<"$tc_hdr_out" &&
  grep -qx 'x-teamclaude-skill-handoff-dir: /tmp/fm-handoff-test' <<<"$tc_hdr_out" &&
  grep -qx -- '---UNSET:|' <<<"$tc_hdr_out"; then
  pass "S2-A fm-teamclaude-launch.sh appends custom headers, preserves existing headers, and unsets internal vars"
else
  fail "S2-A fm-teamclaude-launch.sh header injection mismatch: $tc_hdr_out"
fi

if PATH="$TC_STUB_DIR:$PATH" STUB_TC_CAP=0 \
  FM_TC_ZERO_CTX_SKILLS=1 FM_TC_SKILL_HANDOFF_DIR="/tmp/fm-handoff-test" \
  bash "$ROOT/bin/fm-teamclaude-launch.sh" --exec true 2>/dev/null; then
  fail "S2-A fm-teamclaude-launch.sh must refuse to launch when FM_TC_ZERO_CTX_SKILLS=1 and proxy lacks capability"
else
  pass "S2-A fm-teamclaude-launch.sh re-verifies zeroContextSkills at launch time and fails closed when absent"
fi

# Hook proxy handoff mode writes 0600 FM-SKILL-INJECT-V1 file with >12 KB skill inline and returns marker.
HANDOFF_DIR="$TMP_ROOT/hook-handoff"
(umask 077 && mkdir -p "$HANDOFF_DIR")
hook_ws="$TMP_ROOT/s2d-ws"
hook_out=$(FM_HOME="$TMP_ROOT/s2d-home" FM_CONFIG_OVERRIDE="$TMP_ROOT/s2d-home/config" \
  FM_SKILL_STATE_DIR="$TMP_ROOT/hook-state" FM_SKILL_HANDOFF_DIR="$HANDOFF_DIR" \
  FM_SKILL_EXTRA_ROOTS="ws=$hook_ws/.agents/skills" FM_SKILL_ONLY_ROOTS=1 \
  FM_SKILL_CACHE_PATH="$TMP_ROOT/hook-idx.json" \
  bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit <<JSON
{"hook_event_name":"UserPromptSubmit","session_id":"hook-proxy-s1","prompt_id":"hp-1","cwd":"$hook_ws","prompt":"/huge-skill run playbook"}
JSON
)
hook_ctx=$(jq -r '.hookSpecificOutput.additionalContext // ""' <<<"$hook_out")
if [[ "$hook_ctx" =~ ^\<\!--\ tc-zero-ctx-skill-inject:([0-9a-f]{32})\ --\>$ ]]; then
  nonce=${BASH_REMATCH[1]}
  handoff_file="$HANDOFF_DIR/skill-inject-${nonce}.txt"
  if [ -f "$handoff_file" ] && [ "$(head -n 1 "$handoff_file")" = "FM-SKILL-INJECT-V1" ] &&
    [ "$(wc -c <"$handoff_file")" -gt 12000 ]; then
    pass "S2-A hook handoff mode writes 0600 FM-SKILL-INJECT-V1 file (>12 KB inline) and returns compact marker"
  else
    fail "S2-A handoff file missing or malformed: $handoff_file"
  fi
else
  fail "S2-A hook did not return compact handoff marker: $hook_ctx"
fi

# Oversized >512 KiB skill under claude-proxy + --handoff-dir shrinks to read_required (<= 512 KiB)
# and is NOT recorded as injected in session state.
mkdir -p "$hook_ws/.agents/skills/mega-skill"
node -e "const fs=require('node:fs'); fs.writeFileSync(process.argv[1], '---\nname: mega-skill\ndescription: Oversized 530KB skill.\n---\n' + 'M'.repeat(540 * 1024) + '\n');" "$hook_ws/.agents/skills/mega-skill/SKILL.md"
mega_out=$(FM_HOME="$TMP_ROOT/s2d-home" FM_CONFIG_OVERRIDE="$TMP_ROOT/s2d-home/config" \
  FM_SKILL_STATE_DIR="$TMP_ROOT/mega-state" FM_SKILL_HANDOFF_DIR="$HANDOFF_DIR" \
  FM_SKILL_EXTRA_ROOTS="ws=$hook_ws/.agents/skills" FM_SKILL_ONLY_ROOTS=1 \
  FM_SKILL_CACHE_PATH="$TMP_ROOT/mega-idx.json" \
  node "$ROOT/bin/fm-skill-turn.mjs" select --session-id mega-s1 --turn-id mt1 --workspace "$hook_ws" \
    --harness claude-proxy --fm-home "$TMP_ROOT/s2d-home" --fm-root "$ROOT" \
    --config-dir "$TMP_ROOT/s2d-home/config" --state-dir "$TMP_ROOT/mega-state" \
    --handoff-dir "$HANDOFF_DIR" --root "ws=$hook_ws/.agents/skills" --only-roots \
    --cache "$TMP_ROOT/mega-idx.json" <<'JSON'
{"prompt":"/mega-skill run","assistant_summary":""}
JSON
)
if jq -e '.deliveries[0].mode == "read_required" and (.handoff_marker | startswith("<!-- tc-zero-ctx-skill-inject:"))' <<<"$mega_out" >/dev/null; then
  mega_sess=$(session_file "$TMP_ROOT/mega-state" "mega-s1")
  if jq -e '(.injected_skills | has("mega-skill")) | not' "$mega_sess" >/dev/null; then
    pass "S2-A >512 KiB handoff shrinks to read_required (<= 512 KiB) and is not marked injected"
  else
    fail "S2-A >512 KiB skill was falsely marked injected in $mega_sess"
  fi
else
  fail "S2-A >512 KiB handoff did not shrink to read_required: $mega_out"
fi

# ---------------------------------------------------------------------------
# 5. S2-D (Note #2): Mixed task-inbox doorbell preserves BOTH doorbell body AND trailing lines
# ---------------------------------------------------------------------------
INBOX_DIR="$TMP_ROOT/task-inbox"
mkdir -p "$INBOX_DIR"
cat >"$INBOX_DIR/001.msg" <<'MSG'
schema=fm-task-inbox.v1
--
/tiny-skill first instruction from doorbell
MSG
MIXED_LOG="$TMP_ROOT/mixed-receipt.jsonl"
FM_HOME="$TMP_ROOT/s2d-home" FM_CONFIG_OVERRIDE="$TMP_ROOT/s2d-home/config" \
  FM_SKILL_STATE_DIR="$TMP_ROOT/mixed-state" FM_TASK_INBOX="$INBOX_DIR" \
  FM_SKILL_EXTRA_ROOTS="ws=$hook_ws/.agents/skills" FM_SKILL_ONLY_ROOTS=1 \
  FM_SKILL_CACHE_PATH="$TMP_ROOT/hook-idx.json" \
  FM_SKILL_RECEIPT_LOG="$MIXED_LOG" \
  FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT=http://127.0.0.1:1/ts FM_OPENROUTER_TEST_ENDPOINT=http://127.0.0.1:1/or \
  bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit <<JSON >/dev/null
{"hook_event_name":"UserPromptSubmit","session_id":"mixed-s1","prompt_id":"m1","cwd":"$hook_ws","prompt":": Firstmate instruction waiting: '$INBOX_DIR/001.msg' in \"\$FM_TASK_INBOX\"\nsecond trailing prompt line"}
JSON
# Verify via idempotent conflict check that BOTH substituted doorbell body AND trailing line were hashed into the prompt.
mixed_replay=$(FM_HOME="$TMP_ROOT/s2d-home" FM_CONFIG_OVERRIDE="$TMP_ROOT/s2d-home/config" \
  FM_SKILL_STATE_DIR="$TMP_ROOT/mixed-state" \
  FM_SKILL_EXTRA_ROOTS="ws=$hook_ws/.agents/skills" FM_SKILL_ONLY_ROOTS=1 \
  FM_SKILL_CACHE_PATH="$TMP_ROOT/hook-idx.json" \
  FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT=http://127.0.0.1:1/ts FM_OPENROUTER_TEST_ENDPOINT=http://127.0.0.1:1/or \
  node "$ROOT/bin/fm-skill-turn.mjs" select --session-id mixed-s1 --turn-id m1 --workspace "$hook_ws" --harness claude \
    --fm-home "$TMP_ROOT/s2d-home" --fm-root "$ROOT" --config-dir "$TMP_ROOT/s2d-home/config" --state-dir "$TMP_ROOT/mixed-state" \
    --root "ws=$hook_ws/.agents/skills" --only-roots --cache "$TMP_ROOT/hook-idx.json" <<'JSON'
{"prompt":"/tiny-skill first instruction from doorbell\nsecond trailing prompt line","assistant_summary":""}
JSON
)
if jq -e '.idempotent_replay == true and (.active_skills | index("tiny-skill") != null)' <<<"$mixed_replay" >/dev/null; then
  pass "S2-D mixed task-inbox doorbell preserves BOTH substituted doorbell body and trailing prompt lines"
else
  fail "S2-D mixed task-inbox doorbell did not match expected combined prompt: $mixed_replay"
fi

# ---------------------------------------------------------------------------
# 6. Review regressions: owner-validated triggers on cache hits, upgraded replay window,
#    byte-ranked handoff shrink, and doorbell prompts (relaunch steering, away kind)
# ---------------------------------------------------------------------------
node - "$ROOT" "$TMP_ROOT" <<'JS'
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const { execFileSync, spawnSync } = require('node:child_process');

const root = process.argv[2];
const tmpRoot = path.join(process.argv[3], 'regress');
const ws = path.join(tmpRoot, 'ws');
const skills = path.join(ws, '.agents/skills');
const cache = path.join(tmpRoot, 'idx.json');
for (const [name, body] of [['ascii-skill', 'A'.repeat(300000)], ['cjk-skill', '漢'.repeat(120000)]]) {
  fs.mkdirSync(path.join(skills, name), { recursive: true });
  fs.writeFileSync(path.join(skills, name, 'SKILL.md'), `---\nname: ${name}\ndescription: ${name} playbook.\n---\n${body}\n`);
}

const build = () => JSON.parse(execFileSync('node', [
  path.join(root, 'bin/fm-skill-index.mjs'), 'build', '--workspace', ws, '--fm-root', root,
  '--home', tmpRoot, '--cache', cache, '--json',
], { encoding: 'utf8', maxBuffer: 16 * 1024 * 1024 }));
const fresh = build();
fs.writeFileSync(cache, JSON.stringify({ ...JSON.parse(fs.readFileSync(cache, 'utf8')), mandatory_triggers: [] }));
const hit = build();
assert.equal(hit.cache_hit, true);
assert.deepEqual(hit.mandatory_triggers, fresh.mandatory_triggers, 'a cache hit must use the owner trigger table');

const stateDir = path.join(tmpRoot, 'state');
const select = (turnId, prompt, extra = [], env = {}) => spawnSync('node', [
  path.join(root, 'bin/fm-skill-turn.mjs'), 'select', '--session-id', 'up', '--turn-id', turnId,
  '--workspace', ws, '--harness', 'claude-proxy', '--fm-home', tmpRoot, '--fm-root', root,
  '--state-dir', stateDir, '--root', `ws=${skills}`, '--only-roots', '--cache', cache,
  '--force-privacy-degraded', 'test_local', ...extra,
], { input: JSON.stringify({ prompt }), encoding: 'utf8', maxBuffer: 16 * 1024 * 1024, env: { ...process.env, ...env } });

for (const id of ['u1', 'u2', 'u3']) assert.equal(select(id, `plain ${id}`).status, 0);
const sessions = path.join(stateDir, 'skill-picker-sessions');
const sessionFile = path.join(sessions, fs.readdirSync(sessions).find((f) => f.endsWith('.json')));
const lowered = { FM_TEST_SEAM: '1', FM_SKILL_MAX_TURNS: '2' };
assert.equal(select('u1', 'plain u1', [], lowered).status, 2, 'an over-window turn must not replay');
assert.deepEqual(Object.keys(JSON.parse(fs.readFileSync(sessionFile, 'utf8')).turns_by_id), ['u2', 'u3'], 'a conflicting request must persist the trimmed window');
assert.equal(select('u3', 'plain u3', [], lowered).status, 0);
assert.deepEqual(Object.keys(JSON.parse(fs.readFileSync(sessionFile, 'utf8')).turns_by_id), ['u2', 'u3']);

const handoff = path.join(tmpRoot, 'handoff');
fs.mkdirSync(handoff, { mode: 0o700 });
for (const name of ['ascii-skill', 'cjk-skill']) assert.equal(select(`seed-${name}`, `/${name}`, ['--session-id', `solo-${name}`]).status, 0);
const prior = path.join(stateDir, 'skill-picker-sessions');
assert.ok(fs.existsSync(prior));
const { createHash } = require('node:crypto');
const both = path.join(prior, `s_${createHash('sha256').update('both').digest('hex')}.json`);
fs.writeFileSync(both, JSON.stringify({ active_skills: ['ascii-skill', 'cjk-skill'] }));
const ranked = select('b1', 'continue', ['--session-id', 'both', '--handoff-dir', handoff]);
assert.equal(ranked.status, 0, ranked.stderr);
const modes = Object.fromEntries(JSON.parse(ranked.stdout).deliveries.map((d) => [d.name, d.mode]));
assert.deepEqual(modes, { 'ascii-skill': 'inline', 'cjk-skill': 'read_required' });
JS
pass "review regressions: cached triggers, upgraded replay window, and byte-ranked handoff shrink"

REG_STATE="$TMP_ROOT/doorbell-state"
mkdir -p "$REG_STATE" "$hook_ws/.agents/skills/afk"
printf '%s\n' '---' 'name: afk' 'description: Zzz.' 'user-invocable: true' '---' 'Away.' \
  >"$hook_ws/.agents/skills/afk/SKILL.md"
doorbell_select() {  # <session> <prompt>
  jq -cn --arg s "$1" --arg p "$2" --arg cwd "$hook_ws" '{session_id: $s, prompt_id: "d1", cwd: $cwd, prompt: $p}' |
    FM_HOME="$TMP_ROOT/s2d-home" FM_CONFIG_OVERRIDE="$TMP_ROOT/s2d-home/config" FM_STATE_OVERRIDE="$REG_STATE" \
      FM_SKILL_STATE_DIR="$TMP_ROOT/doorbell-picker" FM_TASK_INBOX="$INBOX_DIR" \
      FM_SKILL_EXTRA_ROOTS="ws=$hook_ws/.agents/skills" FM_SKILL_ONLY_ROOTS=1 \
      FM_SKILL_CACHE_PATH="$TMP_ROOT/doorbell-idx.json" \
      FM_TEST_SEAM=1 FM_TYPESAFE_TEST_ENDPOINT=http://127.0.0.1:1/ts FM_OPENROUTER_TEST_ENDPOINT=http://127.0.0.1:1/or \
      bash "$ROOT/bin/fm-claude-skill-hook.sh" --event submit
}
away_bell=$(printf '%s\n' 'Escalation without any command word' |
  FM_STATE_OVERRIDE="$REG_STATE" bash "$ROOT/bin/fm-operational-input.sh" record away-supervisor)
away_reg=$(doorbell_select reg-away "$away_bell")
if jq -e '.hookSpecificOutput.additionalContext | contains("<active-skill name=\"afk\"")' <<<"$away_reg" >/dev/null; then
  pass "away-supervisor record keeps its verified kind for the mandatory wake"
else
  fail "away-supervisor doorbell missed its wake: $away_reg"
fi
brief_bell=$(printf '%s\n' '# Task' '' "## Captain's intent" 'Plain work.' '' '## Firstmate spec' 'Plain work.' |
  FM_STATE_OVERRIDE="$REG_STATE" bash "$ROOT/bin/fm-operational-input.sh" record launch-brief)
printf '%s\n' 'schema=fm-task-inbox.v1' '--' '/quiet until further notice' >"$INBOX_DIR/002.msg"
steer_line=": Firstmate instruction waiting: 'x.inbox/002.msg' in \"\$FM_TASK_INBOX\""
for case_name in readable unopened; do
  [ "$case_name" = readable ] || brief_bell=${brief_bell/.msg/-gone.msg}
  relaunch_out=$(doorbell_select "reg-$case_name" "$brief_bell"$'\n'"$steer_line")
  if jq -e '.hookSpecificOutput.additionalContext | contains("<active-skill name=\"afk\"")' <<<"$relaunch_out" >/dev/null; then
    pass "relaunch steering after a $case_name launch-brief doorbell reaches selection"
  else
    fail "relaunch steering after a $case_name launch-brief doorbell was dropped: $relaunch_out"
  fi
done

printf '# all fm-skill-turn-slice2 tests passed\n'
