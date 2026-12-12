#!/usr/bin/env node
// Firstmate's bare-shell Backpass caller. Install this entry as `backpass` after
// adopting the reviewed core at data/tools/backpass/node_modules/backpass under
// the installation home (FM_HOME or this caller's home). That home's
// data/tools/backpass/package.json names the repository bound to the approved
// Sol/high application policy in firstmateBackpassRepository.
// firstmateBackpassPolicyHome separately binds the governing model-index home;
// the core/caller installation directory never substitutes for that policy home.
// In that repository only, otherwise-unset roles receive the current Sol release at
// high effort, and every complete role selection must match that current release.
// Elsewhere and in user scope the caller supplies no defaults. All final roles
// require fresh application admission before the core can launch any stage.
// The current release comes from fm-model-index latest, never a release pin.
import fs from "node:fs";
import path from "node:path";
import { fileURLToPath, pathToFileURL } from "node:url";
import { execFile, spawnSync } from "node:child_process";
import { isDeepStrictEqual, promisify } from "node:util";

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..");
const home = process.env.FM_HOME || root;
const prefix = path.join(home, "data/tools/backpass");
const corePath = path.join(prefix, "node_modules/backpass");

function boundDirectory(field) {
  let bound;
  try {
    bound = JSON.parse(fs.readFileSync(path.join(prefix, "package.json"), "utf8"))[field];
  } catch (error) {
    throw new Error(`no readable ${field} binding in ${prefix}/package.json: ${error.message}`);
  }
  if (typeof bound !== "string" || !path.isAbsolute(bound)) {
    throw new Error(`${field} in ${prefix}/package.json must be an absolute directory path`);
  }
  try {
    const directory = fs.realpathSync(bound);
    if (!fs.statSync(directory).isDirectory()) throw new Error("not a directory");
    return directory;
  } catch (error) {
    throw new Error(`${field} in ${prefix}/package.json names no readable directory: ${error.message}`);
  }
}

function inBoundScope(repoRoot, bound) {
  return repoRoot != null && fs.realpathSync(repoRoot) === bound;
}

let policyEnv;
let discovery;
let defaults = {};
function currentModel() {
  policyEnv ??= { ...process.env, FM_HOME: boundDirectory("firstmateBackpassPolicyHome") };
  discovery ??= promisify(execFile)(
    path.join(root, "bin/fm-model-index.sh"),
    ["latest", "omp", "openai-codex/gpt", "sol"],
    { env: policyEnv },
  ).then(({ stdout }) => {
    const model = stdout.trim();
    if (!/^openai-codex\/[^\s]+$/.test(model)) throw new Error("current-model discovery returned no exact subscription model");
    return model;
  });
  return discovery;
}

function admitRoles(roles, env) {
  const result = spawnSync("python3", [path.join(root, "bin/fm-application-roles.py")], {
    input: JSON.stringify({ roles }), encoding: "utf8", env,
  });
  if (result.error) throw new Error(`cannot run application role intake: ${result.error.message}`);
  if (result.status !== 0) {
    throw new Error(result.stderr.trim() || "application role intake failed; repeat intake before launching");
  }
  let admission;
  try {
    admission = JSON.parse(result.stdout);
  } catch {
    throw new Error("invalid application role intake response; check the Firstmate installation");
  }
  if (!isDeepStrictEqual(admission?.roles, roles) || !admission.evidence) {
    throw new Error("application role intake did not confirm all final selections; repeat intake");
  }
  process.stderr.write(result.stdout);
}

try {
  const core = await import(pathToFileURL(path.join(corePath, "src/cli.js")).href);
  if (core.APPLICATION_ROLE_INPUT_VERSION !== 2) {
    throw new Error("the adopted Backpass core does not support validated application role inputs; refusing an older core");
  }
  const args = process.argv.slice(2);
  process.exitCode = await core.main(args, {
    roleDefaults: async ({ roles, repoRoot }) => {
      if (repoRoot == null || !inBoundScope(repoRoot, boundDirectory("firstmateBackpassRepository"))) return {};
      const model = await currentModel();
      defaults = Object.fromEntries(roles.map((role) => [role, { agent: "omp", model, effort: "high" }]));
      return defaults;
    },
    validateRoles: async ({ roles, selections, repoRoot }) => {
      let bound;
      try {
        bound = boundDirectory("firstmateBackpassRepository");
      } catch {
        // No repository binding means no extra Sol constraint, not permission to launch.
      }
      const requiredModel = inBoundScope(repoRoot, bound) ? await currentModel() : null;
      const intent = {};
      for (const role of roles) {
        const { agent, model, effort } = selections[role];
        if (agent !== "omp" || typeof model !== "string" || !model.startsWith("openai-codex/")) {
          throw new Error(`the ${role} role requires --${role}-agent omp and --${role}-model openai-codex/<id>`);
        }
        if (requiredModel && model !== requiredModel) {
          throw new Error(`the ${role} role requires omp/${requiredModel}, the current eligible Sol release`);
        }
        // The core validates supported levels, but also permits omission and implicit fallback.
        if (typeof effort !== "string" || !effort.trim()) {
          throw new Error(`the ${role} role has no explicit effort; pass --${role}-effort <level>`);
        }
        const flag = `--${role}-effort`;
        const overridden = args.some(arg => arg === flag || arg.startsWith(`${flag}=`));
        intent[role] = {
          agent, model, effort,
          reasoning: model.endsWith("-luna") ? "fast" : "powerful",
          effortSource: !overridden && defaults[role]?.effort === effort ? "application" : "explicit",
        };
      }
      admitRoles(intent, requiredModel ? policyEnv : process.env);
    },
  });
} catch (error) {
  console.error(`backpass: ${error.message}`);
  process.exitCode = 1;
}
