#!/usr/bin/env bash
# Slice 3-A verification suite for Firstmate's optional dsh zero-context
# per-turn skill picker adapter:
#   - .dsh/fm-zero-ctx-skill-picker.mjs:
#       * agent/pre-step >14 KB inline delivery & subagent skip
#       * FIRSTMATE_OP: v1 launch-brief reduction & fail-closed degraded fallback
#       * never-send and non-task doorbell exclusion, scratch cleanup, split UTF-8 output decoding
#       * operatorHome forwarding via --home
#       * completed-only compaction reset ordered before next selection
#       * reset after an unadmitted offer; retry and degraded notice on reset failure
#       * a queued reset failure survives an earlier reset's success
#       * authenticated schema=fm-task-inbox.v1 steering doorbell expansion
#       * preset-declared skill plugin stripping and active preset re-activation
#   - bin/fm-dsh.py:
#       * launch_patch disabling skill-filesystem, tool-skill, skill-search & inserting picker
#       * disable_preset_skills breaking hardlinks without mutating operator files
#       * resume() toggling skill_picker in place and reconciling interrupted toggles
set -eu

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
# shellcheck source=tests/fm-skill-turn-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-skill-turn-helpers.sh"

command -v node >/dev/null 2>&1 || { printf 'skip: node not found\n'; exit 0; }
command -v python3 >/dev/null 2>&1 || { printf 'skip: python3 not found\n'; exit 0; }
command -v ruby >/dev/null 2>&1 || fail "ruby is required to parse the dsh preset YAML"

fm_skill_turn_init_fixtures fm-skill-turn-slice3

WS="$TMP_ROOT/s3-ws"
HOME_S3="$TMP_ROOT/s3-home"
OP_HOME="$TMP_ROOT/s3-operator-home"
FAKE_HOME="$TMP_ROOT/s3-fake-home"
STATE_S3="$TMP_ROOT/s3-state"
INBOX_S3="$TMP_ROOT/s3-inbox"
mkdir -p "$WS/.agents/skills/tdd" "$WS/.agents/skills/big-s3" \
  "$OP_HOME/.agents/skills/op-only" "$FAKE_HOME" "$HOME_S3/config" "$STATE_S3" "$INBOX_S3"

cat >"$WS/.agents/skills/tdd/SKILL.md" <<'MD'
---
name: tdd
description: Test driven development workflow.
---
# TDD
Write a failing test first, then make it pass.
MD

node -e "const fs=require('node:fs'); fs.writeFileSync(process.argv[1], '---\nname: big-s3\ndescription: Oversized 14KB skill for dsh inline check.\n---\n# Big\n' + 'B'.repeat(14000) + '\n');" "$WS/.agents/skills/big-s3/SKILL.md"

cat >"$OP_HOME/.agents/skills/op-only/SKILL.md" <<'MD'
---
name: op-only
description: Operator home skill discovered via --home.
---
# Operator Only
OPERATOR_HOME_SKILL_BODY_MARKER
MD

cat >"$INBOX_S3/001.msg" <<'MSG'
schema=fm-task-inbox.v1
--
/tdd run inbox steering tests
MSG

cat >"$INBOX_S3/002-unauth.msg" <<'MSG'
not-a-valid-schema
--
/tdd should not expand
MSG

# ---------------------------------------------------------------------------
# 1. dsh Cordis plugin (.dsh/fm-zero-ctx-skill-picker.mjs) behavioral tests
# ---------------------------------------------------------------------------
HOME="$FAKE_HOME" node --input-type=module - "$ROOT" "$WS" "$HOME_S3" "$OP_HOME" "$STATE_S3" "$INBOX_S3" "$TMP_ROOT" <<'JS'
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import { pathToFileURL } from 'node:url';

const [root, ws, fmHome, opHome, stateDir, inboxDir, tmpRoot] = process.argv.slice(2);
const mod = await import(pathToFileURL(path.join(root, '.dsh/fm-zero-ctx-skill-picker.mjs')).href);

function mountPlugin(overrides = {}) {
  const handlers = new Map();
  const fakeCtx = {
    on(event, fn) {
      handlers.set(event, fn);
    },
  };
  mod.apply(fakeCtx, {
    fmRoot: root,
    fmHome,
    configDir: path.join(fmHome, 'config'),
    stateDir: path.join(stateDir, 'dsh-main'),
    operatorHome: opHome,
    taskInbox: inboxDir,
    workerKind: 'ship',
    workspace: ws,
    taskId: 'dsh-task-1',
    ...overrides,
  });
  return handlers;
}

const handlers = mountPlugin();
const preStep = handlers.get('agent/pre-step');
const onEvent = handlers.get('session/event');
assert.equal(typeof preStep, 'function');
assert.equal(typeof onEvent, 'function');

// 1a. Primary agent turn with /big-s3 prepends >14 KB inline skill message
const userMsg = { id: 'msg-1', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: '/big-s3 execute' }] };
const res = await preStep(
  { agent: { id: 'dsh-sess-1', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: [userMsg] },
  async () => ({ kind: 'enter', messages: [userMsg] })
);
assert.equal(res.kind, 'enter');
assert.equal(res.messages.length, 2, 'must prepend skill message before user message');
assert.ok(res.messages[0].content[0].text.includes('B'.repeat(14000)), 'dsh delivers >14 KB skill inline');
assert.equal(res.messages[1], userMsg);

// 1b. Subagent turn is skipped untouched
const subRes = await preStep(
  { agent: { id: 'dsh-sub-1', session: { header: { origin: 'subagent', delegationDepth: 1 } } }, messages: [userMsg] },
  async () => ({ kind: 'enter', messages: [userMsg] })
);
assert.equal(subRes.messages.length, 1, 'subagent turns must be skipped');

// 1c. Authenticated task-inbox doorbell expands and delivers /tdd
const inboxMsg = {
  id: 'msg-inbox-1',
  role: 'user',
  source: { kind: 'user' },
  content: [{ type: 'text', text: `: Firstmate instruction waiting: '${path.basename(inboxDir)}/001.msg' in "$FM_TASK_INBOX"` }],
};
const inboxRes = await preStep(
  { agent: { id: 'dsh-sess-1', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: [inboxMsg] },
  async () => ({ kind: 'enter', messages: [inboxMsg] })
);
assert.equal(inboxRes.messages.length, 2, 'authenticated inbox doorbell must inject skill');
assert.ok(
  inboxRes.messages[0].content[0].text.includes('Write a failing test first, then make it pass.'),
  'inbox doorbell must deliver tdd SKILL.md'
);

// 1d. Unauthenticated task-inbox file is NOT expanded
const unauthMsg = {
  id: 'msg-inbox-2',
  role: 'user',
  source: { kind: 'user' },
  content: [{ type: 'text', text: `: Firstmate instruction waiting: '${path.basename(inboxDir)}/002-unauth.msg' in "$FM_TASK_INBOX"` }],
};
const unauthRes = await preStep(
  { agent: { id: 'dsh-sess-unauth', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: [unauthMsg] },
  async () => ({ kind: 'enter', messages: [unauthMsg] })
);
const unauthInjected = unauthRes.messages.length > 1 ? unauthRes.messages[0].content[0].text : '';
assert.ok(
  !unauthInjected.includes('Write a failing test first, then make it pass.'),
  'unauthenticated inbox file must not expand /tdd'
);

// 1e. operatorHome is forwarded via --home so skills in operatorHome are discovered even with fake HOME
const opHandlers = mountPlugin({ stateDir: path.join(stateDir, 'dsh-ophome') });
const opPreStep = opHandlers.get('agent/pre-step');
const opMsg = { id: 'msg-op-1', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: '/op-only run' }] };
const opRes = await opPreStep(
  { agent: { id: 'dsh-sess-op', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: [opMsg] },
  async () => ({ kind: 'enter', messages: [opMsg] })
);
assert.equal(opRes.messages.length, 2, 'operatorHome skill must be discovered via --home');
assert.ok(
  opRes.messages[0].content[0].text.includes('OPERATOR_HOME_SKILL_BODY_MARKER'),
  'must deliver operatorHome skill body'
);

// 1f. Inline FIRSTMATE_OP: v1 launch-brief reduces to permitted task sections and fails closed on unextractable brief
const spyCalls = [];
const spyHandlers = mountPlugin({
  stateDir: path.join(stateDir, 'dsh-spy'),
  _runPicker: async (_fmRoot, args, input) => {
    spyCalls.push({ args, input: input ? JSON.parse(input) : null });
    return { code: 0, stdout: JSON.stringify({ rendered_context: '' }), stderr: '' };
  },
});
const spyPreStep = spyHandlers.get('agent/pre-step');
const spyOnEvent = spyHandlers.get('session/event');

const validBrief = [
  '\u2063FIRSTMATE_OP: v1 launch-brief: ',
  '',
  '# Worker role',
  'PRIVATE_OPERATOR_CONTEXT_DO_NOT_LEAK',
  '',
  '# Task',
  '',
  "## Captain's intent",
  'Use /tdd to implement the feature.',
  '',
  '## Firstmate spec',
  'Write unit tests first.',
].join('\n');
await spyPreStep(
  {
    agent: { id: 'dsh-spy-1', session: { header: { origin: 'user', delegationDepth: 0 } } },
    messages: [{ id: 'b1', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: validBrief }] }],
  },
  async () => ({ kind: 'enter', messages: [{ id: 'b1', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: validBrief }] }] })
);
assert.equal(spyCalls.length, 1);
assert.ok(spyCalls[0].input.prompt.includes('/tdd'), 'reduced brief must retain task section');
assert.ok(!spyCalls[0].input.prompt.includes('PRIVATE_OPERATOR_CONTEXT_DO_NOT_LEAK'), 'reduced brief must strip non-task sections');
assert.ok(!spyCalls[0].args.includes('--force-privacy-degraded'), 'valid brief extraction must not force degraded');
assert.ok(spyCalls[0].args.includes('--home') && spyCalls[0].args.includes(opHome), 'must pass --home operatorHome');

const brokenBrief = '\u2063FIRSTMATE_OP: v1 launch-brief: \n\nNo task headings at all.\nSECRET_TOKEN_XYZ\n';
await spyPreStep(
  {
    agent: { id: 'dsh-spy-1', session: { header: { origin: 'user', delegationDepth: 0 } } },
    messages: [{ id: 'b2', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: brokenBrief }] }],
  },
  async () => ({ kind: 'enter', messages: [{ id: 'b2', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: brokenBrief }] }] })
);
assert.equal(spyCalls.length, 2);
assert.equal(spyCalls[1].input.prompt, '', 'failed brief extraction must blank prompt');
const degIdx = spyCalls[1].args.indexOf('--force-privacy-degraded');
assert.ok(degIdx >= 0 && spyCalls[1].args[degIdx + 1] === 'brief_extract_failed', 'failed brief extraction must force privacy degraded');

// 1f2. Doorbells appended to a relaunch brief reach the picker without widening the brief
const relaunchBrief = [
  validBrief,
  '',
  `: Firstmate instruction waiting: '${path.basename(inboxDir)}/001.msg' in "$FM_TASK_INBOX" - act`,
  `: Firstmate instruction waiting: '${path.basename(inboxDir)}/002-unauth.msg' in "$FM_TASK_INBOX" - act`,
].join('\n');
const relaunchMsg = { id: 'b3', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: relaunchBrief }] };
await spyPreStep(
  { agent: { id: 'dsh-spy-2', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: [relaunchMsg] },
  async () => ({ kind: 'enter', messages: [relaunchMsg] })
);
const relaunchPrompt = spyCalls.at(-1).input.prompt;
assert.ok(relaunchPrompt.includes('/tdd run inbox steering tests'), 'surviving steer must reach the picker');
assert.ok(relaunchPrompt.includes('Write unit tests first.'), 'task sections retained');
assert.ok(!relaunchPrompt.includes('PRIVATE_OPERATOR_CONTEXT_DO_NOT_LEAK'), 'privacy boundary retained');
assert.ok(!relaunchPrompt.includes('should not expand') && !relaunchPrompt.includes('002-unauth'), 'unauthenticated doorbell dropped');

// 1f2a. Each batched message is reduced on its own, so steering claimed ahead of the brief cannot unanchor it
const textMsg = (id, text) => ({ id, role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text }] });
const batch = [textMsg('q1', 'queued steering first'), textMsg('q2', validBrief)];
await spyPreStep(
  { agent: { id: 'dsh-spy-batch', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: batch },
  async () => ({ kind: 'enter', messages: batch })
);
const batchPrompt = spyCalls.at(-1).input.prompt;
assert.ok(batchPrompt.includes('queued steering first') && batchPrompt.includes('Write unit tests first.'), 'steering and task sections retained');
assert.ok(!batchPrompt.includes('PRIVATE_OPERATOR_CONTEXT_DO_NOT_LEAK'), 'batched brief must still be reduced');

// 1f2a2. A doorbell naming another task's inbox never opens this task's same-named record
const foreignLine = `: Firstmate instruction waiting: 'other-task.inbox/001.msg' in "$FM_TASK_INBOX" - act`;
for (const [id, text] of [['f1', foreignLine], ['f2', `${validBrief}\n\n${foreignLine}`]]) {
  const messages = [textMsg(id, text)];
  await spyPreStep(
    { agent: { id: `dsh-spy-${id}`, session: { header: { origin: 'user', delegationDepth: 0 } } }, messages },
    async () => ({ kind: 'enter', messages })
  );
  assert.ok(!spyCalls.at(-1).input.prompt.includes('run inbox steering tests'), 'foreign doorbell must not be expanded');
}

// 1f2b. A doorbell inside a never-send region of the brief is never expanded
const markedConfig = path.join(tmpRoot, 's3-marked-config');
fs.mkdirSync(markedConfig, { recursive: true });
fs.writeFileSync(path.join(markedConfig, 'dispatch-never-send'), '# dispatch-never-send marked-sections\n');
fs.writeFileSync(path.join(inboxDir, '003.msg'), 'schema=fm-task-inbox.v1\n--\nPROTECTED_STEER_BODY\n');
const markedCalls = [];
const expansionStateDir = path.join(stateDir, 'dsh-$(true)-marked');
const markedHandlers = mountPlugin({
  configDir: markedConfig,
  stateDir: expansionStateDir,
  _runPicker: async (_fmRoot, _args, input) => {
    markedCalls.push(JSON.parse(input));
    return { code: 0, stdout: JSON.stringify({ rendered_context: '' }), stderr: '' };
  },
});
fs.writeFileSync(path.join(inboxDir, '004.msg'), 'schema=fm-task-inbox.v1\n--\nNON_TASK_STEER_BODY\n');
fs.writeFileSync(path.join(inboxDir, '005.msg'), 'schema=fm-task-inbox.v1\n--\nTASK_SECTION_STEER_BODY\n');
const markedBrief = [
  validBrief,
  `: Firstmate instruction waiting: '${path.basename(inboxDir)}/005.msg' in "$FM_TASK_INBOX" - act`,
  '',
  '# Worker role',
  `: Firstmate instruction waiting: '${path.basename(inboxDir)}/004.msg' in "$FM_TASK_INBOX" - act`,
  'Role boilerplate.',
  '',
  '<!-- dispatch-never-send:start -->',
  `: Firstmate instruction waiting: '${path.basename(inboxDir)}/003.msg' in "$FM_TASK_INBOX" - act`,
  '<!-- dispatch-never-send:end -->',
  `: Firstmate instruction waiting: '${path.basename(inboxDir)}/001.msg' in "$FM_TASK_INBOX" - act`,
].join('\n');
const markedMsg = { id: 'm1', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: markedBrief }] };
await markedHandlers.get('agent/pre-step')(
  { agent: { id: 'dsh-marked-1', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: [markedMsg] },
  async () => ({ kind: 'enter', messages: [markedMsg] })
);
assert.ok(!markedCalls[0].prompt.includes('PROTECTED_STEER_BODY'), 'protected doorbell must not be expanded');
assert.ok(markedCalls[0].prompt.includes('/tdd run inbox steering tests'), 'appended doorbell retained');
assert.ok(markedCalls[0].prompt.includes('TASK_SECTION_STEER_BODY'), 'task-section doorbell retained');
assert.ok(!markedCalls[0].prompt.includes('NON_TASK_STEER_BODY'), 'non-task doorbell must not be expanded');
assert.deepEqual(
  fs.readdirSync(expansionStateDir).filter((n) => n.startsWith('dsh-brief.')),
  [],
  'brief scratch must be removed when the state path holds shell syntax'
);

// 1f2c. Multibyte characters split across pipe chunks survive both subprocess readers
const splitRoot = path.join(tmpRoot, 's3-split-root');
fs.mkdirSync(path.join(splitRoot, 'bin'), { recursive: true });
fs.writeFileSync(path.join(splitRoot, 'bin', 'fm-typesafe-lib.sh'), [
  'fm_typesafe_brief_task() { printf "task\\n" >"$3"; FM_TYPESAFE_BRIEF_EXTRACTED=1; }',
  'cat() { if [ "$#" -eq 0 ]; then command cat; else printf \'caf\\303\'; sleep 0.2; printf \'\\251\\n\'; fi; }',
  '',
].join('\n'));
fs.writeFileSync(path.join(splitRoot, 'bin', 'fm-skill-turn.mjs'), [
  "import fs from 'node:fs';",
  "const input = JSON.parse(fs.readFileSync(0, 'utf8'));",
  "const out = Buffer.from(JSON.stringify({ rendered_context: `\u00e9|${input.prompt}` }));",
  'const cut = out.indexOf(0xc3) + 1;',
  'process.stdout.write(out.subarray(0, cut));',
  'setTimeout(() => process.stdout.write(out.subarray(cut)), 200);', // fixed-wait: pacing - the fake splits its output across a delay; nothing here decides pass/fail
  '',
].join('\n'));
const splitHandlers = mountPlugin({ fmRoot: splitRoot, stateDir: path.join(stateDir, 'dsh-split') });
const splitMsg = { id: 's1', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: validBrief }] };
const splitDecision = await splitHandlers.get('agent/pre-step')(
  { agent: { id: 'dsh-split-1', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: [splitMsg] },
  async () => ({ kind: 'enter', messages: [splitMsg] })
);
assert.equal(splitDecision.messages[0].content[0].text, '\u00e9|caf\u00e9\n', 'split multibyte output must decode intact');

// 1f3. An offered skill message that was never admitted resets delivery before the next select
const offerCalls = [];
let compactResult = 0;
const offerHandlers = mountPlugin({
  stateDir: path.join(stateDir, 'dsh-offer'),
  _runPicker: async (_fmRoot, args) => {
    offerCalls.push(args[0]);
    if (args[0] === 'compact') {
      if (compactResult === 'throw') throw new Error('spawn failed');
      return { code: compactResult, stdout: '', stderr: '' };
    }
    return { code: 0, stdout: JSON.stringify({ rendered_context: 'BODY' }), stderr: '' };
  },
});
const offerTurn = (id) => {
  const msg = { id, role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: '/tdd go' }] };
  return offerHandlers.get('agent/pre-step')(
    { agent: { id: 'dsh-o-1', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: [msg] },
    async () => ({ kind: 'enter', messages: [msg] })
  );
};
const emit = (event) => offerHandlers.get('session/event')({ header: { id: 'dsh-o-1' } }, event);
const admit = (decision) => emit({ type: 'user/message', data: decision.messages[0] });
await offerTurn('o1');
await offerTurn('o2');
assert.deepEqual(offerCalls.splice(0), ['select', 'compact', 'select'], 'unadmitted offer must reset before select');
admit(await offerTurn('o3'));
offerCalls.splice(0);
admit(await offerTurn('o4'));
assert.deepEqual(offerCalls.splice(0), ['select'], 'admitted offer must not reset');

// 1f4. A failed compaction reset is retried, and never lets selection run on stale history
for (const failure of [1, 'throw']) {
  compactResult = failure;
  emit({ type: 'compaction/end' });
  const blocked = await offerTurn(`f-${failure}`);
  assert.deepEqual(offerCalls.splice(0), ['compact', 'compact'], 'failed reset is retried and select is withheld');
  assert.ok(blocked.messages[0].content[0].text.includes('status="degraded"'), 'degraded notice expected');
  compactResult = 0;
  admit(await offerTurn(`r-${failure}`));
  assert.deepEqual(offerCalls.splice(0), ['compact', 'select'], 'recovered reset precedes select');
}

// 1f5. An earlier successful reset never clears a later queued reset's failure
const queuedCodes = [0, 1, 1];
const queuedCalls = [];
const queuedHandlers = mountPlugin({
  stateDir: path.join(stateDir, 'dsh-queued'),
  _runPicker: async (_fmRoot, args) => {
    queuedCalls.push(args[0]);
    const code = args[0] === 'compact' ? queuedCodes.shift() ?? 0 : 0;
    return { code, stdout: JSON.stringify({ rendered_context: '' }), stderr: '' };
  },
});
for (let i = 0; i < 2; i += 1) {
  queuedHandlers.get('session/event')({ header: { id: 'dsh-q-1' } }, { type: 'compaction/end' });
}
const queuedMsg = { id: 'q1', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: 'hello' }] };
const queuedDecision = await queuedHandlers.get('agent/pre-step')(
  { agent: { id: 'dsh-q-1', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: [queuedMsg] },
  async () => ({ kind: 'enter', messages: [queuedMsg] })
);
assert.deepEqual(queuedCalls, ['compact', 'compact', 'compact'], 'later failure must retry the reset and withhold select');
assert.ok(queuedDecision.messages[0].content[0].text.includes('status="degraded"'), 'degraded notice expected');

// 1g. Picker process failure or invalid output surfaces a degraded notice instead of silently proceeding
for (const [label, result] of [
  ['non-zero exit', async () => ({ code: 1, stdout: '', stderr: 'boom' })],
  ['empty stdout', async () => ({ code: 0, stdout: '', stderr: '' })],
  ['invalid json', async () => ({ code: 0, stdout: 'not json', stderr: '' })],
  ['spawn error', async () => { throw new Error('spawn failed'); }],
]) {
  const failHandlers = mountPlugin({ stateDir: path.join(stateDir, 'dsh-fail'), _runPicker: result });
  const failMsg = { id: 'f1', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: '/tdd go' }] };
  const failed = await failHandlers.get('agent/pre-step')(
    { agent: { id: 'dsh-fail-1', session: { header: { origin: 'user', delegationDepth: 0 } } }, messages: [failMsg] },
    async () => ({ kind: 'enter', messages: [failMsg] })
  );
  assert.equal(failed.messages.length, 2, `${label}: must prepend a notice`);
  assert.ok(failed.messages[0].content[0].text.includes('status="degraded"'), `${label}: degraded notice expected`);
  assert.equal(failed.messages[1], failMsg, `${label}: original message preserved`);
}

// 1g. Compaction ordering: compaction/start is ignored; compaction/end completes BEFORE next select starts
const order = [];
const compactHandlers = mountPlugin({
  stateDir: path.join(stateDir, 'dsh-compact'),
  _runPicker: async (_fmRoot, args) => {
    const cmd = args[0];
    order.push(`${cmd}:start`);
    if (cmd === 'compact') {
      await new Promise((r) => setTimeout(r, 40));
    }
    order.push(`${cmd}:end`);
    return { code: 0, stdout: JSON.stringify({ rendered_context: '' }), stderr: '' };
  },
});
const cPreStep = compactHandlers.get('agent/pre-step');
const cOnEvent = compactHandlers.get('session/event');

cOnEvent({ header: { id: 'dsh-c-1' } }, { type: 'compaction/start' });
assert.deepEqual(order, [], 'compaction/start must not trigger compact reset');

cOnEvent({ header: { id: 'dsh-c-1' } }, { type: 'compaction/end' });
await cPreStep(
  {
    agent: { id: 'dsh-c-1', session: { header: { origin: 'user', delegationDepth: 0 } } },
    messages: [{ id: 'c1', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: 'hello' }] }],
  },
  async () => ({ kind: 'enter', messages: [{ id: 'c1', role: 'user', source: { kind: 'user' }, content: [{ type: 'text', text: 'hello' }] }] })
);
assert.deepEqual(order, ['compact:start', 'compact:end', 'select:start', 'select:end'], 'compact reset must complete before next select starts');

// 1h. Preset-declared skill plugins are stripped from pending rows, future registrations and active presets
const presetPlugins = () => [
  { id: 'keep', name: '@deepseek-ai/dsh-tool-fs' },
  { id: 'skill-filesystem', name: '@deepseek-ai/dsh-skill-filesystem' },
  { id: 'renamed', name: '@deepseek-ai/dsh-tool-skill' },
  { id: 'nest', name: 'cordis:group', group: true, config: [
    { id: 'skill-search', name: './skill-search.mjs' },
    { id: 'nested-keep', name: '@deepseek-ai/dsh-tool-web' },
  ] },
];
const ids = (rows) => rows.flatMap((row) => (row.group ? [row.id, ...ids(row.config)] : [row.id]));
const stripped = ['keep', 'nest', 'nested-keep'];
const pendingEntry = { options: { name: '@deepseek-ai/dsh-agent-preset', config: { id: 'standard', plugins: presetPlugins() } } };
const oldGeneration = { retired: false };
const activeRecord = { config: { id: 'ptc', plugins: presetPlugins() }, generation: oldGeneration };
let releaseReady;
activeRecord.ready = new Promise((r) => { releaseReady = r; });
const registered = [];
const lifecycle = [];
const registry = {
  definitions: new Map([['ptc', activeRecord]]),
  async register(definition) { registered.push({ self: this, definition }); return 'disposer'; },
  async collect(generation) { lifecycle.push(['collect', generation === oldGeneration, generation.retired]); },
  async activate(record) { lifecycle.push(['activate', ids(record.config.plugins)]); record.generation = { retired: false }; },
};
mod.apply({
  on() {},
  loader: { entries: () => [pendingEntry] },
  inject(deps, fn) { assert.deepEqual(deps, ['agentPresets']); fn({ agentPresets: registry }); },
}, { fmRoot: root, fmHome });
assert.deepEqual(ids(pendingEntry.options.config.plugins), stripped, 'pending preset row must be stripped');
assert.equal(await registry.register({ id: 'later', plugins: presetPlugins() }), 'disposer');
assert.equal(registered[0].self, registry, 'register must keep its caller receiver');
assert.deepEqual(ids(registered[0].definition.plugins), stripped, 'future registration must be stripped');
assert.deepEqual(lifecycle, [], 're-activation must wait for the first activation');
releaseReady();
await activeRecord.ready;
assert.deepEqual(lifecycle, [['collect', true, true], ['activate', stripped]], 'active preset must retire and re-activate');
JS
pass "S3-A .dsh/fm-zero-ctx-skill-picker.mjs passes inline >14KB, subagent skip, brief reduction, --home, inbox doorbell, compaction ordering, and preset skill stripping"

# ---------------------------------------------------------------------------
# 2. bin/fm-dsh.py: launch_patch, disable_preset_skills (hardlink-safe), resume() guard
# ---------------------------------------------------------------------------
python3 - "$ROOT" "$WS" "$TMP_ROOT" <<'PY'
import importlib.util, io, json, os, pathlib, subprocess, sys
from contextlib import redirect_stdout

root, ws, tmp = sys.argv[1:4]
tmp_p = pathlib.Path(tmp)
spec = importlib.util.spec_from_file_location("fm_dsh", pathlib.Path(root) / "bin/fm-dsh.py")
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)

def load_yaml(path):
    return json.loads(subprocess.check_output(
        ["ruby", "-ryaml", "-rjson", "-e", "print JSON.generate(YAML.safe_load(File.read(ARGV[0])))", str(path)]
    ))

# 2a. launch_patch default vs opted-in
base = mod.launch_patch("deepseek-chat", "default", ws, tmp_p / "dsh", "")
assert not any(r.get("id") == "skill-filesystem" for r in base), "default dsh patch must stay unchanged"

sp = {"fmRoot": root, "fmHome": root, "configDir": root + "/config", "stateDir": tmp + "/sp", "workspace": ws, "taskId": "t-dsh"}
opted = mod.launch_patch("deepseek-chat", "default", ws, tmp_p / "dsh", "", skill_picker=sp)
assert any(r == {"id": "skill-filesystem", "disabled": True} for r in opted)
assert any(r == {"id": "tool-skill", "disabled": True} for r in opted)
assert any(r == {"id": "skill-search", "disabled": True} for r in opted)
inserts = [item for r in opted for item in r.get("insert", [])]
assert any(i.get("id") == "firstmate-zero-ctx-skill-picker" and i.get("name", "").endswith(".dsh/fm-zero-ctx-skill-picker.mjs") for i in inserts)

# 2b. disable_preset_skills patches preset agent.cordis.yml and breaks hardlinks
orig_dir = tmp_p / "dsh-orig-nm" / "@dsh" / "preset"
prof_dir = tmp_p / "dsh-prof-nm" / "@dsh" / "preset"
orig_dir.mkdir(parents=True)
prof_dir.mkdir(parents=True)
orig_yml = orig_dir / "agent.cordis.yml"
orig_text = (
    "- id: skill-filesystem\n"
    "  name: '@dsh/skill-filesystem'\n"
    "- id: tool-skill\n"
    "  name: '@dsh/tool-skill'\n"
    "- id: skill-search\n"
    "  name: '@dsh/skill-search'\n"
    "- id: keep-me\n"
    "  name: '@dsh/keep-me'\n"
)
orig_yml.write_text(orig_text, encoding="utf-8")
disabled_rows = [
    {**row, "disabled": True} if row["id"] in ("skill-filesystem", "tool-skill", "skill-search") else row
    for row in load_yaml(orig_yml)
]
prof_yml = prof_dir / "agent.cordis.yml"
os.link(orig_yml, prof_yml)
assert os.stat(orig_yml).st_ino == os.stat(prof_yml).st_ino

patched = mod.disable_preset_skills(tmp_p / "dsh-prof-nm")
assert patched == 1, f"expected 1 patched file, got {patched}"
assert os.stat(orig_yml).st_ino != os.stat(prof_yml).st_ino, "must break hardlink before writing"
assert orig_yml.read_text(encoding="utf-8") == orig_text, "operator file must remain untouched"
assert load_yaml(prof_yml) == disabled_rows, "only the skill rows must be disabled"
assert mod.disable_preset_skills(tmp_p / "dsh-prof-nm") == 0, "second run must be idempotent"

# 2c. resume() toggles skill_picker in place
state_dir = tmp_p / "dsh-resume-state"
gen_root = state_dir / "task1.dsh" / "gen1"
sess_dir = gen_root / "dsh" / "sessions" / "p1" / "s1"
sess_dir.mkdir(parents=True)
ws_real = str(pathlib.Path(ws).resolve())
sess_id = "11111111-1111-4111-8111-111111111111"
(sess_dir / "session.v1.jsonl").write_text(
    json.dumps({"type": "session", "id": sess_id, "delegationDepth": 0, "cwd": ws_real}) + "\n",
    encoding="utf-8",
)
binding_path = state_dir / "task1.dsh-session"
binding_path.write_text(json.dumps({
    "root": str(gen_root),
    "cwd": ws_real,
    "generation": "gen1",
    "model": "deepseek-chat",
    "effort": "",
    "primary_root": None,
    "skill_picker_enabled": True,
    "skill_picker": sp,
}), encoding="utf-8")

# Matching skill_picker_enabled=True resumes cleanly
import hashlib
picker_sessions = pathlib.Path(sp["stateDir"]) / "skill-picker-sessions"
picker_sessions.mkdir(parents=True)
picker_file = picker_sessions / ("s_" + hashlib.sha256(sess_id.encode()).hexdigest() + ".json")
stale_state = json.dumps({"schema_version": 1, "active_skills": [], "injected_skills": {"stale-skill": {"hash": "x"}}, "prior_turns": [], "turns_by_id": {}, "turn_order": [], "evicted_turn_hashes": {}, "compaction_epoch": 0})
picker_file.write_text(stale_state, encoding="utf-8")
buf = io.StringIO()
with redirect_stdout(buf):
    mod.resume([str(state_dir), "task1", "deepseek/deepseek-chat", "default", ws], skill_picker=sp)
assert buf.getvalue().strip() == str(gen_root), f"expected resume root, got {buf.getvalue()!r}"
resumed_state = json.loads(picker_file.read_text())
assert resumed_state["injected_skills"] == {} and resumed_state["compaction_epoch"] == 1, "same-mode resume must reset picker delivery state"

# Toggling skill_picker off restores the saved preset and keeps the session
nm = gen_root / "dsh" / "profiles" / "dsh-tui" / "node_modules" / "@dsh" / "preset"
nm.mkdir(parents=True)
(nm / "agent.cordis.yml").write_text(orig_text, encoding="utf-8")
assert mod.disable_preset_skills(gen_root / "dsh" / "profiles" / "dsh-tui" / "node_modules") == 1
assert load_yaml(nm / "agent.cordis.yml") == disabled_rows

buf2 = io.StringIO()
with redirect_stdout(buf2):
    mod.resume([str(state_dir), "task1", "deepseek/deepseek-chat", "default", ws], skill_picker=None)
assert buf2.getvalue().strip() == str(gen_root), f"toggle off must resume in place, got {buf2.getvalue()!r}"
assert (nm / "agent.cordis.yml").read_text(encoding="utf-8") == orig_text, "toggle off must restore the original preset"
assert (sess_dir / "session.v1.jsonl").is_file(), "session log must be preserved"
off_binding = json.loads(binding_path.read_text())
assert off_binding["skill_picker_enabled"] is False and "skill_picker" not in off_binding

# Toggling skill_picker back on patches the preset in place and keeps the session
picker_file.write_text(stale_state, encoding="utf-8")
buf3 = io.StringIO()
with redirect_stdout(buf3):
    mod.resume([str(state_dir), "task1", "deepseek/deepseek-chat", "default", ws], skill_picker=sp)
assert buf3.getvalue().strip() == str(gen_root), f"toggle on must resume in place, got {buf3.getvalue()!r}"
assert load_yaml(nm / "agent.cordis.yml") == disabled_rows
assert (sess_dir / "session.v1.jsonl").is_file(), "session log must be preserved"
on_binding = json.loads(binding_path.read_text())
assert on_binding["skill_picker_enabled"] is True and on_binding["skill_picker"] == sp
reset_state = json.loads(picker_file.read_text())
assert reset_state["injected_skills"] == {} and reset_state["compaction_epoch"] == 1, "opt-in must reset picker delivery state"
assert on_binding["preset_skills_reversible"] is True

# An already-disabled preset (nothing patched, no backup) still opts out in place
for backup in gen_root.rglob("*.fm-orig"):
    backup.unlink()
buf5 = io.StringIO()
with redirect_stdout(buf5):
    mod.resume([str(state_dir), "task1", "deepseek/deepseek-chat", "default", ws], skill_picker=None)
assert buf5.getvalue().strip() == str(gen_root), f"no-change preset opt-out must resume in place, got {buf5.getvalue()!r}"
assert (sess_dir / "session.v1.jsonl").is_file()
binding_path.write_text(json.dumps({**json.loads(binding_path.read_text()), "skill_picker_enabled": True, "skill_picker": sp}), encoding="utf-8")

# Toggling off a legacy generation with no saved preset refuses resume
# Opting out reconciles an opt-in interrupted before the binding was written
interrupted = {**json.loads(binding_path.read_text()), "skill_picker_enabled": False}
interrupted.pop("skill_picker", None)
interrupted.pop("preset_skills_reversible", None)
binding_path.write_text(json.dumps(interrupted), encoding="utf-8")
(nm / "agent.cordis.yml").write_text(orig_text, encoding="utf-8")
assert mod.disable_preset_skills(gen_root / "dsh" / "profiles" / "dsh-tui" / "node_modules") == 1
buf6 = io.StringIO()
with redirect_stdout(buf6):
    mod.resume([str(state_dir), "task1", "deepseek/deepseek-chat", "default", ws], skill_picker=None)
assert buf6.getvalue().strip() == str(gen_root)
assert (nm / "agent.cordis.yml").read_text(encoding="utf-8") == orig_text, "interrupted opt-in must be reconciled"

# Retrying opt-in after an interrupted opt-out disables the restored preset again
binding_path.write_text(json.dumps({**json.loads(binding_path.read_text()), "skill_picker_enabled": True, "skill_picker": sp, "preset_skills_reversible": True}), encoding="utf-8")
with redirect_stdout(io.StringIO()):
    mod.resume([str(state_dir), "task1", "deepseek/deepseek-chat", "default", ws], skill_picker=sp)
assert load_yaml(nm / "agent.cordis.yml") == disabled_rows
for backup in gen_root.rglob("*.fm-orig"):
    backup.unlink()

legacy = json.loads(binding_path.read_text())
legacy.pop("preset_skills_reversible", None)
legacy["skill_picker_enabled"] = True
legacy["skill_picker"] = sp
binding_path.write_text(json.dumps(legacy), encoding="utf-8")
buf4 = io.StringIO()
with redirect_stdout(buf4):
    mod.resume([str(state_dir), "task1", "deepseek/deepseek-chat", "default", ws], skill_picker=None)
assert buf4.getvalue().strip() == "", f"legacy toggle off must refuse resume, got {buf4.getvalue()!r}"
PY
pass "S3-A bin/fm-dsh.py passes launch_patch, hardlink-safe disable_preset_skills, and resume skill_picker_enabled guard"

printf '# all fm-skill-turn-slice3 tests passed\n'
