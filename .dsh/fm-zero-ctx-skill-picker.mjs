// Native Cordis zero-context per-turn skill picker plugin for dsh workers.
//
// Loaded only when config/zero-context-skills (or FM_ZERO_CONTEXT_SKILLS=1) opts
// a dsh ship or scout worker in. This plugin strips `skill-filesystem`,
// `tool-skill`, and `skill-search` from every agent preset (bin/fm-dsh.py also
// disables the root and launch-private preset rows), hooks `agent/pre-step` to
// select and inject only the active turn's SKILL.md bodies via
// bin/fm-skill-turn.mjs, and orders compaction resets before the next selection.
import { spawn } from 'node:child_process';
import { createHash, randomUUID } from 'node:crypto';
import fs from 'node:fs';
import { basename, resolve, join } from 'node:path';

export const name = 'firstmate-zero-ctx-skill-picker';

const INBOX_DOORBELL_RE = /^: Firstmate instruction waiting: '([^']*)\/([0-9A-Za-z._-]+\.msg)' in "\$FM_TASK_INBOX"/;
const PRESET_SKILL_IDS = new Set(['skill-filesystem', 'tool-skill', 'skill-search']);
const PRESET_SKILL_NAMES = new Set([
  '@deepseek-ai/dsh-skill-filesystem',
  '@deepseek-ai/dsh-tool-skill',
  './skill-search.mjs',
]);

// Returns the input array itself when nothing needs stripping.
function stripSkillPlugins(rows) {
  if (!Array.isArray(rows)) return rows;
  let changed = false;
  const out = [];
  for (const row of rows) {
    if (PRESET_SKILL_IDS.has(row?.id) || PRESET_SKILL_NAMES.has(row?.name)) {
      changed = true;
      continue;
    }
    const nested = row?.group === true ? stripSkillPlugins(row.config) : row?.config;
    if (row?.group === true && nested !== row.config) {
      changed = true;
      out.push({ ...row, config: nested });
    } else {
      out.push(row);
    }
  }
  return changed ? out : rows;
}

// Presets declared inside the dsh install mount their own plugin trees, which
// launch.yml rows cannot reach, so strip their skill plugins in the live host.
function suppressPresetSkills(ctx) {
  for (const entry of ctx.loader?.entries?.() ?? []) {
    if (entry.options?.name !== '@deepseek-ai/dsh-agent-preset') continue;
    const config = entry.options.config;
    if (config?.plugins) config.plugins = stripSkillPlugins(config.plugins);
  }
  ctx.inject?.(['agentPresets'], (child) => {
    const registry = child.agentPresets;
    const register = registry.register;
    registry.register = function (definition) {
      return register.call(this, { ...definition, plugins: stripSkillPlugins(definition.plugins) });
    };
    for (const record of registry.definitions.values()) {
      const plugins = stripSkillPlugins(record.config.plugins);
      if (plugins === record.config.plugins) continue;
      const previous = record.ready;
      // Replaced synchronously so a session opened from now on waits for the stripped revision.
      record.ready = (async () => {
        await previous;
        record.config = { ...record.config, plugins };
        const old = record.generation;
        record.generation = undefined;
        record.broken = undefined;
        if (old) {
          old.retired = true;
          await registry.collect(old);
        }
        await registry.activate(record);
      })();
    }
  });
}

function sha256Hex(text) {
  return createHash('sha256').update(String(text || ''), 'utf8').digest('hex');
}

function extractUserTexts(messages) {
  if (!Array.isArray(messages)) return [];
  const texts = [];
  for (const msg of messages) {
    if (!msg || msg.role !== 'user') continue;
    if (msg.source?.kind && msg.source.kind !== 'user') continue;
    const parts = [];
    if (typeof msg.content === 'string') {
      parts.push(msg.content);
    } else if (Array.isArray(msg.content)) {
      for (const block of msg.content) {
        if (block && block.type === 'text' && typeof block.text === 'string') {
          parts.push(block.text);
        }
      }
    }
    const text = parts.join('\n').trim();
    if (text) texts.push(text);
  }
  return texts;
}

function expandTaskInboxDoorbells(prompt, taskInboxDir) {
  if (!taskInboxDir || !prompt.includes('$FM_TASK_INBOX')) return prompt;
  const lines = prompt.split('\n');
  const out = [];
  for (const line of lines) {
    const m = line.match(INBOX_DOORBELL_RE);
    if (m && m[1] === basename(taskInboxDir)) {
      const msgPath = join(taskInboxDir, m[2]);
      try {
        const raw = fs.readFileSync(msgPath, 'utf8');
        const msgLines = raw.split('\n');
        const sepIdx = msgLines.indexOf('--');
        if (msgLines[0] === 'schema=fm-task-inbox.v1' && sepIdx > 0) {
          out.push(msgLines.slice(sepIdx + 1).join('\n'));
          continue;
        }
      } catch {
        // Leave unreadable doorbell untouched
      }
    }
    out.push(line);
  }
  return out.join('\n');
}

function reduceLaunchBrief(fmRoot, configDir, stateDir, workerKind, rawPrompt) {
  return new Promise((accept) => {
    const script = [
      'set -euo pipefail',
      'umask 077',
      'mkdir -p "$3"',
      'scratch=$(mktemp -d "$3/dsh-brief.XXXXXX")',
      'trap \'rm -rf -- "$scratch"\' EXIT',
      'cat >"$scratch/brief"',
      '. "$1/bin/fm-typesafe-lib.sh"',
      'if fm_typesafe_brief_task "$scratch/brief" "$2/dispatch-never-send" "$scratch/task" "$4" 2>/dev/null && [ "${FM_TYPESAFE_BRIEF_EXTRACTED:-0}" -eq 1 ] && grep -q "[^[:space:]]" "$scratch/task"; then',
      '  cat "$scratch/task"',
      'else',
      '  exit 1',
      'fi',
    ].join('\n');
    const child = spawn('bash', ['-c', script, '_', fmRoot, configDir, stateDir, workerKind || ''], {
      cwd: fmRoot,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    let stdout = '';
    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (c) => { stdout += c; });
    child.on('error', () => accept({ ok: false, text: '' }));
    child.on('close', (code) => accept({ ok: code === 0 && stdout.trim().length > 0, text: stdout }));
    child.stdin.on('error', () => {});
    child.stdin.end(rawPrompt);
  });
}

function runPicker(fmRoot, args, input, env) {
  return new Promise((accept, reject) => {
    const child = spawn('node', [join(fmRoot, 'bin', 'fm-skill-turn.mjs'), ...args], {
      cwd: fmRoot,
      env,
      stdio: ['pipe', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    child.stdout.setEncoding('utf8');
    child.stderr.setEncoding('utf8');
    child.stdout.on('data', (chunk) => { stdout += chunk; });
    child.stderr.on('data', (chunk) => { stderr += chunk; });
    child.on('error', reject);
    child.on('close', (code) => accept({ code, stdout, stderr }));
    child.stdin.on('error', () => {});
    child.stdin.end(input);
  });
}

function frozenSkillMessage(text) {
  return Object.freeze({
    id: randomUUID(),
    role: 'user',
    source: Object.freeze({ kind: 'system' }),
    content: Object.freeze([Object.freeze({ type: 'text', text })]),
  });
}

export function apply(ctx, config = {}) {
  const fmRoot = resolve(String(config.fmRoot || process.cwd()));
  const fmHome = resolve(String(config.fmHome || fmRoot));
  const configDir = resolve(String(config.configDir || join(fmHome, 'config')));
  const stateDir = resolve(String(config.stateDir || join(fmHome, 'state', 'skill-picker-dsh')));
  const operatorHome = config.operatorHome ? resolve(String(config.operatorHome)) : '';
  const taskInbox = config.taskInbox ? resolve(String(config.taskInbox)) : '';
  const workerKind = String(config.workerKind || '');
  const workspace = resolve(String(config.workspace || process.cwd()));
  const taskId = String(config.taskId || 'dsh-default');
  const runPickerImpl = typeof config._runPicker === 'function' ? config._runPicker : runPicker;

  suppressPresetSkills(ctx);

  let turnSeq = 0;
  let pendingCompact = Promise.resolve();
  const staleSessions = new Set();
  const offeredMessages = new Map();

  const compactSeq = new Map();

  const markStale = (sessionId) => {
    compactSeq.set(sessionId, (compactSeq.get(sessionId) || 0) + 1);
    staleSessions.add(sessionId);
  };

  const resetDelivery = (sessionId) => {
    const seq = compactSeq.get(sessionId);
    pendingCompact = pendingCompact.then(async () => {
      try {
        const res = await runPickerImpl(
          fmRoot,
          ['compact', '--session-id', sessionId, '--state-dir', stateDir],
          '',
          { ...process.env, FM_HOME: fmHome, FM_CONFIG_OVERRIDE: configDir }
        );
        if (res.code !== 0) staleSessions.add(sessionId);
        else if (seq === compactSeq.get(sessionId)) staleSessions.delete(sessionId);
      } catch {
        staleSessions.add(sessionId);
      }
    });
  };

  const drainResets = async () => {
    let seen;
    do {
      seen = pendingCompact;
      await seen;
    } while (seen !== pendingCompact);
  };

  // Returns null when a launch brief cannot be reduced to its permitted sections.
  const selectionText = async (text) => {
    const decoded = text.replace(/^[\s\u2063]+/, '');
    if (!/^FIRSTMATE_OP:\s*v1\s+launch-brief\b/.test(decoded)) return expandTaskInboxDoorbells(text, taskInbox);
    const lines = decoded.split('\n');
    const appendedAt = lines.findLastIndex((line) => line.trim() && !INBOX_DOORBELL_RE.test(line)) + 1;
    const reduced = await reduceLaunchBrief(fmRoot, configDir, stateDir, workerKind, lines.slice(0, appendedAt).join('\n'));
    if (!reduced.ok) return null;
    const steers = [...new Set(lines.slice(appendedAt).filter((line) => INBOX_DOORBELL_RE.test(line)))]
      .map((line) => ({ line, text: expandTaskInboxDoorbells(line, taskInbox) }))
      .filter(({ line, text: expanded }) => expanded !== line)
      .map(({ text: expanded }) => expanded);
    return [expandTaskInboxDoorbells(reduced.text, taskInbox), ...steers].join('\n');
  };

  ctx.on('agent/pre-step', async (payload, next) => {
    const decision = await next();
    if (!decision || decision.kind !== 'enter') return decision;
    const header = payload?.agent?.session?.header;
    if (header?.origin === 'subagent' || (header?.delegationDepth ?? 0) > 0) return decision;

    const texts = extractUserTexts(decision.messages);
    if (!texts.length) return decision;
    const rawPrompt = texts.join('\n');

    const sessionId = String(payload?.agent?.id || taskId);
    const degraded = () => {
      const notice = '<skill-picker-notice status="degraded">\nSkill selection failed for this turn and native skill discovery is disabled. Proceed without selected skills and tell the operator if a skill was expected.\n</skill-picker-notice>';
      return { kind: 'enter', messages: [frozenSkillMessage(notice), ...decision.messages] };
    };

    // Delivery history must match the conversation before this turn selects.
    await drainResets();
    if (offeredMessages.delete(sessionId) || staleSessions.has(sessionId)) {
      resetDelivery(sessionId);
      await drainResets();
      if (staleSessions.has(sessionId)) return degraded();
    }

    const parts = [];
    let forceDegraded = '';
    for (const text of texts) {
      const part = await selectionText(text);
      if (part === null) forceDegraded = 'brief_extract_failed';
      else parts.push(part);
    }
    const prompt = forceDegraded ? '' : parts.join('\n');

    turnSeq += 1;
    const firstMsgId = decision.messages?.[0]?.id;
    const turnId = firstMsgId ? `dsh-${firstMsgId}` : `dsh-t${turnSeq}-${sha256Hex(rawPrompt).slice(0, 12)}`;

    const args = [
      'select',
      '--session-id', sessionId,
      '--turn-id', turnId,
      '--workspace', workspace,
      '--harness', 'dsh',
      '--fm-home', fmHome,
      '--fm-root', fmRoot,
      '--config-dir', configDir,
      '--state-dir', stateDir,
    ];
    if (operatorHome) args.push('--home', operatorHome);
    if (forceDegraded) args.push('--force-privacy-degraded', forceDegraded);

    const env = { ...process.env, FM_HOME: fmHome, FM_CONFIG_OVERRIDE: configDir };
    const input = JSON.stringify({ prompt, assistant_summary: '' });

    // A failed select may already have recorded bodies that never reach the conversation.
    const failed = () => {
      markStale(sessionId);
      return degraded();
    };
    try {
      const res = await runPickerImpl(fmRoot, args, input, env);
      if (res.code === 2) {
        const notice = '<skill-picker-notice status="conflict">\nSkill selection did not run for this turn: its turn id was already used for a different request. Check which skills apply before you act.\n</skill-picker-notice>';
        return { kind: 'enter', messages: [frozenSkillMessage(notice), ...decision.messages] };
      }
      if (res.code !== 0 || !res.stdout.trim()) return failed();
      const parsed = JSON.parse(res.stdout);
      if (!parsed || typeof parsed !== 'object' || typeof parsed.rendered_context !== 'string') return failed();
      const rendered = parsed.rendered_context;
      if (!rendered) return decision;
      const offered = frozenSkillMessage(rendered);
      offeredMessages.set(sessionId, offered.id);
      return { kind: 'enter', messages: [offered, ...decision.messages] };
    } catch {
      return failed();
    }
  });

  ctx.on('session/event', (session, event) => {
    const type = event?.type;
    const sessionId = String(session?.header?.id || taskId);
    if (type === 'user/message' && event.data?.id === offeredMessages.get(sessionId)) {
      offeredMessages.delete(sessionId);
    }
    if (type === 'compaction/end') {
      markStale(sessionId);
      resetDelivery(sessionId);
    }
  });
}
