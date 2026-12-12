#!/usr/bin/env bash
# Behavioral test verifying the Pi primary watcher extension stays inert in non-supervisor sessions.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

TMP_ROOT=$(fm_test_tmproot fm-pi-watch-non-supervisor)
EXT="$ROOT/.pi/extensions/fm-primary-pi-watch.ts"
export NODE_NO_WARNINGS=1

install_pi_watch_extension_fixture() {
  local repo=$1
  mkdir -p \
    "$repo/.pi/extensions/lib" \
    "$repo/node_modules/@earendil-works/pi-coding-agent" \
    "$repo/node_modules/@earendil-works/pi-tui" \
    "$repo/node_modules/typebox"
  cp "$EXT" "$repo/.pi/extensions/fm-primary-pi-watch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$repo/.pi/extensions/lib/fm-branch-dispatch.ts"
  cp "$ROOT/.pi/extensions/lib/fm-native-contract.ts" "$repo/.pi/extensions/lib/fm-native-contract.ts"
  cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$repo/.pi/extensions/lib/fm-async-exec.ts"
  cp "$ROOT/.pi/extensions/lib/fm-calm-visibility.ts" "$repo/.pi/extensions/lib/fm-calm-visibility.ts"
  cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$repo/.pi/extensions/lib/fm-operational-input.ts"
  cp "$ROOT/.pi/extensions/lib/fm-watch-lifecycle.ts" "$repo/.pi/extensions/lib/fm-watch-lifecycle.ts"
  mkdir -p "$repo/bin"
  cp "$ROOT/bin/fm-operational-input.sh" "$repo/bin/fm-operational-input.sh"
  chmod +x "$repo/bin/fm-operational-input.sh"
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/package.json" <<'JSON'
{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-coding-agent/index.js" <<'JS'
export function getMarkdownTheme() { return {}; }
export class UserMessageComponent {
  render() { return []; }
  invalidate() {}
}
JS
  cat > "$repo/node_modules/@earendil-works/pi-tui/package.json" <<'JSON'
{"name":"@earendil-works/pi-tui","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-tui/index.js" <<'JS'
export class Box {
  addChild() {}
  clear() {}
  setBgFn() {}
}
export class Container {}
export class Text {}
JS
  cat > "$repo/node_modules/typebox/package.json" <<'JSON'
{"name":"typebox","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/typebox/index.js" <<'JS'
export const Type = {
  Object(properties) {
    return { type: "object", properties, additionalProperties: false };
  },
};
JS
}

test_pi_non_supervisor_session_never_publishes_or_arms() {
  local repo home out status
  repo="$TMP_ROOT/pi-nonsup-root"
  home="$TMP_ROOT/pi-nonsup-home"
  mkdir -p "$repo/bin" "$home/state" "$home/config"
  install_pi_watch_extension_fixture "$repo"
  cat > "$repo/bin/fm-watch-arm.sh" <<'SH'
#!/usr/bin/env bash
: > "${FM_HOME:?}/armed"
SH
  chmod +x "$repo/bin/fm-watch-arm.sh"
  status=0
  out=$(PLUGIN="$repo/.pi/extensions/fm-primary-pi-watch.ts" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" \
    FM_NON_SUPERVISOR=1 node --input-type=module 2>&1 <<'EOF'
import { existsSync, writeFileSync } from "node:fs";
import { pathToFileURL } from "node:url";
const home = process.env.FM_HOME;
const handlers = new Map();
const registered = [];
writeFileSync(`${home}/state/.lock`, `${process.pid}\n`);
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default({
  on(event, handler) { handlers.set(event, handler); },
  registerCommand(name) { registered.push(name); },
  registerTool(tool) { registered.push(tool.name); },
  sendUserMessage: async () => {},
  events: { on() {}, emit() {} },
});
await handlers.get("session_start")?.({ type: "session_start", reason: "startup" }, {});
await new Promise((resolve) => setTimeout(resolve, 500));
if (existsSync(`${home}/state/.pi-watch-extension-loaded`)) throw new Error("published watcher ownership");
if (existsSync(`${home}/armed`)) throw new Error("armed the watcher");
if (registered.length !== 0) throw new Error(`registered arm surfaces: ${registered}`);
EOF
  ) || status=$?
  expect_code 0 "$status" "non-supervisor Pi session must neither publish nor arm: $out"
  pass "Pi watcher extension stays inert in a non-supervisor session"
}

test_pi_non_supervisor_session_never_starts_the_session_start_transport() {
  local repo home out status
  repo="$TMP_ROOT/pi-nonsup-guard-root"
  home="$TMP_ROOT/pi-nonsup-guard-home"
  mkdir -p "$repo/bin" "$home/state"
  install_pi_watch_extension_fixture "$repo"
  cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  cp "$ROOT/.pi/extensions/lib/fm-sessionstart-supervisor.mjs" "$repo/.pi/extensions/lib/fm-sessionstart-supervisor.mjs"
  cat > "$repo/bin/fm-sessionstart-run.sh" <<'SH'
#!/usr/bin/env bash
: > "${FM_HOME:?}/session-started"
printf 'fixture digest\n'
SH
  chmod +x "$repo/bin/fm-sessionstart-run.sh"
  status=0
  out=$(PLUGIN="$repo/.pi/extensions/fm-primary-turnend-guard.ts" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" \
    FM_NON_SUPERVISOR=1 node --input-type=module 2>&1 <<'EOF'
import { existsSync } from "node:fs";
import { pathToFileURL } from "node:url";
const home = process.env.FM_HOME;
const handlers = new Map();
const sent = [];
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default({
  on(event, handler) { handlers.set(event, handler); },
  sendMessage(message) { sent.push(message); },
  sendUserMessage: async () => {},
});
await handlers.get("session_start")?.({ type: "session_start", reason: "startup" }, {});
const first = await handlers.get("before_agent_start")?.({ type: "before_agent_start" }, {});
await handlers.get("session_compact")?.({ type: "session_compact" }, {});
await new Promise((resolve) => setTimeout(resolve, 500));
if (existsSync(`${home}/session-started`)) throw new Error("started the session-start transport");
if (first || sent.length) throw new Error("delivered a session-start message");
EOF
  ) || status=$?
  expect_code 0 "$status" "non-supervisor Pi session must not run session start: $out"
  pass "Pi turn-end extension starts no session-start transport in a non-supervisor session"
}

test_pi_non_supervisor_session_still_renders_saved_branch_outcomes() {
  local repo home out status
  repo="$TMP_ROOT/pi-nonsup-branch-root"
  home="$TMP_ROOT/pi-nonsup-branch-home"
  mkdir -p "$repo/bin" "$home/state" "$repo/node_modules/@earendil-works/pi-ai"
  install_pi_watch_extension_fixture "$repo"
  cp "$ROOT/.pi/extensions/fm-branch-supervision.ts" "$repo/.pi/extensions/fm-branch-supervision.ts"
  cp "$ROOT/.pi/extensions/lib/fm-branch-model-picker.ts" "$repo/.pi/extensions/lib/fm-branch-model-picker.ts"
  cat > "$repo/node_modules/@earendil-works/pi-ai/package.json" <<'JSON'
{"name":"@earendil-works/pi-ai","type":"module","exports":"./index.js"}
JSON
  cat > "$repo/node_modules/@earendil-works/pi-ai/index.js" <<'JS'
export function clampThinkingLevel() {}
export function getSupportedThinkingLevels() { return []; }
JS
  cat >> "$repo/node_modules/@earendil-works/pi-coding-agent/index.js" <<'JS'
export function createAgentSession() {}
export function createBashToolDefinition() {}
export class DefaultResourceLoader {}
export class DynamicBorder {}
export function getAgentDir() { return ""; }
export function keyHint() { return ""; }
export class ModelRuntime {}
export class SessionManager {}
export class ToolExecutionComponent {}
export const VERSION = "0.0.0";
JS
  cat > "$repo/node_modules/@earendil-works/pi-tui/index.js" <<'JS'
export class Box {}
export class Container {}
export class Input {}
export class SelectList {}
export function fuzzyFilter() { return []; }
export class Text { constructor(text) { this.text = text; } }
JS
  status=0
  out=$(PLUGIN="$repo/.pi/extensions/fm-branch-supervision.ts" FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" \
    FM_NON_SUPERVISOR=1 node --input-type=module 2>&1 <<'EOF'
import { readdirSync } from "node:fs";
import { pathToFileURL } from "node:url";
const entries = new Map();
const messages = new Map();
const refuse = (surface) => () => { throw new Error(`a non-supervisor bound ${surface}`); };
const mod = await import(pathToFileURL(process.env.PLUGIN).href);
mod.default({
  registerEntryRenderer(type, render) { entries.set(type, render); },
  registerMessageRenderer(type, render) { messages.set(type, render); },
  on: refuse("an event"), registerTool: refuse("a tool"), registerCommand: refuse("a command"),
  events: { on: refuse("the bus"), emit: refuse("the bus") },
});
const theme = { fg: (_color, text) => text };
const data = { version: 1, seq: 7, task: "task-x1", verdict: "captain", summary: "saved outcome", silent: false };
const outcome = entries.get("fm-branch-visible-outcome")?.({ data }, {}, theme);
if (!outcome?.text.includes("saved outcome")) throw new Error("a saved captain outcome did not render");
const note = messages.get("fm-branch-merge")?.({ content: "saved note" }, {}, theme);
if (!note?.text.includes("saved note")) throw new Error("a saved merge note did not render");
const written = readdirSync(`${process.env.FM_HOME}/state`);
if (written.length) throw new Error(`a non-supervisor wrote home state: ${written.join(",")}`);
EOF
  ) || status=$?
  expect_code 0 "$status" "non-supervisor Pi session must keep saved outcome renderers: $out"
  pass "Pi branch supervision renders saved outcomes without supervising in a non-supervisor session"
}

fm_test_run_cases \
  test_pi_non_supervisor_session_still_renders_saved_branch_outcomes \
  test_pi_non_supervisor_session_never_publishes_or_arms \
  test_pi_non_supervisor_session_never_starts_the_session_start_transport \
  -- "$@"
