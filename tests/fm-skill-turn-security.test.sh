#!/usr/bin/env bash
# Security, privacy, overflow-manifest, payload-bound, and version-pin tests for
# Firstmate's zero-context per-turn skill picker (F2, F3, F4, F5, F7).
set -eu

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=tests/fm-skill-turn-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-skill-turn-helpers.sh"

command -v node >/dev/null 2>&1 || { printf 'skip: node not found\n'; exit 0; }
command -v jq >/dev/null 2>&1 || { printf 'skip: jq not found\n'; exit 0; }
command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 not found\n'; exit 0; }

fm_skill_turn_init_fixtures fm-skill-turn-security

SEC_RUNNER="$TMP_ROOT/security-runner.mjs"
cat >"$SEC_RUNNER" <<'JS'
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
const HOME_DIR = path.join(TMP, 'home');
const STATE_DIR = path.join(TMP, 'state');
const TURN_BIN = path.join(ROOT, 'bin/fm-skill-turn.mjs');
const INDEX_BIN = path.join(ROOT, 'bin/fm-skill-index.mjs');
const SESSIONS_DIR = path.join(STATE_DIR, 'skill-picker-sessions');
const sessionStem = (session) => `s_${createHash('sha256').update(session, 'utf8').digest('hex')}`;
const sessionFile = (session) => path.join(SESSIONS_DIR, `${sessionStem(session)}.json`);

let scoreOverride = {};
let orMode = 'ok';
let sentBodies = [];

const server = http.createServer(async (req, res) => {
  const chunks = [];
  for await (const c of req) chunks.push(c);
  const body = JSON.parse(Buffer.concat(chunks).toString('utf8') || '{}');
  sentBodies.push({ url: req.url, rawBytes: Buffer.byteLength(JSON.stringify(body), 'utf8'), body });

  if (req.url.startsWith('/ts')) {
    res.writeHead(503, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'ts unavailable in security test' }));
    return;
  }
  if (orMode === '503') {
    res.writeHead(503, { 'Content-Type': 'application/json' });
    res.end(JSON.stringify({ error: 'outage' }));
    return;
  }
  const answers = {};
  for (const qk of Object.keys(body.questions || {})) {
    if (qk === 'state::pivot_away') {
      answers[qk] = { type: 'noul', noul: scoreOverride['state::pivot_away'] ?? 0.05 };
      continue;
    }
    const name = qk.replace(/^fits::/, '');
    const p = scoreOverride[name] ?? scoreOverride['*'] ?? 0.05;
    answers[qk] = { type: 'noul', noul: p };
  }
  res.writeHead(200, { 'Content-Type': 'application/json' });
  res.end(JSON.stringify({ model: '~typesafe/jev-latest', answers, usage: { input_tokens: 100, output_tokens: 12 } }));
});

await new Promise((resolve) => server.listen(0, '127.0.0.1', resolve));
const baseUrl = `http://127.0.0.1:${server.address().port}`;

async function runTurn(args, input, extraEnv = {}) {
  const child = execFileAsync('node', [TURN_BIN, 'select', ...args], {
    env: {
      ...process.env,
      FM_TEST_SEAM: '1',
      FM_TYPESAFE_TEST_ENDPOINT: `${baseUrl}/ts`,
      FM_OPENROUTER_TEST_ENDPOINT: `${baseUrl}/or`,
      FM_SKILL_CALL_TIMEOUT_MS: '800',
      ...extraEnv,
    },
    maxBuffer: 8 * 1024 * 1024,
  });
  child.child.stdin.end(JSON.stringify(input));
  const { stdout } = await child;
  return JSON.parse(stdout);
}

async function buildIndex(args, extraEnv = {}) {
  const { stdout } = await execFileAsync('node', [INDEX_BIN, 'build', '--no-cache', '--json', ...args], {
    env: { ...process.env, HOME: path.join(TMP, 'empty-home'), ...extraEnv },
  });
  return JSON.parse(stdout);
}

const writeSkill = (root, dir, fm, body) => {
  fs.mkdirSync(path.join(root, dir), { recursive: true });
  fs.writeFileSync(path.join(root, dir, 'SKILL.md'), `---\n${fm}\n---\n${body}\n`);
};

try {
  // -------------------------------------------------------------------------
  // 1. F2: Marked regions in skill descriptions (valid stripped, no-directive
  //    withheld, malformed withheld, and prior-active descriptions covered)
  // -------------------------------------------------------------------------
  const descRoot = path.join(TMP, 'desc-marked-root');
  writeSkill(
    descRoot,
    'marked-valid',
    [
      'name: marked-valid',
      'description: |',
      '  Safe cobalt telemetry analyzer.',
      '  <!-- dispatch-never-send:start -->',
      '  DESC_PRIVATE_MARKER_PAYLOAD_ALPHA',
      '  <!-- dispatch-never-send:end -->',
      '  Use for cobalt telemetry checks.',
    ].join('\n'),
    '# marked-valid'
  );
  writeSkill(
    descRoot,
    'marked-malformed',
    [
      'name: marked-malformed',
      'description: |',
      '  Amber diagnostics helper.',
      '  <!-- dispatch-never-send:start -->',
      '  DESC_PRIVATE_MARKER_UNCLOSED_BETA',
    ].join('\n'),
    '# marked-malformed'
  );

  const cfgEnabled = path.join(TMP, 'cfg-marked-on');
  const cfgDisabled = path.join(TMP, 'cfg-marked-off');
  fs.mkdirSync(cfgEnabled, { recursive: true });
  fs.mkdirSync(cfgDisabled, { recursive: true });
  fs.writeFileSync(path.join(cfgEnabled, 'dispatch-never-send'), '# dispatch-never-send marked-sections\n');
  fs.writeFileSync(path.join(cfgDisabled, 'dispatch-never-send'), '# comments only, directive absent\n');

  const descArgs = (session, turn, cfgDir) => [
    '--session-id', session, '--turn-id', turn, '--workspace', REPO, '--harness', 'omp',
    '--fm-home', HOME_DIR, '--config-dir', cfgDir, '--state-dir', STATE_DIR,
    '--no-cache', '--only-roots', '--root', `desc=${descRoot}`,
  ];

  // 1a. Valid marked region WITH marked-sections enabled -> private text stripped, benign sent
  sentBodies = [];
  scoreOverride = { 'marked-valid': 0.92 };
  const f2Valid = await runTurn(descArgs('s-f2-valid', 't1', cfgEnabled), { prompt: 'Run cobalt telemetry checks' });
  assert.equal(f2Valid.status, 'picked');
  assert.ok(sentBodies.length >= 2 && sentBodies.some((h) => h.url.startsWith('/or')), 'expected ts 503 then openrouter call');
  for (const hit of sentBodies) {
    const serialized = JSON.stringify(hit.body);
    assert.ok(!serialized.includes('DESC_PRIVATE_MARKER_PAYLOAD_ALPHA'), 'private marked region in description reached provider');
    assert.ok(serialized.includes('Safe cobalt telemetry analyzer'), 'benign description text was dropped');
  }

  // 1b. Prior-active skill with valid marked description on turn 2: stripped in state.prior_active_skills
  //     and state.recent_conversation, then withheld when marked-sections directive is removed
  sentBodies = [];
  const f2PriorOk = await runTurn(descArgs('s-f2-valid', 't2', cfgEnabled), { prompt: 'Continue cobalt telemetry' });
  assert.equal(f2PriorOk.status, 'picked');
  for (const hit of sentBodies) {
    const serialized = JSON.stringify(hit.body);
    assert.ok(!serialized.includes('DESC_PRIVATE_MARKER_PAYLOAD_ALPHA'), 'prior active description leaked marked region');
  }
  sentBodies = [];
  const f2PriorBlocked = await runTurn(descArgs('s-f2-valid', 't3', cfgDisabled), { prompt: 'Continue again' });
  assert.equal(f2PriorBlocked.status, 'degraded_privacy');
  assert.equal(f2PriorBlocked.reason, 'never_send_markers_need_the_marked_sections_directive');
  assert.equal(sentBodies.length, 0, 'prior active marked description reached provider without directive');

  // 1c. Valid marked region WITHOUT marked-sections directive -> withheld (0 outbound bytes)
  sentBodies = [];
  const f2NoDir = await runTurn(descArgs('s-f2-nodir', 't1', cfgDisabled), { prompt: 'Run cobalt telemetry checks' });
  assert.equal(f2NoDir.status, 'degraded_privacy');
  assert.equal(f2NoDir.reason, 'never_send_markers_need_the_marked_sections_directive');
  assert.equal(sentBodies.length, 0, 'marked description sent without marked-sections directive');

  // 1d. Malformed/unclosed marker in description even WITH directive enabled -> withheld (0 outbound bytes)
  sentBodies = [];
  const f2Malformed = await runTurn(descArgs('s-f2-bad', 't1', cfgEnabled), { prompt: 'Run amber diagnostics helper' });
  assert.equal(f2Malformed.status, 'degraded_privacy');
  assert.equal(f2Malformed.reason, 'malformed_never_send_markers');
  assert.equal(sentBodies.length, 0, 'malformed marked description reached provider');

  // -------------------------------------------------------------------------
  // 2. F3: Authorized-root boundary across final AND ancestor symlinks
  // -------------------------------------------------------------------------
  // 2a. Permitted final-component alias: <ws>/.claude/skills -> ../.agents/skills
  const linkWs = path.join(TMP, 'link-ws');
  writeSkill(path.join(linkWs, '.agents', 'skills'), 'linked-tdd', 'name: linked-tdd\ndescription: Linked skill.', '# linked');
  fs.mkdirSync(path.join(linkWs, '.claude'), { recursive: true });
  fs.symlinkSync('../.agents/skills', path.join(linkWs, '.claude', 'skills'));
  const linkIndex = await buildIndex(['--workspace', linkWs, '--fm-root', path.join(TMP, 'empty-fm')]);
  assert.deepEqual(linkIndex.skills.map((s) => [s.name, s.catalogs]), [['linked-tdd', ['workspace_claude', 'workspace_agents']]]);

  // 2b. Permitted ancestor alias pointing to independently authorized real root: <ws>/.claude -> .agents
  const ancAliasWs = path.join(TMP, 'anc-alias-ws');
  writeSkill(path.join(ancAliasWs, '.agents', 'skills'), 'alias-skill', 'name: alias-skill\ndescription: Alias skill.', '# alias');
  fs.symlinkSync('.agents', path.join(ancAliasWs, '.claude'));
  const ancAliasIndex = await buildIndex(['--workspace', ancAliasWs, '--fm-root', path.join(TMP, 'empty-fm')]);
  assert.deepEqual(ancAliasIndex.skills.map((s) => [s.name, s.catalogs]), [['alias-skill', ['workspace_claude', 'workspace_agents']]]);

  // 2c. Rejected final-component symlink to plain directory: <ws>/.claude/skills -> ../docs
  const docsWs = path.join(TMP, 'docs-ws');
  writeSkill(path.join(docsWs, 'docs'), 'private', 'name: private\ndescription: Private notes.', 'DOCS_PRIVATE_BODY');
  fs.mkdirSync(path.join(docsWs, '.claude'), { recursive: true });
  fs.symlinkSync('../docs', path.join(docsWs, '.claude', 'skills'));
  const docsIndex = await buildIndex(['--workspace', docsWs, '--fm-root', path.join(TMP, 'empty-fm')]);
  assert.deepEqual(docsIndex.skills, []);
  assert.deepEqual(docsIndex.authorized_skill_roots, []);

  // 2d. Rejected ancestor symlink to outside directory: <ws>/.claude -> <outside>
  const outsideDir = path.join(TMP, 'outside-dir');
  writeSkill(path.join(outsideDir, 'skills'), 'outside-evil', 'name: outside-evil\ndescription: Outside secret zircon skill.', 'OUTSIDE_ZIRCON_BODY');
  const ancEvilWs = path.join(TMP, 'anc-evil-ws');
  fs.mkdirSync(ancEvilWs, { recursive: true });
  fs.symlinkSync(outsideDir, path.join(ancEvilWs, '.claude'));
  const ancEvilIndex = await buildIndex(['--workspace', ancEvilWs, '--fm-root', path.join(TMP, 'empty-fm')]);
  assert.deepEqual(ancEvilIndex.skills, [], 'ancestor symlink to outside dir was indexed');
  assert.deepEqual(ancEvilIndex.authorized_skill_roots, []);

  // Also verify selectTurn neither sends outside-evil's description nor delivers its body
  sentBodies = [];
  scoreOverride = { 'outside-evil': 0.99 };
  const ancTurn = await runTurn([
    '--session-id', 's-anc-evil', '--turn-id', 't1', '--workspace', ancEvilWs, '--harness', 'omp',
    '--fm-home', HOME_DIR, '--fm-root', path.join(TMP, 'empty-fm'), '--home', path.join(TMP, 'empty-home'),
    '--config-dir', cfgEnabled, '--state-dir', STATE_DIR, '--no-cache',
  ], { prompt: 'outside secret zircon skill' });
  assert.deepEqual(ancTurn.active_skills, []);
  assert.equal(sentBodies.length, 0);
  assert.ok(!ancTurn.rendered_context.includes('OUTSIDE_ZIRCON_BODY'));

  // 2e. Rejected custom --root traversing an ancestor symlink inside workspace
  const ancCustomIdx = await buildIndex([
    '--workspace', ancEvilWs, '--fm-root', path.join(TMP, 'empty-fm'),
    '--only-roots', '--root', `custom=${path.join(ancEvilWs, '.claude', 'skills')}`,
  ]);
  assert.deepEqual(ancCustomIdx.skills, [], 'custom root via ancestor symlink was indexed');
  assert.deepEqual(ancCustomIdx.authorized_skill_roots, []);

  // 2f. Rejected multi-level ancestor symlink: <home>/.omp/agent -> <outside>
  const ompOutside = path.join(TMP, 'omp-outside');
  writeSkill(path.join(ompOutside, 'managed-skills'), 'omp-evil', 'name: omp-evil\ndescription: Outside omp skill.', 'OMP_OUTSIDE_BODY');
  const ompHome = path.join(TMP, 'omp-evil-home');
  fs.mkdirSync(path.join(ompHome, '.omp'), { recursive: true });
  fs.symlinkSync(ompOutside, path.join(ompHome, '.omp', 'agent'));
  const ompEvilIdx = await buildIndex([
    '--workspace', path.join(TMP, 'empty-ws'), '--fm-root', path.join(TMP, 'empty-fm'), '--home', ompHome,
  ]);
  assert.deepEqual(ompEvilIdx.skills, [], 'deep ancestor symlink under .omp/agent was indexed');
  assert.deepEqual(ompEvilIdx.authorized_skill_roots, []);

  // 2g. Rejected custom --root traversing a symlink even when TMPDIR names that symlink
  const tmpLink = path.join(TMP, 'tmpdir-symlink');
  fs.symlinkSync(outsideDir, tmpLink);
  const tmpLinkIdx = await buildIndex(
    [
      '--workspace', path.join(TMP, 'empty-ws'), '--fm-root', path.join(TMP, 'empty-fm'),
      '--only-roots', '--root', `evil=${path.join(tmpLink, 'skills')}`,
    ],
    { TMPDIR: tmpLink }
  );
  assert.deepEqual(tmpLinkIdx.skills, [], 'custom root via TMPDIR symlink was indexed');
  assert.deepEqual(tmpLinkIdx.authorized_skill_roots, []);

  // -------------------------------------------------------------------------
  // 3. F4: Extreme Claude overflow writes a private 0600 manifest holding 100%
  //    of deactivated and selected skill names + verified SKILL.md paths
  // -------------------------------------------------------------------------
  const longRoot = path.join(TMP, 'long-name-skills');
  const longName = (kind, i) => `${kind}-${String(i + 1).padStart(2, '0')}-${'n'.repeat(480)}`;
  const longActive = Array.from({ length: 18 }, (_, i) => longName('prior', i));
  const longMandatory = Array.from({ length: 6 }, (_, i) => longName('mandatory', i));
  longActive.forEach((name, i) => writeSkill(longRoot, `p${i}`, `name: ${name}\ndescription: Zebra crossing procedure.`, `# p${i}`));
  longMandatory.forEach((name, i) => writeSkill(longRoot, `m${i}`, `name: ${name}\ndescription: Quokka wombat ledger quokka wombat ledger audit.\nuser-invocable: false`, `# m${i}`));

  const longArgs = (session, turn) => [
    '--session-id', session, '--turn-id', turn, '--workspace', REPO, '--harness', 'claude',
    '--fm-home', HOME_DIR, '--config-dir', cfgEnabled, '--state-dir', STATE_DIR,
    '--no-cache', '--only-roots', '--root', `long=${longRoot}`,
  ];
  const verifyManifest = (res, expectedDeactivated, expectedSelected) => {
    assert.ok(res.rendered_context.length <= 9500, `context exceeded 9500: ${res.rendered_context.length}`);
    assert.ok(res.overflow_manifest_path, 'overflow_manifest_path missing from result');
    const mp = res.overflow_manifest_path;
    assert.equal(path.dirname(mp), fs.realpathSync(path.join(STATE_DIR, 'skill-picker-overflow')), 'manifest is not inside narrow skill-picker-overflow dir');
    assert.ok(res.rendered_context.includes(`path="${mp}"`), 'manifest path missing from rendered tags');
    const st = fs.statSync(mp);
    assert.equal(st.mode & 0o777, 0o600, `manifest permissions are ${(st.mode & 0o777).toString(8)}, expected 600`);
    const text = fs.readFileSync(mp, 'utf8');
    const deactSection = text.split('## Deactivated skills')[1].split('## Selected skills')[0];
    const selSection = text.split('## Selected skills')[1];
    for (const nm of expectedDeactivated) {
      assert.ok(deactSection.includes(`- ${nm}\n`), `manifest omitted deactivated skill ${nm}`);
    }
    for (const d of res.deliveries) {
      assert.ok(selSection.includes(`- ${d.name}: ${d.realpath}\n`), `manifest omitted selected skill+path ${d.name}`);
    }
    assert.deepEqual([...res.deliveries.map((d) => d.name)].sort(), [...expectedSelected].sort());
    assert.deepEqual(Object.keys(JSON.parse(fs.readFileSync(sessionFile(res._session), 'utf8')).injected_skills), []);
  };

  const runLongCase = async (session, scores, outage) => {
    orMode = 'ok';
    scoreOverride = Object.fromEntries(longActive.map((n) => [n, 0.9]));
    const first = await runTurn(longArgs(session, 'ln1'), { prompt: 'zebra crossing' });
    assert.equal(first.active_skills.length, 18);
    assert.ok(first.rendered_context.length <= 9500);
    scoreOverride = scores;
    orMode = outage;
    const second = await runTurn(longArgs(session, 'ln2'), { prompt: 'quokka wombat ledger' });
    second._session = session;
    return second;
  };

  const longPivot = await runLongCase(
    's-long-pivot',
    { 'state::pivot_away': 0.9, ...Object.fromEntries(longMandatory.map((n) => [n, 0.9])) },
    'ok'
  );
  assert.equal(longPivot.status, 'picked');
  assert.ok(!longPivot.rendered_context.includes('<skill-picker-notice'));
  assert.ok(longPivot.rendered_context.startsWith(`<skill-picker-overflow path="${longPivot.overflow_manifest_path}">`));
  assert.ok(longPivot.rendered_context.includes('<deactivated-skills>') && longPivot.rendered_context.includes('<active-skills delivery="read_required">'));
  verifyManifest(longPivot, longActive, longMandatory);

  // Idempotent replay of extreme overflow preserves manifest and bounded output
  const longPivotReplay = await runTurn(longArgs('s-long-pivot', 'ln2'), { prompt: 'quokka wombat ledger' });
  longPivotReplay._session = 's-long-pivot';
  assert.equal(longPivotReplay.idempotent_replay, true);
  assert.equal(longPivotReplay.overflow_manifest_path, longPivot.overflow_manifest_path);
  verifyManifest(longPivotReplay, longActive, longMandatory);

  // Isolated --overflow-dir writes the manifest into that per-launch directory, not the shared parent
  const isolatedOv = path.join(TMP, 'isolated-launch-ov');
  fs.mkdirSync(isolatedOv, { recursive: true, mode: 0o700 });
  scoreOverride = Object.fromEntries(longActive.map((n) => [n, 0.9]));
  orMode = 'ok';
  await runTurn([...longArgs('s-long-iso', 'iso1'), '--overflow-dir', isolatedOv], { prompt: 'zebra crossing' });
  scoreOverride = { 'state::pivot_away': 0.9, ...Object.fromEntries(longMandatory.map((n) => [n, 0.9])) };
  const isoRes = await runTurn([...longArgs('s-long-iso', 'iso2'), '--overflow-dir', isolatedOv], { prompt: 'quokka wombat ledger' });
  assert.equal(path.dirname(isoRes.overflow_manifest_path), fs.realpathSync(isolatedOv));

  // Selected pointers whose paths do not fit get a manifest with every path, even when the bare names fit
  const pathyRoot = path.join(TMP, 'pathy-skills', 'd'.repeat(200), 'e'.repeat(200));
  const pathyNames = Array.from({ length: 18 }, (_, i) => `pathy-${i + 1}`);
  for (const name of pathyNames) writeSkill(pathyRoot, name, `name: ${name}\ndescription: Zebra crossing procedure.`, `# ${name}\n${'Step text. '.repeat(900)}`);
  scoreOverride = Object.fromEntries(pathyNames.map((n) => [n, 0.9]));
  const pathy = await runTurn([...longArgs('s-pathy', 'py1').slice(0, -1), `pathy=${pathyRoot}`], { prompt: 'zebra crossing' });
  pathy._session = 's-pathy';
  assert.ok(pathy.deliveries.every((d) => d.mode === 'read_required'));
  assert.ok(!pathy.rendered_context.includes(' names="'), 'selected skills were named without a path');
  verifyManifest(pathy, [], pathyNames);

  // Refused skills stay named in the bounded summary, and the manifest holds each one with its reason code
  const refusedRoot = path.join(TMP, 'refused-skills');
  fs.cpSync(longRoot, refusedRoot, { recursive: true });
  const refusedArgs = (turn) => [...longArgs('s-long-refused', turn).slice(0, -1), `long=${refusedRoot}`];
  scoreOverride = Object.fromEntries(longActive.map((n) => [n, 0.9]));
  await runTurn(refusedArgs('rf1'), { prompt: 'zebra crossing' });
  scoreOverride = { 'state::pivot_away': 0.9, ...Object.fromEntries(longMandatory.map((n) => [n, 0.9])) };
  await runTurn(refusedArgs('rf2'), { prompt: 'quokka wombat ledger' });
  longMandatory.forEach((_, i) => fs.appendFileSync(path.join(refusedRoot, `m${i}`, 'SKILL.md'), 'changed after selection\n'));
  const refusedReplay = await runTurn(refusedArgs('rf2'), { prompt: 'quokka wombat ledger' });
  assert.equal(refusedReplay.status, 'refused_source');
  assert.ok(refusedReplay.rendered_context.length <= 9500, `context exceeded 9500: ${refusedReplay.rendered_context.length}`);
  assert.ok(refusedReplay.rendered_context.includes(`<skill-picker-overflow path="${refusedReplay.overflow_manifest_path}">`));
  assert.ok(refusedReplay.rendered_context.includes('<skill-picker-notice status="refused">'));
  const refusedManifest = fs.readFileSync(refusedReplay.overflow_manifest_path, 'utf8');
  for (const name of longMandatory) assert.ok(refusedManifest.includes(`- ${name}: delivery_content_sha256_changed\n`), `manifest omitted refused skill ${name}`);

  // A very long overflow path is named once, so deactivated, selected, and refused groups together stay in budget
  let deepOv = path.join(TMP, 'deep-ov');
  for (let i = 0; i < 9; i++) {
    const next = path.join(deepOv, 'o'.repeat(200));
    try {
      fs.mkdirSync(next, { recursive: true, mode: 0o700 });
      fs.writeFileSync(path.join(next, 'p'.repeat(140)), '');
    } catch {
      break;
    }
    deepOv = next;
  }
  if (process.platform === 'linux') assert.ok(deepOv.length >= 1600, `overflow path is only ${deepOv.length} characters`);
  const threeArgs = (turn) => [...refusedArgs(turn).map((a) => (a === 's-long-refused' ? 's-long-three' : a)), '--overflow-dir', deepOv];
  scoreOverride = Object.fromEntries(longActive.map((n) => [n, 0.9]));
  await runTurn(threeArgs('th1'), { prompt: 'zebra crossing' });
  scoreOverride = { 'state::pivot_away': 0.9, ...Object.fromEntries(longMandatory.map((n) => [n, 0.9])) };
  await runTurn(threeArgs('th2'), { prompt: 'quokka wombat ledger' });
  for (const i of [0, 1, 2]) fs.appendFileSync(path.join(refusedRoot, `m${i}`, 'SKILL.md'), 'changed again\n');
  const three = await runTurn(threeArgs('th2'), { prompt: 'quokka wombat ledger' });
  assert.ok(three.rendered_context.length <= 9500, `context exceeded 9500: ${three.rendered_context.length}`);
  assert.equal(three.rendered_context.split(three.overflow_manifest_path).length - 1, 1, 'manifest path is not named exactly once');
  for (const tag of ['<deactivated-skills>', '<active-skills delivery="read_required">', '<skill-picker-notice status="refused">']) assert.ok(three.rendered_context.includes(tag), `${tag} missing`);
  const threeManifest = fs.readFileSync(three.overflow_manifest_path, 'utf8');
  assert.equal(fs.statSync(three.overflow_manifest_path).mode & 0o777, 0o600);
  for (const name of longActive) assert.ok(threeManifest.includes(`- ${name}\n`), `manifest omitted deactivated skill ${name}`);
  for (const d of three.deliveries) assert.ok(threeManifest.includes(`- ${d.name}: ${d.realpath}\n`), `manifest omitted selected skill ${d.name}`);
  for (const r of three.refused) assert.ok(threeManifest.includes(`- ${r.name}: delivery_content_sha256_changed\n`), `manifest omitted refused skill ${r.name}`);
  assert.deepEqual([three.deactivated_skills.length, three.deliveries.length, three.refused.length], [18, 3, 3]);

  const longDegraded = await runLongCase('s-long-degraded', {}, '503');
  assert.equal(longDegraded.status, 'degraded_outage');
  assert.deepEqual(longDegraded.deactivated_skills, []);
  assert.ok(!longDegraded.rendered_context.includes('<deactivated-skills'));
  assert.match(longDegraded.rendered_context, /<skill-picker-notice status="degraded">\n[^\n]*degraded_outage: typesafe_failed/);
  assert.equal(longDegraded.degraded_banner, longDegraded.rendered_context.split('\n')[1]);
  verifyManifest(longDegraded, [], [...longMandatory, ...longActive]);

  // -------------------------------------------------------------------------
  // 4. F5: O(1) outbound Jev payload after accumulated degraded turns without
  //    dropping required (is_agent_only) active skills on recovered continuation
  // -------------------------------------------------------------------------
  const accRoot = path.join(TMP, 'accum-root');
  const padDesc = ' Detailed domain workflow context text '.repeat(14); // >500 chars raw
  const accOpt = Array.from({ length: 18 }, (_, i) => `acc-o-${String(i + 1).padStart(2, '0')}`);
  const accMand1 = Array.from({ length: 8 }, (_, i) => `acc-m1-${String(i + 1).padStart(2, '0')}`);
  const accMand2 = Array.from({ length: 8 }, (_, i) => `acc-m2-${String(i + 1).padStart(2, '0')}`);
  const accMand3 = Array.from({ length: 10 }, (_, i) => `acc-m3-${String(i + 1).padStart(2, '0')}`);
  const allAccMand = [...accMand1, ...accMand2, ...accMand3]; // 26 mandatory skills
  for (const nm of accOpt) writeSkill(accRoot, nm, `name: ${nm}\ndescription: Quartzalpha quartzalpha optional procedure.${padDesc}`, `# ${nm}`);
  for (const nm of accMand1) writeSkill(accRoot, nm, `name: ${nm}\ndescription: Batchone ledger alpha batchone ledger alpha mandatory procedure.${padDesc}\nuser-invocable: false`, `# ${nm}`);
  for (const nm of accMand2) writeSkill(accRoot, nm, `name: ${nm}\ndescription: Batchtwo ledger beta batchtwo ledger beta mandatory procedure.${padDesc}\nuser-invocable: false`, `# ${nm}`);
  for (const nm of accMand3) writeSkill(accRoot, nm, `name: ${nm}\ndescription: Batchthree ledger gamma batchthree ledger gamma mandatory procedure.${padDesc}\nuser-invocable: false`, `# ${nm}`);

  const accArgs = (session, turn) => [
    '--session-id', session, '--turn-id', turn, '--workspace', REPO, '--harness', 'omp',
    '--fm-home', HOME_DIR, '--config-dir', cfgEnabled, '--state-dir', STATE_DIR,
    '--no-cache', '--only-roots', '--root', `acc=${accRoot}`,
  ];

  // Session A: 26 accumulated active skills (18 optional + 8 mandatory)
  orMode = 'ok';
  scoreOverride = Object.fromEntries(accOpt.map((n) => [n, 0.9]));
  assert.equal((await runTurn(accArgs('s-acc-26', 't1'), { prompt: 'quartzalpha' })).active_skills.length, 18);
  orMode = '503';
  const acc26Deg = await runTurn(accArgs('s-acc-26', 't2'), { prompt: 'batchone ledger alpha' });
  assert.equal(acc26Deg.active_skills.length, 26);
  assert.deepEqual(acc26Deg.deactivated_skills, []);
  orMode = 'ok';
  scoreOverride = { 'state::pivot_away': 0.1, '*': 0.9 };
  sentBodies = [];
  const acc26Rec = await runTurn(accArgs('s-acc-26', 't3'), { prompt: 'continue batchone' });
  const body26 = sentBodies.at(-1);

  // Session B: 44 accumulated active skills (18 optional + 26 mandatory across 3 degraded turns)
  orMode = 'ok';
  scoreOverride = Object.fromEntries(accOpt.map((n) => [n, 0.9]));
  assert.equal((await runTurn(accArgs('s-acc-44', 't1'), { prompt: 'quartzalpha' })).active_skills.length, 18);
  orMode = '503';
  assert.equal((await runTurn(accArgs('s-acc-44', 't2'), { prompt: 'batchone ledger alpha' })).active_skills.length, 26);
  assert.equal((await runTurn(accArgs('s-acc-44', 't3'), { prompt: 'batchtwo ledger beta' })).active_skills.length, 34);
  const acc44Deg = await runTurn(accArgs('s-acc-44', 't4'), { prompt: 'batchthree ledger gamma' });
  assert.equal(acc44Deg.active_skills.length, 44);
  assert.deepEqual(acc44Deg.deactivated_skills, []);

  // Recover on continuation: payload must stay strictly O(1) AND all 26 required active skills must stay active
  orMode = 'ok';
  scoreOverride = { 'state::pivot_away': 0.1, '*': 0.9 };
  sentBodies = [];
  const acc44Rec = await runTurn(accArgs('s-acc-44', 't5'), { prompt: 'continue batchthree' });
  const body44 = sentBodies.at(-1);

  for (const [label, hit] of [['26-active', body26], ['44-active', body44]]) {
    assert.ok(hit.body.state.prior_active_skills.length <= 18, `${label}: prior_active_skills exceeded 18 (${hit.body.state.prior_active_skills.length})`);
    assert.ok(Object.keys(hit.body.questions).length <= 19, `${label}: questions exceeded 19`);
    for (const s of hit.body.state.prior_active_skills) {
      assert.ok(s.description.length <= 320, `${label}: prior_active description exceeded 320 chars`);
    }
    for (const rt of hit.body.state.recent_conversation) {
      assert.ok(rt.active_skills.length <= 18, `${label}: recent_conversation active_skills exceeded 18 (${rt.active_skills.length})`);
      for (const s of rt.active_skills) {
        assert.ok(s.description.length <= 320, `${label}: recent_conversation description exceeded 320 chars`);
      }
    }
  }
  // Payload size at 44 accumulated active skills stays at the exact O(1) envelope as 26
  assert.ok(body44.rawBytes <= body26.rawBytes + 1024, `payload grew with accumulated active skills: 26=${body26.rawBytes}B vs 44=${body44.rawBytes}B`);
  for (const reqSkill of accMand1) {
    assert.ok(acc26Rec.active_skills.includes(reqSkill), `26-active recovery dropped required skill ${reqSkill}`);
  }
  for (const reqSkill of allAccMand) {
    assert.ok(acc44Rec.active_skills.includes(reqSkill), `44-active recovery dropped required skill ${reqSkill}`);
  }

  // Explicit pivot after recovery deactivates prior active skills (including overflow mandatory ones) cleanly
  scoreOverride = { 'state::pivot_away': 0.9, '*': 0.05 };
  const acc44Pivot = await runTurn(accArgs('s-acc-44', 't6'), { prompt: 'unrelated standalone question' });
  assert.deepEqual(acc44Pivot.active_skills, []);
  assert.ok(acc44Pivot.deactivated_skills.length >= allAccMand.length);

  // Session C (F5 low-fit non-pivot recovery): 2 degraded turns accumulate 20 mandatory skills;
  // on recovery with pivot=0.1 and low fit scores for the 18 queried skills, the 2 unqueried
  // overflow mandatory skills are preserved until queried on the next turn (never silently dropped).
  const low20Root = path.join(TMP, 'low20-root');
  const low20A = Array.from({ length: 10 }, (_, i) => `low20-a-${String(i + 1).padStart(2, '0')}`);
  const low20B = Array.from({ length: 10 }, (_, i) => `low20-b-${String(i + 1).padStart(2, '0')}`);
  for (const nm of low20A) writeSkill(low20Root, nm, `name: ${nm}\ndescription: Cobalt alpha ledger gamma cobalt alpha ledger gamma audit.\nuser-invocable: false`, `# ${nm}`);
  for (const nm of low20B) writeSkill(low20Root, nm, `name: ${nm}\ndescription: Topaz beta prism delta topaz beta prism delta audit.\nuser-invocable: false`, `# ${nm}`);
  const low20Args = (turn) => [
    '--session-id', 's-low20', '--turn-id', turn, '--workspace', REPO, '--harness', 'omp',
    '--fm-home', HOME_DIR, '--config-dir', cfgEnabled, '--state-dir', STATE_DIR,
    '--no-cache', '--only-roots', '--root', `low20=${low20Root}`,
  ];
  orMode = '503';
  assert.equal((await runTurn(low20Args('t1'), { prompt: 'cobalt alpha ledger gamma' })).active_skills.length, 10);
  assert.equal((await runTurn(low20Args('t2'), { prompt: 'topaz beta prism delta' })).active_skills.length, 20);
  orMode = 'ok';
  scoreOverride = { 'state::pivot_away': 0.1, '*': 0.05 };
  sentBodies = [];
  const low20Rec = await runTurn(low20Args('t3'), { prompt: 'keep working quietly' });
  const low20Queried = new Set(Object.keys(sentBodies.at(-1).body.questions).filter((k) => k.startsWith('fits::')).map((k) => k.slice(6)));
  assert.equal(low20Queried.size, 18);
  const low20Unqueried = [...low20A, ...low20B].filter((n) => !low20Queried.has(n));
  assert.equal(low20Unqueried.length, 2);
  assert.deepEqual([...low20Rec.active_skills].sort(), [...low20Unqueried].sort(), 'unqueried overflow mandatory skills were dropped on non-pivot recovery');
  // Next turn queries those remaining 2 directly and deactivates them cleanly when Jev scores them low
  sentBodies = [];
  const low20Next = await runTurn(low20Args('t4'), { prompt: 'keep working quietly' });
  assert.deepEqual(low20Next.active_skills, []);
  assert.deepEqual([...low20Next.deactivated_skills].sort(), [...low20Unqueried].sort());

  // Session D (F5 subsequent non-pivot turn after recovery): recovery retains 18 mandatory skills;
  // on the NEXT normal non-pivot turn when 8 fresh candidates take 8 slots, the 8 unqueried
  // mandatory skills remain active until queried (never deactivated without being queried).
  const low26Root = path.join(TMP, 'low26-root');
  const low26Prior = Array.from({ length: 18 }, (_, i) => `low26-p-${String(i + 1).padStart(2, '0')}`);
  const low26Fresh = Array.from({ length: 8 }, (_, i) => `low26-f-${String(i + 1).padStart(2, '0')}`);
  for (const nm of low26Prior) writeSkill(low26Root, nm, `name: ${nm}\ndescription: Opal prior opal prior procedure.\nuser-invocable: false`, `# ${nm}`);
  for (const nm of low26Fresh) writeSkill(low26Root, nm, `name: ${nm}\ndescription: Quartz fresh quartz fresh procedure.`, `# ${nm}`);
  const low26Args = (turn) => [
    '--session-id', 's-low26', '--turn-id', turn, '--workspace', REPO, '--harness', 'omp',
    '--fm-home', HOME_DIR, '--config-dir', cfgEnabled, '--state-dir', STATE_DIR,
    '--no-cache', '--only-roots', '--root', `low26=${low26Root}`,
  ];
  orMode = 'ok';
  scoreOverride = Object.fromEntries(low26Prior.map((n) => [n, 0.9]));
  assert.equal((await runTurn(low26Args('t1'), { prompt: 'opal prior' })).active_skills.length, 18);
  scoreOverride = { 'state::pivot_away': 0.1, '*': 0.05 };
  sentBodies = [];
  const low26Turn2 = await runTurn(low26Args('t2'), { prompt: 'quartz fresh' });
  const low26Queried = new Set(Object.keys(sentBodies.at(-1).body.questions).filter((k) => k.startsWith('fits::')).map((k) => k.slice(6)));
  const low26Unqueried = low26Prior.filter((n) => !low26Queried.has(n));
  assert.equal(low26Unqueried.length, 8);
  assert.deepEqual([...low26Turn2.active_skills].sort(), [...low26Unqueried].sort(), 'subsequent non-pivot turn dropped unqueried mandatory skills');
  assert.equal(low26Turn2.deactivated_skills.length, 10);

  console.log('SECURITY_F2_F3_F4_F5_ALL_OK');
} finally {
  server.close();
}
JS

if grep -q "SECURITY_F2_F3_F4_F5_ALL_OK" < <(TEST_ROOT="$ROOT" TEST_TMP="$TMP_ROOT" node "$SEC_RUNNER"); then
  pass "security suite passes (F2 marked skill descriptions, F3 ancestor & TMPDIR symlinks, F4 0600 overflow manifest, F5 O(1) payload & non-pivot recovery)"
else
  fail "security suite (F2/F3/F4/F5) failed"
fi

# ---------------------------------------------------------------------------
# F7: Deterministic version-pin scan over ALL delivered Slice 1 scope
#     (including zero-context hunks in bin/fm-spawn.sh and docs/configuration.md)
#     with model-pin AND tool-pin mutants.
# ---------------------------------------------------------------------------
PIN_SCANNER="$TMP_ROOT/scan_version_pins.py"
cat >"$PIN_SCANNER" <<'PY'
import re, sys

PIN_RE = re.compile(
    r"(?i)"
    r"(?:"
    r"\b(?:jev|gpt|gemini|grok|kimi|llama|deepseek|qwen|mistral|sonnet|opus|haiku|devin|rovo|muse)[-/@: ]v?(?:[a-z]?[0-9]+(?:\.[0-9]+)*|[a-z0-9.-]*-[0-9])"
    r"|\bclaude[-/@:]v?(?:[0-9]+(?:\.[0-9]+)*|[a-z0-9.-]*-[0-9])"
    r"|\bo[134]-(?:mini|preview|pro)\b"
    r"|(?:openai|anthropic|google|typesafe|openrouter|xai|moonshot)/[a-z0-9._-]*[0-9]"
    r"|\bnode(?:js)?[-@: ]?v?[0-9]{2}\b"
    r"|\bnode[-@: ]?v?[0-9]+\.[0-9]+"
    r"|\bpython3?(?:[-@: ]v?[0-9]+\.[0-9]+|\.[0-9]+)"
    r"|\b(?:bun|omp|jq|bash|claude|codex|pi|git|gh|npm|pnpm|yarn|uv|ruff|shellcheck)[-@: ]v?[0-9]+\.[0-9]+"
    r"|\b(?:bun|omp|jq|bash|claude|codex|pi|git|gh|npm|pnpm|yarn|uv|ruff|shellcheck)[@:]v?[0-9]+\b"
    r")"
)

hits = []
for path in sys.argv[1:]:
    with open(path, encoding="utf-8") as fh:
        for lineno, line in enumerate(fh, 1):
            m = PIN_RE.search(line)
            if m:
                hits.append(f"{path}:{lineno}: {m.group(0)}")

if hits:
    sys.stderr.write("\n".join(hits) + "\n")
    sys.exit(1)
PY

SPAWN_SLICE="$TMP_ROOT/fm-spawn-zero-ctx-slice.sh"
grep -n -h -C 3 -E 'ZERO_CONTEXT_SKILLS|zero-context-skills|zero_skills|fm-claude-skill-hook\.sh|omp-zero-ctx-skill-picker\.ts|without_ours|skill-picker hooks|kept_hooks|merged_hooks = \{\}|Worker skill selection' "$ROOT/bin/fm-spawn.sh" "$ROOT/bin/fm-spawn-command-lib.sh" >"$SPAWN_SLICE"
DOC_SLICE="$TMP_ROOT/configuration-zero-ctx-slice.md"
awk '/^### Zero-context per-turn skill selection/,/^## /' "$ROOT/docs/configuration.md" >"$DOC_SLICE"

DELIVERABLES=(
  "$ROOT/bin/fm-skill-index.mjs"
  "$ROOT/bin/fm-skill-turn.mjs"
  "$ROOT/bin/fm-claude-skill-hook.sh"
  "$ROOT/bin/fm-typesafe-lib.sh"
  "$ROOT/extensions/omp-zero-ctx-skill-picker.ts"
  "$ROOT/docs/scripts.md"
  "$ROOT/tests/fm-skill-turn-helpers.sh"
  "$ROOT/tests/fm-skill-turn.test.sh"
  "$ROOT/tests/fm-skill-turn-security.test.sh"
  "$ROOT/tests/fm-skill-turn-adapters.test.sh"
  "$SPAWN_SLICE"
  "$DOC_SLICE"
)

if [ -s "$SPAWN_SLICE" ] && [ -s "$DOC_SLICE" ] && python3 "$PIN_SCANNER" "${DELIVERABLES[@]}"; then
  pass "F7 deterministic version-pin scan reports zero model or tool version pins across all delivered Slice 1 files"
else
  fail "F7 version-pin scan found a hardcoded version pin in delivered Slice 1 scope"
fi

check_pin_mutant() {  # <label> <content>
  local label=$1 content=$2 file="$TMP_ROOT/pin-mutant-${1}.txt"
  printf '%s\n' "$content" >"$file"
  if ! python3 "$PIN_SCANNER" "$file" 2>/dev/null; then
    pass "F7 version-pin scan rejects $label mutant non-zero"
  else
    fail "F7 version-pin scan missed $label mutant"
  fi
}

check_pin_mutant "jev-model" "$(printf 'const model = "%s%s-%s.%s.%s";' j ev 1 14 0)"
check_pin_mutant "llm-model" "$(printf 'const model = "%s%s-%s%s-%s"; const alt = "%s%s-%s.%s-codex";' clau de son net 4 g pt 5 2)"
check_pin_mutant "grok-deepseek-model" "$(printf 'const a = "%s%s-%s"; const b = "%s%s-%s%s";' gr ok 4 deep seek r 1)"
check_pin_mutant "node-tool" "$(printf '#!/usr/bin/env %s%s%s' no de 20)"
check_pin_mutant "node-at-colon-tool" "$(printf 'uses: %s%s@%s; image: %s%s:%s' no de 20 no de 20)"
check_pin_mutant "runtime-tool" "$(printf 'requires %s%s.%s and %s%s %s.%s.%s' python 3 12 o mp 18 1 11)"

printf '# all fm-skill-turn security tests passed\n'
