// Firstmate primary watcher bridge for omp (Oh My Pi).
//
// A port of .pi/extensions/fm-primary-pi-watch.ts for the omp fork. The arm,
// successor, retry, and replacement-handoff logic follows the Pi contract;
// the omp-specific differences are stated once here:
//   - omp auto-discovers this file from <cwd>/.omp/extensions with no trust
//     gate, so an omp primary or secondmate started inside its home loads it
//     without -e (naming it both ways loads it twice - verified, omp 18.1.11).
//   - Accepting a wake means sendUserMessage returned or its promise fulfilled,
//     not that a turn consumed it. Delivery settlement is awaited separately
//     from serialized successor restoration, so a model turn cannot hold re-arm.
//   - omp reports no session_shutdown reason, so EVERY shutdown with a pending
//     actionable close persists the replacement handoff. The next owning
//     activation, through session_start, self-heal, or an arm call, replays it;
//     a later process can also replay the durable handoff. If publication fails,
//     the pending wake and failure detail remain in process memory for recovery.
//     Watcher delivery re-reads the durable queue rather than replaying headlines.
//   - Replacement shutdown retires the established predecessor arm before the
//     successor arms; unlike Pi, it is not retained until a distinct active
//     successor generation commits its own arm, so omp keeps the plain
//     teardown-and-rearm replacement shape.
//   - The Pi supervision branch is out of scope for omp: every actionable wake
//     is delivered to main, so no branch offer is made and no calm presentation
//     hooks exist.
//   - The arming tool is fm_watch_arm_omp and its human fallback
//     /fm-watch-arm-omp; the loaded-build marker is state/.omp-watch-extension-loaded.
//   - Supervision host: a home opted in with config/supervision-host
//     (docs/configuration.md "Supervision host" owns the gate, which
//     bin/fm-supervision-engine-lib.sh enabled answers; config/supervision-host-off opts out) spawns
//     bin/fm-supervision-host.sh park --restart in the arm's place, which
//     takes away-posture wakes itself and closes only when main is needed; its
//     header owns the output read here. Operational hand-backs carry only the
//     "supervision-host:" lines, deduplicated by hostNotes; no wake line from
//     the close is injected. Every other host close is a queue-read mark under
//     docs/watcher-continuity.md#omp-stale-wake-gating. The host
//     prints the first cycle's status line as soon as it is verified, so
//     readiness and the handling handoff work as they do for the arm, with a
//     longer readiness notice window for the host's own startup. On a home
//     that does not run the host nothing below changes.
//
// Session-generation ownership (stated once here):
// Current task-session proof handles switch events separately in
// lib/fm-task-session.ts.
// omp emits session_shutdown for ordinary same-process replacements (/new,
// /resume, /fork) as well as terminal quit. This extension binds one generation
// per session activation. Only the active live generation may start, stop,
// rearm, or clear the arm child. An owning replacement session_start or arm
// call activates its new generation without a model turn. A replacement
// handoff carries actionable closes that were still pending delivery; its
// durable state lives at state/extensions/omp-primary-watch/session-replacement-actionable.json.
// Stale callbacks from a prior generation are no-ops against the active replacement.
// A stopped generation is never a dead end: omp can stop a session generation
// with no matching session_start reaching this extension, and a stopped
// generation refuses every arm. If no successor has bound within
// FM_OMP_SUCCESSOR_GRACE_MS (configuration reference owns the default) while
// this process still owns the home lock, the extension binds a fresh generation
// itself, exactly as session_start would, and an arm call does the same because
// it proves a live session. Recovery waits for predecessor retirement, and a
// real successor arriving later finds the generation live and arms nothing twice.
// Recovery remains pending until activation hands off to a tracked arm or
// scheduled retry. Timed activation failures surface through the failure-wake
// path and leave recovery available to a later arm call or successor.
// Single instance: the latest factory bind in this process owns the home unless
// it waits for primary proof (below; .pi/extensions/lib/fm-watch-lifecycle.ts
// owns the registry). An earlier
// instance retires its generation and its event handlers become no-ops, and
// its arm tool and command forward to the current instance, so a session that
// loaded this file twice still has exactly one live generation and one arm.
// Ownership is judged by positive evidence, never by a record that an owner once existed:
//   - The primary session owns the home and its wakes. omp's agent registry
//     names every session in this process with its kind: "main" is the
//     primary, and a task or subagent helper session has another kind. A
//     factory bind made while the primary session already runs (a helper
//     session loading this file, or a rebind for the primary) does not take
//     the home: it waits, and claims the home only when a session_start, turn
//     start, or arm call whose context is the primary session reaches it. So a
//     helper never retires the primary's generation, never holds the home, and
//     never receives a forwarded arm or a wake, whether or not it is still
//     live; its own arm call reaches the primary's instance without the
//     helper's context. With no registry the latest bind owns the home.
//   - An arm child counts as owned only while its process is alive and its
//     readiness has not failed; a child whose process ended is replaced, and
//     the repair call reports started, not unchanged.
//   - A child that printed "watcher: FAILED" is not verified, so it does not own the watch.
//   - An arm ends at its process exit. "close" also waits for every descendant
//     that still holds an output pipe, so after the exit the remaining output
//     is drained for at most FM_WATCH_ARM_RETIRE_TIMEOUT_MS, and then the
//     retry, wake delivery, and ownership paths see the end as a close.
// .pi/extensions/lib/fm-watch-lifecycle.ts owns the best-effort lifecycle record
// at state/extensions/omp-primary-watch/lifecycle.log.
//
// Delivery versus consumption (stated once here):
// A main wake is delivered once omp accepts it (sendUserMessage returns or its promise fulfills).
// docs/watcher-continuity.md owns idle queue-read delivery, consumption, and
// restored-editor safety; accepted watcher text is never replay authority.
//
// Complete wake text left unsent in an idle composer by other wiring is found
// by a low-rate poll, removed, and marked like a watcher close, so the queue
// read decides what is sent; docs/watcher-continuity.md (omp stranded wake
// text) owns what it may touch.
import { spawn, spawnSync, type ChildProcess } from "node:child_process";
import { createHash } from "node:crypto";
import { existsSync, mkdirSync, readFileSync, renameSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, resolve } from "node:path";
import { fileURLToPath } from "node:url";
// typebox resolves inside omp's extension loader (verified, omp 18.1.11); the
// injected TypeBox compatibility shim keeps it available for tool parameters.
import { Type } from "typebox";
// The operational-input encoder is shared with the omp extensions; its owner
// resolves bin/fm-operational-input.sh relative to its own location, which is
// the same repository root this file lives in.
import { encodeFirstmateOperationalInput, isNonSupervisorSession } from "../../.pi/extensions/lib/fm-operational-input.ts";
import { installTaskSessionProof, isAncestorPid, resolveLocalSecondmateTask } from "./lib/fm-task-session.ts";
import { bindWatchInstance, createLifecycleLog, setLifecycleDeadline } from "../../.pi/extensions/lib/fm-watch-lifecycle.ts";
import { taskWorkerSession } from "./lib/fm-task-worker.ts";

// The omp extension API surface this file uses. omp is a Pi fork and ships no
// separately installable type package, so the contract is declared locally
// rather than imported from the Pi package name.
type ExtensionAPI = {
  pi: Parameters<typeof installTaskSessionProof>[0]["pi"];
  on?: (event: string, handler: (event: any, ctx: any) => unknown) => void;
  sendUserMessage: (content: string, options?: { deliverAs?: string }) => unknown;
  registerCommand?: (name: string, command: { description: string; handler: (args: string, ctx: any) => Promise<void> | void }) => void;
  registerTool?: (tool: Record<string, unknown>) => void;
};

type ArmResult = {
  ok: boolean;
  message: string;
};

type LockOwnership = "owned" | "missing" | "other";

type CloseClassification = {
  kind: "actionable" | "failure";
  message: string;
};

type PendingActionableClose = {
  version: 1;
  token: string;
  message: string;
  predecessorArmPid: string;
  delivered?: true;
};

type ReplacementActionableHandoff = {
  version: 2;
  pending: PendingActionableClose[];
};

type UnconsumedWake = {
  content: string;
  message?: string;
  pending?: PendingActionableClose;
  prepared?: true;
};

type HeldWake = {
  pending: PendingActionableClose;
};

type SessionGeneration = {
  id: number;
  stopping: boolean;
  replacement: boolean;
  child: ChildProcess | null;
  retryTimer: ReturnType<typeof setTimeout> | null;
  cleanupTimer: ReturnType<typeof setTimeout> | null;
  retryFailures: number;
  restoring: boolean;
  seq: number;
  pendingActionables: PendingActionableClose[];
  cleanupFailure: string;
  // Main wakes omp has accepted but not yet consumed, by pending token.
  // Never cleared at shutdown: a delivery continuation that runs after the
  // replacement began still needs to distinguish unconsumed wakes from
  // consumed ones.
  unconsumedWakes: Map<string, UnconsumedWake>;
  // Actionable wakes held for an idle session, by pending token, in close order.
  heldWakes: Map<string, HeldWake>;
  flushTimer: ReturnType<typeof setTimeout> | null;
  flushing: boolean;
  queueReadFailures: number;
  restorePendingWaits: number;
  queueStuckReported: boolean;
  // Tokens of pending records held by an earlier generation's delivery claim
  // that this generation reprocesses once that claim settles.
  claimWaits: Set<string>;
  // A verified successor's failure close that arrived while restoration was
  // still in flight; its bounded retry runs once restoration settles instead
  // of being skipped by the single-flight guard.
  deferredClose: { message: string; predecessorArmPid: string } | null;
};

const extensionFile = fileURLToPath(import.meta.url);
const extensionDir = dirname(extensionFile);
const root = resolve(extensionDir, "../..");
const fmHome = process.env.FM_HOME || process.env.FM_ROOT_OVERRIDE || root;
const fmRoot = process.env.FM_ROOT_OVERRIDE || root;
const state = process.env.FM_STATE_OVERRIDE || `${fmHome}/state`;
const config = process.env.FM_CONFIG_OVERRIDE || `${fmHome}/config`;
const armScript = `${fmRoot}/bin/fm-watch-arm.sh`;
const drainScript = `${fmRoot}/bin/fm-wake-drain.sh`;
const hostScript = `${fmRoot}/bin/fm-supervision-host.sh`;
const marker = `${state}/.omp-watch-extension-loaded`;
const handoffDir = `${state}/extensions/omp-primary-watch`;
const actionableHandoff = `${handoffDir}/session-replacement-actionable.json`;
const lifecycleLogPath = `${handoffDir}/lifecycle.log`;
const extensionVersion = `sha256:${createHash("sha256").update(readFileSync(extensionFile)).digest("hex")}`;
const retryBaseMs = positiveInteger("FM_WATCH_REARM_RETRY_BASE_MS", 250);
const retryMaxMs = positiveInteger("FM_WATCH_REARM_RETRY_MAX_MS", 4000);
const retryLimit = positiveInteger("FM_WATCH_REARM_RETRY_LIMIT", 5);
// How long a wake waits for its successor to report before it goes out with a
// still-starting line. A notice window only: the successor is never stopped for
// it, since the arm owns startup no-progress detection.
const armReadyNoticeMs = positiveInteger(
  "FM_OMP_ARM_READY_TIMEOUT_MS",
  process.platform === "win32" ? 35000 : 12000,
);
const hostReadyNoticeMs = Math.max(armReadyNoticeMs, 30000);
const armRetireTimeoutMs = positiveInteger("FM_WATCH_ARM_RETIRE_TIMEOUT_MS", 1000);
const successorGraceMs = positiveInteger("FM_OMP_SUCCESSOR_GRACE_MS", 15000);
const repairOnlyHint = "call fm_watch_arm_omp again only after a later notification says the cycle is missing, failed, or unhealthy";
const wakeDueMessage = "check: wake may be due";
const awayNote = "This wake comes from automatic supervision under the away-posture record, not from the captain: it is not a return, so handle it under the away posture.";
const shuttingDownMessage = "watcher: not armed - omp session is shutting down";

let nextGenerationId = 0;
let nextHandoffId = 0;
let activeGeneration: SessionGeneration | null = null;
type ReplacementActionableReceiver = (pending: PendingActionableClose) => void;
type ActionableDeliveryClaim = {
  owner: SessionGeneration;
  settlement: Promise<"delivered" | "failed">;
};
type ReplacementCoordinator = {
  receiver: ReplacementActionableReceiver | null;
  pending: PendingActionableClose[];
  nextTokenId: number;
  deliveries: Map<string, ActionableDeliveryClaim>;
};
type ReplacementCoordinatorGlobal = typeof globalThis & {
  __firstmateOmpWatchReplacements?: Map<string, ReplacementCoordinator>;
};
const replacementCoordinatorGlobal = globalThis as ReplacementCoordinatorGlobal;
const replacementCoordinators = replacementCoordinatorGlobal.__firstmateOmpWatchReplacements ??= new Map<string, ReplacementCoordinator>();
function replacementCoordinatorFor(handoff: string): ReplacementCoordinator {
  const existing = replacementCoordinators.get(handoff);
  if (existing) return existing;
  const created: ReplacementCoordinator = {
    receiver: null,
    pending: [],
    nextTokenId: 0,
    deliveries: new Map(),
  };
  replacementCoordinators.set(handoff, created);
  return created;
}
const replacementCoordinator = replacementCoordinatorFor(actionableHandoff);
const armReadiness = new WeakMap<ChildProcess, Promise<boolean>>();
const armClose = new WeakMap<ChildProcess, Promise<void>>();
// Children the extension itself asked to exit; their close is not a failure
// of the successor and never earns a deferred retry.
const armRetired = new WeakSet<ChildProcess>();
const armLeftStarting = new WeakSet<ChildProcess>();
// Children whose readiness settled as failed before their close was observed.
const armUnverified = new WeakSet<ChildProcess>();
const armHostMode = new WeakMap<ChildProcess, boolean>();
const armRecovery = new WeakMap<ChildProcess, { generation: string; watcherPid: string }>();
const armPendingActionable = new WeakMap<ChildProcess, PendingActionableClose>();

function positiveInteger(name: string, fallback: number): number {
  const value = Number(process.env[name]);
  if (!Number.isFinite(value) || value <= 0) return fallback;
  return Math.floor(value);
}

function pidAlive(pid: string): boolean {
  try {
    process.kill(Number(pid), 0);
    return true;
  } catch {
    return false;
  }
}

// An arm child owns the watch only while its process runs and its readiness has
// not failed. The handle's exit state is authoritative: it is set when the
// process ends, before "close" fires, and "close" waits for every descendant
// that still holds an output pipe.
function armChildExited(child: ChildProcess): boolean {
  return child.exitCode !== null || child.signalCode !== null;
}

function armChildOwnsWatch(child: ChildProcess): boolean {
  if (armChildExited(child)) return false;
  if (child.pid === undefined || !pidAlive(String(child.pid))) return false;
  return !armUnverified.has(child);
}

type AgentSessionRef = { kind?: unknown; session?: { sessionManager?: unknown } | null };

// omp's process-global agent registry (see the header); null when this omp
// exposes none.
function agentSessions(pi: ExtensionAPI): AgentSessionRef[] | null {
  try {
    const refs = (pi.pi as { AgentRegistry?: { global?: () => { list?: () => unknown } } } | undefined)
      ?.AgentRegistry?.global?.()?.list?.();
    return Array.isArray(refs) ? refs : null;
  } catch {
    return null;
  }
}

function primarySessionRunning(pi: ExtensionAPI): boolean {
  return agentSessions(pi)?.some((ref) => ref.kind === "main" && ref.session) ?? false;
}

// Positive proof that ctx comes from the primary session, by its identity.
function fromPrimarySession(pi: ExtensionAPI, ctx: unknown): boolean {
  const manager = (ctx as { sessionManager?: unknown } | null | undefined)?.sessionManager;
  if (!manager) return false;
  return agentSessions(pi)?.some((ref) => ref.kind === "main" && ref.session?.sessionManager === manager) ?? false;
}

// The lock records the omp process that runs the extensions, and omp loads them
// in that same process (verified live, omp 18.6.3: the recorded pid equals
// process.pid). Only that process owns the home. A descendant omp that
// auto-discovers these files from the same working directory - an `omp -p`
// child a turn runs, for example - is another session: it must not arm a second
// watcher in this home or record itself as the loaded session.
function lockOwnership(): LockOwnership {
  let lockPid = "";
  try {
    lockPid = readFileSync(`${state}/.lock`, "utf8").trim();
  } catch {
    return "missing";
  }
  if (!/^[0-9]+$/.test(lockPid) || lockPid === "1") return "other";
  if (lockPid === String(process.pid)) return "owned";
  return pidAlive(lockPid) ? "other" : "missing";
}

function lockHeldByAncestor(): boolean {
  let lockPid = "";
  try {
    lockPid = readFileSync(`${state}/.lock`, "utf8").trim();
  } catch {
    return false;
  }
  return isAncestorPid(lockPid);
}

// Writes only on a change, so the turn-boundary calls below stay cheap.
function markLoaded(): void {
  if (lockOwnership() === "other") return;
  const record = `${extensionVersion}\n${process.pid}\n`;
  try {
    if (readFileSync(marker, "utf8") === record) return;
  } catch {
    // Absent or unreadable: write it below.
  }
  mkdirSync(state, { recursive: true });
  writeFileSync(marker, record);
}

const headlinePattern = /^(signal:|stale:|check:|heartbeat($|:))/;

function actionableLine(output: string): string {
  return output.split(/\r?\n/).find((line) => headlinePattern.test(line)) || "";
}

function completedActionableLine(output: string): string {
  const newline = output.lastIndexOf("\n");
  return newline < 0 ? "" : actionableLine(output.slice(0, newline + 1));
}

// An away record, never quiet mode's (bin/fm-afk-contract.sh mode owns that
// reading): a record whose mode cannot be read as quiet reads as away.
function awayRecordPresent(): boolean {
  if (!existsSync(`${state}/.afk-contract`)) return false;
  const result = spawnSync("bash", [`${fmRoot}/bin/fm-afk-contract.sh`, "mode"], {
    encoding: "utf8",
    env: { ...process.env, FM_STATE_OVERRIDE: state },
  });
  return String(result.stdout || "").trim() !== "quiet";
}

// Whether this home runs the supervision host for an omp primary; the gate's
// owner answers, and a query that cannot run reads as no host.
function hostModeEnabled(): boolean {
  const result = spawnSync("bash", [`${fmRoot}/bin/fm-supervision-engine-lib.sh`, "enabled", config, "omp"], {
    stdio: "ignore",
  });
  return result.status === 0;
}

function operationalHandback(message: string): boolean {
  return /^(?:FIRSTMATE SUPERVISION HOST: )?supervision-host: (?:branch-outcome:|outcome [0-9]+\b|.*\bthe captain returned\b)/m.test(message);
}

function hostNotes(message: string): string[] {
  return [...new Set(message.split(/\r?\n/).filter((line) => /^supervision-host:/.test(line)))];
}

function diagnosticNote(line: string): boolean {
  return /^supervision-host: (?!cycle boundary\b)/.test(line);
}

function watcherMark(message: string): string {
  return [wakeDueMessage, ...hostNotes(message)].join("\n");
}

function operationalMessage(message: string): string {
  const lines = message.replace(/^FIRSTMATE SUPERVISION HOST: /, "").split(/\r?\n/).filter((line) => !headlinePattern.test(line) && line !== awayNote);
  return `FIRSTMATE SUPERVISION HOST: ${lines.join("\n")}`;
}

// Operational hand-backs carry outcomes even without a durable wake row;
// every other host close is only a hint until the queue is read.
function hostWakeMessage(output: string): string {
  const lines = hostNotes(output);
  const operational = operationalHandback(output);
  if (!operational && !actionableLine(output) && lines.length === 0) return "";
  return operational ? `FIRSTMATE SUPERVISION HOST: ${lines.join("\n")}` : watcherMark(lines.join("\n"));
}

// The text omp carries in a user message_start: sendUserMessage wraps a string
// as one text part, so the joined text parts equal the sent content.
function userMessageText(content: unknown): string {
  if (typeof content === "string") return content;
  if (!Array.isArray(content)) return "";
  const parts: string[] = [];
  for (const part of content) {
    if (
      typeof part === "object" && part !== null &&
      (part as { type?: unknown }).type === "text" &&
      typeof (part as { text?: unknown }).text === "string"
    ) {
      parts.push((part as { text: string }).text);
    }
  }
  return parts.join("\n");
}

function nodeErrorCode(error: unknown): string {
  return typeof error === "object" && error !== null && "code" in error
    ? String((error as { code?: unknown }).code ?? "")
    : "";
}

function createPendingActionable(message: string, predecessorArmPid: string): PendingActionableClose {
  return {
    version: 1,
    token: `${process.pid}-${Date.now()}-${++replacementCoordinator.nextTokenId}`,
    message: operationalHandback(message) ? message : watcherMark(message),
    predecessorArmPid,
  };
}

function validatePendingActionable(value: unknown): PendingActionableClose {
  if (
    typeof value !== "object" || value === null ||
    (value as { version?: unknown }).version !== 1 ||
    typeof (value as { token?: unknown }).token !== "string" ||
    !/^[0-9]+-[0-9]+-[0-9]+$/.test((value as { token: string }).token) ||
    typeof (value as { message?: unknown }).message !== "string" ||
    (value as { message: string }).message.trim() === "" ||
    typeof (value as { predecessorArmPid?: unknown }).predecessorArmPid !== "string" ||
    !/^[0-9]*$/.test((value as { predecessorArmPid: string }).predecessorArmPid) ||
    ((value as { delivered?: unknown }).delivered !== undefined &&
      (value as { delivered?: unknown }).delivered !== true)
  ) {
    throw new Error(`invalid omp replacement actionable handoff at ${actionableHandoff}`);
  }
  return value as PendingActionableClose;
}

function validateReplacementHandoff(value: unknown): PendingActionableClose[] {
  if (
    typeof value !== "object" || value === null ||
    (value as { version?: unknown }).version !== 2 ||
    !Array.isArray((value as { pending?: unknown }).pending) ||
    (value as { pending: unknown[] }).pending.length === 0
  ) {
    throw new Error(`invalid omp replacement actionable handoff at ${actionableHandoff}`);
  }
  const pending = (value as { pending: unknown[] }).pending.map(validatePendingActionable);
  if (new Set(pending.map((item) => item.token)).size !== pending.length) {
    throw new Error(`invalid omp replacement actionable handoff at ${actionableHandoff}`);
  }
  let watcher: PendingActionableClose | undefined;
  return pending.filter((item) => {
    if (operationalHandback(item.message)) {
      item.message = operationalMessage(item.message);
      return true;
    }
    item.message = watcherMark(item.message);
    if (item.delivered) return true;
    if (watcher) {
      watcher.message = watcherMark(`${watcher.message}\n${item.message}`);
      return false;
    }
    watcher = item;
    return true;
  });
}

function writeReplacementHandoff(pending: PendingActionableClose[]): void {
  pending = validateReplacementHandoff({ version: 2, pending });
  mkdirSync(handoffDir, { recursive: true });
  const temporary = `${actionableHandoff}.tmp-${process.pid}-${++nextHandoffId}`;
  const handoff: ReplacementActionableHandoff = { version: 2, pending };
  try {
    writeFileSync(temporary, `${JSON.stringify(handoff)}\n`, { mode: 0o600 });
    renameSync(temporary, actionableHandoff);
  } catch (error) {
    try {
      unlinkSync(temporary);
    } catch {
      // Preserve the original handoff publication error.
    }
    throw error;
  }
}

function persistReplacementHandoff(pending: PendingActionableClose[]): void {
  if (pending.length === 0) return;
  writeReplacementHandoff(pending);
}

function loadReplacementHandoff(): PendingActionableClose[] {
  try {
    const stored = JSON.parse(readFileSync(actionableHandoff, "utf8"));
    const original = JSON.stringify(stored.pending);
    const pending = validateReplacementHandoff(stored);
    if (JSON.stringify(pending) !== original) writeReplacementHandoff(pending);
    return [...pending];
  } catch (error) {
    if (nodeErrorCode(error) === "ENOENT") {
      return [];
    }
    throw error;
  }
}

function mergeReplacementHandoff(pending: PendingActionableClose): void {
  const stored = loadReplacementHandoff();
  if (!stored.some((item) => item.token === pending.token)) stored.push(pending);
  writeReplacementHandoff(stored);
}

function clearReplacementHandoff(pending: PendingActionableClose): void {
  try {
    const stored = loadReplacementHandoff();
    const remaining = stored.filter((item) => item.token !== pending.token);
    if (remaining.length === stored.length) return;
    if (remaining.length > 0) {
      writeReplacementHandoff(remaining);
    } else {
      unlinkSync(actionableHandoff);
    }
  } catch (error) {
    if (nodeErrorCode(error) !== "ENOENT") throw error;
  }
}

function classifyClose(
  hostMode: boolean,
  stdout: string,
  stderr: string,
  code: number | null,
  signal: NodeJS.Signals | null,
): CloseClassification {
  const combined = `${stdout}\n${stderr}`.trim();
  if (hostMode) {
    const message = hostWakeMessage(combined);
    if (message) return { kind: "actionable", message };
    const stoodDown = combined.split(/\r?\n/).find((line) => /^supervision-host stood down:/.test(line));
    if (stoodDown) return { kind: "failure", message: `watcher: FAILED - ${stoodDown}` };
  }
  const reason = actionableLine(combined);
  if (reason) return { kind: "actionable", message: reason };
  const healthy = combined.split(/\r?\n/).find((line) => /^watcher: healthy\b/.test(line));
  if (healthy) {
    return {
      kind: "failure",
      message: `watcher: FAILED - omp extension arm child found an external healthy watcher instead of owning wake delivery\n${healthy}`,
    };
  }
  const failed = combined.split(/\r?\n/).find((line) => /^watcher: FAILED/.test(line));
  if (failed) return { kind: "failure", message: failed };
  if (signal) {
    return {
      kind: "failure",
      message: `watcher: FAILED - omp extension arm child ended from ${signal}${combined ? `\n${combined}` : ""}`,
    };
  }
  if (code && code !== 0) {
    const script = hostMode ? "fm-supervision-host.sh" : "fm-watch-arm.sh";
    return {
      kind: "failure",
      message: `watcher: FAILED - ${script} exited ${code}${combined ? `\n${combined}` : ""}`,
    };
  }
  return {
    kind: "failure",
    message: "watcher: FAILED - omp extension arm cycle ended without an actionable reason",
  };
}

function createGeneration(): SessionGeneration {
  return {
    id: ++nextGenerationId,
    stopping: false,
    replacement: false,
    child: null,
    retryTimer: null,
    cleanupTimer: null,
    retryFailures: 0,
    restoring: false,
    seq: 0,
    pendingActionables: [],
    cleanupFailure: "",
    unconsumedWakes: new Map(),
    heldWakes: new Map(),
    flushTimer: null,
    flushing: false,
    queueReadFailures: 0,
    restorePendingWaits: 0,
    queueStuckReported: false,
    claimWaits: new Set(),
    deferredClose: null,
  };
}

function activateGeneration(generation: SessionGeneration): void {
  activeGeneration = generation;
}

function generationIsLive(generation: SessionGeneration): boolean {
  return activeGeneration === generation && !generation.stopping;
}

function stopGeneration(generation: SessionGeneration): ChildProcess | null {
  generation.stopping = true;
  if (generation.retryTimer) clearTimeout(generation.retryTimer);
  if (generation.cleanupTimer) clearTimeout(generation.cleanupTimer);
  if (generation.flushTimer) clearTimeout(generation.flushTimer);
  generation.retryTimer = null;
  generation.cleanupTimer = null;
  generation.flushTimer = null;
  const child = generation.child;
  if (child) child.kill("SIGTERM");
  generation.child = null;
  return child;
}

async function waitForGenerationChildClose(
  armChild: ChildProcess | null,
  lifecycle: ReturnType<typeof createLifecycleLog>,
): Promise<void> {
  if (!armChild) return;
  const closed = armClose.get(armChild);
  if (!closed) return;
  await new Promise<void>((resolveWait) => {
    const timer = setLifecycleDeadline(() => {
      lifecycle("bound-expired", {
        waiter: "omp-watch-extension",
        "waited-on": "shutdown-arm-close",
        bound: `${armRetireTimeoutMs}ms`,
        actual: `${timer.elapsedMs()}ms`,
      });
      resolveWait();
    }, armRetireTimeoutMs);
    void closed.then(() => {
      timer.cancel();
      resolveWait();
    });
  });
}

async function stopSessionGeneration(
  generation: SessionGeneration,
  replacement: boolean,
  lifecycle: ReturnType<typeof createLifecycleLog>,
): Promise<void> {
  generation.replacement = replacement;
  let persisted = "";
  const persistPending = (): boolean => {
    try {
      persistReplacementHandoff(generation.pendingActionables);
      return true;
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      for (const pending of generation.pendingActionables) {
        if (replacementCoordinator.pending.some((item) => item.token === pending.token)) continue;
        replacementCoordinator.pending.push({
          ...pending,
          message: `${pending.message}\n\nwatcher: FAILED - omp extension could not persist a replacement-session actionable wake\n${detail}`,
        });
      }
      return false;
    }
  };
  try {
    if (replacement && generation.pendingActionables.length > 0 && persistPending()) {
      persisted = JSON.stringify(generation.pendingActionables);
    }
  } finally {
    const child = stopGeneration(generation);
    await waitForGenerationChildClose(child, lifecycle);
  }
  const current = JSON.stringify(generation.pendingActionables);
  if (replacement && generation.pendingActionables.length > 0 && current !== persisted) {
    persistPending();
  }
}

// The wake body is `<prefix><message><suffix>` inside the watcher envelope the
// operational-input owner encodes; sendWake builds it and the stranded-wake
// finder below recognizes it, so the two share these parts.
const wakeBodyPrefix = "FIRSTMATE WATCHER WAKE: ";
const wakeBodySuffix = "\n\nRun bin/fm-wake-drain.sh first and handle the queued wake. Watcher continuity is extension-owned.";

// The envelope header (transport mark included) comes from the owner's encoder,
// never from a literal here. A failed encode answers null and is retried next time.
let watcherEnvelopeHeaderCache: string | null = null;
function watcherEnvelopeHeader(): string | null {
  if (watcherEnvelopeHeaderCache !== null) return watcherEnvelopeHeaderCache;
  try {
    const encoded = encodeFirstmateOperationalInput("watcher", wakeBodyPrefix);
    if (!encoded.endsWith(wakeBodyPrefix)) return null;
    watcherEnvelopeHeaderCache = encoded.slice(0, -wakeBodyPrefix.length);
  } catch {
    return null;
  }
  return watcherEnvelopeHeaderCache;
}

type StrandedWake = {
  // The complete wake as this extension emits it, transport mark restored.
  content: string;
  // The editor without the wake and one transport blank-line separator.
  remainder: string;
};

function findStrandedWake(editor: string, eligible: (content: string) => boolean): StrandedWake | null {
  if (!editor.includes(wakeBodyPrefix)) return null;
  const header = watcherEnvelopeHeader();
  if (!header) return null;
  const mark = header.startsWith("\u2063") ? "\u2063" : "";
  const opening = header.slice(mark.length) + wakeBodyPrefix;
  let from = 0;
  for (;;) {
    const at = editor.indexOf(opening, from);
    if (at < 0) return null;
    from = at + opening.length;
    const start = mark && at > 0 && editor[at - 1] === mark ? at - 1 : at;
    if (start !== 0 && (start < 2 || editor.slice(start - 2, start) !== "\n\n")) continue;
    const closing = editor.indexOf(wakeBodySuffix, from);
    if (closing <= from) continue;
    if (editor.slice(from, closing).includes(opening)) continue;
    const stop = closing + wakeBodySuffix.length;
    if (stop !== editor.length && editor.slice(stop, stop + 2) !== "\n\n") continue;
    const content = mark + editor.slice(at, stop);
    if (!eligible(content)) continue;
    let cutStart = start;
    let cutEnd = stop;
    if (cutStart >= 2 && editor.slice(cutStart - 2, cutStart) === "\n\n") cutStart -= 2;
    else if (editor.slice(cutEnd, cutEnd + 2) === "\n\n") cutEnd += 2;
    return {
      content,
      remainder: editor.slice(0, cutStart) + editor.slice(cutEnd),
    };
  }
}

function removeRestoredWake(editor: string, content: string): string | null {
  const marked = content.startsWith("\u2063");
  const needle = (marked ? content.slice(1) : content).replace(/[.*+?^${}()|[\]\\]/g, "\\$&");
  const match = new RegExp(`(^|\\n\\n)${marked ? "\\u2063?" : ""}${needle}(?=\\n\\n|(?![\\s\\S]))`).exec(editor);
  if (!match) return null;
  const start = match.index;
  let end = start + match[0].length;
  if (match[1] === "" && editor.slice(end, end + 2) === "\n\n") end += 2;
  return editor.slice(0, start) + editor.slice(end);
}

const cleanupOnProcessExit = () => {
  if (activeGeneration) stopGeneration(activeGeneration);
};
process.once("exit", cleanupOnProcessExit);

type OmpWatchInstanceApi = {
  activate: (ctx?: unknown) => Promise<ArmResult>;
  retire: () => { recovery: boolean; stopped: Promise<void>; context: unknown };
};

export default function (pi: ExtensionAPI) {
  // A task worker is not a home: it arms no watcher and writes no home state.
  if (taskWorkerSession()) return;
  const parentTask = resolveLocalSecondmateTask(fmRoot, fmHome, state);
  // A descendant omp (an `omp -p` child of the lock holder) must not rewrite its
  // secondmate's proof. Each event rechecks ancestry rather than one load-time
  // lock read, because a stale lock PID reused by an unrelated process is not an ancestor.
  if (parentTask) {
    installTaskSessionProof({
      pi: pi.pi,
      on: (event, handler) => pi.on?.(event, (payload, ctx) => lockHeldByAncestor() ? undefined : handler(payload, ctx)),
    }, parentTask.state, parentTask.id);
  }
  if (isNonSupervisorSession()) return;
  // A bind while the primary session already runs waits for proof; see the header.
  let awaitingPrimaryProof = primarySessionRunning(pi);
  const instance = bindWatchInstance<OmpWatchInstanceApi>("__firstmateOmpWatchInstances", state, { claim: !awaitingPrimaryProof });
  const lifecycle = createLifecycleLog(lifecycleLogPath, () => instance.id);
  let generation = createGeneration();
  lifecycle("generation-create", { generation: generation.id, cause: "factory-bind" });
  if (!awaitingPrimaryProof) {
    activateGeneration(generation);
    lifecycle("generation-activate", { generation: generation.id, cause: "factory-bind" });
  }
  // The stop of the latest generation, so a self-heal never races the child
  // retirement that stop is still waiting on.
  let generationStopped: Promise<void> = Promise.resolve();
  let healTimer: ReturnType<typeof setLifecycleDeadline> | null = null;
  let recoveryPending = false;
  let latestContext: any = null;
  lifecycle("factory-bind", {
    generation: generation.id,
    superseded: instance.previous?.id,
    waiting: awaitingPrimaryProof ? "primary-session" : undefined,
  });
  if (instance.previous?.api) {
    const predecessor = instance.previous.api.retire();
    generationStopped = predecessor.stopped;
    recoveryPending = predecessor.recovery;
    rememberContext(predecessor.context);
    if (recoveryPending) scheduleSelfHeal(generation);
    void generationStopped.catch(() => {});
  }
  instance.previous = null;

  function clearHealTimer(): void {
    healTimer?.cancel();
    healTimer = null;
  }

  // Bind the generation a live session runs on: the existing one when it is
  // still live, otherwise a fresh one. session_start, the timed self-heal, and
  // an arm call on a stopped generation all bind through here.
  function bindLiveGeneration(cause: string): void {
    clearHealTimer();
    if (generation.stopping) {
      generation = createGeneration();
      lifecycle("generation-create", { generation: generation.id, cause });
    }
    activateGeneration(generation);
    lifecycle("generation-activate", { generation: generation.id, cause });
  }

  function scheduleSelfHeal(stopped: SessionGeneration): void {
    if (!instance.isCurrent() || generation !== stopped || !recoveryPending) return;
    clearHealTimer();
    const retirement = generationStopped;
    const timer = setLifecycleDeadline(async () => {
      if (healTimer === timer) healTimer = null;
      try {
        await retirement;
        if (!instance.isCurrent() || generation !== stopped || generationStopped !== retirement || !recoveryPending) return;
        const owned = lockOwnership() === "owned";
        lifecycle("bound-expired", {
          waiter: "omp-watch-extension",
          "waited-on": "session_start",
          bound: `${successorGraceMs}ms`,
          actual: `${timer.elapsedMs()}ms`,
          outcome: owned ? "self-heal" : "lock-not-owned",
        });
        if (!owned) return;
        bindLiveGeneration("self-heal");
        markLoaded();
        const result = activateOwnedWatch(generation);
        lifecycle("self-heal", { generation: generation.id, ok: result.ok });
        if (!result.ok) surfaceFailure(generation, `watcher: FAILED - omp extension could not activate successor recovery\n${result.message}`);
      } catch (error) {
        if (!instance.isCurrent()) return;
        const detail = error instanceof Error ? error.message : String(error);
        lifecycle("self-heal-failed", { generation: generation.id, error: detail });
        surfaceFailure(generation, `watcher: FAILED - omp extension could not activate successor recovery\n${detail}`);
      }
    }, successorGraceMs);
    timer.unref();
    healTimer = timer;
  }

  // A waiting instance takes the home only with proof that ctx is the primary
  // session (see the header). The holder is retired as a factory bind retires
  // its predecessor, and the caller binds and activates this instance.
  function claimHomeForPrimary(cause: string, ctx: unknown): boolean {
    if (!awaitingPrimaryProof || !fromPrimarySession(pi, ctx)) return false;
    awaitingPrimaryProof = false;
    const displaced = instance.claim();
    lifecycle("home-claimed", { cause, from: displaced?.id });
    rememberContext(ctx);
    if (displaced?.api) {
      const retired = displaced.api.retire();
      generationStopped = retired.stopped;
      void generationStopped.catch(() => {});
    }
    recoveryPending = true;
    return true;
  }

  // The arm tool and command. A superseded or waiting instance forwards to the
  // current one; a stopped generation is healed first, because the call itself
  // proves the session is live.
  async function armFromSession(ctx?: unknown): Promise<ArmResult> {
    if (!instance.isCurrent() && !claimHomeForPrimary("arm-call", ctx)) {
      const current = instance.current();
      lifecycle("arm-forwarded", { to: current?.id });
      // A waiting instance's context is not the primary session's.
      if (current?.api) return await current.api.activate(awaitingPrimaryProof ? undefined : ctx);
      return { ok: false, message: shuttingDownMessage };
    }
    rememberContext(ctx);
    const stopped = generation;
    const retirement = generationStopped;
    await retirement;
    if (!instance.isCurrent() || generation !== stopped || generationStopped !== retirement) {
      return armFromSession();
    }
    if (generation.stopping || recoveryPending) {
      lifecycle("self-heal-requested", { generation: generation.id, cause: "arm-call" });
      bindLiveGeneration("arm-call");
      markLoaded();
    }
    return activateOwnedWatch(generation);
  }
  const wakeTemplate = encodeFirstmateOperationalInput("watcher", "{body}");

  async function sendWake(
    owner: SessionGeneration,
    message: string,
    pending?: PendingActionableClose,
  ): Promise<"sent" | "held" | "dropped" | false> {
    if (!generationIsLive(owner)) return false;
    if (pending && !operationalHandback(pending.message)) {
      owner.heldWakes.set(pending.token, { pending });
      return await flushHeldWakes(owner);
    }
    const content = wakeContent(operationalHandback(message) && awayRecordPresent() ? `${message}\n${awayNote}` : message);
    const token = pending?.token ?? `${process.pid}-${Date.now()}-${++replacementCoordinator.nextTokenId}`;
    return submitWake(owner, token, { content, message, pending });
  }

  function wakeContent(message: string): string {
    const body = `${operationalHandback(message) ? message : `${wakeBodyPrefix}${message}`}${wakeBodySuffix}`;
    return wakeTemplate.replace("{body}", () => body)
      .replace(/\r\n?/g, "\n").replaceAll("\t", "   ").replace(/[\x00-\x09\x0b-\x1f]/g, "");
  }

  async function submitWake(
    owner: SessionGeneration,
    token: string,
    wake: UnconsumedWake,
  ): Promise<"sent" | "held" | "dropped" | false> {
    if (!generationIsLive(owner)) return false;
    const watcher = wake.pending && !operationalHandback(wake.pending.message);
    if (watcher && !sessionIsIdle()) return "held";
    owner.unconsumedWakes.set(token, wake);
    try {
      if (watcher || sessionIsIdle()) await pi.sendUserMessage(wake.content);
      else await pi.sendUserMessage(wake.content, { deliverAs: "followUp" });
    } catch (error) {
      owner.unconsumedWakes.delete(token);
      throw error;
    }
    if (generationIsLive(owner)) scheduleWakeFlush(owner);
    // Accepted by omp (a synchronous return or a fulfilled promise).
    // A generation replaced while omp was
    // accepting it may have lost the wake with the old session, so report
    // it undelivered and let the replacement replay the still-pending record.
    return generationIsLive(owner) ? "sent" : false;
  }

  // omp can merge several queued follow-ups into one user message_start
  // (joined by a blank line), so every pending wake whose full content the
  // text carries is consumed, once per occurrence. Longest content first keeps
  // a wake from claiming text that belongs to a longer one; each matched
  // occurrence is cut out so identical wakes need as many occurrences.
  function consumeWake(owner: SessionGeneration, text: string): void {
    let remaining = text;
    const byLength = [...owner.unconsumedWakes].sort((a, b) => b[1].content.length - a[1].content.length);
    for (const [token, wake] of byLength) {
      const at = remaining.indexOf(wake.content);
      if (at < 0) continue;
      remaining = `${remaining.slice(0, at)}\n\n${remaining.slice(at + wake.content.length)}`;
      if (wake.pending) wake.pending.delivered = true;
      owner.unconsumedWakes.delete(token);
      owner.heldWakes.delete(token);
      if (!wake.pending) continue;
      try {
        finishPendingActionable(owner, wake.pending);
      } catch (error) {
        surfaceCleanupFailure(owner, error);
        schedulePendingCleanup(owner);
      }
    }
  }

  let sessionActivity = 0;
  // Editor and stuck-queue recovery state. The context is whichever one omp
  // passed to the latest event: timers run outside any handler, and a context
  // that went stale with a replaced session throws on use, which only skips
  // the check.
  const restoreAttemptLimit = 3;
  // Further one-second flush checks that wait for omp's queue to drain into a
  // run before an idle session's queue counts as stuck; a compaction can hold
  // the queue for a while.
  const restorePendingWaitLimit = 30;
  const strandedPollMs = 3000;
  const restoreAttempts = new Map<string, number>();
  const strandedAttempts = new Map<string, number>();
  let strandedTimer: ReturnType<typeof setInterval> | null = null;
  let strandedSeen = "";

  function rememberContext(ctx: unknown): void {
    if (typeof ctx === "object" && ctx !== null) latestContext = ctx;
  }

  function sessionIsIdle(): boolean {
    try {
      return typeof latestContext?.isIdle === "function" && latestContext.isIdle() === true;
    } catch {
      return false;
    }
  }

  function readWakeQueue(): Promise<string[]> {
    return new Promise((resolveRows, rejectRows) => {
      let output = "";
      const child = spawn("bash", [drainScript, "--queued"], {
        cwd: fmRoot,
        env: { ...process.env, FM_HOME: fmHome, FM_STATE_OVERRIDE: state, FM_ROOT_OVERRIDE: fmRoot, FM_SUPERVISION_ACTOR: "main" },
        stdio: ["ignore", "pipe", "ignore"],
      });
      const timer = setTimeout(() => {
        child.kill("SIGKILL");
        rejectRows(new Error("wake queue query timed out"));
      }, 10000);
      timer.unref();
      child.stdout.setEncoding("utf8");
      child.stdout.on("data", (chunk: string) => { output += chunk; });
      child.once("error", (error: Error) => {
        clearTimeout(timer);
        rejectRows(error);
      });
      child.once("close", (code: number | null) => {
        clearTimeout(timer);
        if (code !== 0) { rejectRows(new Error(`wake queue query exited ${code}`)); return; }
        const rows = output.split(/\r?\n/).filter((line) => line !== "");
        if (rows.some((row) => { const fields = row.split("\t"); return fields.length < 5 || !/^[0-9]+$/.test(fields[1]); })) {
          rejectRows(new Error("wake queue query returned invalid rows"));
          return;
        }
        resolveRows(rows);
      });
    });
  }

  function releaseWatcherWakes(owner: SessionGeneration, droppedOnly = false): void {
    for (const [token, wake] of [...owner.unconsumedWakes]) {
      if (!wake.pending || operationalHandback(wake.pending.message)) continue;
      if (droppedOnly && !wake.prepared) continue;
      owner.heldWakes.set(token, { pending: wake.pending });
    }
  }

  function retirePending(owner: SessionGeneration, pending: PendingActionableClose): void {
    owner.unconsumedWakes.delete(pending.token);
    owner.heldWakes.delete(pending.token);
    pending.delivered = true;
    try {
      finishPendingActionable(owner, pending);
    } catch (error) {
      surfaceCleanupFailure(owner, error);
      schedulePendingCleanup(owner);
    }
  }

  function scheduleWakeFlush(owner: SessionGeneration): void {
    if (!generationIsLive(owner) || owner.flushTimer || (owner.heldWakes.size === 0 && owner.unconsumedWakes.size === 0)) return;
    const timer = setTimeout(() => {
      if (owner.flushTimer === timer) owner.flushTimer = null;
      void flushHeldWakes(owner);
    }, 1000);
    timer.unref();
    owner.flushTimer = timer;
  }

  async function flushHeldWakes(owner: SessionGeneration): Promise<"sent" | "held" | "dropped" | false> {
    if (!generationIsLive(owner)) return false;
    if (owner.flushing) return "held";
    owner.flushing = true;
    try {
      if (!sessionIsIdle()) return "held";
      if (await recoverRestoredWake(owner)) return "held";
      releaseWatcherWakes(owner, true);
      const outstanding = [...owner.unconsumedWakes].some(([token, wake]) => wake.pending && !operationalHandback(wake.pending.message) && (!owner.heldWakes.has(token) || latestContext?.hasPendingMessages?.()));
      if (outstanding || owner.heldWakes.size === 0) return "held";
      const held = [...owner.heldWakes.values()];
      const activity = sessionActivity;
      let rows: string[];
      try {
        rows = await readWakeQueue();
      } catch {
        if (!generationIsLive(owner)) return false;
        owner.queueReadFailures += 1;
        if (owner.queueReadFailures === 3) surfaceFailure(owner, "watcher: FAILED - could not read the wake queue");
        return "held";
      }
      if (!generationIsLive(owner)) return false;
      owner.queueReadFailures = 0;
      if (activity !== sessionActivity || !sessionIsIdle()) return "held";
      const notes = hostNotes(held.map((item) => item.pending.message).join("\n"));
      if (rows.length === 0 && !notes.some(diagnosticNote)) {
        for (const { pending } of held) retirePending(owner, pending);
        return "dropped";
      }
      const pending = held[0].pending;
      pending.message = watcherMark(held.map((item) => item.pending.message).join("\n"));
      const headline = rows.length === 0 ? wakeDueMessage : rows[0].split("\t").slice(4).join("\t");
      if (awayRecordPresent() && hostModeEnabled()) notes.push(awayNote);
      const message = [`${headline}${rows.length > 1 ? `\nand ${rows.length - 1} more queued` : ""}`, ...notes].join("\n");
      const delivered = await submitWake(owner, pending.token, { content: wakeContent(message), pending });
      if (delivered === "sent") {
        owner.heldWakes.delete(pending.token);
        for (const item of held.slice(1)) retirePending(owner, item.pending);
      }
      return delivered;
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      surfaceFailure(owner, `watcher: FAILED - omp extension could not deliver a held actionable wake\n${detail}`);
      return "held";
    } finally {
      owner.flushing = false;
      scheduleWakeFlush(owner);
    }
  }

  function editorContext(): any {
    const ctx = latestContext;
    if (!ctx?.hasUI || typeof ctx.isIdle !== "function" || typeof ctx.ui?.getEditorText !== "function" || typeof ctx.ui?.setEditorText !== "function") return null;
    return ctx;
  }

  // A wait this extension cannot resolve is shown in omp's own UI, not dropped.
  function reportWait(ctx: any, message: string): void {
    try {
      ctx.ui?.notify?.(message, "warning");
    } catch {}
  }

  // An operational hand-back is sent again with the message it was first sent
  // with, plus its send-time note; other text, which names no queued row, is
  // resent as emitted. A refused send leaves the wake tracked as it was, so
  // every caller keeps its attempt bound and its pending record stays owed.
  async function resendPrompt(owner: SessionGeneration, token: string, wake: UnconsumedWake): Promise<boolean> {
    if (wake.pending) owner.unconsumedWakes.delete(token);
    try {
      if (wake.pending) await sendWake(owner, wake.message ?? wake.pending.message, wake.pending);
      else await pi.sendUserMessage(wake.content);
      return true;
    } catch {
      owner.unconsumedWakes.set(token, wake);
      scheduleWakeFlush(owner);
      return false;
    }
  }

  // An unconsumed watcher wake becomes a mark again, so the queue read builds
  // fresh text; any other wake is resent as a prompt.
  function redeliverWake(owner: SessionGeneration, token: string, wake: UnconsumedWake): boolean {
    if (!wake.pending || operationalHandback(wake.pending.message)) {
      void resendPrompt(owner, token, wake);
      return true;
    }
    owner.unconsumedWakes.delete(token);
    owner.heldWakes.set(token, { pending: wake.pending });
    return false;
  }

  // omp is idle with messages still queued after the bounded wait, so nothing
  // will run them: the follow-up gate refused to start a turn for them. A
  // prompt-starting send starts that turn and flushes the queue behind it, and
  // the wake's own consumption proves delivery. The stuck copy can then reach
  // main too, which the idempotent drain absorbs.
  function flushStuckQueue(owner: SessionGeneration, ctx: any): boolean {
    for (const [token, wake] of [...owner.unconsumedWakes]) {
      if (wake.pending?.delivered) continue;
      const attempts = restoreAttempts.get(token) ?? 0;
      if (attempts >= restoreAttemptLimit) continue;
      restoreAttempts.set(token, attempts + 1);
      return redeliverWake(owner, token, wake);
    }
    if (owner.queueStuckReported) return false;
    owner.queueStuckReported = true;
    reportWait(
      ctx,
      `watcher: wake not delivered - omp is idle with queued messages it will not run, and ${restoreAttemptLimit} resubmissions did not start a turn; the wake stays in the durable queue for bin/fm-wake-drain.sh`,
    );
    return false;
  }

  // The one place that decides a restored or stuck-queue prompt: it sends at
  // most one and reports whether it did. flushHeldWakes is its only caller, and
  // every trigger (turn end, flush timer, new work) goes through flushHeldWakes.
  async function recoverRestoredWake(owner: SessionGeneration): Promise<boolean> {
    if (!generationIsLive(owner)) return false;
    const ctx = editorContext();
    if (!ctx) return false;
    try {
      // Queued messages normally drain into the next run within moments, and
      // so does a prompt this owner already resent that is still unconsumed
      // with no copy in the composer, so the check waits for either. Skipping
      // for good would strand a queue omp will never run; after the bounded
      // wait the stuck queue is handled below.
      const queued = ctx.hasPendingMessages?.() === true;
      const inFlight = [...owner.unconsumedWakes].some(([token, wake]) => {
        const attempts = restoreAttempts.get(token) ?? 0;
        return !wake.pending?.delivered && attempts > 0 && attempts < restoreAttemptLimit &&
          removeRestoredWake(String(ctx.ui.getEditorText() ?? ""), wake.content) === null;
      });
      if (!queued && !inFlight) {
        owner.restorePendingWaits = 0;
        owner.queueStuckReported = false;
      }
      if (owner.unconsumedWakes.size === 0) return false;
      if ((queued || inFlight) && owner.restorePendingWaits < restorePendingWaitLimit) {
        owner.restorePendingWaits += 1;
        return false;
      }
      let recovered = false;
      for (const [token, wake] of [...owner.unconsumedWakes]) {
        if (wake.pending?.delivered) continue;
        const editor = String(ctx.ui.getEditorText() ?? "");
        const remainder = removeRestoredWake(editor, wake.content);
        if (remainder === null) continue;
        const prompt = !wake.pending || operationalHandback(wake.pending.message);
        const attempts = restoreAttempts.get(token) ?? 0;
        if (prompt && attempts >= restoreAttemptLimit) continue;
        ctx.ui.setEditorText(remainder);
        recovered = true;
        if (!prompt) {
          redeliverWake(owner, token, wake);
          continue;
        }
        restoreAttempts.set(token, attempts + 1);
        owner.restorePendingWaits = 0;
        if (!(await resendPrompt(owner, token, wake))) {
          if (String(ctx.ui.getEditorText() ?? "") === remainder) ctx.ui.setEditorText(editor);
          if (attempts + 1 === restoreAttemptLimit) {
            reportWait(
              ctx,
              `watcher: wake not delivered - omp refused ${restoreAttemptLimit} resubmissions of a restored wake; it stays in the composer`,
            );
          }
        }
        return true;
      }
      return queued && !recovered && flushStuckQueue(owner, ctx);
    } catch {}
    return false;
  }

  // Tracked wakes retain ownership even when their composer copies are missing
  // or edited; template matching must not bypass exact restored recovery.
  // docs/watcher-continuity.md#omp-stranded-wake-text owns polling behavior.
  function pollStrandedWake(owner: SessionGeneration): void {
    if (!generationIsLive(owner) || lockOwnership() !== "owned") return;
    const ctx = editorContext();
    if (!ctx) return;
    try {
      if (ctx.isIdle() !== true) {
        owner.restorePendingWaits = 0;
        owner.queueStuckReported = false;
        strandedSeen = "";
        return;
      }
      if (ctx.hasPendingMessages?.() !== true) {
        owner.restorePendingWaits = 0;
        owner.queueStuckReported = false;
      }
      const editor = String(ctx.ui.getEditorText() ?? "");
      const tracked = [...owner.unconsumedWakes.values()];
      let unownedEditor = editor;
      for (const wake of tracked) {
        const remainder = removeRestoredWake(unownedEditor, wake.content);
        if (remainder === null) {
          strandedSeen = "";
          return;
        }
        unownedEditor = remainder;
      }
      const bare = (text: string): string => (text.startsWith("\u2063") ? text.slice(1) : text);
      const found = findStrandedWake(editor, (content) =>
        !tracked.some((wake) => bare(wake.content) === bare(content)) &&
        (strandedAttempts.get(content) ?? 0) < restoreAttemptLimit,
      );
      if (!found) {
        strandedSeen = "";
        return;
      }
      if (strandedSeen !== editor) {
        strandedSeen = editor;
        return;
      }
      const attempts = strandedAttempts.get(found.content) ?? 0;
      strandedAttempts.set(found.content, attempts + 1);
      // The text is never submitted as found: it may name rows main already
      // drained. Removing it marks that a wake may be due, like a watcher
      // close, and the queue read decides what is sent.
      ctx.ui.setEditorText(found.remainder);
      strandedSeen = "";
      const pending = createPendingActionable(wakeDueMessage, "");
      owner.pendingActionables.push(pending);
      owner.heldWakes.set(pending.token, { pending });
      void flushHeldWakes(owner);
    } catch {}
  }

  function startStrandedPoll(): void {
    if (strandedTimer) return;
    const timer = setInterval(() => pollStrandedWake(generation), strandedPollMs);
    timer.unref();
    strandedTimer = timer;
  }

  function stopStrandedPoll(): void {
    if (strandedTimer) clearInterval(strandedTimer);
    strandedTimer = null;
    strandedSeen = "";
  }

  function confirmHandlingDelivery(recovery: { generation: string; watcherPid: string }): {
    ok: boolean;
    detail: string;
  } {
    try {
      const result = spawnSync(
        "bash",
        [armScript, "--handling-delivered", recovery.generation, "--watcher-pid", recovery.watcherPid],
        {
          cwd: fmRoot,
          encoding: "utf8",
          env: { ...process.env, FM_HOME: fmHome, FM_STATE_OVERRIDE: state, FM_ROOT_OVERRIDE: fmRoot },
        },
      );
      if (result.status === 0) return { ok: true, detail: "" };
      const stderr = (result.stderr || "").trim();
      return {
        ok: false,
        detail: `watcher: FAILED - handling delivery confirmation was rejected (status=${result.status ?? "none"} generation=${recovery.generation} watcherPid=${recovery.watcherPid})${stderr ? `\n${stderr}` : ""}`,
      };
    } catch (error) {
      const message = error instanceof Error ? error.message : String(error);
      return {
        ok: false,
        detail: `watcher: FAILED - handling delivery confirmation could not be executed (generation=${recovery.generation} watcherPid=${recovery.watcherPid})\n${message}`,
      };
    }
  }

  function confirmHandlingDeliveryWithRetry(
    owner: SessionGeneration,
    recovery: { generation: string; watcherPid: string },
  ): { ok: boolean; detail: string } {
    const snapshot = (): { generation: string; watcherPid: string } => {
      const current = owner.child ? armRecovery.get(owner.child) : undefined;
      return current ?? recovery;
    };
    const first = confirmHandlingDelivery(snapshot());
    if (first.ok) return first;
    return confirmHandlingDelivery(snapshot());
  }

  async function deliverActionableWake(
    owner: SessionGeneration,
    message: string,
    pending: PendingActionableClose,
    recovery?: { generation: string; watcherPid: string },
  ): Promise<"sent" | "held" | "dropped" | false> {
    if (!generationIsLive(owner)) return false;
    if (recovery) {
      const confirmed = confirmHandlingDeliveryWithRetry(owner, recovery);
      if (!confirmed.ok) {
        const watcherPid = recovery.watcherPid;
        if (!pidAlive(watcherPid)) {
          await retireArm(owner.child);
        }
        if (operationalHandback(pending.message)) return await sendWake(owner, `${message}\n\n${confirmed.detail}`, pending);
        surfaceFailure(owner, confirmed.detail);
        return await sendWake(owner, message, pending);
      }
    }
    // No supervision branch on omp: every actionable wake goes to main.
    return await sendWake(owner, message, pending);
  }

  function surfaceFailure(owner: SessionGeneration, message: string): void {
    void sendWake(owner, message).catch(() => {
      // omp owns delivery errors; continuity restoration never waits on prompting.
    });
  }

  function enqueuePendingActionable(
    owner: SessionGeneration,
    pending: PendingActionableClose,
  ): void {
    if (!operationalHandback(pending.message)) {
      const failure = pending.message.indexOf("\n\nwatcher: FAILED - ");
      if (failure >= 0) surfaceFailure(owner, pending.message.slice(failure + 2));
      pending.message = watcherMark(pending.message);
    }
    const existing = owner.pendingActionables.find((item) => item.token === pending.token);
    if (existing && !owner.stopping) return;
    if (!existing) owner.pendingActionables.push(pending);
    if (owner.stopping && owner.replacement) {
      let replacementPending = pending;
      try {
        mergeReplacementHandoff(pending);
      } catch (error) {
        const detail = error instanceof Error ? error.message : String(error);
        replacementPending = {
          ...pending,
          message: `${pending.message}\n\nwatcher: FAILED - omp extension could not persist a late replacement-session actionable wake\n${detail}`,
        };
      }
      if (replacementCoordinator.receiver) {
        replacementCoordinator.receiver(replacementPending);
      } else if (replacementPending !== pending) {
        replacementCoordinator.pending.push(replacementPending);
      }
    }
  }

  function finishPendingActionable(owner: SessionGeneration, pending: PendingActionableClose): void {
    clearReplacementHandoff(pending);
    const index = owner.pendingActionables.findIndex((item) => item.token === pending.token);
    if (index >= 0) owner.pendingActionables.splice(index, 1);
    owner.cleanupFailure = "";
  }

  function surfaceCleanupFailure(
    owner: SessionGeneration,
    error: unknown,
  ): void {
    const detail = error instanceof Error ? error.message : String(error);
    if (owner.cleanupFailure === detail) return;
    owner.cleanupFailure = detail;
    surfaceFailure(owner, `watcher: FAILED - omp extension could not clear a delivered replacement-session actionable wake\n${detail}`);
  }

  function schedulePendingCleanup(owner: SessionGeneration): void {
    if (!generationIsLive(owner) || owner.cleanupTimer) return;
    const timer = setTimeout(() => {
      if (owner.cleanupTimer === timer) owner.cleanupTimer = null;
      void processPendingActionables(owner);
    }, retryDelay(1));
    timer.unref();
    owner.cleanupTimer = timer;
  }

  function awaitForeignClaim(owner: SessionGeneration, pending: PendingActionableClose, claim: ActionableDeliveryClaim): void {
    if (owner.claimWaits.has(pending.token)) return;
    owner.claimWaits.add(pending.token);
    lifecycle("restore-claim-wait", { generation: owner.id, predecessor: pending.predecessorArmPid });
    void claim.settlement.then((settlement) => {
      owner.claimWaits.delete(pending.token);
      if (!generationIsLive(owner)) return;
      if (settlement === "delivered") {
        pending.delivered = true;
      } else if (replacementCoordinator.deliveries.get(pending.token) === claim) {
        replacementCoordinator.deliveries.delete(pending.token);
      }
      void processPendingActionables(owner);
    });
  }

  async function processPendingActionables(owner: SessionGeneration, predecessorArmPid?: string): Promise<void> {
    if (owner.pendingActionables.length === 0) return;
    if (!generationIsLive(owner) || owner.restoring) {
      lifecycle("restore-skipped", { generation: owner.id, predecessor: predecessorArmPid, reason: !generationIsLive(owner) ? "generation-not-live" : "restoring" });
      return;
    }
    owner.restoring = true;
    const attemptedCleanup = new Set<string>();
    try {
      while (generationIsLive(owner) && owner.pendingActionables.length > 0) {
        for (const delivered of owner.pendingActionables.filter((item) => item.delivered && !attemptedCleanup.has(item.token))) {
          attemptedCleanup.add(delivered.token);
          try {
            finishPendingActionable(owner, delivered);
          } catch (error) {
            surfaceCleanupFailure(owner, error);
          }
        }
        // An earlier generation's claim is never taken over or awaited here:
        // its record waits for that claim to settle while later closes restore.
        for (const item of owner.pendingActionables) {
          const claim = replacementCoordinator.deliveries.get(item.token);
          if (claim && claim.owner !== owner) awaitForeignClaim(owner, item, claim);
        }
        // A record omp has accepted but not consumed is neither redelivered
        // nor finished here: consumption finishes it, replacement replays it.
        const pending = owner.pendingActionables.find(
          (item) => !item.delivered && !owner.unconsumedWakes.has(item.token) && !owner.heldWakes.has(item.token)
            && !replacementCoordinator.deliveries.has(item.token),
        );
        if (!pending) break;
        let settleClaim: (settlement: "delivered" | "failed") => void = () => {};
        const settlement = new Promise<"delivered" | "failed">((resolveSettlement) => {
          settleClaim = resolveSettlement;
        });
        const deliveryClaim = { owner, settlement };
        replacementCoordinator.deliveries.set(pending.token, deliveryClaim);
        const releaseClaim = (): void => {
          if (replacementCoordinator.deliveries.get(pending.token) === deliveryClaim) {
            replacementCoordinator.deliveries.delete(pending.token);
          }
        };
        try {
          // A new restoration supersedes whatever became of the previous
          // successor; only a failure during this delivery is retried after it.
          owner.deferredClose = null;
          const restoration = await restoreAfterActionableClose(owner, pending.predecessorArmPid);
          if (!generationIsLive(owner)) {
            settleClaim("failed");
            releaseClaim();
            return;
          }
          const note = restoration.failure || restoration.notice;
          if (note && !operationalHandback(pending.message)) surfaceFailure(owner, note);
          const message = note ? `${pending.message}\n\n${note}` : pending.message;
          // Serialize restoration, not the host's model turn. Keep the claim
          // until the awaited delivery settles, so another processing pass
          // cannot submit this record twice and a replacement can still replay it.
          const completeDelivery = async (): Promise<void> => {
            lifecycle("wake-delivery-start", { generation: owner.id, predecessor: pending.predecessorArmPid });
            try {
              const delivered = await deliverActionableWake(owner, message, pending, restoration.recovery);
              if (!delivered || delivered === "held") {
                // The idle flush or replacement keeps the still-pending record.
                settleClaim("failed");
                return;
              }
              if (delivered === "dropped") {
                settleClaim("delivered");
                return;
              }
              const awaitingConsumption = owner.unconsumedWakes.has(pending.token);
              if (awaitingConsumption && !generationIsLive(owner)) {
                // Accepted but not consumed by the replaced session: replay it.
                settleClaim("failed");
                return;
              }
              settleClaim("delivered");
              if (!awaitingConsumption) {
                pending.delivered = true;
                try {
                  finishPendingActionable(owner, pending);
                } catch (error) {
                  surfaceCleanupFailure(owner, error);
                }
              }
            } catch (error) {
              settleClaim("failed");
              const detail = error instanceof Error ? error.message : String(error);
              surfaceFailure(owner, `watcher: FAILED - omp extension could not deliver an actionable wake\n${detail}`);
            } finally {
              releaseClaim();
              if (pending.delivered) schedulePendingCleanup(owner);
              lifecycle("wake-delivery-settled", { generation: owner.id, predecessor: pending.predecessorArmPid });
            }
          };
          void completeDelivery();
        } catch (error) {
          settleClaim("failed");
          releaseClaim();
          throw error;
        }
      }
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      surfaceFailure(owner, `watcher: FAILED - omp extension could not deliver an actionable wake\n${detail}`);
    } finally {
      if (generationIsLive(owner)) {
        owner.restoring = false;
        if (owner.pendingActionables.some((pending) => pending.delivered)) schedulePendingCleanup(owner);
        // No bare arm is launched here. A generation without a child at this
        // point has either delivered a typed restoration failure after its
        // bounded retries, which hands repair to main through fm_watch_arm_omp
        // (one more silent launch past the bound could hold a hung child that
        // the repair call would then report as "unchanged"), or lost a
        // verified successor during restoration, which takes the ordinary
        // bounded, lock-checked retry it would have taken had restoration
        // been idle.
        const deferred = owner.deferredClose;
        owner.deferredClose = null;
        if (deferred && !owner.child && !owner.retryTimer) {
          scheduleRetry(owner, deferred.message, deferred.predecessorArmPid);
        }
      }
    }
  }

  const receiveReplacementActionable: ReplacementActionableReceiver = (pending) => {
    if (!generationIsLive(generation)) return;
    enqueuePendingActionable(generation, pending);
    void processPendingActionables(generation);
  };

  function retryDelay(attempt: number): number {
    return Math.min(retryMaxMs, retryBaseMs * 2 ** Math.max(0, attempt - 1));
  }

  function waitForRetry(attempt: number): Promise<void> {
    return new Promise((resolveRetry) => {
      const timer = setTimeout(resolveRetry, retryDelay(attempt));
      timer.unref();
    });
  }

  function waitForReadiness(armChild: ChildProcess): Promise<"ready" | "failed" | "starting"> {
    const readiness = armReadiness.get(armChild);
    if (!readiness) return Promise.resolve("failed");
    const notice = armHostMode.get(armChild) ? hostReadyNoticeMs : armReadyNoticeMs;
    return new Promise((resolveReady) => {
      const timer = setLifecycleDeadline(() => resolveReady("starting"), notice);
      timer.unref();
      void readiness.then((ready) => {
        timer.cancel();
        resolveReady(ready ? "ready" : "failed");
      });
    });
  }

  async function retireArm(armChild: ChildProcess | null): Promise<boolean> {
    if (!armChild) return true;
    armRetired.add(armChild);
    armChild.kill("SIGTERM");
    const closed = armClose.get(armChild);
    if (!closed) return false;
    return new Promise((resolveRetired) => {
      const timer = setLifecycleDeadline(() => {
        lifecycle("bound-expired", {
          waiter: "omp-watch-extension",
          "waited-on": "unready-arm-close",
          bound: `${armRetireTimeoutMs}ms`,
          actual: `${timer.elapsedMs()}ms`,
        });
        resolveRetired(armChildExited(armChild));
      }, armRetireTimeoutMs);
      timer.unref();
      void closed.then(() => {
        timer.cancel();
        resolveRetired(true);
      });
    });
  }

  async function restoreAfterActionableClose(owner: SessionGeneration, predecessorArmPid: string): Promise<{
    failure: string;
    notice?: string;
    recovery?: { generation: string; watcherPid: string };
  }> {
    lifecycle("restore-start", { generation: owner.id, predecessor: predecessorArmPid });
    let failure = "";
    let failureReason = "retries-exhausted";
    for (let attempt = 0; attempt <= retryLimit; attempt += 1) {
      if (!generationIsLive(owner)) {
        lifecycle("restore-skipped", { generation: owner.id, predecessor: predecessorArmPid, reason: "generation-not-live" });
        return { failure: "" };
      }
      const replacement = startArm(owner, predecessorArmPid);
      if (replacement.ok && replacement.message.startsWith("watcher: unchanged")) {
        lifecycle("restore-unchanged", { generation: owner.id, predecessor: predecessorArmPid, reason: owner.child ? "owned-child" : "scheduled-retry" });
      }
      const successorChild = owner.child;
      const readiness = replacement.ok && successorChild ? await waitForReadiness(successorChild) : "failed";
      if (successorChild && readiness === "ready") {
        return { failure: "", recovery: armRecovery.get(successorChild) };
      }
      if (successorChild && readiness === "starting") {
        armLeftStarting.add(successorChild);
        return { failure: "", notice: `watcher: successor pid=${successorChild.pid ?? "unknown"} still starting; it keeps running and reports its own result` };
      }
      if (replacement.ok) {
        failure = "watcher: FAILED - omp extension could not verify a ready successor watcher";
        if (!(await retireArm(successorChild))) {
          lifecycle("restore-failed", { generation: owner.id, predecessor: predecessorArmPid, reason: "unready-arm-retirement" });
          return {
            failure: `${failure}\nwatcher: FAILED - omp extension could not restore watcher continuity because the unready successor arm did not exit within ${armRetireTimeoutMs}ms`,
          };
        }
      } else {
        failure = /(?:read-only|no live session)/.test(replacement.message)
          ? `watcher: FAILED - omp extension cannot restore continuity because this session no longer owns the lock\n${replacement.message}`
          : `watcher: FAILED - omp extension could not start the successor watcher cycle\n${replacement.message}`;
        if (/(?:read-only|no live session)/.test(replacement.message)) {
          failureReason = "lock-lost";
          break;
        }
      }
      if (attempt === retryLimit) break;
      await waitForRetry(attempt + 1);
    }
    lifecycle("restore-failed", { generation: owner.id, predecessor: predecessorArmPid, reason: failureReason });
    return { failure: `${failure}\nwatcher: FAILED - omp extension could not restore watcher continuity after ${retryLimit} retries` };
  }

  function scheduleRetry(owner: SessionGeneration, message: string, predecessorArmPid: string): void {
    if (!generationIsLive(owner) || owner.child || owner.retryTimer) return;
    const ownership = lockOwnership();
    if (ownership !== "owned") {
      surfaceFailure(owner, `watcher: FAILED - omp extension cannot restore continuity because this session no longer owns the lock\n${message}`);
      return;
    }
    owner.retryFailures += 1;
    if (owner.retryFailures > retryLimit) {
      surfaceFailure(owner, `watcher: FAILED - omp extension could not restore watcher continuity after ${retryLimit} retries\n${message}`);
      return;
    }
    const timer = setTimeout(() => {
      if (owner.retryTimer === timer) owner.retryTimer = null;
      if (!generationIsLive(owner)) return;
      const result = startArm(owner, predecessorArmPid);
      if (!result.ok) {
        surfaceFailure(owner, `watcher: FAILED - omp extension could not launch a continuity retry\n${result.message}`);
      }
    }, retryDelay(owner.retryFailures));
    timer.unref();
    owner.retryTimer = timer;
  }

  function startArm(owner: SessionGeneration, predecessorArmPid = ""): ArmResult {
    if (!generationIsLive(owner)) return { ok: false, message: shuttingDownMessage };
    const ownership = lockOwnership();
    if (ownership === "other") return { ok: false, message: "watcher: read-only - session lock is held by another firstmate session" };
    if (ownership === "missing") {
      return {
        ok: false,
        message: "watcher: not armed - no live session holds the lock; run bin/fm-session-start.sh to reclaim it, then call fm_watch_arm_omp to re-arm",
      };
    }
    markLoaded();
    if (owner.child) {
      if (armChildOwnsWatch(owner.child)) {
        return {
          ok: true,
          message: `watcher: unchanged - omp extension already owns an arm child; no manual re-arm needed; ${repairOnlyHint}`,
        };
      }
      // The recorded child is gone or failed: its process ended, or its close
      // is held open by a descendant. A flag naming it is not ownership.
      const stale = owner.child;
      const staleAlive = stale.pid !== undefined && pidAlive(String(stale.pid));
      lifecycle("arm-owner-stale", {
        pid: stale.pid,
        exit: stale.exitCode ?? stale.signalCode ?? (staleAlive ? "alive-unverified" : "ended-unreaped"),
      });
      owner.child = null;
      if (!armChildExited(stale) && staleAlive) {
        armRetired.add(stale);
        stale.kill("SIGTERM");
      }
    }
    if (owner.retryTimer) {
      return {
        ok: true,
        message: `watcher: unchanged - omp extension already owns a scheduled continuity retry; no manual re-arm needed; ${repairOnlyHint}`,
      };
    }
    const id = ++owner.seq;
    const hostMode = hostModeEnabled();
    const env: NodeJS.ProcessEnv = {
      ...process.env,
      FM_HOME: fmHome,
      FM_ROOT_OVERRIDE: fmRoot,
      FM_CONFIG_OVERRIDE: config,
      FM_WATCH_ARM_SCRIPT: hostMode ? hostScript : armScript,
      FM_WATCH_PREDECESSOR_ARM_PID: predecessorArmPid,
    };
    if (hostMode) env.FM_SUPERVISION_HOST_PRIMARY = "omp";
    const command = hostMode ? "exec \"$FM_WATCH_ARM_SCRIPT\" park --restart" : "exec \"$FM_WATCH_ARM_SCRIPT\" --restart";
    const armChild = spawn("bash", ["-lc", `config_dir="\${FM_CONFIG_OVERRIDE:-$FM_HOME/config}"; [ -f "$config_dir/x-mode.env" ] && . "$config_dir/x-mode.env"; ${command}`], {
      cwd: fmRoot,
      env,
      stdio: ["ignore", "pipe", "pipe"],
    });
    armHostMode.set(armChild, hostMode);
    owner.child = armChild;
    let stdout = "";
    let stderr = "";
    let settled = false;
    let readinessSettled = false;
    let verified = false;
    let resolveReadiness: (ready: boolean) => void = () => {};
    let resolveClosed: () => void = () => {};
    const readiness = new Promise<boolean>((resolveReady) => {
      resolveReadiness = resolveReady;
    });
    armReadiness.set(armChild, readiness);
    const closed = new Promise<void>((resolveClosedChild) => {
      resolveClosed = resolveClosedChild;
    });
    armClose.set(armChild, closed);
    const settleReadiness = (ready: boolean): void => {
      if (readinessSettled) return;
      readinessSettled = true;
      verified = ready;
      if (!ready) armUnverified.add(armChild);
      resolveReadiness(ready);
    };
    const observeEstablishedArm = (): void => {
      const combined = `${stdout}\n${stderr}`;
      const recovery = combined.match(/^watcher: started pid=([0-9]+).* recovery-generation=([A-Za-z0-9._-]+)$/m);
      if (recovery) armRecovery.set(armChild, { watcherPid: recovery[1], generation: recovery[2] });
      if (/^watcher: (?:started|attached)\b/m.test(combined)) {
        settleReadiness(true);
      } else if (/^watcher: FAILED\b/m.test(combined)) {
        settleReadiness(false);
      }
      if (hostMode) return;
      const reason = completedActionableLine(stdout) || completedActionableLine(stderr);
      if (reason && !armPendingActionable.has(armChild)) {
        const pending = createPendingActionable(reason, String(armChild.pid ?? ""));
        armPendingActionable.set(armChild, pending);
        enqueuePendingActionable(owner, pending);
      }
    };
    const releaseChild = (): void => {
      if (owner.child === armChild) owner.child = null;
    };
    armChild.stdout.setEncoding("utf8");
    armChild.stderr.setEncoding("utf8");
    armChild.stdout.on("data", (chunk: string) => {
      stdout += chunk;
      observeEstablishedArm();
    });
    armChild.stderr.on("data", (chunk: string) => {
      stderr += chunk;
      observeEstablishedArm();
    });
    const endArm = (code: number | null, signal: NodeJS.Signals | null): void => {
      if (settled) return;
      settled = true;
      resolveClosed();
      settleReadiness(false);
      releaseChild();
      const classification = classifyClose(hostMode, stdout, stderr, code, signal);
      const predecessor = String(armChild.pid ?? "");
      if (classification.kind === "actionable") {
        const pending = (owner.stopping && !operationalHandback(classification.message) ? undefined : armPendingActionable.get(armChild))
          ?? createPendingActionable(classification.message, predecessor);
        enqueuePendingActionable(owner, pending);
        lifecycle("actionable-close", { generation: owner.id, predecessor });
        if (!generationIsLive(owner)) {
          lifecycle("restore-skipped", { generation: owner.id, predecessor, reason: "generation-not-live" });
          return;
        }
        owner.retryFailures = 0;
        void processPendingActionables(owner, predecessor);
        return;
      }
      if (!generationIsLive(owner)) return;
      // A successor left still starting when its wake went out reports its own
      // later startup failure here, where this close is observed.
      if (armLeftStarting.has(armChild) && !verified && !armRetired.has(armChild)) {
        surfaceFailure(owner, classification.message);
      }
      if (owner.restoring) {
        // Restoration is still in flight. A verified or still-starting
        // successor that failed on its own keeps its bounded retry for the
        // end of restoration; an unready child closing here was retired by
        // the restoration itself.
        if ((verified || armLeftStarting.has(armChild)) && !armRetired.has(armChild)) {
          owner.deferredClose = { message: classification.message, predecessorArmPid: predecessor };
        }
        return;
      }
      scheduleRetry(owner, classification.message, predecessor);
    };
    // The arm ends at its process exit; see the header.
    armChild.on("exit", (code: number | null, signal: NodeJS.Signals | null) => {
      if (settled) return;
      const drain = setLifecycleDeadline(() => {
        lifecycle("bound-expired", {
          waiter: "omp-watch-extension",
          "waited-on": "arm-output-drain",
          bound: `${armRetireTimeoutMs}ms`,
          actual: `${drain.elapsedMs()}ms`,
        });
        armChild.stdout.destroy();
        armChild.stderr.destroy();
        endArm(code, signal);
      }, armRetireTimeoutMs);
      drain.unref();
      armChild.once("close", () => drain.cancel());
    });
    armChild.on("close", endArm);
    armChild.on("error", (error: Error) => {
      if (settled) return;
      settled = true;
      resolveClosed();
      settleReadiness(false);
      releaseChild();
      if (!generationIsLive(owner)) return;
      if (owner.restoring) return;
      scheduleRetry(owner, `watcher: FAILED - omp extension arm child ${id} failed: ${error.message}`, String(armChild.pid ?? ""));
    });
    return {
      ok: true,
      message: `watcher: started omp extension arm child ${id}; future ordinary re-arms are automatic; ${repairOnlyHint}`,
    };
  }

  function activateOwnedWatch(owner: SessionGeneration): ArmResult {
    if (!generationIsLive(owner)) return { ok: false, message: shuttingDownMessage };
    if (lockOwnership() !== "owned") return startArm(owner);
    replacementCoordinator.receiver = receiveReplacementActionable;
    startStrandedPoll();
    let pending: PendingActionableClose[] = [];
    let loadFailure = "";
    try {
      pending = loadReplacementHandoff();
    } catch (error) {
      const detail = error instanceof Error ? error.message : String(error);
      loadFailure = `watcher: FAILED - omp extension could not load a replacement-session actionable wake\n${detail}`;
    }
    const inProcessPending = replacementCoordinator.pending.splice(0);
    for (const actionable of [...inProcessPending, ...pending]) {
      enqueuePendingActionable(owner, actionable);
    }
    if (owner.pendingActionables.length > 0) {
      if (loadFailure) surfaceFailure(owner, loadFailure);
      const armResult = startArm(owner, owner.pendingActionables[0].predecessorArmPid);
      if (armResult.ok) recoveryPending = false;
      if (!armResult.ok) {
        surfaceFailure(owner, `watcher: FAILED - omp extension could not arm before replacement wake delivery\n${armResult.message}`);
      }
      void processPendingActionables(owner);
      return armResult;
    }
    const result = startArm(owner);
    if (result.ok) recoveryPending = false;
    if (loadFailure) surfaceFailure(owner, `${loadFailure}\n${result.message}`);
    return result;
  }

  // Bind and activate this instance's generation for a session event.
  // A failure is recorded and surfaced, and leaves the bounded self-heal to retry.
  async function bindForSession(cause: string, ctx: unknown): Promise<void> {
    rememberContext(ctx);
    try {
      await generationStopped;
      if (!instance.isCurrent()) return;
      bindLiveGeneration(cause);
      markLoaded();
      if (lockOwnership() !== "owned") return;
      activateOwnedWatch(generation);
    } catch (error) {
      if (!instance.isCurrent()) return;
      const detail = error instanceof Error ? error.message : String(error);
      lifecycle("session-bind-failed", { cause, generation: generation.id, error: detail });
      surfaceFailure(generation, `watcher: FAILED - omp extension could not bind the session generation\n${detail}`);
      recoveryPending = true;
      scheduleSelfHeal(generation);
    }
  }

  pi.on?.("before_agent_start", (_event, ctx) => {
    if (!instance.isCurrent()) {
      if (!claimHomeForPrimary("turn-start", ctx)) return;
      void bindForSession("turn-start", ctx);
    }
    sessionActivity += 1;
    rememberContext(ctx);
    markLoaded();
    for (const wake of generation.unconsumedWakes.values()) {
      if (wake.pending && !operationalHandback(wake.pending.message) && !wake.pending.delivered) wake.prepared = true;
    }
  });
  pi.on?.("message_start", (event, ctx) => {
    if (!instance.isCurrent()) return;
    sessionActivity += 1;
    rememberContext(ctx);
    const message = (event as { message?: { role?: unknown; content?: unknown } })?.message;
    if (!message || message.role !== "user") return;
    generation.restorePendingWaits = 0;
    generation.queueStuckReported = false;
    consumeWake(generation, userMessageText(message.content));
  });
  pi.on?.("agent_end", (_event, ctx) => {
    if (!instance.isCurrent()) return;
    sessionActivity += 1;
    rememberContext(ctx);
    generation.restorePendingWaits = 0;
    generation.queueStuckReported = false;
    releaseWatcherWakes(generation);
    void flushHeldWakes(generation);
    scheduleWakeFlush(generation);
  });

  pi.on?.("session_start", async (_event, ctx) => {
    if (!instance.isCurrent() && !claimHomeForPrimary("session_start", ctx)) {
      lifecycle("session_start-ignored", { reason: awaitingPrimaryProof ? "not-primary-session" : "superseded-instance" });
      return;
    }
    lifecycle("session_start", { generation: generation.id, stopping: generation.stopping });
    await bindForSession("session_start", ctx);
  });
  pi.on?.("session_shutdown", async (_event, ctx) => {
    // omp carries no shutdown reason, so pending work is always persisted;
    // watcher delivery re-reads the queue on the next owning activation.
    if (!instance.isCurrent()) {
      lifecycle("session_shutdown-ignored", { reason: awaitingPrimaryProof ? "not-primary-session" : "superseded-instance" });
      return;
    }
    lifecycle("session_shutdown", { generation: generation.id });
    if (replacementCoordinator.receiver === receiveReplacementActionable) replacementCoordinator.receiver = null;
    releaseWatcherWakes(generation);
    stopStrandedPoll();
    rememberContext(ctx);
    const stopped = generation;
    recoveryPending = true;
    generationStopped = Promise.all([generationStopped, stopSessionGeneration(stopped, true, lifecycle)]).then(() => {});
    try {
      await generationStopped;
    } finally {
      lifecycle("generation-stop", { generation: stopped.id });
      scheduleSelfHeal(stopped);
    }
  });

  pi.registerCommand?.("fm-watch-arm-omp", {
    description: "Arm firstmate watcher supervision through the omp extension instead of foreground bash.",
    handler: async (_args, ctx) => {
      const result = await armFromSession(ctx);
      ctx?.ui?.notify?.(result.message, result.ok ? "info" : "warning");
    },
  });

  pi.registerTool?.({
    name: "fm_watch_arm_omp",
    label: "Arm firstmate watcher",
    description: "Start the first required omp watcher cycle, or repair one only after a notification says the cycle is missing, failed, or unhealthy. Do not call after ordinary work or ordinary notifications; the omp extension re-arms automatically. Never run bin/fm-watch-arm.sh through bash.",
    promptSnippet: "Start the first required omp watcher cycle or repair a cycle reported missing, failed, or unhealthy; ordinary re-arming is automatic.",
    promptGuidelines: [
      "Call fm_watch_arm_omp only for the first required cycle or after a notification says the cycle is missing, failed, or unhealthy. Do not call it after ordinary work, turn completion, or ordinary signal, stale, check, or heartbeat handling because the omp extension owns re-arming. Never run bin/fm-watch-arm.sh through bash.",
    ],
    parameters: Type.Object({}),
    execute: async (_toolCallId: unknown, _params: unknown, _signal: unknown, _onUpdate: unknown, ctx: unknown) => {
      const result = await armFromSession(ctx);
      return {
        content: [{ type: "text", text: result.message }],
        details: result,
      };
    },
  });

  instance.publish({
    activate: armFromSession,
    retire: () => {
      clearHealTimer();
      stopStrandedPoll();
      lifecycle("instance-retired", { generation: generation.id, by: instance.current()?.id });
      if (replacementCoordinator.receiver === receiveReplacementActionable) replacementCoordinator.receiver = null;
      releaseWatcherWakes(generation);
      const stopped = generation;
      if (!stopped.stopping) {
        recoveryPending = true;
        generationStopped = Promise.all([generationStopped, stopSessionGeneration(stopped, true, lifecycle)]).then(() => {});
      }
      const retirement = generationStopped.finally(() => {
        lifecycle("generation-stop", { generation: stopped.id, cause: "factory-retire" });
      });
      return { recovery: recoveryPending, stopped: retirement, context: latestContext };
    },
  });

  markLoaded();
}
