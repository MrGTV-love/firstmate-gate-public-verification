#!/usr/bin/env bash
# Strict no-emit contract check for the tracked Firstmate Pi extensions.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=tests/fm-pi-resolve-helpers.sh
. "$ROOT/tests/fm-pi-resolve-helpers.sh"

IN_CI=0
if [ "${CI:-}" = true ] || [ "${GITHUB_ACTIONS:-}" = true ]; then
  IN_CI=1
fi

command -v node >/dev/null 2>&1 || {
  if [ "$IN_CI" -eq 1 ]; then
    echo "not ok - Pi extension typecheck prerequisite not found: node" >&2
    exit 1
  fi
  echo "skip: Pi extension typecheck prerequisite not found: node"
  exit 0
}

# Resolve tsc: explicit FM_TSC_BIN fails closed (never falls back to PATH);
# in CI an unset FM_TSC_BIN fails rather than using ambient tsc or skipping.
if [ -n "${FM_TSC_BIN:-}" ]; then
  if [ ! -f "$FM_TSC_BIN" ] || [ ! -x "$FM_TSC_BIN" ]; then
    echo "not ok - Pi extension typecheck prerequisite not found: FM_TSC_BIN is not executable: $FM_TSC_BIN" >&2
    exit 1
  fi
  TSC_BIN="$FM_TSC_BIN"
elif [ "$IN_CI" -eq 1 ]; then
  echo "not ok - Pi extension typecheck prerequisite not found: FM_TSC_BIN is unset in CI" >&2
  exit 1
else
  TSC_BIN=$(command -v tsc 2>/dev/null || true)
  if [ -z "$TSC_BIN" ]; then
    echo "skip: Pi extension typecheck prerequisite not found: tsc"
    exit 0
  fi
fi

# Resolve installed Pi package: explicit FM_PI_PACKAGE_DIR needs no npm on PATH
# and fails closed if missing.
if [ -n "${FM_PI_PACKAGE_DIR:-}" ]; then
  PI_PACKAGE_DIR="$FM_PI_PACKAGE_DIR"
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "not ok - Pi extension typecheck prerequisite not found: FM_PI_PACKAGE_DIR missing package.json: $PI_PACKAGE_DIR" >&2
    exit 1
  fi
elif [ "$IN_CI" -eq 1 ]; then
  echo "not ok - Pi extension typecheck prerequisite not found: FM_PI_PACKAGE_DIR is unset in CI" >&2
  exit 1
else
  command -v npm >/dev/null 2>&1 || { echo "skip: Pi extension typecheck prerequisite not found: npm"; exit 0; }
  PI_PACKAGE_DIR="$(npm root -g)/@earendil-works/pi-coding-agent"
  if [ ! -f "$PI_PACKAGE_DIR/package.json" ]; then
    echo "skip: Pi extension typecheck prerequisite not found: installed @earendil-works/pi-coding-agent package"
    exit 0
  fi
fi

PI_TUI_DIR=$(fm_pi_resolve_dep_dir "$PI_PACKAGE_DIR" "@earendil-works/pi-tui" 2>/dev/null || true)
PI_AI_DIR=$(fm_pi_resolve_dep_dir "$PI_PACKAGE_DIR" "@earendil-works/pi-ai" 2>/dev/null || true)
TYPEBOX_DIR=$(fm_pi_resolve_dep_dir "$PI_PACKAGE_DIR" "typebox" 2>/dev/null || true)

if [ -n "${FM_TYPES_NODE_DIR:-}" ]; then
  if [ ! -f "$FM_TYPES_NODE_DIR/package.json" ]; then
    echo "not ok - Pi extension typecheck prerequisite not found: FM_TYPES_NODE_DIR missing package.json: $FM_TYPES_NODE_DIR" >&2
    exit 1
  fi
  TYPES_NODE_DIR="$FM_TYPES_NODE_DIR"
else
  TYPES_NODE_DIR=$(fm_pi_resolve_dep_dir "$PI_PACKAGE_DIR" "@types/node" 2>/dev/null || true)
fi

if [ -z "$TYPEBOX_DIR" ] || [ -z "$PI_TUI_DIR" ] || [ -z "$PI_AI_DIR" ] || [ -z "$TYPES_NODE_DIR" ]; then
  echo "not ok - installed Pi package is missing pi-tui, pi-ai, typebox, or Node declarations" >&2
  exit 1
fi

TMP_ROOT=$(mktemp -d "${TMPDIR:-/tmp}/fm-pi-primary-types.XXXXXX")
cleanup() {
  rm -rf "$TMP_ROOT"
}
trap cleanup EXIT

mkdir -p "$TMP_ROOT/lib" "$TMP_ROOT/node_modules/@earendil-works" "$TMP_ROOT/node_modules/@types"
cp "$ROOT/.pi/extensions/fm-branch-supervision.ts" "$TMP_ROOT/fm-branch-supervision.ts"
cp "$ROOT/.pi/extensions/fm-calm.ts" "$TMP_ROOT/fm-calm.ts"
cp "$ROOT/.pi/extensions/fm-primary-pi-watch.ts" "$TMP_ROOT/fm-primary-pi-watch.ts"
cp "$ROOT/.pi/extensions/fm-primary-turnend-guard.ts" "$TMP_ROOT/fm-primary-turnend-guard.ts"
cp "$ROOT/.pi/extensions/lib/fm-branch-dispatch.ts" "$TMP_ROOT/lib/fm-branch-dispatch.ts"
cp "$ROOT/.pi/extensions/lib/fm-native-contract.ts" "$TMP_ROOT/lib/fm-native-contract.ts"
cp "$ROOT/.pi/extensions/lib/fm-async-exec.ts" "$TMP_ROOT/lib/fm-async-exec.ts"
cp "$ROOT/.pi/extensions/lib/fm-branch-model-picker.ts" "$TMP_ROOT/lib/fm-branch-model-picker.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-assistant-layout.ts" "$TMP_ROOT/lib/fm-calm-assistant-layout.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-preservation.ts" "$TMP_ROOT/lib/fm-calm-preservation.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-operational-user-layout.ts" "$TMP_ROOT/lib/fm-calm-operational-user-layout.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-pending-operational-layout.ts" "$TMP_ROOT/lib/fm-calm-pending-operational-layout.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-visibility.ts" "$TMP_ROOT/lib/fm-calm-visibility.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-working-ship.ts" "$TMP_ROOT/lib/fm-calm-working-ship.ts"
cp "$ROOT/.pi/extensions/lib/fm-calm-working-ship-sprite.ts" "$TMP_ROOT/lib/fm-calm-working-ship-sprite.ts"
cp "$ROOT/.pi/extensions/lib/fm-operational-input.ts" "$TMP_ROOT/lib/fm-operational-input.ts"
cp "$ROOT/.pi/extensions/lib/fm-watch-lifecycle.ts" "$TMP_ROOT/lib/fm-watch-lifecycle.ts"
ln -s "$PI_PACKAGE_DIR" "$TMP_ROOT/node_modules/@earendil-works/pi-coding-agent"
ln -s "$PI_TUI_DIR" "$TMP_ROOT/node_modules/@earendil-works/pi-tui"
ln -s "$PI_AI_DIR" "$TMP_ROOT/node_modules/@earendil-works/pi-ai"
ln -s "$TYPEBOX_DIR" "$TMP_ROOT/node_modules/typebox"
ln -s "$TYPES_NODE_DIR" "$TMP_ROOT/node_modules/@types/node"

cat > "$TMP_ROOT/package.json" <<'JSON'
{"type":"module"}
JSON
cat > "$TMP_ROOT/tsconfig.json" <<'JSON'
{
  "compilerOptions": {
    "allowImportingTsExtensions": true,
    "module": "NodeNext",
    "moduleResolution": "NodeNext",
    "noEmit": true,
    "skipLibCheck": true,
    "strict": true,
    "target": "ES2022",
    "types": ["node"]
  },
  "include": ["*.ts", "lib/*.ts"]
}
JSON

"$TSC_BIN" -p "$TMP_ROOT/tsconfig.json" || exit 1
version=$(jq -r '.version' "$PI_PACKAGE_DIR/package.json" 2>/dev/null || printf 'unknown')
printf 'ok - tracked Pi extensions pass strict no-emit typecheck against Pi %s\n' "$version"
