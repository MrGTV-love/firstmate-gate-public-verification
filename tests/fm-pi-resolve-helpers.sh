# shellcheck shell=bash
# Shared Pi package and dependency resolution helpers for Pi extension tests.
# Uses Node's createRequire from the installed Pi package.json rather than
# assuming every dependency lives under <pi-package>/node_modules/.

# fm_pi_resolve_dep_dir <pi-package-dir> <package-name>
# Prints the resolved directory containing <package-name>'s package.json, or
# returns 1 if not found.
fm_pi_resolve_dep_dir() {
  local pi_dir=$1 pkg=$2
  node --input-type=module - "$pi_dir" "$pkg" <<'JS'
import { createRequire } from "node:module";
import fs from "node:fs";
import path from "node:path";

const [piDir, pkg] = process.argv.slice(2);
const pkgParts = pkg.split("/");

function hasPkgJson(dir) {
  try {
    const data = JSON.parse(fs.readFileSync(path.join(dir, "package.json"), "utf8"));
    return data && data.name === pkg;
  } catch {
    return false;
  }
}

function walkUpToPkg(startPath) {
  let cur = path.dirname(startPath);
  while (true) {
    if (hasPkgJson(cur)) return cur;
    const parent = path.dirname(cur);
    if (parent === cur) return null;
    cur = parent;
  }
}

const piPkgJson = path.join(piDir, "package.json");
if (fs.existsSync(piPkgJson)) {
  const req = createRequire(piPkgJson);
  for (const specifier of [`${pkg}/package.json`, pkg]) {
    try {
      const resolved = req.resolve(specifier);
      const dir = specifier.endsWith("/package.json")
        ? path.dirname(resolved)
        : walkUpToPkg(resolved);
      if (dir && hasPkgJson(dir)) {
        process.stdout.write(`${dir}\n`);
        process.exit(0);
      }
    } catch {
      // Try next resolution strategy.
    }
  }
}

const candidates = [
  path.join(piDir, "node_modules", ...pkgParts),
  path.resolve(piDir, "..", "..", ...pkgParts),
  path.resolve(piDir, "..", ...pkgParts),
];
for (const dir of candidates) {
  if (hasPkgJson(dir)) {
    process.stdout.write(`${dir}\n`);
    process.exit(0);
  }
}

process.exit(1);
JS
}

# fm_pi_link_deps <pi-package-dir> <node-modules-dir> <dep>...
# Resolves each dependency from <pi-package-dir> and symlinks it into
# <node-modules-dir>. Prints an error and returns 1 if any dependency is absent.
fm_pi_link_deps() {
  local pi_dir=$1 nm_dir=$2 dep dep_dir
  shift 2
  for dep in "$@"; do
    dep_dir=$(fm_pi_resolve_dep_dir "$pi_dir" "$dep") || {
      printf 'could not resolve %s from %s\n' "$dep" "$pi_dir" >&2
      return 1
    }
    mkdir -p "$nm_dir/$(dirname "$dep")"
    ln -s "$dep_dir" "$nm_dir/$dep"
  done
}
