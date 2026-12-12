#!/usr/bin/env node
// Per-turn zero-context skill picker CLI for Firstmate (Claude Code, omp, and future adapters).
// Usage:
//   node bin/fm-skill-turn.mjs select --session-id <id> --turn-id <id> --workspace <dir>
//        --harness <claude|claude-proxy|omp|dsh> [--fm-home <dir>] [--fm-root <dir>] [--home <dir>]
//        [--config-dir <dir>] [--state-dir <dir>] [--overflow-dir <dir>] [--cache <path>]
//        [--no-cache] [--root <label>=<dir>]... [--only-roots] [--profile <recall|precision>]
//        [--force-privacy-degraded <reason>] [--request-identity-sha256 <64-hex>]
//        [--doorbell-identity-sha256 <64-hex>] [--request-identity-unopened] < turn.json
//   node bin/fm-skill-turn.mjs compact --session-id <id> [--state-dir <dir>]
//   node bin/fm-skill-turn.mjs --help
//
// --turn-id is the host event's identity: the adapters pass the host's own id, or derive one
// that a retry of the same event repeats and a different event does not.
//
// --force-privacy-degraded <reason> makes the turn local only: no provider request is built or
// sent, and the turn takes the degraded_privacy path with the given reason. The caller uses it
// when it could not prepare safe text for part of the prompt, and leaves that part out.
//
// --request-identity-sha256 <64-hex> stands for the prompt in the idempotency hash. The caller
// gives the digest of the original host input when the prompt text it passes can differ between
// retries of that input (a launch brief that is extracted on one try and withheld on another).
//
// Pipeline:
//   Stage 0A: Race-free atomic session lock + canonical base request SHA-256 idempotency; a
//             replay revalidates its recorded skills and makes 0 provider calls.
//   Stage 0S: Never-send marked regions leave the prompt, the assistant summary, every stored
//             prior turn, and every serialized skill description before matching, sending, or
//             persisting.
//   Stage 0B: Explicit leading /<skill> or /skill:<skill> fast-path (0 API calls); a skill with
//             user-invocable: false is refused there (not_user_invocable).
//   Stage 0C: Prior active + deterministic wake hints + workspace-scoped BM25 shortlist (cap 18;
//             up to 8 slots held for wake hints and current-turn matches when there are any).
//             Outbound prior-active and recent-conversation skill lists are bounded to the same
//             18-entry cap (with 320-char descriptions) so remote payloads stay O(1) after
//             accumulated degraded turns without dropping unevaluated required active skills on
//             non-pivot recovery. disable-model-invocation does not exclude a skill from automatic
//             selection.
//   Stage 1:  Fail-closed full-payload privacy check via bin/fm-typesafe-lib.sh over prompt,
//             prior turns, AND candidate descriptions (and unreadable policy -> 0 outbound bytes),
//             then again over each provider's own request, model included, before its transport.
//   Stage 2:  Single-call TypeSafe Jev multi-label noul verification -> OpenRouter fallback on
//             5xx/429/timeout -> observable <mandatory-skill-candidate> near-miss notices.
//   Stage 3:  Mandatory-preserving local degraded fallback on privacy withholding or dual outage.
//             It keeps every prior active skill and deactivates none.
//   Stage 4:  Delivery-time realpath + narrow-root + SHA-256 revalidation inside selectTurn(),
//             compaction-aware inline deduplication, and atomic 0600 session-state commit.
//             A skill already delivered in the session is delivered in full again when its
//             SKILL.md content or the folder it resolves from changed.
//             An inline body follows a base-directory line naming the folder where the skill was
//             discovered, resolved to a real path; it is not the SKILL.md realpath, which is the
//             shared template's folder when SKILL.md is a link.
//             With --harness claude the whole context stays within 9,500 characters: bodies
//             that do not fit become delivery="read_required" pointers (largest net reduction
//             first, skipping bodies already shorter than their pointer), then
//             near-miss notices are dropped, continue stubs become one shared name list,
//             the degraded notice names fewer skills, and last a bounded summary keeps the
//             degraded reason and writes a private 0600 overflow manifest with every
//             deactivated, selected (plus SKILL.md path), and refused skill name whenever it
//             names a selected or refused skill or omits any name.
//             With --harness claude-proxy (TeamClaude wire injection) or --harness omp,
//             full SKILL.md bodies are delivered inline without the 9,500-character hook cap.
//             A skill refused at delivery is named, with its reason code, in a refused notice;
//             skill_folder_unresolvable means the discovery folder could not be resolved, and
//             skill_folder_outside_authorized_roots that it resolves outside every authorized skill root.
//
// Exit codes: 0 on success/degraded/refused_source, 2 on turn_id conflict, 1 on usage/fatal error.

import { execFileSync } from 'node:child_process';
import { createHash, randomBytes } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { performance } from 'node:perf_hooks';
import { fileURLToPath } from 'node:url';
import { authorizeSkillFile, buildSkillIndex, DEFAULT_FM_ROOT, isInsideAuthorizedRoots } from './fm-skill-index.mjs';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const TYPESAFE_LIB = path.join(__dirname, 'fm-typesafe-lib.sh');

let JevClient, noul;
try {
  ({ JevClient } = await import('./ten-levels/src/core/client.ts'));
  ({ noul } = await import('./ten-levels/src/core/helpers.ts'));
} catch (err) {
  process.stderr.write(`fm-skill-turn error: could not load vendored Jev client: ${err.message}\n`);
  process.exit(1);
}

const DEFAULT_CALL_TIMEOUT_MS = 10_000;
const NEAR_MISS_MANDATORY_FLOOR = 0.25;
const MAX_SHORTLIST = 18;
const FRESH_RESERVE = 8;
const MAX_DESC_CHARS = 320;
// Claude Code replaces hook additionalContext above 10,000 characters with a short preview.
const CLAUDE_CONTEXT_BUDGET = 9_500;

const PROFILES = {
  recall: { mandatoryThreshold: 0.40, optionalThreshold: 0.50 },
  precision: { mandatoryThreshold: 0.50, optionalThreshold: 0.70 },
};

const STOPWORDS = new Set([
  'a','an','the','and','or','but','if','then','else','when','for','to','of','in','on','at','by','with',
  'from','as','is','are','was','were','be','been','being','it','its','this','that','these','those',
  'do','does','did','can','could','should','would','will','may','might','must','have','has','had',
  'use','using','used','any','all','not','no','only','also','about','into','over','before','after',
  'your','our','my','their','you','we','they','i','me','us','what','which','how','why','where','who',
  'now','just','very','more','most','some','each','other','than','so','up','out','make','run','get',
]);

const ALIAS_EXPANSIONS = [
  [/\bpull request\b/i, ' pr '],
  [/\bpr\b/i, ' pull request '],
  [/\bci\/cd\b/i, ' ci cd pipeline '],
  [/\bkv\b/i, ' cloudflare kv '],
];

const DEFAULT_MAX_RETAINED_TURNS = 200;
const MAX_RETAINED_TURNS = (() => {
  if (process.env.FM_TEST_SEAM === '1' && process.env.FM_SKILL_MAX_TURNS) {
    const n = Number.parseInt(process.env.FM_SKILL_MAX_TURNS, 10);
    if (Number.isInteger(n) && n >= 1 && n <= DEFAULT_MAX_RETAINED_TURNS) return n;
  }
  return DEFAULT_MAX_RETAINED_TURNS;
})();

function compileMandatoryTriggers(rawTriggers) {
  if (!Array.isArray(rawTriggers)) return [];
  const compiled = [];
  for (const entry of rawTriggers) {
    if (!entry || typeof entry.pattern !== 'string' || !Array.isArray(entry.skills)) continue;
    try {
      compiled.push({
        id: String(entry.id || ''),
        re: new RegExp(entry.pattern, typeof entry.flags === 'string' ? entry.flags : ''),
        skills: entry.skills,
      });
    } catch {
      // Skip invalid pattern entries rather than crashing turn selection
    }
  }
  return compiled;
}

function sha256(text) {
  return createHash('sha256').update(String(text), 'utf8').digest('hex');
}

function tokenize(text) {
  let raw = String(text || '').toLowerCase();
  for (const [re, rep] of ALIAS_EXPANSIONS) {
    if (re.test(raw)) raw += rep;
  }
  const words = raw.match(/[a-z0-9][a-z0-9_-]{1,}/g) || [];
  const tokens = [];
  for (const w of words) {
    if (!STOPWORDS.has(w)) tokens.push(w);
    if (w.includes('-') || w.includes('_')) {
      for (const part of w.split(/[-_]+/)) {
        if (part.length >= 2 && !STOPWORDS.has(part)) tokens.push(part);
      }
    }
  }
  return tokens;
}

class BM25Index {
  constructor(skills) {
    this.docs = [];
    this.df = new Map();
    let totalLen = 0;
    for (const s of skills) {
      const nameToks = tokenize(s.name);
      const descToks = tokenize(s.description);
      const docToks = [...nameToks, ...nameToks, ...nameToks, ...descToks];
      const tf = new Map();
      for (const t of docToks) tf.set(t, (tf.get(t) || 0) + 1);
      for (const t of tf.keys()) this.df.set(t, (this.df.get(t) || 0) + 1);
      this.docs.push({ skill: s, tf, len: docToks.length });
      totalLen += docToks.length;
    }
    this.avgdl = totalLen / Math.max(1, this.docs.length);
    this.N = this.docs.length;
  }

  search(query, topK = 15) {
    const qToks = tokenize(query);
    if (!qToks.length) return [];
    const rawLower = String(query || '').toLowerCase();
    const k1 = 1.5;
    const b = 0.75;
    const scored = [];
    for (const doc of this.docs) {
      let score = 0;
      for (const qt of qToks) {
        const f = doc.tf.get(qt) || 0;
        if (!f) continue;
        const df = this.df.get(qt) || 0;
        const idf = Math.log(1 + (this.N - df + 0.5) / (df + 0.5));
        score += idf * ((f * (k1 + 1)) / (f + k1 * (1 - b + b * (doc.len / this.avgdl))));
      }
      if (
        doc.skill.name.length >= 2 &&
        new RegExp(`\\b${doc.skill.name.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}\\b`, 'i').test(rawLower)
      ) {
        score += 6.0;
      }
      if (score > 0) scored.push({ skill: doc.skill, score });
    }
    scored.sort((a, b) => b.score - a.score || a.skill.name.localeCompare(b.skill.name));
    return scored.slice(0, topK);
  }
}

export function canonicalBaseRequestHash(req) {
  return sha256(
    JSON.stringify({
      turn_id: String(req.turn_id || ''),
      ...(req.request_identity_sha256 ? { request_identity_sha256: req.request_identity_sha256 } : { prompt: String(req.prompt || '') }),
      assistant_summary: String(req.assistant_summary || ''),
      workspace: path.resolve(String(req.workspace || process.cwd())),
      harness: String(req.harness || ''),
    })
  );
}

function lockEntryOwnerAlive(name) {
  const m = /-(?<pid>[0-9]+)-[0-9a-f]{16}$/.exec(name);
  if (!m) return false;
  try {
    process.kill(Number(m.groups.pid), 0);
    return true;
  } catch (err) {
    return err.code !== 'ESRCH';
  }
}

/**
 * Race-free bakery session lock with no wall-clock cutoff while an owning PID is alive.
 * Every contender owns only files named with its own <pid>-<random id> inside <lockDir>:
 * an `entering-` file while it picks a number, then a `ticket-<seq>-` file. The lowest
 * live ticket holds the lock. A file whose PID is dead is unlinked by anyone, at any stage,
 * and no contender ever unlinks a file that carries a live contender's id.
 */
export async function acquireSessionLock(lockDir) {
  fs.mkdirSync(lockDir, { recursive: true, mode: 0o700 });
  const myId = `${process.pid}-${randomBytes(8).toString('hex')}`;
  const publish = (tmpName, finalName, record) => {
    fs.writeFileSync(path.join(lockDir, tmpName), JSON.stringify({ pid: process.pid, id: myId, at: Date.now(), ...record }), {
      mode: 0o600,
      flag: 'wx',
    });
    fs.renameSync(path.join(lockDir, tmpName), path.join(lockDir, finalName));
  };
  const liveEntries = () =>
    fs.readdirSync(lockDir).filter((name) => {
      if (lockEntryOwnerAlive(name)) return true;
      try { fs.unlinkSync(path.join(lockDir, name)); } catch {}
      return false;
    });

  const entering = `entering-${myId}`;
  publish(`.tmp-${myId}`, entering, {});
  let maxSeq = 0;
  for (const name of fs.readdirSync(lockDir)) {
    const m = /^ticket-([0-9]{12})-/.exec(name);
    if (m) maxSeq = Math.max(maxSeq, Number(m[1]));
  }
  const myTicket = `ticket-${String(maxSeq + 1).padStart(12, '0')}-${myId}`;
  publish(`.tmp2-${myId}`, myTicket, { seq: maxSeq + 1 });
  fs.unlinkSync(path.join(lockDir, entering));

  const stillEntering = new Set(liveEntries().filter((name) => name.startsWith('entering-')));
  let backoffMs = 10;
  for (;;) {
    const live = liveEntries();
    for (const name of stillEntering) if (!live.includes(name)) stillEntering.delete(name);
    if (!stillEntering.size && live.filter((name) => name.startsWith('ticket-')).sort()[0] === myTicket) break;
    await new Promise((r) => setTimeout(r, backoffMs));
    backoffMs = Math.min(Math.round(backoffMs * 1.5), 100);
  }
  return () => {
    try { fs.unlinkSync(path.join(lockDir, myTicket)); } catch {}
  };
}

/**
 * Picker state lives only under <stateDir>/skill-picker-sessions, never beside other records
 * of the state directory, and each session id maps to its own file stem: lowercase hex, so two
 * ids never share a file on a case-insensitive filesystem.
 */
function resolveSessionPaths(stateDir, sessionId, overflowDirOverride = null) {
  const sessionsDir = path.join(stateDir, 'skill-picker-sessions');
  const overflowDir = overflowDirOverride || path.join(stateDir, 'skill-picker-overflow');
  const stem = `s_${sha256(String(sessionId))}`;
  return {
    sessionsDir,
    overflowDir,
    stem,
    sessionFile: path.join(sessionsDir, `${stem}.json`),
    lockDir: path.join(sessionsDir, `${stem}.lock.d`),
  };
}

function ownKeyMap(value) {
  return Object.assign(Object.create(null), value && typeof value === 'object' ? value : {});
}

const HANDOFF_MAGIC = 'FM-SKILL-INJECT-V1\n';
const MAX_HANDOFF_BYTES = 512 * 1024;

function writeHandoffPayloadAtomic(handoffDir, renderedContext) {
  const payload = `${HANDOFF_MAGIC}${renderedContext}`;
  const payloadBytes = Buffer.byteLength(payload, 'utf8');
  if (payloadBytes > MAX_HANDOFF_BYTES) {
    throw new Error(`Refusing handoff write exceeding ${MAX_HANDOFF_BYTES} bytes (${payloadBytes} bytes)`);
  }
  const nonce = randomBytes(16).toString('hex');
  fs.mkdirSync(handoffDir, { recursive: true, mode: 0o700 });
  const dirStat = fs.lstatSync(handoffDir);
  if (!dirStat.isDirectory() || dirStat.isSymbolicLink() || (dirStat.mode & 0o077) !== 0) {
    throw new Error(`Refusing handoff write into unsafe directory: ${handoffDir}`);
  }
  const finalPath = path.join(handoffDir, `skill-inject-${nonce}.txt`);
  const tmpPath = path.join(handoffDir, `.skill-inject-${nonce}.tmp.${process.pid}.${randomBytes(4).toString('hex')}`);
  try {
    fs.writeFileSync(tmpPath, payload, { mode: 0o600, flag: 'wx' });
    fs.renameSync(tmpPath, finalPath);
  } catch (err) {
    try { fs.rmSync(tmpPath, { force: true }); } catch {}
    throw err;
  }
  return `<!-- tc-zero-ctx-skill-inject:${nonce} -->`;
}

const trimmedSessions = new WeakSet();

function trimReplayWindow(session) {
  while (session.turn_order.length > MAX_RETAINED_TURNS) {
    const evicted = session.turn_order.shift();
    const oldRec = session.turns_by_id[evicted];
    if (oldRec && typeof oldRec.request_sha256 === 'string') {
      session.evicted_turn_hashes[evicted] = oldRec.request_sha256;
    }
    delete session.turns_by_id[evicted];
    trimmedSessions.add(session);
  }
}

function readSessionState(sessionFile) {
  if (!fs.existsSync(sessionFile)) {
    return {
      schema_version: 1,
      active_skills: [],
      injected_skills: ownKeyMap(),
      prior_turns: [],
      turns_by_id: ownKeyMap(),
      turn_order: [],
      evicted_turn_hashes: ownKeyMap(),
      compaction_epoch: 0,
    };
  }
  const parsed = JSON.parse(fs.readFileSync(sessionFile, 'utf8'));
  const turnsById = ownKeyMap(parsed.turns_by_id);
  const turnOrder = Array.isArray(parsed.turn_order)
    ? parsed.turn_order.filter((k) => typeof k === 'string' && Object.hasOwn(turnsById, k))
    : Object.keys(turnsById);
  const session = {
    schema_version: 1,
    active_skills: Array.isArray(parsed.active_skills) ? parsed.active_skills : [],
    injected_skills: ownKeyMap(parsed.injected_skills),
    prior_turns: Array.isArray(parsed.prior_turns) ? parsed.prior_turns : [],
    turns_by_id: turnsById,
    turn_order: turnOrder,
    evicted_turn_hashes: ownKeyMap(parsed.evicted_turn_hashes),
    compaction_epoch: Number.isInteger(parsed.compaction_epoch) ? parsed.compaction_epoch : 0,
  };
  trimReplayWindow(session);
  return session;
}

function writeSessionStateAtomic(sessionFile, session) {
  fs.mkdirSync(path.dirname(sessionFile), { recursive: true, mode: 0o700 });
  const tmpPath = `${sessionFile}.tmp.${process.pid}.${randomBytes(4).toString('hex')}`;
  fs.writeFileSync(tmpPath, JSON.stringify(session, null, 2) + '\n', { mode: 0o600 });
  fs.renameSync(tmpPath, sessionFile);
}

function runTypesafeLib(script, args, input) {
  try {
    const out = execFileSync(
      'bash',
      [
        '-c',
        `. "$1"; ${script} || { printf "%s\\n" "\${FM_TYPESAFE_WITHHELD_REASON:-withheld}" >&2; exit 1; }`,
        'fm-skill-turn',
        TYPESAFE_LIB,
        ...args,
      ],
      { input, encoding: 'utf8', stdio: ['pipe', 'pipe', 'pipe'] }
    );
    return { permitted: true, reason: null, out };
  } catch (err) {
    return { permitted: false, reason: String(err.stderr || err.message || 'withheld_by_never_send').trim(), out: '' };
  }
}

const NEVER_SEND_MARKER = /<!--\s*dispatch-never-send/i;
const NEVER_SEND_START = '<!-- dispatch-never-send:start -->';
const NEVER_SEND_END = '<!-- dispatch-never-send:end -->';

/**
 * The never-send marked-region rules of docs/configuration.md for one free text, with no
 * brief-section extraction: every other line, headings included, is kept as written.
 */
function stripMarkedRegions(text, markedSections) {
  if (!NEVER_SEND_MARKER.test(text)) return { ok: true, text };
  if (!markedSections) return { ok: false, reason: 'never_send_markers_need_the_marked_sections_directive' };
  const malformed = { ok: false, reason: 'malformed_never_send_markers' };
  const kept = [];
  let hidden = false;
  for (const line of text.split('\n')) {
    const marker = line.trim();
    if (marker === NEVER_SEND_START) {
      if (hidden) return malformed;
      hidden = true;
    } else if (marker === NEVER_SEND_END) {
      if (!hidden) return malformed;
      hidden = false;
    } else if (NEVER_SEND_MARKER.test(line)) {
      return malformed;
    } else if (!hidden) {
      kept.push(line);
    }
  }
  return hidden ? malformed : { ok: true, text: kept.join('\n') };
}

/**
 * Filters the current turn's texts and every stored prior turn. A text that cannot be
 * filtered is blanked, never kept, and makes the whole turn withhold (ok: false).
 */
function sanitizeTurnTexts(req, priorTurns, policyPath) {
  const policy = runTypesafeLib('fm_typesafe_policy_marked_sections "$2" && printf "%s" "$FM_TYPESAFE_MARKED_SECTIONS"', [policyPath], '');
  let reason = policy.permitted ? null : policy.reason;
  const clean = (text) => {
    const res = stripMarkedRegions(String(text || ''), policy.out === '1');
    if (res.ok) return res.text;
    reason ??= res.reason;
    return '';
  };
  const prompt = clean(req.prompt);
  const assistantSummary = clean(req.assistant_summary);
  const cleanPriorTurns = priorTurns.map((t) => ({ ...t, user: clean(t.user), assistant_summary: clean(t.assistant_summary) }));
  return { ok: reason === null, reason, markedSections: policy.out === '1', prompt, assistantSummary, priorTurns: cleanPriorTurns };
}

/**
 * Full-payload fail-closed never-send literal check over ALL strings and keys in payloadObj
 * (model, prompt, prior turns, AND candidate skill descriptions) using bin/fm-typesafe-lib.sh.
 * The scanner's copy of the request text is an owner-only file in an owner-only directory.
 */
function checkFullPayloadNeverSend(payloadObj, policyPath, scratchDir) {
  const scratchPath = path.join(scratchDir, `request-strings.${randomBytes(4).toString('hex')}.txt`);
  fs.closeSync(fs.openSync(scratchPath, 'wx', 0o600));
  return runTypesafeLib(
    'request=$(jq \'{body: ., keys: [.. | objects | keys[]]}\') || exit 1; fm_typesafe_permitted "$request" "$2" "$3"',
    [policyPath, scratchPath],
    JSON.stringify(payloadObj)
  );
}

/**
 * Resolves TypeSafe and OpenRouter API keys privately via bin/fm-typesafe-lib.sh
 * into process memory only (never exported, logged, copied, or passed on argv).
 */
function resolveProviderKeys(fmHome) {
  try {
    const out = execFileSync(
      'bash',
      [
        '-c',
        '. "$1"; ts=""; or=""; fm_typesafe_key "$2" && ts="$TYPESAFE_API_KEY_PRIVATE" || true; fm_openrouter_key "$2" && or="$OPENROUTER_API_KEY_PRIVATE" || true; printf "%s\\n%s\\n" "$ts" "$or"',
        'fm-skill-turn-keys',
        TYPESAFE_LIB,
        fmHome,
      ],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] }
    );
    const [tsKey = '', orKey = ''] = out.split(/\r?\n/);
    return { tsKey: tsKey.trim(), orKey: orKey.trim() };
  } catch {
    return { tsKey: '', orKey: '' };
  }
}

function loadPickerProfile(configDir, profileOverride) {
  let profileName = profileOverride || 'recall';
  let customMand = null;
  let customOpt = null;
  if (configDir) {
    const cfgPath = path.join(configDir, 'skill-picker.json');
    if (fs.existsSync(cfgPath)) {
      try {
        const cfg = JSON.parse(fs.readFileSync(cfgPath, 'utf8'));
        if (!profileOverride && typeof cfg.profile === 'string' && PROFILES[cfg.profile]) {
          profileName = cfg.profile;
        }
        if (typeof cfg.mandatory_threshold === 'number') customMand = cfg.mandatory_threshold;
        if (typeof cfg.optional_threshold === 'number') customOpt = cfg.optional_threshold;
      } catch {
        // Ignore malformed optional picker tuning file and keep safe defaults
      }
    }
  }
  const base = PROFILES[profileName] || PROFILES.recall;
  return {
    profile: PROFILES[profileName] ? profileName : 'recall',
    mandatoryThreshold: customMand ?? base.mandatoryThreshold,
    optionalThreshold: customOpt ?? base.optionalThreshold,
  };
}

function degradedBannerText(status, reason, loaded, skills, maxUnloaded = Infinity, maxLoaded = Infinity) {
  const unloadedMandatory = skills.filter((s) => s.is_agent_only && !loaded.includes(s.name)).map((s) => s.name);
  const why = maxUnloaded === Infinity ? reason : String(reason).slice(0, 200);
  const some = (names, max) => [...names.slice(0, max), ...(names.length > max ? [`${names.length - Math.max(max, 0)} more not named here`] : [])].join(', ');
  let banner = loaded.length
    ? `Local degraded skill selection (${status}: ${why}). Prior active skills and mandatory candidates loaded locally: ${some(loaded, maxLoaded)}.`
    : `Local degraded skill selection (${status}: ${why}). Remote classifier unavailable; check applicable skills if needed.`;
  if (unloadedMandatory.length) {
    banner += `\nThese mandatory agent-only procedures were not loaded. Before you act, read each one that applies to this turn: ${some(unloadedMandatory, maxUnloaded)}.`;
  }
  return banner;
}

/** As many whole names as fit in `room` characters, then " (+N more)" for the rest. */
function packNames(names, room) {
  const more = (count) => (count ? ` (+${count} more)` : '');
  const shown = [];
  let used = 0;
  for (const name of names) {
    const piece = (shown.length ? ', ' : '') + name;
    if (used + piece.length + more(names.length - shown.length - 1).length > room) break;
    shown.push(name);
    used += piece.length;
  }
  const omitted = names.length - shown.length;
  if (!shown.length && names.length) {
    const fallback = more(names.length).trimStart();
    return { text: room >= fallback.length ? fallback : '', truncated: true };
  }
  return { text: shown.join(', ') + more(omitted), truncated: omitted > 0 };
}

/** The reason code of a refusal: the text before any path or system detail. */
const refusalCode = (reason) => String(reason).split(':')[0];

/**
 * Atomically writes a private 0600 overflow manifest holding the complete deactivated,
 * selected (with verified SKILL.md paths), and refused skill lists for Claude's bounded
 * overflow summary inside the 9,500-character hook limit.
 */
function writeOverflowManifest(overflowDir, stem, turnId, degraded, deactivatedNames, deliveries, unloadedMandatory, refused) {
  fs.mkdirSync(overflowDir, { recursive: true, mode: 0o700 });
  const realDir = fs.realpathSync(overflowDir);
  const manifestPath = path.join(realDir, `${stem}.${sha256(String(turnId)).slice(0, 16)}.txt`);
  const lines = [
    '# Firstmate skill picker overflow manifest',
    `turn_id: ${turnId}`,
    `status: ${degraded ? degraded.status : 'picked'}`,
  ];
  if (degraded) lines.push(`reason: ${degraded.reason}`);
  lines.push('', '## Deactivated skills (stop following every skill listed here)');
  if (deactivatedNames.length) {
    for (const name of deactivatedNames) lines.push(`- ${name}`);
  } else {
    lines.push('- none');
  }
  lines.push('', '## Selected skills (read each SKILL.md file before acting)');
  if (deliveries.length) {
    for (const d of deliveries) lines.push(`- ${d.name}: ${d.realpath}`);
  } else {
    lines.push('- none');
  }
  if (degraded && unloadedMandatory.length) {
    lines.push('', '## Unloaded mandatory skills (read each applicable SKILL.md before acting)');
    for (const name of unloadedMandatory) lines.push(`- ${name}`);
  }
  if (refused.length) {
    lines.push('', '## Refused skills (not loaded; do not act as if you had read them)');
    for (const r of refused) lines.push(`- ${r.name}: ${refusalCode(r.reason)}`);
  }
  const tmpPath = `${manifestPath}.tmp.${process.pid}.${randomBytes(4).toString('hex')}`;
  fs.writeFileSync(tmpPath, lines.join('\n') + '\n', { mode: 0o600, flag: 'wx' });
  fs.renameSync(tmpPath, manifestPath);
  return manifestPath;
}

/**
 * The last, always-fitting form of a turn's context: the degraded status and reason, the
 * deactivated, selected, and refused skill names, each cut to its share of `budget`. Whenever
 * a skill is selected or refused or any name is omitted from the inline text, writes a private 0600
 * manifest file with every complete name and SKILL.md path and names that manifest path once,
 * so the fixed text stays far inside `budget` whatever the path length.
 */
function renderBoundedOverflowSummary(budget, degraded, deactivatedNames, deliveries, refused, createManifest) {
  const selectedNames = deliveries.map((d) => d.name);
  const refusedNames = refused.map((r) => r.name);
  const renderWith = (manifestPath) => {
    const banner = degraded
      ? `Local degraded skill selection (${degraded.status}: ${String(degraded.reason).slice(0, 160)}). Read each mandatory agent-only procedure that applies to this turn before you act.`
      : null;
    const sections = [
      [deactivatedNames, '<deactivated-skills>Stop following these previously active skills: ', '</deactivated-skills>'],
      [selectedNames, '<active-skills delivery="read_required">Read the SKILL.md file of each selected skill before acting: ', '</active-skills>'],
      [refusedNames, `<skill-picker-notice status="refused">${REFUSED_NOTICE_TEXT}: `, '</skill-picker-notice>'],
    ].filter(([names]) => names.length);
    const chunks = banner ? [`<skill-picker-notice status="degraded">\n${banner}\n</skill-picker-notice>`] : [];
    if (manifestPath) {
      chunks.push(
        `<skill-picker-overflow path="${manifestPath}">Read the file at this path before acting. It holds the full list of every skill group named below, with the SKILL.md path of each selected skill and the reason for each refused skill.</skill-picker-overflow>`
      );
    }
    const fixed =
      chunks.join('').length +
      2 * Math.max(0, chunks.length + sections.length - 1) +
      sections.reduce((n, [, open, close]) => n + open.length + close.length, 0);
    let room = Math.max(0, budget - fixed);
    const need = sections.map(([names]) => names.join(', ').length);
    let truncated = false;
    sections.forEach(([names, open, close], i) => {
      const others = need.slice(i + 1).reduce((n, len) => n + len, 0);
      const share = Math.max(0, Math.max(Math.floor(room / (sections.length - i)), room - others));
      const packed = packNames(names, share);
      if (packed.truncated) truncated = true;
      room = Math.max(0, room - packed.text.length);
      chunks.push(open + packed.text + close);
    });
    return { text: chunks.join('\n\n'), banner, truncated };
  };

  if (!selectedNames.length && !refusedNames.length) {
    const direct = renderWith(null);
    if (!direct.truncated && direct.text.length <= budget) {
      return { text: direct.text, banner: direct.banner, manifestPath: null };
    }
  }
  const manifestPath = createManifest();
  const withManifest = renderWith(manifestPath);
  return { text: withManifest.text, banner: withManifest.banner, manifestPath };
}

const REFUSED_NOTICE_TEXT =
  'The skill picker refused to load these skills, so their procedures are not in this context; do not act as if you had read them';

// One renderer for the inline block, used by renderDeliveries and by the budget estimate, so the two
// never disagree. The folder line lets the agent resolve the skill's relative references (references/,
// scripts/, assets/); the body below it is untouched and stays hash-verified. The folder is where the
// skill was discovered, not the SKILL.md realpath: a SKILL.md that links to a shared template keeps
// its own references/ beside the link.
function renderInlineBlock(d) {
  return `<active-skill name="${d.name}" mode="inline">\nBase directory for this skill: ${d.skill_dir} (relative paths in this skill resolve against it, not the working directory)\n${d.body}\n</active-skill>`;
}

/**
 * The context text of one turn. `terse` writes the deactivated names once. A continue delivery
 * marked `compact` is named in one shared block. Refused skills are named once per reason code.
 */
function renderDeliveries(deliveries, nearMissMandatory, degradedBanner, deactivatedNames = [], terse = false, refused = []) {
  const chunks = [];
  if (degradedBanner) {
    chunks.push(`<skill-picker-notice status="degraded">\n${degradedBanner}\n</skill-picker-notice>`);
  }
  for (const code of new Set(refused.map((r) => refusalCode(r.reason)))) {
    const names = refused.filter((r) => refusalCode(r.reason) === code).map((r) => r.name);
    chunks.push(`<skill-picker-notice status="refused" reason="${code}" names="${names.join(',')}">${REFUSED_NOTICE_TEXT}.</skill-picker-notice>`);
  }
  if (deactivatedNames.length > 0) {
    chunks.push(
      terse
        ? `<deactivated-skills names="${deactivatedNames.join(',')}">The previously active skills named here no longer apply to this turn; stop following them.</deactivated-skills>`
        : `<deactivated-skills names="${deactivatedNames.join(',')}">The following previously active skill(s) no longer apply to this turn; stop following them: ${deactivatedNames.join(', ')}.</deactivated-skills>`
    );
  }
  for (const d of deliveries) {
    if (d.mode === 'inline') {
      chunks.push(renderInlineBlock(d));
    } else if (d.compact) {
      continue;
    } else if (d.mode === 'continue') {
      chunks.push(
        `<active-skill name="${d.name}" mode="continue">Continue applying active skill '${d.name}' already loaded earlier in this session.</active-skill>`
      );
    } else {
      chunks.push(
        `<active-skill name="${d.name}" delivery="read_required" path="${d.realpath}">This skill exceeds Claude Code's 10,000-character hook output limit. Read the full file at ${d.realpath} with the Read tool before acting.</active-skill>`
      );
    }
  }
  const compactNames = deliveries.filter((d) => d.compact).map((d) => d.name).join(',');
  if (compactNames) {
    chunks.push(
      `<active-skills mode="continue" names="${compactNames}">Continue applying these active skills already loaded earlier in this session.</active-skills>`
    );
  }
  for (const nm of nearMissMandatory) {
    chunks.push(
      `<mandatory-skill-candidate name="${nm.name}" score="${nm.score.toFixed(2)}" path="${nm.realpath}">Borderline mandatory procedure '${nm.name}' was shortlisted but below threshold; inspect if applicable before acting.</mandatory-skill-candidate>`
    );
  }
  return chunks.join('\n\n');
}

export async function handleCompaction({ sessionId, stateDir }) {
  const { sessionFile, lockDir } = resolveSessionPaths(stateDir, sessionId);
  const release = await acquireSessionLock(lockDir);
  try {
    if (!fs.existsSync(sessionFile)) {
      return { reset: false, cleared_injected_count: 0, compaction_epoch: 0, active_skills: [] };
    }
    const session = readSessionState(sessionFile);
    const prevCount = Object.keys(session.injected_skills).length;
    session.injected_skills = ownKeyMap();
    session.compaction_epoch += 1;
    writeSessionStateAtomic(sessionFile, session);
    return {
      reset: true,
      cleared_injected_count: prevCount,
      compaction_epoch: session.compaction_epoch,
      active_skills: session.active_skills,
    };
  } finally {
    release();
  }
}

export async function selectTurn(req, opts = {}) {
  const t0 = performance.now();
  const stateDir = opts.stateDir || path.join(os.homedir(), '.cache', 'fm-skills', 'sessions');
  const fmHome = opts.fmHome || process.env.FM_HOME || DEFAULT_FM_ROOT;
  const configDir = opts.configDir || process.env.FM_CONFIG_OVERRIDE || path.join(fmHome, 'config');
  const { sessionsDir, overflowDir, stem, sessionFile, lockDir } = resolveSessionPaths(stateDir, req.session_id, opts.overflowDir || null);

  const release = await acquireSessionLock(lockDir);
  let scratchDir = null;
  try {
    const session = readSessionState(sessionFile);

    // STAGE 0A: Canonical idempotency & conflict check BEFORE slash, privacy, or provider calls
    const reqHash = canonicalBaseRequestHash(req);
    const doorbellHash = req.doorbell_identity_sha256
      ? canonicalBaseRequestHash({ ...req, request_identity_sha256: req.doorbell_identity_sha256 })
      : null;
    const priorRecord = Object.hasOwn(session.turns_by_id, req.turn_id) ? session.turns_by_id[req.turn_id] : null;
    const evictedHash = !priorRecord && Object.hasOwn(session.evicted_turn_hashes, req.turn_id)
      ? session.evicted_turn_hashes[req.turn_id]
      : null;
    const matchesPrior =
      priorRecord &&
      (priorRecord.request_sha256 === reqHash ||
        (Boolean(priorRecord.doorbell_sha256) &&
          priorRecord.doorbell_sha256 === doorbellHash &&
          (priorRecord.record_unopened === true || req.request_identity_unopened === true)));
    if ((priorRecord && !matchesPrior) || evictedHash !== null) {
      if (trimmedSessions.has(session)) writeSessionStateAtomic(sessionFile, session);
      return {
        status: 'conflict',
        reason: evictedHash !== null ? 'turn_id_evicted_from_replay_window' : 'turn_id_reused_with_modified_base_request',
        turn_id: req.turn_id,
        idempotent_replay: false,
        active_skills: [],
        deliveries: [],
        refused: [],
        near_miss_mandatory: [],
        rendered_context: '',
      };
    }

    // The cache supplies skill records only; authorized roots are always resolved here and now
    const index = buildSkillIndex({
      workspace: req.workspace,
      fmRoot: opts.fmRoot || DEFAULT_FM_ROOT,
      fmHome,
      configDir,
      homeDir: opts.homeDir || os.homedir(),
      rootsOverride: opts.onlyRoots ? opts.extraRoots || [] : null,
      extraRoots: opts.onlyRoots ? [] : opts.extraRoots || [],
      cachePath: opts.cachePath || null,
      useCache: opts.useCache !== false,
    });
    const byName = new Map(index.skills.map((s) => [s.name, s]));
    const authorizedRoots = index.authorized_skill_roots;

    // Delivery-time realpath + narrow-root + content SHA-256 revalidation INSIDE selectTurn(),
    // from each target's original entry path. A body is inline unless an earlier, different turn
    // already injected the same content from the same folder. For Claude an inline body that would take the whole
    // context past the hook output budget becomes a read_required pointer, and is not recorded
    // as injected; the other parts of the context shrink next, so the whole stays in budget.
    // `fields` holds the result fields that do not come from delivery.
    const deliver = (targets, fields) => {
      const deliveries = [];
      const refused = [];
      for (const t of targets) {
        if (t.refusal) {
          refused.push({ name: t.name, reason: t.refusal });
          continue;
        }
        if (!/^[0-9a-f]{64}$/.test(String(t.content_sha256 || ''))) {
          refused.push({ name: t.name, reason: 'missing_content_sha256' });
          continue;
        }
        const auth = authorizeSkillFile(t.entry_path, authorizedRoots, t.realpath, t.content_sha256);
        if (!auth.ok) {
          refused.push({ name: t.name, reason: auth.reason });
          continue;
        }
        let skillDir;
        try {
          skillDir = fs.realpathSync(path.dirname(t.entry_path));
        } catch {
          refused.push({ name: t.name, reason: 'skill_folder_unresolvable' });
          continue;
        }
        if (!isInsideAuthorizedRoots(skillDir, authorizedRoots, { allowRootItself: true })) {
          refused.push({ name: t.name, reason: 'skill_folder_outside_authorized_roots' });
          continue;
        }
        const already = session.injected_skills[t.name];
        const seen = already && already.content_sha256 === auth.sha256 && already.skill_dir === skillDir && already.turn_id !== req.turn_id;
        deliveries.push({ name: t.name, realpath: auth.realpath, skill_dir: skillDir, content_sha256: auth.sha256, mode: seen ? 'continue' : 'inline', body: auth.body });
      }
      const names = deliveries.map((d) => d.name);
      const deactivated = fields.deactivated_skills ?? session.active_skills.filter((n) => !names.includes(n));
      const degraded = fields.provider === 'local_degraded';
      let nearMiss = fields.near_miss_mandatory;
      let unloadedShown = Infinity;
      let loadedShown = Infinity;
      let summary = null;
      const banner = () => {
        if (summary) return summary.banner;
        return degraded ? degradedBannerText(fields.base_status, fields.reason, names, index.skills, unloadedShown, loadedShown) : null;
      };
      const render = () => summary?.text ?? renderDeliveries(deliveries, nearMiss, banner(), deactivated, unloadedShown !== Infinity, refused);
      const needsHandoffBudget = Boolean(opts.handoffDir);
      const overBudget = () => {
        if (req.harness === 'claude' && render().length > CLAUDE_CONTEXT_BUDGET) return true;
        if (needsHandoffBudget && Buffer.byteLength(`${HANDOFF_MAGIC}${render()}`, 'utf8') > MAX_HANDOFF_BYTES) return true;
        return false;
      };
      if (req.harness === 'claude' || needsHandoffBudget) {
        // Each step makes the whole context smaller; a step repeats until the context fits or
        // the step has nothing left to do. Only a body that stays inline is recorded as injected.
        // Savings are measured in the unit of the budget: characters for Claude, bytes for a handoff.
        const size = (text) => (req.harness === 'claude' ? text.length : Buffer.byteLength(text, 'utf8'));
        const inlineSaving = (d) =>
          size(renderInlineBlock(d)) -
          size(`<active-skill name="${d.name}" delivery="read_required" path="${d.realpath}">This skill exceeds Claude Code's 10,000-character hook output limit. Read the full file at ${d.realpath} with the Read tool before acting.</active-skill>`);
        const shrinkSteps = [
          () => {
            const largest = deliveries
              .filter((d) => d.mode === 'inline' && inlineSaving(d) > 0)
              .sort((a, b) => inlineSaving(b) - inlineSaving(a))[0];
            if (largest) largest.mode = 'read_required';
            return Boolean(largest);
          },
          () => {
            if (!nearMiss.length) return false;
            nearMiss = nearMiss.slice(0, -1);
            return true;
          },
          () => {
            const stub = deliveries.findLast((d) => d.mode === 'continue' && !d.compact);
            if (stub) stub.compact = true;
            return Boolean(stub);
          },
          () => {
            if (unloadedShown === 0) return false;
            unloadedShown = unloadedShown === Infinity ? 40 : Math.floor(unloadedShown / 4);
            return true;
          },
          () => {
            if (loadedShown === 0) return false;
            loadedShown = loadedShown === Infinity ? 5 : 0;
            return true;
          },
          () => {
            if (summary) return false;
            const unloadedMandatory = degraded
              ? index.skills.filter((s) => s.is_agent_only && !names.includes(s.name)).map((s) => s.name)
              : [];
            summary = renderBoundedOverflowSummary(
              CLAUDE_CONTEXT_BUDGET,
              degraded ? { status: fields.base_status, reason: fields.reason } : null,
              deactivated,
              deliveries,
              refused,
              () =>
                writeOverflowManifest(
                  overflowDir,
                  stem,
                  req.turn_id,
                  degraded ? { status: fields.base_status, reason: fields.reason } : null,
                  deactivated,
                  deliveries,
                  unloadedMandatory,
                  refused
                )
            );
            return true;
          },
        ];
        for (const shrink of shrinkSteps) {
          while (overBudget() && shrink()) {}
        }
      }
      const renderedContext = render();
      if (req.harness === 'claude' && renderedContext.length > CLAUDE_CONTEXT_BUDGET) {
        throw new Error(`rendered context is ${renderedContext.length} characters, over the ${CLAUDE_CONTEXT_BUDGET} limit`);
      }
      let handoffMarker = null;
      if (opts.handoffDir && renderedContext) {
        handoffMarker = writeHandoffPayloadAtomic(opts.handoffDir, renderedContext);
      }
      // Record inline delivery only after the handoff payload (when used) is durably written,
      // and never when a bounded overflow summary replaced inline bodies with read instructions.
      for (const d of deliveries) {
        if (!summary && d.mode === 'inline') session.injected_skills[d.name] = { content_sha256: d.content_sha256, skill_dir: d.skill_dir, turn_id: req.turn_id };
      }
      return {
        ...fields,
        status: refused.length && !deliveries.length ? 'refused_source' : fields.base_status,
        turn_id: req.turn_id,
        active_skills: names,
        deactivated_skills: deactivated,
        degraded_banner: banner(),
        ...(summary?.manifestPath ? { overflow_manifest_path: summary.manifestPath } : {}),
        ...(handoffMarker ? { handoff_marker: handoffMarker } : {}),
        deliveries: deliveries.map(({ body, ...rest }) => ({ ...rest, chars: rest.mode === 'inline' ? body.length : 112 })),
        refused,
        rendered_context: renderedContext,
        injected_bytes: Buffer.byteLength(renderedContext, 'utf8'),
        latency_ms: Math.round(performance.now() - t0),
        compaction_epoch: session.compaction_epoch,
      };
    };

    if (priorRecord) {
      const result = deliver(priorRecord.targets, priorRecord.fields);
      writeSessionStateAtomic(sessionFile, session);
      return { ...result, idempotent_replay: true };
    }

    // STAGE 0S: never-send marked regions leave the current texts and every stored prior turn
    // before matching, sending, or persisting; local matching alone may read a withheld prompt
    const policyPath = path.join(configDir, 'dispatch-never-send');
    const sanitized = sanitizeTurnTexts(req, session.prior_turns, policyPath);
    session.prior_turns = sanitized.priorTurns;
    const prompt = sanitized.ok ? sanitized.prompt : String(req.prompt || '');
    // The incoming summary is the assistant's answer to the preceding turn, so it joins that turn
    if (sanitized.assistantSummary) {
      const preceding = session.prior_turns.at(-1) || { user: '', active_skills: [] };
      session.prior_turns = [...session.prior_turns.slice(0, -1), { ...preceding, assistant_summary: sanitized.assistantSummary }];
    }

    const deliverAndCommit = (baseStatus, targets, extra = {}) => {
      const fields = {
        base_status: baseStatus,
        near_miss_mandatory: extra.near_miss_mandatory || [],
        ...extra.meta,
      };
      const result = deliver(targets, fields);

      session.active_skills = result.active_skills;
      session.prior_turns = [
        ...session.prior_turns.slice(-1),
        { user: sanitized.prompt, assistant_summary: '', active_skills: result.active_skills },
      ];
      session.turns_by_id[req.turn_id] = {
        request_sha256: reqHash,
        ...(doorbellHash ? { doorbell_sha256: doorbellHash } : {}),
        ...(req.request_identity_unopened ? { record_unopened: true } : {}),
        targets: targets.map(({ name, entry_path, realpath, content_sha256, refusal }) => ({ name, entry_path, realpath, content_sha256, refusal })),
        fields: { ...fields, deactivated_skills: result.deactivated_skills },
      };
      session.turn_order.push(req.turn_id);
      trimReplayWindow(session);
      writeSessionStateAtomic(sessionFile, session);
      return { ...result, idempotent_replay: false };
    };
    const skillsNamed = (names) => names.map((n) => byName.get(n));

    // STAGE 0B: Explicit leading /<skill> or /skill:<skill> fast-path (0 API calls)
    const slashM = prompt.trim().match(/^\/(?:skill:)?([a-z0-9][a-z0-9_-]*)\b/i);
    if (slashM && byName.has(slashM[1])) {
      const named = byName.get(slashM[1]);
      // user-invocable: false means the user may not call the skill by name
      return deliverAndCommit('explicit_slash', [named.user_invocable === false ? { name: named.name, refusal: 'not_user_invocable' } : named], {
        meta: { provider: 'none', input_tokens: 0, output_tokens: 0 },
      });
    }

    // STAGE 0C: Bounded shortlist (cap 18): prior-active skills, then wake hints and current-turn
    // BM25 hits. Up to 8 slots are held for those fresh matches when there are any, so a session
    // with many active skills can still pivot, and every other slot stays with the active skills.
    // disable-model-invocation: true does NOT exclude a skill here. Most local skills set it only
    // to keep their descriptions out of Claude Code's own system prompt, which this picker
    // replaces; excluding them would hide most of the catalog from automatic selection.
    const bm25 = new BM25Index(index.skills);
    const bm25Hits = bm25.search(prompt, index.skills.length);
    const bm25HitSet = new Set(bm25Hits.map((h) => h.skill.name));
    const wakeHints = [];
    const mandatoryTriggers = compileMandatoryTriggers(index.mandatory_triggers);
    for (const r of mandatoryTriggers) {
      if (r.re.test(prompt)) {
        for (const skName of r.skills) {
          if (byName.has(skName) && !wakeHints.includes(skName)) wakeHints.push(skName);
        }
      }
    }
    const wakeSet = new Set(wakeHints);
    const priorActive = session.active_skills.filter((n) => byName.has(n));
    const prioritizedPrior = [
      ...priorActive.filter((n) => byName.get(n)?.is_agent_only && (wakeSet.has(n) || bm25HitSet.has(n))),
      ...priorActive.filter((n) => byName.get(n)?.is_agent_only && !wakeSet.has(n) && !bm25HitSet.has(n)),
      ...priorActive.filter((n) => !byName.get(n)?.is_agent_only && (wakeSet.has(n) || bm25HitSet.has(n))),
      ...priorActive.filter((n) => !byName.get(n)?.is_agent_only && !wakeSet.has(n) && !bm25HitSet.has(n)),
    ];
    const freshCandidates = [...new Set([...wakeHints, ...bm25Hits.map((h) => h.skill.name)])].filter(
      (n) => !priorActive.includes(n)
    );
    const priorSlots = MAX_SHORTLIST - Math.min(freshCandidates.length, FRESH_RESERVE);
    const shortlistedPrior = prioritizedPrior.slice(0, priorSlots);
    const overflowPriorActive = prioritizedPrior.slice(priorSlots);
    const candList = [...shortlistedPrior, ...freshCandidates.slice(0, MAX_SHORTLIST - shortlistedPrior.length)];
    const candSet = new Set(candList);
    const candidates = skillsNamed(candList);

    const runLocalDegraded = (status, reason) => {
      const matched = [...wakeHints];
      const mandHits = bm25.search(prompt, 20);
      for (const h of mandHits) {
        if (h.skill.is_agent_only && h.score >= 3.5 && !matched.includes(h.skill.name)) {
          matched.push(h.skill.name);
        }
      }
      for (const p of priorActive) if (!matched.includes(p)) matched.push(p);
      return deliverAndCommit(status, skillsNamed(matched), {
        meta: { provider: 'local_degraded', reason, deactivated_skills: [], input_tokens: 0, output_tokens: 0 },
      });
    };

    if (opts.forcePrivacyDegraded) {
      return runLocalDegraded('degraded_privacy', opts.forcePrivacyDegraded);
    }
    if (!sanitized.ok) {
      return runLocalDegraded('degraded_privacy', sanitized.reason);
    }

    // Build complete outbound Jev payload (human-readable skill names & descriptions, never opaque IDs).
    // Apply the same marked-region rules to every outbound skill description and bound serialized
    // prior-active / recent-conversation skill lists to MAX_SHORTLIST so remote payload size stays O(1).
    let descPrivacyReason = null;
    const cleanDescCache = new Map();
    const cleanSkillDesc = (name) => {
      if (cleanDescCache.has(name)) return cleanDescCache.get(name);
      const raw = String(byName.get(name)?.description || '');
      const res = stripMarkedRegions(raw, sanitized.markedSections);
      if (!res.ok) {
        descPrivacyReason ??= res.reason;
        cleanDescCache.set(name, '');
        return '';
      }
      const clipped = res.text.trim().slice(0, MAX_DESC_CHARS);
      cleanDescCache.set(name, clipped);
      return clipped;
    };
    const boundTurnSkills = (names) => {
      const present = (names || []).filter((n) => byName.has(n));
      const ordered = [
        ...present.filter((n) => candSet.has(n)),
        ...present.filter((n) => !candSet.has(n) && byName.get(n)?.is_agent_only),
        ...present.filter((n) => !candSet.has(n) && !byName.get(n)?.is_agent_only),
      ];
      return ordered.slice(0, MAX_SHORTLIST).map((n) => ({
        name: n,
        description: cleanSkillDesc(n),
      }));
    };

    const state = {
      workspace: path.basename(path.resolve(req.workspace || process.cwd())),
      current_user_turn: prompt,
      recent_conversation: session.prior_turns.map((t, i) => ({
        turn: i + 1,
        user: t.user,
        assistant_summary: t.assistant_summary,
        active_skills: boundTurnSkills(t.active_skills),
      })),
      prior_active_skills: shortlistedPrior.map((n) => ({
        name: n,
        description: cleanSkillDesc(n),
      })),
    };
    const questions = {};
    if (priorActive.length > 0) {
      questions['state::pivot_away'] = noul(
        'Is the current_user_turn pivoting away from the prior_active_skills workflow to an unrelated topic, different workflow, or simple standalone side question?',
        {
          true: 'User switched to a new topic/skill or asked an unrelated side question',
          false: 'User is continuing or following up on the prior active workflow',
        }
      );
    }
    for (const s of candidates) {
      questions[`fits::${s.name}`] = noul(
        `Should the assistant load and apply the skill '${s.name}' specifically for the current_user_turn? Description: ${cleanSkillDesc(s.name)}`,
        {
          true: `The current turn specifically needs '${s.name}' (or is a terse continuation of an active '${s.name}' workflow without pivoting away)`,
          false: 'Not needed (simple lookup/edit/prose Q&A, wrong skill, or user pivoted away)',
        }
      );
    }
    if (descPrivacyReason !== null) {
      return runLocalDegraded('degraded_privacy', descPrivacyReason);
    }

    // STAGE 1: Full-payload fail-closed privacy withholding check, before any early return
    scratchDir = fs.mkdtempSync(path.join(sessionsDir, 'never-send-scan.'));
    const perm = checkFullPayloadNeverSend({ state, questions }, policyPath, scratchDir);
    if (!perm.permitted) {
      return runLocalDegraded('degraded_privacy', perm.reason);
    }

    if (!candidates.length) {
      return deliverAndCommit('picked', [], {
        meta: { provider: 'none', input_tokens: 0, output_tokens: 0 },
      });
    }

    // STAGE 2: Direct TypeSafe first -> OpenRouter fallback -> Dual-outage degraded mode
    const testSeam = process.env.FM_TEST_SEAM === '1';
    const tsTestUrl = testSeam && process.env.FM_TYPESAFE_TEST_ENDPOINT ? process.env.FM_TYPESAFE_TEST_ENDPOINT : undefined;
    const orTestUrl = testSeam && process.env.FM_OPENROUTER_TEST_ENDPOINT ? process.env.FM_OPENROUTER_TEST_ENDPOINT : undefined;
    const callTimeoutMs =
      testSeam && process.env.FM_SKILL_CALL_TIMEOUT_MS
        ? Number(process.env.FM_SKILL_CALL_TIMEOUT_MS)
        : DEFAULT_CALL_TIMEOUT_MS;

    const keys = opts.keys || resolveProviderKeys(fmHome);
    const tsKey = keys.tsKey || (tsTestUrl ? 'mock-typesafe-key' : '');
    const orKey = keys.orKey || (orTestUrl ? 'mock-openrouter-key' : '');

    let res = null;
    let usedProvider = 'none';
    let lastErr = 'no_provider_key_configured';
    let withheldReason = null;

    // Each provider's own request, with the model the client really puts in it, passes the
    // never-send check before its transport; a refusal ends selection with no fallback.
    for (const [provider, apiKey, baseUrl] of [['typesafe', tsKey, tsTestUrl], ['openrouter', orKey, orTestUrl]]) {
      if (!apiKey) continue;
      try {
        const client = new JevClient({
          provider,
          apiKey,
          ...(baseUrl ? { baseUrl } : {}),
          timeoutMs: callTimeoutMs,
          retryDelayMs: testSeam ? 5 : 200,
        });
        client.on((event) => {
          if (event.kind !== 'request') return;
          const sendable = checkFullPayloadNeverSend(
            { model: event.model, state: event.state, questions: event.questions },
            policyPath,
            scratchDir
          );
          if (!sendable.permitted) {
            withheldReason = sendable.reason;
            throw new Error('withheld_by_never_send');
          }
        });
        res = await client.systemOne(state, questions);
        usedProvider = provider;
        break;
      } catch (err) {
        if (withheldReason !== null) return runLocalDegraded('degraded_privacy', withheldReason);
        lastErr = provider === 'typesafe' ? `typesafe_failed: ${err.message}` : `${lastErr}; openrouter_failed: ${err.message}`;
      }
    }

    if (!res) {
      return runLocalDegraded('degraded_outage', lastErr);
    }

    const { profile, mandatoryThreshold, optionalThreshold } = loadPickerProfile(configDir, opts.profile);
    const pivotScore = priorActive.length > 0 ? (res.answers['state::pivot_away']?.noul ?? 0) : 0;

    const mandatoryPicked = [];
    const optionalPicked = [];
    const nearMissMandatory = [];

    for (const s of candidates) {
      const p = res.answers[`fits::${s.name}`]?.noul ?? 0;
      const isPrior = priorActive.includes(s.name);
      if (isPrior && pivotScore >= 0.65) continue;
      const thr = s.is_agent_only ? mandatoryThreshold : optionalThreshold;
      const keep = (isPrior && pivotScore <= 0.35 && p >= 0.40) || p >= thr;
      if (keep) {
        if (s.is_agent_only) mandatoryPicked.push({ name: s.name, p });
        else optionalPicked.push({ name: s.name, p });
      } else if (s.is_agent_only && p >= NEAR_MISS_MANDATORY_FLOOR) {
        nearMissMandatory.push({ name: s.name, score: Number(p.toFixed(4)), realpath: s.realpath });
      }
    }

    // Never drop an unqueried active mandatory (is_agent_only) skill on any non-pivot turn;
    // it stays active until Jev evaluates it directly or confirms a pivot (pivot_away >= 0.65).
    if (pivotScore < 0.65) {
      for (const name of overflowPriorActive) {
        const skill = byName.get(name);
        if (skill && skill.is_agent_only && !mandatoryPicked.some((x) => x.name === name)) {
          mandatoryPicked.push({ name, p: 1 });
        }
      }
    }

    mandatoryPicked.sort((a, b) => b.p - a.p);
    optionalPicked.sort((a, b) => b.p - a.p);
    nearMissMandatory.sort((a, b) => b.score - a.score);

    const selected = [...mandatoryPicked, ...optionalPicked].map((x) => x.name);
    return deliverAndCommit('picked', skillsNamed(selected), {
      near_miss_mandatory: nearMissMandatory,
      meta: {
        provider: usedProvider,
        profile,
        pivot_score: Number(pivotScore.toFixed(4)),
        shortlist_size: candidates.length,
        input_tokens: res.usage?.input_tokens || 0,
        output_tokens: res.usage?.output_tokens || 0,
      },
    });
  } finally {
    if (scratchDir) fs.rmSync(scratchDir, { recursive: true, force: true });
    release();
  }
}

function printHelp() {
  process.stdout.write(
    'Usage:\n' +
    '  node bin/fm-skill-turn.mjs select --session-id <id> --turn-id <id> --workspace <dir>\n' +
    '       --harness <claude|claude-proxy|omp|dsh> [--fm-home <dir>] [--fm-root <dir>] [--home <dir>]\n' +
    '       [--config-dir <dir>] [--state-dir <dir>] [--overflow-dir <dir>] [--handoff-dir <dir>] [--cache <path>]\n' +
    '       [--no-cache] [--root <label>=<dir>]... [--only-roots] [--profile <recall|precision>]\n' +
    '       [--force-privacy-degraded <reason>] [--request-identity-sha256 <64-hex>]\n' +
    '       [--doorbell-identity-sha256 <64-hex>] [--request-identity-unopened] < turn.json\n' +
    '  node bin/fm-skill-turn.mjs compact --session-id <id> [--state-dir <dir>]\n'
  );
}

function emitAndExit(result, code) {
  process.stdout.write(JSON.stringify(result) + '\n', () => process.exit(code));
}

function parseCliArgs(argv) {
  const cmd = argv[0];
  if (!cmd || cmd === '--help' || cmd === '-h') return { help: true };
  const opts = {
    cmd,
    sessionId: '',
    turnId: '',
    workspace: process.cwd(),
    harness: 'claude',
    fmHome: process.env.FM_HOME || DEFAULT_FM_ROOT,
    fmRoot: DEFAULT_FM_ROOT,
    homeDir: os.homedir(),
    configDir: null,
    stateDir: null,
    overflowDir: null,
    handoffDir: null,
    cachePath: null,
    profile: null,
    forcePrivacyDegraded: null,
    requestIdentitySha256: null,
    doorbellIdentitySha256: null,
    requestIdentityUnopened: false,
    extraRoots: [],
    onlyRoots: false,
    useCache: true,
  };
  for (let i = 1; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--session-id') opts.sessionId = argv[++i];
    else if (a === '--turn-id') opts.turnId = argv[++i];
    else if (a === '--workspace') opts.workspace = argv[++i];
    else if (a === '--harness') opts.harness = argv[++i];
    else if (a === '--fm-home') opts.fmHome = argv[++i];
    else if (a === '--fm-root') opts.fmRoot = argv[++i];
    else if (a === '--home') opts.homeDir = argv[++i];
    else if (a === '--config-dir') opts.configDir = argv[++i];
    else if (a === '--state-dir') opts.stateDir = argv[++i];
    else if (a === '--overflow-dir') opts.overflowDir = argv[++i];
    else if (a === '--handoff-dir') opts.handoffDir = argv[++i];
    else if (a === '--cache') opts.cachePath = argv[++i];
    else if (a === '--no-cache') opts.useCache = false;
    else if (a === '--profile') opts.profile = argv[++i];
    else if (a === '--force-privacy-degraded') opts.forcePrivacyDegraded = argv[++i];
    else if (a === '--request-identity-sha256') {
      opts.requestIdentitySha256 = argv[++i];
      if (!/^[0-9a-f]{64}$/.test(String(opts.requestIdentitySha256))) throw new Error('--request-identity-sha256 needs 64 lowercase hex characters');
    }
    else if (a === '--doorbell-identity-sha256') {
      opts.doorbellIdentitySha256 = argv[++i];
      if (!/^[0-9a-f]{64}$/.test(String(opts.doorbellIdentitySha256))) throw new Error('--doorbell-identity-sha256 needs 64 lowercase hex characters');
    }
    else if (a === '--request-identity-unopened') opts.requestIdentityUnopened = true;
    else if (a === '--only-roots') opts.onlyRoots = true;
    else if (a === '--root') {
      const spec = argv[++i] || '';
      const eq = spec.indexOf('=');
      if (eq > 0) opts.extraRoots.push({ label: spec.slice(0, eq), path: spec.slice(eq + 1) });
      else opts.extraRoots.push({ label: `root_${opts.extraRoots.length}`, path: spec });
    } else if (a === '--help' || a === '-h') {
      return { help: true };
    } else {
      throw new Error(`Unknown argument: ${a}`);
    }
  }
  return opts;
}

if (process.argv[1] && path.resolve(process.argv[1]) === __filename) {
  (async () => {
    try {
      const opts = parseCliArgs(process.argv.slice(2));
      if (opts.help) {
        printHelp();
        return;
      }
      if (!opts.sessionId) throw new Error('--session-id is required');
      const stateDir = opts.stateDir || path.join(os.homedir(), '.cache', 'fm-skills', 'sessions');

      if (opts.cmd === 'compact') {
        const res = await handleCompaction({ sessionId: opts.sessionId, stateDir });
        emitAndExit(res, 0);
        return;
      }

      if (opts.cmd !== 'select') throw new Error(`Unknown subcommand: ${opts.cmd}`);
      if (!opts.turnId) throw new Error('--turn-id is required');
      const rawStdin = fs.readFileSync(0, 'utf8');
      let inputObj;
      try {
        inputObj = JSON.parse(rawStdin);
      } catch {
        inputObj = { prompt: rawStdin, assistant_summary: '' };
      }

      const res = await selectTurn(
        {
          session_id: opts.sessionId,
          turn_id: opts.turnId,
          prompt: String(inputObj.prompt ?? ''),
          assistant_summary: String(inputObj.assistant_summary ?? ''),
          workspace: opts.workspace,
          harness: opts.harness,
          request_identity_sha256: opts.requestIdentitySha256,
          doorbell_identity_sha256: opts.doorbellIdentitySha256,
          request_identity_unopened: opts.requestIdentityUnopened,
        },
        {
          fmHome: opts.fmHome,
          fmRoot: opts.fmRoot,
          homeDir: opts.homeDir,
          configDir: opts.configDir,
          stateDir,
          overflowDir: opts.overflowDir,
          handoffDir: opts.handoffDir,
          cachePath: opts.cachePath,
          useCache: opts.useCache,
          extraRoots: opts.extraRoots,
          onlyRoots: opts.onlyRoots,
          profile: opts.profile,
          forcePrivacyDegraded: opts.forcePrivacyDegraded,
        }
      );

      emitAndExit(res, res.status === 'conflict' ? 2 : 0);
    } catch (err) {
      process.stderr.write(`fm-skill-turn error: ${err.message}\n`);
      process.exit(1);
    }
  })();
}
