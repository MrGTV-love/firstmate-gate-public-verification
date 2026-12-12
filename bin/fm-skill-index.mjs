#!/usr/bin/env node
// Compiled zero-context skill catalog indexer for Firstmate's per-turn skill picker.
// Usage:
//   node bin/fm-skill-index.mjs build [--workspace <dir>] [--fm-root <dir>] [--fm-home <dir>] [--config-dir <dir>] [--home <dir>]
//        [--root <label>=<dir>]... [--only-roots] [--cache <path>] [--no-cache] [--json]
//   node bin/fm-skill-index.mjs roots [--workspace <dir>] [--fm-root <dir>] [--fm-home <dir>] [--config-dir <dir>] [--home <dir>]
//        [--root <label>=<dir>]... [--only-roots]
//   node bin/fm-skill-index.mjs --help
//
// Discovers valid SKILL.md entries across authorized local skill roots (workspace, user,
// Firstmate, Gemini, omp managed skills, and absolute directories listed in <config>/skill-roots),
// following symlinks ONLY when the resolved
// realpath is a regular file named SKILL.md inside an authorized skill root.
// Never trusts broad repository roots, symlinked root ancestors, or external symlink targets.
// A root that is itself a symlink, or whose ancestor under its base is a symlink, counts only
// when it resolves to another independently authorized real skill directory (for example
// .claude/skills -> ../.agents/skills).
// Invalidates cached index automatically when any root directory or skill target mtime changes.

import { createHash } from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
export const DEFAULT_FM_ROOT = path.resolve(__dirname, '..');

export function sha256Text(text) {
  return createHash('sha256').update(text, 'utf8').digest('hex');
}

function unquoteYamlScalar(raw) {
  const s = String(raw ?? '').trim();
  if (s.startsWith('"') && s.endsWith('"') && s.length >= 2) {
    try { return JSON.parse(s); } catch { return s.slice(1, -1); }
  }
  if (s.startsWith("'") && s.endsWith("'") && s.length >= 2) {
    return s.slice(1, -1).replaceAll("''", "'");
  }
  return s;
}

/**
 * Parses YAML frontmatter fields used by the skill index:
 * name, description (single-line or folded/literal block), user-invocable,
 * and disable-model-invocation.
 */
export function parseFrontmatter(text) {
  const raw = String(text || '');
  const m = raw.match(/^---\r?\n([\s\S]*?)\r?\n---(?:\r?\n|$)/);
  if (!m) {
    return {
      name: '',
      description: '',
      user_invocable: null,
      disable_model_invocation: null,
      body_no_frontmatter: raw,
    };
  }
  const fm = m[1];
  const bodyNoFm = raw.slice(m[0].length);
  const lines = fm.split(/\r?\n/);
  const data = {};

  for (let i = 0; i < lines.length; i++) {
    const line = lines[i];
    if (/^\s*$/.test(line) || /^\s*#/.test(line)) continue;
    const km = line.match(/^([A-Za-z0-9_-]+)\s*:\s*(.*)$/);
    if (!km) continue;
    const key = km[1];
    const val = km[2].trim();
    if (/^[>|][+-]?$/.test(val)) {
      const blockLines = [];
      let baseIndent = null;
      while (i + 1 < lines.length) {
        const nxt = lines[i + 1];
        if (/^\s*$/.test(nxt)) {
          blockLines.push('');
          i++;
          continue;
        }
        const indM = nxt.match(/^(\s+)/);
        if (!indM) break;
        if (baseIndent === null) baseIndent = indM[1].length;
        if (indM[1].length < baseIndent) break;
        blockLines.push(nxt.slice(baseIndent));
        i++;
      }
      const joined = val.startsWith('>')
        ? blockLines.join(' ').replace(/\s+/g, ' ').trim()
        : blockLines.join('\n').trim();
      data[key] = joined;
    } else {
      data[key] = unquoteYamlScalar(val);
    }
  }

  const uiRaw = data['user-invocable'];
  const dmiRaw = data['disable-model-invocation'];
  return {
    name: String(data.name || '').trim(),
    description: String(data.description || '').trim(),
    user_invocable: uiRaw === undefined ? null : String(uiRaw).toLowerCase() !== 'false',
    disable_model_invocation: dmiRaw === undefined ? null : String(dmiRaw).toLowerCase() === 'true',
    body_no_frontmatter: bodyNoFm,
  };
}

/**
 * Walks every relative segment below a trusted base directory using lstat, returning the
 * canonical realpath only when every component (intermediate ancestors and the final root) is
 * a real directory and never a symlink.
 */
function realDirWithoutSymlinksUnder(baseDir, relSegments) {
  let cur;
  try {
    cur = fs.realpathSync(baseDir);
  } catch {
    return null;
  }
  for (const seg of relSegments) {
    if (!seg || seg === '.') continue;
    if (seg === '..') return null;
    cur = path.join(cur, seg);
    let st;
    try {
      st = fs.lstatSync(cur);
    } catch {
      return null;
    }
    if (!st.isDirectory()) return null;
  }
  try {
    const real = fs.realpathSync(cur);
    return real === cur ? real : null;
  } catch {
    return null;
  }
}

/**
 * Walks every segment of an absolute path from the filesystem root using lstat, allowing only
 * macOS's fixed OS-level root symlinks (/var -> /private/var and /tmp -> /private/tmp) and
 * rejecting every other symlink anywhere along the path (never trusting TMPDIR).
 */
function realDirWithoutSymlinksFromRoot(normPath) {
  const parsed = path.parse(normPath);
  const segments = normPath.slice(parsed.root.length).split(path.sep).filter(Boolean);
  let cur = parsed.root;
  for (const seg of segments) {
    if (seg === '.' || seg === '..') return null;
    cur = path.join(cur, seg);
    let st;
    try {
      st = fs.lstatSync(cur);
    } catch {
      return null;
    }
    if (st.isSymbolicLink()) {
      if (process.platform === 'darwin' && (cur === '/var' || cur === '/tmp')) {
        try {
          const target = fs.realpathSync(cur);
          if (target === `/private${cur}`) {
            cur = target;
            continue;
          }
        } catch {
          return null;
        }
      }
      return null;
    }
    if (!st.isDirectory()) return null;
  }
  try {
    const real = fs.realpathSync(cur);
    return real === cur ? real : null;
  } catch {
    return null;
  }
}

/**
 * Resolves the realpath of a skill root that has zero symlink components below its base
 * directory (or from the filesystem root for custom roots outside the four known bases, never
 * trusting TMPDIR), or null when it is absent, traverses a symlink, or is broad. A root that
 * resolves to the workspace, the user home, the Firstmate code root, the Firstmate home, or any
 * directory above one of them (the filesystem root included) is not a skill directory and
 * authorizes nothing.
 */
function narrowRootRealpath(root, { workspace, fmRoot, fmHome, homeDir }) {
  let real = null;
  if (root.base && Array.isArray(root.rel)) {
    real = realDirWithoutSymlinksUnder(root.base, root.rel);
  } else {
    const norm = path.resolve(root.path);
    const candidateBases = [workspace, fmRoot, fmHome, homeDir].filter(Boolean);
    let bestBase = null;
    let bestRel = null;
    for (const b of candidateBases) {
      const variants = [path.resolve(b)];
      try {
        const rb = fs.realpathSync(b);
        if (!variants.includes(rb)) variants.push(rb);
      } catch {}
      for (const prefix of variants) {
        const sepPrefix = prefix.endsWith(path.sep) ? prefix : prefix + path.sep;
        if (norm.startsWith(sepPrefix)) {
          if (!bestBase || prefix.length > bestBase.length) {
            bestBase = prefix;
            bestRel = norm.slice(sepPrefix.length).split(path.sep).filter(Boolean);
          }
        }
      }
    }
    if (bestBase && bestRel) {
      real = realDirWithoutSymlinksUnder(bestBase, bestRel);
    } else {
      real = realDirWithoutSymlinksFromRoot(norm);
    }
  }
  if (!real) return null;
  for (const dir of [workspace, fmRoot, fmHome, homeDir]) {
    let broad;
    try {
      broad = fs.realpathSync(dir);
    } catch {
      broad = path.resolve(dir);
    }
    if (broad === real || broad.startsWith(real.endsWith(path.sep) ? real : real + path.sep)) return null;
  }
  return real;
}

/**
 * Gives every root its authorized realpath. A real directory with no symlinked ancestors below
 * its base authorizes itself; a root that traverses a symlink (at the final component or any
 * ancestor) is authorized only when it resolves to one of those independently authorized real
 * skill roots, so an alias to any outside directory (for example <workspace>/.claude -> /outside
 * or <workspace>/.claude/skills -> ../docs) authorizes nothing.
 */
function withAuthorizedRealpaths(roots, bounds) {
  const direct = roots.map((r) => ({ ...r, realpath: narrowRootRealpath(r, bounds) }));
  const directReal = new Set(direct.map((r) => r.realpath).filter(Boolean));
  return direct.map((r) => {
    if (r.realpath) return r;
    let target = null;
    try {
      if (fs.statSync(r.path).isDirectory()) target = fs.realpathSync(r.path);
    } catch {}
    return { ...r, realpath: directReal.has(target) ? target : null };
  });
}

/**
 * Reads optional operator-configured skill roots from <configDir>/skill-roots (one absolute path
 * per line; blank lines and # comments ignored), returning { digest, entries } so any byte change
 * to skill-roots invalidates the compiled index signature. Refuses symlinked config directories,
 * symlinked skill-roots files, and relative paths; narrowRootRealpath still enforces non-symlinked
 * narrow directories on every returned entry.
 */
export function loadConfiguredSkillRootsInfo(configDir) {
  if (!configDir) return { digest: 'absent', entries: [] };
  const cfgDir = path.resolve(configDir);
  try {
    const dirSt = fs.lstatSync(cfgDir);
    if (!dirSt.isDirectory() || dirSt.isSymbolicLink()) return { digest: 'invalid_dir', entries: [] };
  } catch {
    return { digest: 'absent', entries: [] };
  }
  const filePath = path.join(cfgDir, 'skill-roots');
  try {
    const st = fs.lstatSync(filePath);
    if (!st.isFile() || st.isSymbolicLink()) return { digest: 'invalid_file', entries: [] };
  } catch {
    return { digest: 'absent', entries: [] };
  }
  let rawBytes;
  try {
    rawBytes = fs.readFileSync(filePath);
  } catch {
    return { digest: 'unreadable', entries: [] };
  }
  const raw = rawBytes.toString('utf8');
  const entries = [];
  for (const rawLine of raw.split(/\r?\n/)) {
    const line = rawLine.trim();
    if (!line || line.startsWith('#')) continue;
    if (!path.isAbsolute(line)) continue;
    entries.push({ label: `config_skill_root_${entries.length}`, scope: 'user', path: path.resolve(line) });
  }
  const rawDigest = createHash('sha256').update(rawBytes).digest('hex');
  return { digest: `sha256:${rawDigest}`, entries };
}

export function loadConfiguredSkillRoots(configDir) {
  return loadConfiguredSkillRootsInfo(configDir).entries;
}

/**
 * Resolves the default authorized local skill roots for a workspace (including any valid
 * operator-configured <config>/skill-roots entries).
 * Order determines first-seen priority on duplicate skill names.
 */
export function defaultSkillRoots({
  workspace = process.cwd(),
  fmRoot = DEFAULT_FM_ROOT,
  fmHome = process.env.FM_HOME || fmRoot,
  configDir = null,
  homeDir = os.homedir(),
  extraRoots = [],
} = {}) {
  const ws = path.resolve(workspace);
  const fm = path.resolve(fmRoot);
  const home = path.resolve(homeDir);
  const resolvedConfigDir = configDir || process.env.FM_CONFIG_OVERRIDE || path.join(path.resolve(fmHome), 'config');
  const configuredRoots = loadConfiguredSkillRoots(resolvedConfigDir);
  const raw = [
    { label: 'workspace_claude', scope: 'workspace', base: ws, rel: ['.claude', 'skills'], path: path.join(ws, '.claude', 'skills') },
    { label: 'workspace_agents', scope: 'workspace', base: ws, rel: ['.agents', 'skills'], path: path.join(ws, '.agents', 'skills') },
    { label: 'user_claude', scope: 'user', base: home, rel: ['.claude', 'skills'], path: path.join(home, '.claude', 'skills') },
    { label: 'user_agents', scope: 'user', base: home, rel: ['.agents', 'skills'], path: path.join(home, '.agents', 'skills') },
    { label: 'fm_agents', scope: 'firstmate', base: fm, rel: ['.agents', 'skills'], path: path.join(fm, '.agents', 'skills') },
    { label: 'user_gemini', scope: 'user', base: home, rel: ['.gemini', 'skills'], path: path.join(home, '.gemini', 'skills') },
    { label: 'omp_managed', scope: 'user', base: home, rel: ['.omp', 'agent', 'managed-skills'], path: path.join(home, '.omp', 'agent', 'managed-skills') },
    ...configuredRoots,
    ...extraRoots.map((r) => ({
      label: r.label,
      scope: r.scope || 'custom',
      path: path.resolve(r.path),
    })),
  ];

  // Deduplicate exact normalized paths while preserving first-seen label/order
  const seen = new Set();
  const roots = [];
  for (const r of raw) {
    const norm = path.resolve(r.path);
    if (seen.has(norm)) continue;
    seen.add(norm);
    roots.push({ ...r, path: norm });
  }
  return withAuthorizedRealpaths(roots, { workspace, fmRoot, fmHome, homeDir });
}

/**
 * True when an already-canonical path lies strictly inside one of the authorized skill directories,
 * or, with allowRootItself (for a skill folder, never for a file), is one of them.
 */
export function isInsideAuthorizedRoots(real, authorizedRealRoots, { allowRootItself = false } = {}) {
  return authorizedRealRoots.filter(Boolean).some((r) => {
    let root;
    try { root = fs.realpathSync(r); } catch { return false; }
    return real.startsWith(root + path.sep) || (allowRootItself && real === root);
  });
}

/**
 * Narrow authorized-skill-root check used at BOTH index build time and delivery time.
 * Admits regular SKILL.md files and symlinks ONLY when the resolved canonical target:
 *   1. is an existing regular file,
 *   2. has exact basename "SKILL.md",
 *   3. lies strictly inside one of the explicit authorized skill directories (never a bare repo root),
 *   4. matches expectedRealpath and expectedSha256 when provided (delivery-time revalidation).
 */
export function authorizeSkillFile(entryPath, authorizedRealRoots, expectedRealpath = null, expectedSha256 = null) {
  let real;
  try {
    real = fs.realpathSync(entryPath);
  } catch (err) {
    return { ok: false, reason: `unreadable_or_broken_path: ${err.code || err.message}` };
  }
  let st;
  try {
    st = fs.statSync(real);
  } catch (err) {
    return { ok: false, reason: `stat_failed: ${err.code || err.message}` };
  }
  if (!st.isFile()) {
    return { ok: false, reason: `target_not_regular_file: ${real}` };
  }
  if (path.basename(real) !== 'SKILL.md') {
    return { ok: false, reason: `target_not_SKILL_md: ${real}` };
  }
  if (!isInsideAuthorizedRoots(real, authorizedRealRoots)) {
    return { ok: false, reason: `target_outside_authorized_skill_roots: ${real}` };
  }
  if (expectedRealpath && real !== expectedRealpath) {
    return { ok: false, reason: `delivery_realpath_changed: expected=${expectedRealpath} got=${real}` };
  }
  let body;
  try {
    body = fs.readFileSync(real, 'utf8');
  } catch (err) {
    return { ok: false, reason: `read_failed: ${err.code || err.message}` };
  }
  const digest = sha256Text(body);
  if (expectedSha256 && digest !== expectedSha256) {
    return { ok: false, reason: 'delivery_content_sha256_changed' };
  }
  return { ok: true, realpath: real, sha256: digest, body, mtimeMs: st.mtimeMs, size: st.size };
}

function computeRootsSignature(roots) {
  const parts = [];
  for (const r of roots) {
    if (!r.realpath) {
      parts.push(`${r.label}:${r.path}:ABSENT`);
      continue;
    }
    let dirMtime = 0;
    try { dirMtime = Math.floor(fs.statSync(r.realpath).mtimeMs); } catch {}
    const entrySigs = [];
    try {
      const entries = fs.readdirSync(r.realpath, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
      for (const e of entries) {
        if (e.name.startsWith('.')) continue;
        const skillMd = path.join(r.realpath, e.name, 'SKILL.md');
        try {
          const st = fs.statSync(skillMd);
          if (st.isFile()) {
            const rp = fs.realpathSync(skillMd);
            entrySigs.push(`${e.name}:${rp}:${Math.floor(st.mtimeMs)}:${st.size}`);
          }
        } catch {
          // Not a skill dir or broken symlink; still include entry name so broken links invalidate if fixed
          entrySigs.push(`${e.name}:NONE`);
        }
      }
    } catch {}
    parts.push(`${r.label}:${r.realpath}:${dirMtime}:[${entrySigs.join('|')}]`);
  }
  return sha256Text(parts.join('\n'));
}

export function defaultCachePath(homeDir = os.homedir()) {
  return path.join(homeDir, '.cache', 'fm-skills', 'index.v1.json');
}

export const EXTERNAL_TRIGGER_SKILLS = Object.freeze([
  'no-mistakes',
  'quota-axi',
  'guard-design',
  'eval-design',
  'hook-design',
  'hook-audit',
]);

const EXTERNAL_TRIGGER_SKILL_SET = new Set(EXTERNAL_TRIGGER_SKILLS);
const REQUIRED_DESIGN_GATE_TRIGGER_IDS = [
  'guard-design-gate',
  'eval-design-gate',
  'hook-design-gate',
  'guard-hook-audit-scout',
];

const FALLBACK_MANDATORY_TRIGGERS = [
  { id: 'stale-wake', pattern: '\\bstale:', flags: 'i', skills: ['stuck-crewmate-recovery'] },
  { id: 'check-wake', pattern: '\\bcheck:', flags: 'i', skills: ['check-result-handling'] },
  { id: 'procevent-wake', pattern: '\\bprocevent\\b', flags: 'i', skills: ['process-event-sources'] },
  { id: 'ask-user-finding', pattern: '\\bask-user\\b', flags: 'i', skills: ['ask-user-authority'] },
  { id: 'secondmate', pattern: '\\bsecondmate\\b', flags: 'i', skills: ['secondmate-provisioning'] },
  {
    id: 'bootstrap-diagnostics',
    pattern: '\\b(MISSING|MISSING_MANUAL|NEEDS_GH_AUTH|FLEET_SYNC|SECONDMATE_SYNC|STARTUP_MEMORY_BUDGET)\\b',
    flags: '',
    skills: ['bootstrap-diagnostics'],
  },
  { id: 'quota-array-dispatch', pattern: '\\b(quota-axi|spendPriority)\\b', flags: 'i', skills: ['quota-axi', 'quota-array-dispatch'] },
  {
    id: 'guard-design-gate',
    pattern: '\\bguard-design\\b|--guard-design\\b|docs/guards/|\\.github/(workflows|v3)/|scripts/ci/|triggers\\.json|\\b(add|change|create|design|establish|fix|harden|modify|refactor|update|tighten|weaken|remove|loosen|enforce|implement|ship|build|write)\\b[^\\n]{0,80}\\b(guards?|ratchets?|enforcement[- ]gates?|merge[- ]gates?|pre-?push|allowlists?|deny[- ]?lists?|baseline)\\b',
    flags: 'i',
    skills: ['guard-design'],
  },
  {
    id: 'eval-design-gate',
    pattern: '\\beval-design\\b|--eval-design\\b|check_evidence\\.py|eval-plan\\.json|eval-custody|\\b(eval[-_ ]?(suite|plan|scorer|rubric|benchmark|gate)|calibration\\s+witness(?:es)?|min_itt_pass_rate)\\b|\\b(benchmarks?|scorers?|rubrics?)\\b[^\\n]{0,80}\\b(add|build|change|create|design|establish|fix|harden|update|modify|refactor|calibrate|promot(?:e|ion)|gate|regression|ship|tune|write|implement)\\b|\\b(add|build|change|create|design|establish|fix|harden|update|modify|refactor|calibrate|write|implement|ship|tune|wire)\\b[^\\n]{0,80}\\b(eval(?:uation)?s?\\b|benchmarks?|scorers?|rubrics?)',
    flags: 'i',
    skills: ['eval-design'],
  },
  {
    id: 'hook-design-gate',
    pattern: '\\bhook-design\\b|--hook-design\\b|\\.pre-commit-(?:config|hooks)\\.ya?ml|\\.githooks/|\\.(?:claude|codex|cursor|gemini|grok|agents)/hooks(?:\\.json|/)|\\.claude/(?:settings(?:\\.local)?\\.json|mods/[^\\s]+/hooks/)|\\.(?:omp|pi)/extensions/|\\.opencode/plugins/|\\b(add|build|change|create|design|establish|fix|harden|implement|modify|refactor|register|ship|update|wire|write)\\b[^\\n]{0,80}\\b(hooks?|PreToolUse|PostToolUse|SessionStart|SessionEnd|TurnEnd|UserPromptSubmit|rewake|autoarm|hold-release)\\b',
    flags: 'i',
    skills: ['hook-design'],
  },
  {
    id: 'guard-hook-audit-scout',
    pattern: '\\bhook-audit\\b|\\b(audit|assess|usefulness|false[- ]?trips?|missed\\s+trips?|rarely\\s+trips?|never\\s+trips?|keep,?\\s+change,?\\s+or\\s+remove)\\b[^\\n]{0,80}\\b(existing\\s+)?(hooks?|guards?)\\b|\\b(read-only|scout)\\b[^\\n]{0,80}\\b(review|inspect|check|audit)\\b[^\\n]{0,60}\\b(hooks?|guards?)\\b',
    flags: 'i',
    skills: ['guard-design', 'hook-audit'],
  },
];

export function loadMandatoryTriggerTable(fmRoot = DEFAULT_FM_ROOT) {
  const resolvedFmRoot = path.resolve(fmRoot);
  const triggerPath = path.join(resolvedFmRoot, '.agents', 'skills', 'agent-skill-trigger-index', 'triggers.json');
  const fallback = (reason) => ({
    path: triggerPath,
    content_sha256: `fallback:${reason}`,
    triggers: FALLBACK_MANDATORY_TRIGGERS.map((t) => ({ ...t, skills: [...t.skills] })),
  });
  let st;
  try {
    st = fs.lstatSync(triggerPath);
    if (!st.isFile() || st.isSymbolicLink()) return fallback('absent');
  } catch {
    return fallback('absent');
  }
  const internalSkillsRoot = path.join(resolvedFmRoot, '.agents', 'skills');
  const hasInternalSkillsCatalog = fs.existsSync(path.join(internalSkillsRoot, 'check-result-handling', 'SKILL.md'));
  try {
    const raw = fs.readFileSync(triggerPath, 'utf8');
    const parsed = JSON.parse(raw);
    if (!parsed || parsed.schema !== 'fm-mandatory-triggers.v1' || !Array.isArray(parsed.triggers) || parsed.triggers.length === 0) {
      return fallback('invalid_schema');
    }
    const compiled = [];
    for (const entry of parsed.triggers) {
      if (!entry || typeof entry.id !== 'string' || !entry.id.trim() || typeof entry.pattern !== 'string' || !entry.pattern.trim() || !Array.isArray(entry.skills) || entry.skills.length === 0) {
        return fallback('invalid_entry');
      }
      if (entry.flags !== undefined && typeof entry.flags !== 'string') {
        return fallback('invalid_flags');
      }
      const flags = entry.flags ?? '';
      new RegExp(entry.pattern, flags);
      if (entry.skills.some((s) => typeof s !== 'string' || !s.trim())) {
        return fallback('invalid_skills');
      }
      const skills = entry.skills.map((s) => s.trim());
      if (hasInternalSkillsCatalog) {
        for (const sk of skills) {
          if (!EXTERNAL_TRIGGER_SKILL_SET.has(sk) && !fs.existsSync(path.join(internalSkillsRoot, sk, 'SKILL.md'))) {
            return fallback('unknown_skill');
          }
        }
      }
      const id = entry.id.trim();
      if (compiled.some((c) => c.id === id)) return fallback('duplicate_id');
      compiled.push({ id, pattern: entry.pattern, flags, skills });
    }
    if (hasInternalSkillsCatalog) {
      const compiledIds = new Set(compiled.map((c) => c.id));
      for (const reqId of REQUIRED_DESIGN_GATE_TRIGGER_IDS) {
        if (!compiledIds.has(reqId)) return fallback('missing_gate_triggers');
      }
    }
    return { path: triggerPath, content_sha256: sha256Text(raw), triggers: compiled };
  } catch {
    return fallback('parse_error');
  }
}

/**
 * Builds or loads a fresh compiled skill index for the resolved roots.
 */
export function buildSkillIndex({
  workspace = process.cwd(),
  fmRoot = DEFAULT_FM_ROOT,
  fmHome = process.env.FM_HOME || fmRoot,
  configDir = null,
  homeDir = os.homedir(),
  rootsOverride = null,
  extraRoots = [],
  cachePath = null,
  useCache = true,
} = {}) {
  const resolvedConfigDir = configDir || process.env.FM_CONFIG_OVERRIDE || path.join(path.resolve(fmHome), 'config');
  const configRootsDigest = rootsOverride ? 'override' : loadConfiguredSkillRootsInfo(resolvedConfigDir).digest;
  const roots = rootsOverride
    ? withAuthorizedRealpaths(
        rootsOverride.map((r) => ({ label: r.label, scope: r.scope || 'custom', path: path.resolve(r.path) })),
        { workspace, fmRoot, fmHome, homeDir }
      )
    : defaultSkillRoots({ workspace, fmRoot, fmHome, configDir: resolvedConfigDir, homeDir, extraRoots });

  const authorizedRealRoots = [...new Set(roots.map((r) => r.realpath).filter(Boolean))];
  const triggerTable = loadMandatoryTriggerTable(fmRoot);
  const signature = sha256Text(
    `${computeRootsSignature(roots)}\nconfig_roots:${resolvedConfigDir}:${configRootsDigest}\ntriggers:${triggerTable.path}:${triggerTable.content_sha256}`
  );
  const resolvedCachePath = cachePath || defaultCachePath(homeDir);

  if (useCache && resolvedCachePath && fs.existsSync(resolvedCachePath)) {
    try {
      const cached = JSON.parse(fs.readFileSync(resolvedCachePath, 'utf8'));
      if (cached && cached.schema_version === 1 && cached.signature === signature && Array.isArray(cached.skills)) {
        return { ...cached, mandatory_triggers: triggerTable.triggers, authorized_skill_roots: authorizedRealRoots, roots, cache_hit: true };
      }
    } catch {
      // Rebuild cleanly on corrupt cache
    }
  }

  const byName = new Map();
  const refused = [];

  for (const root of roots) {
    if (!root.realpath) continue;
    let entries = [];
    try {
      entries = fs.readdirSync(root.realpath, { withFileTypes: true }).sort((a, b) => a.name.localeCompare(b.name));
    } catch {
      continue;
    }
    for (const entry of entries) {
      if (entry.name.startsWith('.')) continue;
      const entryDir = path.join(root.realpath, entry.name);
      const entryPath = path.join(entryDir, 'SKILL.md');
      if (!fs.existsSync(entryPath)) {
        // Also check dangling symlink so it is recorded cleanly as refused rather than silently crashing
        try {
          fs.lstatSync(entryPath);
          refused.push({ root: root.label, entry: entry.name, entry_path: entryPath, reason: 'dangling_symlink' });
        } catch {}
        continue;
      }

      const auth = authorizeSkillFile(entryPath, authorizedRealRoots);
      if (!auth.ok) {
        refused.push({ root: root.label, entry: entry.name, entry_path: entryPath, reason: auth.reason });
        continue;
      }

      const fm = parseFrontmatter(auth.body);
      const skillName = fm.name || entry.name;
      const isAgentOnly = fm.user_invocable === false;
      const existing = byName.get(skillName);
      if (existing) {
        if (!existing.catalogs.includes(root.label)) existing.catalogs.push(root.label);
        if (isAgentOnly) existing.is_agent_only = true;
        if (fm.user_invocable === false) existing.user_invocable = false;
        if (fm.disable_model_invocation === true) existing.disable_model_invocation = true;
        continue;
      }

      byName.set(skillName, {
        name: skillName,
        dir_name: entry.name,
        description: fm.description,
        is_agent_only: isAgentOnly,
        user_invocable: fm.user_invocable !== false,
        disable_model_invocation: fm.disable_model_invocation === true,
        entry_path: entryPath,
        realpath: auth.realpath,
        content_sha256: auth.sha256,
        body_chars: auth.body.length,
        mtime_ms: Math.floor(auth.mtimeMs),
        first_catalog: root.label,
        catalogs: [root.label],
      });
    }
  }

  const skills = [...byName.values()].sort((a, b) => a.name.localeCompare(b.name));
  const index = {
    schema_version: 1,
    generated_at: new Date().toISOString(),
    signature,
    workspace: path.resolve(workspace),
    authorized_skill_roots: authorizedRealRoots,
    roots,
    skill_count: skills.length,
    refused_count: refused.length,
    mandatory_triggers: triggerTable.triggers,
    skills,
    refused,
    cache_hit: false,
  };

  if (useCache && resolvedCachePath) {
    try {
      fs.mkdirSync(path.dirname(resolvedCachePath), { recursive: true, mode: 0o700 });
      const tmp = `${resolvedCachePath}.tmp.${process.pid}.${Date.now()}`;
      fs.writeFileSync(tmp, JSON.stringify(index, null, 2) + '\n', { mode: 0o600 });
      fs.renameSync(tmp, resolvedCachePath);
    } catch {
      // Non-fatal if cache dir is read-only; caller still gets fresh index
    }
  }

  return index;
}

function printHelp() {
  process.stdout.write(
    'Usage:\n' +
    '  node bin/fm-skill-index.mjs build [--workspace <dir>] [--fm-root <dir>] [--fm-home <dir>] [--config-dir <dir>] [--home <dir>]\n' +
    '       [--root <label>=<dir>]... [--only-roots] [--cache <path>] [--no-cache] [--json]\n' +
    '  node bin/fm-skill-index.mjs roots [--workspace <dir>] [--fm-root <dir>] [--fm-home <dir>] [--config-dir <dir>] [--home <dir>]\n' +
    '       [--root <label>=<dir>]... [--only-roots]\n'
  );
}

function parseCliArgs(argv) {
  const cmd = argv[0];
  if (!cmd || cmd === '--help' || cmd === '-h') return { help: true };
  const opts = {
    cmd,
    workspace: process.cwd(),
    fmRoot: DEFAULT_FM_ROOT,
    fmHome: null,
    configDir: null,
    homeDir: os.homedir(),
    extraRoots: [],
    onlyRoots: false,
    cachePath: null,
    useCache: true,
    json: false,
  };
  for (let i = 1; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--workspace') opts.workspace = argv[++i];
    else if (a === '--fm-root') opts.fmRoot = argv[++i];
    else if (a === '--fm-home') opts.fmHome = argv[++i];
    else if (a === '--config-dir') opts.configDir = argv[++i];
    else if (a === '--home') opts.homeDir = argv[++i];
    else if (a === '--cache') opts.cachePath = argv[++i];
    else if (a === '--no-cache') opts.useCache = false;
    else if (a === '--only-roots') opts.onlyRoots = true;
    else if (a === '--json') opts.json = true;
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
  try {
    const opts = parseCliArgs(process.argv.slice(2));
    if (opts.help) {
      printHelp();
      process.exit(0);
    }
    const buildOpts = {
      workspace: opts.workspace,
      fmRoot: opts.fmRoot,
      fmHome: opts.fmHome || process.env.FM_HOME || opts.fmRoot,
      configDir: opts.configDir,
      homeDir: opts.homeDir,
      rootsOverride: opts.onlyRoots ? opts.extraRoots : null,
      extraRoots: opts.onlyRoots ? [] : opts.extraRoots,
      cachePath: opts.cachePath,
      useCache: opts.useCache,
    };
    if (opts.cmd === 'roots') {
      const roots = opts.onlyRoots
        ? buildOpts.rootsOverride
        : defaultSkillRoots({ workspace: opts.workspace, fmRoot: opts.fmRoot, fmHome: buildOpts.fmHome, configDir: opts.configDir, homeDir: opts.homeDir, extraRoots: opts.extraRoots });
      process.stdout.write(JSON.stringify(roots, null, 2) + '\n');
    } else if (opts.cmd === 'build') {
      const idx = buildSkillIndex(buildOpts);
      if (opts.json) {
        process.stdout.write(JSON.stringify(idx, null, 2) + '\n');
      } else {
        process.stdout.write(
          `indexed=${idx.skill_count} refused_count=${idx.refused_count} cache_hit=${idx.cache_hit} roots=${idx.authorized_skill_roots.length}\n`
        );
      }
    } else {
      throw new Error(`Unknown subcommand: ${opts.cmd}`);
    }
  } catch (err) {
    process.stderr.write(`fm-skill-index error: ${err.message}\n`);
    process.exit(1);
  }
}
