#!/usr/bin/env bash
# fm-test-size-guard.sh - report tests/*.test.sh files over the 1,000-line
# target. Advisory only: a size never fails it (owner decision 2026-12-06), so it
# exits 0 whatever the sizes; splitting an oversized file stays a review call.
#
# Usage:
#   bin/fm-test-size-guard.sh [--root <dir>] [--base <git-ref>]
#
# --base limits the report to top-level test files changed between the
# merge-base of <git-ref> and HEAD, so a branch sees only the files it touched;
# without it every top-level test file is checked.
#
# Output: one line per file over the target, then a summary:
#   fm-test-size-guard: advisory: <path>: <n> lines is over the 1000-line target; consider splitting it into focused suites
#   FM_TEST_SIZE_GUARD advisory checked=<n> over=<n> max_lines=1000
#
# Exit: 0 always, except 2 for a usage error or a --base with no merge-base.
set -euo pipefail

ROOT=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
MAX_LINES=1000
BASE=''

usage_error() { printf 'fm-test-size-guard: %s\n' "$*" >&2; exit 2; }

while [ "$#" -gt 0 ]; do
  case "$1" in
    --root|--base)
      [ "$#" -ge 2 ] || usage_error "$1 requires a value"
      if [ "$1" = --root ]; then ROOT=$2; else BASE=$2; fi
      shift 2
      ;;
    -h|--help)
      sed -n '2,/^set -euo pipefail$/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
      exit 0
      ;;
    *) usage_error "unknown argument: $1" ;;
  esac
done

cd "$ROOT" || usage_error "cannot enter root: $ROOT"
if [ -n "$BASE" ]; then
  merge_base=$(git merge-base "$BASE" HEAD 2>/dev/null) || usage_error "no merge-base between '$BASE' and HEAD"
  files=$(git diff --name-only --diff-filter=d "$merge_base" HEAD -- 'tests/*.test.sh')
else
  files=$(find tests -maxdepth 1 -type f -name '*.test.sh' 2>/dev/null | sed 's|^\./||' | sort)
fi

checked=0
over=0
while IFS= read -r rel; do
  case "$rel" in ''|tests/*/*) continue ;; esac
  [ -f "$rel" ] || continue
  checked=$((checked + 1))
  lines=$(awk 'END { print NR }' "$rel")
  if [ "$lines" -gt "$MAX_LINES" ]; then
    over=$((over + 1))
    printf 'fm-test-size-guard: advisory: %s: %s lines is over the %s-line target; consider splitting it into focused suites\n' \
      "$rel" "$lines" "$MAX_LINES"
  fi
done <<<"$files"

printf 'FM_TEST_SIZE_GUARD advisory checked=%s over=%s max_lines=%s\n' "$checked" "$over" "$MAX_LINES"
