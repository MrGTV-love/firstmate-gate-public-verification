#!/usr/bin/env bash
# Behavior regression for the task-worker boundary of the tracked OpenCode
# plugins and Pi extensions that do not consult bin/fm-primary-scope-lib.sh.
# A firstmate-repo task worktree inherits these registrations, so FM_TASK_ID
# must make each one inert while an unmarked primary session keeps it active.
# The shell hooks stand down through bin/fm-primary-scope-lib.sh and
# bin/fm-turnend-guard.sh (tests/fm-upstream-port-batch-b.test.sh), and the
# watcher-arm seatbelt hosts deliberately stay registered for task workers.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-primary-hook-scope)
export NODE_NO_WARNINGS=1

test_opencode_plugin_scope() {
  local plugin export_name mode out status
  while IFS='|' read -r plugin export_name; do
    for mode in primary worker; do
      if [ "$mode" = worker ]; then
        out=$(FM_TASK_ID=task-probe MODE="$mode" PLUGIN="$ROOT/.opencode/plugins/$plugin" \
          EXPORT_NAME="$export_name" WORKTREE="$ROOT" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";

const mod = await import(`${pathToFileURL(process.env.PLUGIN).href}?scope=${Date.now()}`);
const client = { session: { promptAsync: async () => {} } };
const hooks = await mod[process.env.EXPORT_NAME]({
  client,
  directory: process.env.WORKTREE,
  worktree: process.env.WORKTREE,
});
if (process.env.MODE === "primary" && (!hooks || Object.keys(hooks).length === 0)) {
  throw new Error("unmarked primary plugin registered no hooks");
}
if (process.env.MODE === "worker" && (!hooks || Object.keys(hooks).length !== 0)) {
  throw new Error(`task worker plugin returned hooks: ${Object.keys(hooks ?? {}).join(",")}`);
}
JS
        )
      else
        out=$(env -u FM_TASK_ID MODE="$mode" PLUGIN="$ROOT/.opencode/plugins/$plugin" \
          EXPORT_NAME="$export_name" WORKTREE="$ROOT" node --input-type=module 2>&1 <<'JS'
import { pathToFileURL } from "node:url";

const mod = await import(`${pathToFileURL(process.env.PLUGIN).href}?scope=${Date.now()}`);
const client = { session: { promptAsync: async () => {} } };
const hooks = await mod[process.env.EXPORT_NAME]({
  client,
  directory: process.env.WORKTREE,
  worktree: process.env.WORKTREE,
});
if (!hooks || Object.keys(hooks).length === 0) {
  throw new Error("unmarked primary plugin registered no hooks");
}
JS
        )
      fi
      status=$?
      expect_code 0 "$status" "OpenCode $plugin $mode scope: $out"
      [ -z "$out" ] || fail "OpenCode $plugin $mode-scope test printed output: $out"
    done
  done <<'EOF'
fm-primary-sessionstart-nudge.js|FmPrimarySessionstartNudge
fm-primary-turnend-guard.js|FmPrimaryTurnendGuard
fm-primary-watch-arm.js|FmPrimaryWatchArm
EOF
  pass "OpenCode primary plugins other than the watcher-arm seatbelt are active in primary sessions and inert in task workers"
}

install_extension_fixture() { # <fixture>
  local fixture=$1
  mkdir -p "$fixture/.pi" "$fixture/.omp" \
    "$fixture/node_modules/@earendil-works/pi-ai" \
    "$fixture/node_modules/@earendil-works/pi-coding-agent" \
    "$fixture/node_modules/@earendil-works/pi-tui" \
    "$fixture/node_modules/typebox"
  cp -RL "$ROOT/.pi/extensions" "$fixture/.pi/extensions"
  cp -RL "$ROOT/.omp/extensions" "$fixture/.omp/extensions"
  printf '{"type":"module"}\n' > "$fixture/package.json"
  printf '{"name":"@earendil-works/pi-ai","type":"module","exports":"./index.js"}\n' \
    > "$fixture/node_modules/@earendil-works/pi-ai/package.json"
  cat > "$fixture/node_modules/@earendil-works/pi-ai/index.js" <<'JS'
export const clampThinkingLevel = (_model, level) => level;
export const getSupportedThinkingLevels = () => ["low"];
JS
  printf '{"name":"@earendil-works/pi-coding-agent","type":"module","exports":"./index.js"}\n' \
    > "$fixture/node_modules/@earendil-works/pi-coding-agent/package.json"
  cat > "$fixture/node_modules/@earendil-works/pi-coding-agent/index.js" <<'JS'
class Component {
  addChild() {}
  clear() {}
  render() { return []; }
  setBgFn() {}
}
export class AssistantMessageComponent { updateContent() {} }
export class UserMessageComponent { render() { return []; } }
export class InteractiveMode {
  addMessageToChat() {}
  getAllQueuedMessages() { return { steering: [], followUp: [] }; }
  updatePendingMessagesDisplay() {}
  clearAllQueues() { return { steering: [], followUp: [] }; }
  restoreQueuedMessagesToEditor() { return 0; }
}
export class DefaultResourceLoader extends Component {}
export class DynamicBorder extends Component {}
export class ModelRuntime extends Component {}
export class SessionManager extends Component {}
export class ToolExecutionComponent extends Component {}
export const createAgentSession = async () => ({});
const tool = (name) => () => ({
  name,
  parameters: {},
  execute: async () => ({ content: [] }),
  renderCall: () => new Component(),
  renderResult: () => new Component(),
});
export const createBashToolDefinition = tool("bash");
export const createEditToolDefinition = tool("edit");
export const createFindToolDefinition = tool("find");
export const createGrepToolDefinition = tool("grep");
export const createLsToolDefinition = tool("ls");
export const createReadToolDefinition = tool("read");
export const createWriteToolDefinition = tool("write");
export const getAgentDir = () => process.cwd();
export const keyHint = () => "key";
export const getMarkdownTheme = () => ({});
export const VERSION = "0.99.0";
JS
  printf '{"name":"@earendil-works/pi-tui","type":"module","exports":"./index.js"}\n' \
    > "$fixture/node_modules/@earendil-works/pi-tui/package.json"
  cat > "$fixture/node_modules/@earendil-works/pi-tui/index.js" <<'JS'
class Component {
  addChild() {}
  clear() {}
  render() { return []; }
  setBgFn() {}
}
export class Box extends Component {}
export class Container extends Component {}
export class Input extends Component {}
export class SelectList extends Component {}
export class Text extends Component {}
export const fuzzyFilter = (items) => items;
export const getKeybindings = () => ({ matches: () => false });
JS
  printf '{"name":"typebox","type":"module","exports":"./index.js"}\n' \
    > "$fixture/node_modules/typebox/package.json"
  cat > "$fixture/node_modules/typebox/index.js" <<'JS'
export const Type = new Proxy({}, { get: () => (..._args) => ({}) });
JS
}

assert_extension_scope() { # <fixture> <extension>
  local fixture=$1 extension=$2 mode out status
  for mode in primary worker; do
    if [ "$mode" = worker ]; then
      out=$(FM_TASK_ID=task-probe MODE="$mode" EXT="$fixture/$extension" \
        FM_HOME="$fixture/home-worker" node --input-type=module 2>&1 <<'JS'
import { mkdirSync } from "node:fs";
import { pathToFileURL } from "node:url";

mkdirSync(`${process.env.FM_HOME}/state`, { recursive: true });
const mod = await import(`${pathToFileURL(process.env.EXT).href}?scope=${Date.now()}`);
const calls = [];
const pi = {
  events: {
    emit() {},
    on(name) { calls.push(`events:${name}`); },
  },
  getAllTools() { return []; },
  on(name) { calls.push(`on:${name}`); },
  registerCommand(name) { calls.push(`command:${name}`); },
  registerEntryRenderer(name) { calls.push(`renderer:${name}`); },
  registerTool(tool) { calls.push(`tool:${tool?.name ?? "unknown"}`); },
  sendMessage() {},
  sendUserMessage() {},
};

await mod.default(pi);
if (process.env.MODE === "worker" && calls.length !== 0) {
  throw new Error(`task worker extension registered: ${calls.join(",")}`);
}
JS
      )
    else
      out=$(env -u FM_TASK_ID MODE="$mode" EXT="$fixture/$extension" \
        FM_HOME="$fixture/home-primary" node --input-type=module 2>&1 <<'JS'
import { mkdirSync } from "node:fs";
import { pathToFileURL } from "node:url";

mkdirSync(`${process.env.FM_HOME}/state`, { recursive: true });
const mod = await import(`${pathToFileURL(process.env.EXT).href}?scope=${Date.now()}`);
const calls = [];
const pi = {
  events: {
    emit() {},
    on(name) { calls.push(`events:${name}`); },
  },
  getAllTools() { return []; },
  on(name) { calls.push(`on:${name}`); },
  registerCommand(name) { calls.push(`command:${name}`); },
  registerEntryRenderer(name) { calls.push(`renderer:${name}`); },
  registerTool(tool) { calls.push(`tool:${tool?.name ?? "unknown"}`); },
  sendMessage() {},
  sendUserMessage() {},
};

await mod.default(pi);
if (calls.length === 0) throw new Error("unmarked primary extension registered nothing");
JS
      )
    fi
    status=$?
    expect_code 0 "$status" "$extension $mode scope: $out"
    [ -z "$out" ] || fail "$extension $mode-scope test printed output: $out"
  done
}

test_pi_extension_scope() {
  local fixture extension
  fixture="$TMP_ROOT/extensions"
  install_extension_fixture "$fixture"
  for extension in \
    .pi/extensions/fm-branch-supervision.ts \
    .pi/extensions/fm-calm.ts \
    .pi/extensions/fm-primary-pi-watch.ts; do
    assert_extension_scope "$fixture" "$extension"
  done
  pass "Pi primary extensions other than the watcher-arm seatbelt host are active in primary sessions and inert in task workers"
}

# The watcher-arm seatbelt (bin/fm-arm-pretool-check.sh) stays active in task
# workers, so its hosts must not gain the whole-plugin stand-down.
test_seatbelt_hosts_stay_registered_for_task_workers() {
  local host
  for host in .opencode/plugins/fm-primary-pretool-check.js .pi/extensions/fm-primary-turnend-guard.ts \
    .omp/extensions/fm-primary-turnend-guard.ts; do
    assert_grep 'fm-arm-pretool-check' "$ROOT/$host" "$host no longer hosts the watcher-arm seatbelt"
    assert_no_grep 'if (process.env.FM_TASK_ID) return' "$ROOT/$host" "$host stands down wholesale for task workers"
  done
  pass "the watcher-arm seatbelt hosts stay registered for task workers"
}

test_opencode_plugin_scope
test_pi_extension_scope
test_seatbelt_hosts_stay_registered_for_task_workers
