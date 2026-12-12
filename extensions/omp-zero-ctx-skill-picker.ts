// Native omp (Oh My Pi) extension for Firstmate's zero-context per-turn skill picker.
// Load with `-e extensions/omp-zero-ctx-skill-picker.ts` alongside `skills.manualSkills: ["*"]`
// and `skills.enableSkillCommands: true`.
//
// The turn id is the event's own id when omp supplies one. Otherwise it is built from the
// session entry count, the last entry id, and the prompt hash, so a retry of one event
// repeats its id and a later or different prompt does not.
//
// The picker session is omp's own conversation (its session file, else its session id), so a
// continued conversation keeps its delivery history and a fresh one starts clean.
// Each Firstmate task-inbox doorbell line in a prompt is replaced, for selection, by the body
// of the "$FM_TASK_INBOX" record it names; other lines stay, and the records are only read.
// The last assistant answer is read from the active branch (getBranch) when omp has one.
// Written limit: delivery history is per conversation, not per branch, so after a /tree
// rewind a skill delivered only on the abandoned branch can still arrive as `continue`.
// The picker CLI runs as an awaited child process, so omp stays responsive while it waits.
//
// Hooks:
//   - before_agent_start: calls bin/fm-skill-turn.mjs select (--harness omp) and injects
//     delivered <active-skill> blocks + any <mandatory-skill-candidate> notices as a hidden
//     custom message (display: false) without altering systemPrompt (preserving prompt cache).
//     Native `/skill:<name>` prompts are left to omp's built-in manual expansion to avoid duplication.
//   - session_compact: calls bin/fm-skill-turn.mjs compact to clear inline dedup state while
//     preserving active_skills so the next turn re-inlines full SKILL.md bodies. A turn that
//     was already given a `continue` delivery and has not ended is selected again and its
//     full bodies are sent with pi.sendMessage, because compaction removed the earlier ones.
//   - agent_end: the turn is over, so nothing is pending for a later compaction.

import { spawn } from "node:child_process";
import { createHash } from "node:crypto";
import fs from "node:fs";
import os from "node:os";
import path from "node:path";
import { fileURLToPath } from "node:url";

const __filename = fileURLToPath(import.meta.url);
const __dirname = path.dirname(__filename);
const FM_ROOT = path.resolve(__dirname, "..");
const TURN_CLI = path.join(FM_ROOT, "bin", "fm-skill-turn.mjs");
const NODE_BIN = process.env.FM_NODE_BIN || "node";

function resolveSessionId(ctx: any, workspace: string): string {
  for (const read of ["getSessionFile", "getSessionId"]) {
    try {
      const sid = ctx?.sessionManager?.[read]?.();
      if (typeof sid === "string" && sid.trim()) return sid.trim();
    } catch {}
  }
  if (process.env.FM_SKILL_PICKER_SESSION_ID) {
    return [process.env.FM_SKILL_PICKER_SESSION_ID, process.env.FM_SPAWN_GEN].filter(Boolean).join("-");
  }
  return "omp-" + createHash("sha256").update(path.resolve(workspace)).digest("hex").slice(0, 12);
}

function runTurnCli(args: string[], input: string): Promise<{ status: number | null; stdout: string }> {
  return new Promise((resolve) => {
    const child = spawn(NODE_BIN, [TURN_CLI, ...args], { stdio: ["pipe", "pipe", "ignore"] });
    const chunks: Buffer[] = [];
    child.stdout.on("data", (chunk: Buffer) => chunks.push(chunk));
    child.on("error", () => resolve({ status: null, stdout: "" }));
    child.on("close", (status) => resolve({ status, stdout: Buffer.concat(chunks).toString("utf8") }));
    child.stdin.on("error", () => {});
    child.stdin.end(input);
  });
}

const TASK_INBOX_DOORBELL = /^: Firstmate instruction waiting: '[^']*\/([0-9A-Za-z._-]+\.msg)' in "\$FM_TASK_INBOX"/;

function steeredInstructionText(prompt: string): string {
  const inbox = process.env.FM_TASK_INBOX;
  if (!inbox) return prompt;
  return prompt
    .split("\n")
    .map((line) => {
      const m = TASK_INBOX_DOORBELL.exec(line);
      if (!m) return line;
      try {
        const record = fs.readFileSync(path.join(inbox, m[1]), "utf8");
        const sep = record.indexOf("\n--\n");
        if (record.startsWith("schema=fm-task-inbox.v1\n") && sep >= 0) return record.slice(sep + 4);
      } catch {}
      return line;
    })
    .join("\n");
}

function resolveStateDir(): string {
  return process.env.FM_SKILL_STATE_DIR || path.join(os.homedir(), ".cache", "fm-skills", "sessions");
}

function appendReceipt(record: Record<string, unknown>): void {
  const logPath = process.env.FM_SKILL_RECEIPT_LOG;
  if (!logPath) return;
  try {
    fs.appendFileSync(logPath, JSON.stringify(record) + "\n", { mode: 0o600 });
  } catch {}
}

function extractLastAssistantSummary(ctx: any): string {
  try {
    const entries = ctx?.sessionManager?.getBranch?.() || ctx?.sessionManager?.getEntries?.() || [];
    for (let i = entries.length - 1; i >= 0; i--) {
      const msg = entries[i]?.message;
      if (msg && msg.role === "assistant") {
        const content = msg.content;
        if (typeof content === "string") return content.slice(0, 400);
        if (Array.isArray(content)) {
          const txt = content
            .filter((b: any) => b && b.type === "text" && typeof b.text === "string")
            .map((b: any) => b.text)
            .join(" ");
          if (txt) return txt.slice(0, 400);
        }
      }
    }
  } catch {}
  return "";
}

export default function ompZeroCtxSkillPicker(pi: any): void {
  // The select call of a turn that got a `continue` delivery and has not ended yet.
  let pendingContinue: { sessionId: string; args: string[]; input: string } | null = null;

  pi.on("agent_end", async () => {
    pendingContinue = null;
  });

  pi.on("session_compact", async (_event: any, ctx: any) => {
    const workspace = process.env.FM_SKILL_WORKSPACE || ctx?.cwd || process.cwd();
    const sessionId = resolveSessionId(ctx, workspace);
    const stateDir = resolveStateDir();
    const ran = await runTurnCli(["compact", "--session-id", sessionId, "--state-dir", stateDir], "");
    try {
      if (ran.status === 0) appendReceipt({ event: "compact", session_id: sessionId, result: JSON.parse(ran.stdout) });
    } catch {}
    const pending = pendingContinue;
    if (!pending || pending.sessionId !== sessionId) return;
    pendingContinue = null;
    const again = await runTurnCli(pending.args, pending.input);
    if (again.status !== 0) return;
    try {
      const result = JSON.parse(again.stdout);
      appendReceipt({ event: "session_compact_redelivery", session_id: sessionId, turn_id: result?.turn_id, result });
      if (typeof result?.rendered_context === "string" && result.rendered_context.trim()) {
        pi.sendMessage?.({ customType: "fm-skill-delivery", content: result.rendered_context, display: false });
      }
    } catch {}
  });

  pi.on("before_agent_start", async (event: any, ctx: any) => {
    const eventPrompt = typeof event?.prompt === "string" ? event.prompt : "";
    // A native /skill:<name> command is omp's to expand, and omp expands it before this event:
    // the prompt then opens with omp's own skill header and already carries the body. This
    // holds for what omp itself received, not for a steering record a doorbell names.
    if (/^(\/skill:[a-z0-9][a-z0-9_-]*\b|\[IMPORTANT: User invoked the "[^"]+" skill;)/i.test(eventPrompt.trim())) return undefined;
    const prompt = steeredInstructionText(eventPrompt);
    if (!prompt.trim()) return undefined;

    const workspace = process.env.FM_SKILL_WORKSPACE || ctx?.cwd || process.cwd();
    const sessionId = resolveSessionId(ctx, workspace);
    const stateDir = resolveStateDir();
    const fmHome = process.env.FM_HOME || FM_ROOT;
    const configDir = process.env.FM_CONFIG_OVERRIDE || path.join(fmHome, "config");
    const assistantSummary = extractLastAssistantSummary(ctx);
    let turnId = event?.turnId || event?.id;
    if (!turnId) {
      let entries: any[] = [];
      try {
        entries = ctx?.sessionManager?.getEntries?.() || [];
      } catch {}
      const anchor = entries.length ? `${entries.length}-${entries[entries.length - 1]?.id || ""}` : "0";
      turnId = `omp-${anchor}-${createHash("sha256").update(eventPrompt).digest("hex").slice(0, 12)}`;
    }

    const args = [
      "select",
      "--session-id", sessionId,
      "--turn-id", String(turnId),
      "--workspace", workspace,
      "--harness", "omp",
      "--fm-home", fmHome,
      "--fm-root", FM_ROOT,
      "--config-dir", configDir,
      "--state-dir", stateDir,
    ];
    if (process.env.FM_SKILL_CACHE_PATH) args.push("--cache", process.env.FM_SKILL_CACHE_PATH);
    if (process.env.FM_SKILL_PROFILE) args.push("--profile", process.env.FM_SKILL_PROFILE);
    if (process.env.FM_SKILL_ONLY_ROOTS === "1") args.push("--only-roots");
    if (process.env.FM_SKILL_EXTRA_ROOTS) {
      for (const spec of process.env.FM_SKILL_EXTRA_ROOTS.split(":")) {
        if (spec.trim()) args.push("--root", spec.trim());
      }
    }

    const input = JSON.stringify({ prompt, assistant_summary: assistantSummary });
    const ran = await runTurnCli(args, input);
    let result: any;
    if (ran.status === 0) {
      try {
        result = JSON.parse(ran.stdout);
      } catch {
        return undefined;
      }
    } else {
      if (ran.status !== 2) return undefined;
      appendReceipt({ event: "before_agent_start", session_id: sessionId, turn_id: turnId, result: { status: "conflict" } });
      return {
        message: {
          customType: "fm-skill-delivery",
          content:
            '<skill-picker-notice status="conflict">\nSkill selection did not run for this turn: its turn id was already used for a different request. Check which skills apply before you act.\n</skill-picker-notice>',
          display: false,
        },
      };
    }

    appendReceipt({ event: "before_agent_start", session_id: sessionId, turn_id: result?.turn_id, result });
    pendingContinue = (result?.deliveries || []).some((d: any) => d?.mode === "continue") ? { sessionId, args, input } : null;

    const rendered = typeof result?.rendered_context === "string" ? result.rendered_context : "";
    if (!rendered.trim()) return undefined;

    return {
      message: {
        customType: "fm-skill-delivery",
        content: rendered,
        display: false,
      },
    };
  });
}
