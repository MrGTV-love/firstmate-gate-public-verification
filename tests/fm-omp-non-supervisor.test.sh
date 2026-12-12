#!/usr/bin/env bash
# tests/fm-omp-non-supervisor.test.sh - non-supervisor isolation for .omp primary extensions.
set -u

# shellcheck source=tests/fm-omp-harness-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-omp-harness-helpers.sh"

test_turnend_guard_extension_publishes_nothing_for_a_non_supervisor() {
  local repo home out status
  repo="$TMP_ROOT/guard-nonsup/repo"
  home="$TMP_ROOT/guard-nonsup/home"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state"
  out=$(env -u FM_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL \
    FM_NON_SUPERVISOR=1 FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    EXT="$repo/.omp/extensions/fm-primary-turnend-guard.ts" \
    node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { readdirSync } from "node:fs";
const handlers = new Map();
const pi = { on(e, h) { handlers.set(e, [...(handlers.get(e) ?? []), h]); }, sendMessage() {} };
(await import(pathToFileURL(process.env.EXT).href)).default(pi);
const ctx = { model: { provider: "deepseek", id: "deepseek-v4-pro" }, sessionManager: { getSessionId: () => "s1" } };
for (const name of ["session_start", "before_agent_start", "agent_start", "agent_end"]) {
  for (const handler of handlers.get(name) ?? []) {
    const result = await handler({ type: name }, ctx);
    if (result?.message) throw new Error(`a non-supervisor received a session-start message: ${JSON.stringify(result)}`);
  }
}
const written = readdirSync(`${process.env.FM_HOME}/state`);
if (written.length) throw new Error(`a non-supervisor wrote home state: ${written.join(",")}`);
EOF
  )
  status=$?
  expect_code 0 "$status" "omp non-supervisor guard extension: $out"
  [ -z "$out" ] || fail "omp non-supervisor guard extension test printed output: $out"
  pass ".omp turn-end guard: a non-supervisor session publishes no home state and gets no digest"
}

test_watch_extension_keeps_a_non_supervisor_secondmate_proof() {
  local repo home parent out status
  repo="$TMP_ROOT/watch-nonsup/repo"; home="$TMP_ROOT/watch-nonsup/home"
  parent="$TMP_ROOT/watch-nonsup/parent"
  install_omp_extension_fixture "$repo"
  mkdir -p "$home/state" "$parent/state"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$parent" > "$home/.fm-secondmate-parent"
  printf 'sm\n' > "$home/.fm-secondmate-home"
  printf 'spawn_gen=secondmate-gen\n' > "$parent/state/sm.meta"
  cat > "$TMP_ROOT/watch-nonsup/load.mjs" <<'EOF'
import { pathToFileURL } from "node:url";
import { writeFileSync } from "node:fs";
writeFileSync(process.env.SESSION, "{}\n");
const handlers = new Map();
const sessionManager = { getSessionFile: () => process.env.SESSION };
const registry = { list: () => [{ kind: "main", session: { sessionManager, waitForSessionTransition: () => Promise.resolve() } }] };
const refuse = () => { throw new Error("a non-supervisor registered a watcher surface"); };
const pi = {
  on(e, h) { handlers.set(e, [...(handlers.get(e) ?? []), h]); },
  registerCommand: refuse, registerTool: refuse,
  pi: { AgentRegistry: { global: () => registry } },
};
(await import(pathToFileURL(process.env.EXT).href)).default(pi);
for (const handler of handlers.get("session_start") ?? []) await handler({ type: "session_start" }, { sessionManager });
EOF
  out=$(env -u FM_SUPERVISOR -u CLAUDE_BG_SESSION_CREDENTIAL -u FM_TASK_ID \
    FM_NON_SUPERVISOR=1 FM_HOME="$home" FM_ROOT_OVERRIDE="$repo" FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" FM_DATA_OVERRIDE="$home/data" FM_SPAWN_GEN=secondmate-gen \
    EXT="$repo/.omp/extensions/fm-primary-omp-watch.ts" SESSION="$TMP_ROOT/watch-nonsup/session.jsonl" \
    LOAD="$TMP_ROOT/watch-nonsup/load.mjs" PROOF="$parent/state/sm.omp-session.json" \
    node --input-type=module 2>&1 <<'EOF'
import { pathToFileURL } from "node:url";
import { spawnSync } from "node:child_process";
import { readdirSync, readFileSync } from "node:fs";
await import(pathToFileURL(process.env.LOAD).href);
const proof = readFileSync(process.env.PROOF, "utf8");
if (JSON.parse(proof).pid !== process.pid) throw new Error(`proof does not name this session: ${proof}`);
const child = spawnSync(process.execPath, [process.env.LOAD], { encoding: "utf8", env: { ...process.env, SESSION: `${process.env.SESSION}.child` } });
if (child.status !== 0) throw new Error(`descendant failed: ${child.stderr}`);
if (readFileSync(process.env.PROOF, "utf8") !== proof) throw new Error("a descendant rewrote the proof");
const written = readdirSync(`${process.env.FM_HOME}/state`);
if (written.length) throw new Error(`a non-supervisor wrote home state: ${written.join(",")}`);
process.exit(0);
EOF
  )
  status=$?
  expect_code 0 "$status" "omp non-supervisor secondmate watch extension: $out"
  pass ".omp watch: a non-supervisor secondmate publishes its task-session proof without arming"
}

fm_test_run_cases \
  test_turnend_guard_extension_publishes_nothing_for_a_non_supervisor \
  test_watch_extension_keeps_a_non_supervisor_secondmate_proof \
  -- "$@"
