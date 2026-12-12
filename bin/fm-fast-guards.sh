#!/usr/bin/env bash
# fm-fast-guards.sh - single canonical fast CI guards entrypoint shared by
# local git pre-push hooks (bin/fm-prepush-hook.sh), bin/fm-prepush-check.sh,
# repair-lane merge checks, and CI's test-coverage job.
#
# Usage:
#   bin/fm-fast-guards.sh [--base <git-ref>] [--root <dir>] [--ci] [--skip-lint] [-h|--help]
#
# Checks (every check runs even after an earlier one fails so one pass reports
# every violation):
#   coverage      bin/fm-test-run.sh --check-coverage
#   partitions    env -u FM_TEST_ONLY bash tests/fm-test-run-splits.test.sh <partition cases>
#   pr-guards     bin/fm-pr-guards.sh --base <base>
#   doc-audience  bin/fm-doc-audience-check.sh
#   lint-changed  bin/fm-lint.sh --fast <changed-shell-files> and workflow lint
#                 (skipped with --ci or --skip-lint; CI runs its own lint jobs)
#   --ci          Fail closed unless every required fast-guard script exists and
#                 is executable inside --root (no silent skips in CI/plan-policy).
#
# Output:
#   FAST_GUARD <check> rc=<n>
#   FAST_GUARDS_SUMMARY checks=<n> failed=<n> base=<merge-base>
#
# Exit: 0 all checks passed; 1 one or more checks failed; 2 usage or base error.
set -u

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd -P)"
ROOT="$(cd "$SCRIPT_DIR/.." && pwd -P)"

usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; }
die_usage() { echo "fm-fast-guards: $*" >&2; exit 2; }

base_ref=''
ci_mode=0
skip_lint=0

while [ $# -gt 0 ]; do
  case "$1" in
    --base) [ $# -ge 2 ] || die_usage "--base needs a git ref"; base_ref=$2; shift 2 ;;
    --root) [ $# -ge 2 ] || die_usage "--root needs a directory"; ROOT=$2; shift 2 ;;
    --ci) ci_mode=1; shift ;;
    --skip-lint) skip_lint=1; shift ;;
    -h|--help) usage; exit 0 ;;
    *) die_usage "unknown argument '$1'" ;;
  esac
done

[ -d "$ROOT" ] || die_usage "root directory does not exist: $ROOT"
ROOT=$(cd "$ROOT" && pwd -P)

if [ -z "$base_ref" ]; then
  for candidate in origin/main main; do
    if git -C "$ROOT" rev-parse --verify -q "$candidate^{commit}" >/dev/null 2>&1; then
      base_ref=$candidate
      break
    fi
  done
  [ -n "$base_ref" ] || die_usage "neither origin/main nor main resolves in $ROOT; pass --base <git-ref>"
fi

merge_base=$(git -C "$ROOT" merge-base "$base_ref" HEAD 2>/dev/null) \
  || die_usage "no merge-base between '$base_ref' and HEAD in $ROOT; pass --base <git-ref>"

checks=0
failed=0
run_check() {  # <name> <command...>
  local name=$1 rc=0
  shift
  (cd "$ROOT" && "$@") || rc=$?
  checks=$((checks + 1))
  [ "$rc" -eq 0 ] || failed=$((failed + 1))
  printf 'FAST_GUARD %s rc=%s\n' "$name" "$rc"
}

if [ "$ci_mode" -eq 1 ]; then
  missing_ci_deps=""
  if [ ! -f "$ROOT/bin/fm-pr-guards.sh" ] || [ ! -x "$ROOT/bin/fm-pr-guards.sh" ]; then
    missing_ci_deps="bin/fm-pr-guards.sh"
  fi
  if [ -f "$ROOT/ci/pr-gate.py" ] || [ -f "$ROOT/bin/fm-test-run.sh" ] \
    || [ -f "$ROOT/tests/fm-test-run-helpers.sh" ] || [ -f "$ROOT/bin/fm-doc-audience-check.sh" ]; then
    for dep in \
      bin/fm-test-run.sh \
      bin/fm-doc-audience-check.sh \
      bin/fm-test-size-guard.sh \
      bin/fm-guard-refcheck.sh \
      bin/fm-sweep-config-lint.py \
      bin/fm-defaults-lint.py \
      bin/fm-correct-lint.py \
      bin/fm-guard-lint.sh \
      tests/fm-test-run-splits.test.sh
    do
      if [ ! -f "$ROOT/$dep" ] || [ ! -x "$ROOT/$dep" ]; then
        missing_ci_deps="${missing_ci_deps:+$missing_ci_deps }$dep"
      fi
    done
  fi
  if [ -n "$missing_ci_deps" ]; then
    checks=$((checks + 1))
    failed=$((failed + 1))
    printf 'fm-fast-guards: --ci requires executable guard dependencies: %s\n' "$missing_ci_deps" >&2
    printf 'FAST_GUARD ci-deps rc=1\n'
  fi
fi

if [ -x "$ROOT/bin/fm-test-run.sh" ]; then
  run_check coverage bash "$ROOT/bin/fm-test-run.sh" --check-coverage
fi

if [ -x "$ROOT/bin/fm-pr-guards.sh" ]; then
  run_check pr-guards bash "$ROOT/bin/fm-pr-guards.sh" --base "$base_ref"
elif [ "$ci_mode" -eq 0 ] && [ -x "$SCRIPT_DIR/fm-pr-guards.sh" ]; then
  # Older branch without fm-pr-guards.sh: run individual guards against $ROOT.
  if [ -x "$ROOT/bin/fm-test-size-guard.sh" ]; then
    run_check pr-size bash "$ROOT/bin/fm-test-size-guard.sh" --root "$ROOT"
  fi
  if [ -x "$ROOT/bin/fm-guard-refcheck.sh" ]; then
    run_check pr-refcheck bash "$ROOT/bin/fm-guard-refcheck.sh" --root "$ROOT"
  fi
  if [ -x "$ROOT/bin/fm-guard-lint.sh" ]; then
    run_check pr-touched bash "$ROOT/bin/fm-guard-lint.sh" --root "$ROOT" --mode new-or-touched --base "$merge_base"
  fi
fi

if [ -x "$ROOT/bin/fm-doc-audience-check.sh" ]; then
  run_check doc-audience bash "$ROOT/bin/fm-doc-audience-check.sh" --root "$ROOT"
fi

run_partition_checks() {
  local splits="$ROOT/tests/fm-test-run-splits.test.sh"
  if [ ! -f "$splits" ]; then
    if [ -f "$ROOT/bin/fm-test-run.sh" ] || [ -f "$ROOT/tests/fm-test-run-helpers.sh" ]; then
      checks=$((checks + 1))
      failed=$((failed + 1))
      printf 'fm-fast-guards: missing split-suite partition test %s\n' "$splits" >&2
      printf 'FAST_GUARD partitions rc=1\n'
    fi
    return 0
  fi
  run_check partitions env -u FM_TEST_ONLY bash "$splits" \
    test_teardown_groups_register_each_case_once \
    test_control_relaunch_groups_partition_one_inventory \
    test_watch_triage_waits_groups_partition_one_inventory \
    test_pr_merge_groups_partition_one_inventory \
    test_fm_lint_groups_partition_one_inventory
}

run_partition_checks

if [ "$ci_mode" -eq 0 ] && [ "$skip_lint" -eq 0 ] && [ -x "$ROOT/bin/fm-lint.sh" ]; then
  changed_shell=()
  while IFS= read -r rel; do
    [ -n "$rel" ] || continue
    [ -f "$ROOT/$rel" ] || continue
    changed_shell+=("$rel")
  done < <(
    {
      git -C "$ROOT" diff --name-only --diff-filter=ACMR "$merge_base" HEAD -- 'bin/*.sh' 'bin/backends/*.sh' 'tests/*.sh' 2>/dev/null || true
      git -C "$ROOT" diff --name-only --diff-filter=ACMR -- 'bin/*.sh' 'bin/backends/*.sh' 'tests/*.sh' 2>/dev/null || true
      git -C "$ROOT" ls-files --others --exclude-standard -- 'bin/*.sh' 'bin/backends/*.sh' 'tests/*.sh' 2>/dev/null || true
    } | sort -u
  )
  if [ "${#changed_shell[@]}" -gt 0 ]; then
    run_check lint-changed bash "$ROOT/bin/fm-lint.sh" --fast "${changed_shell[@]}"
  fi
  changed_wf=$(
    {
      git -C "$ROOT" diff --name-only "$merge_base" HEAD -- '.github/workflows/*' 2>/dev/null || true
      git -C "$ROOT" diff --name-only -- '.github/workflows/*' 2>/dev/null || true
      git -C "$ROOT" ls-files --others --exclude-standard -- '.github/workflows/*' 2>/dev/null || true
    } | head -n 1
  )
  if [ -n "$changed_wf" ] && [ -x "$ROOT/bin/fm-lint-workflows.sh" ]; then
    run_check lint-workflows bash "$ROOT/bin/fm-lint-workflows.sh"
  fi
fi

printf 'FAST_GUARDS_SUMMARY checks=%s failed=%s base=%s\n' "$checks" "$failed" "$merge_base"
[ "$failed" -eq 0 ]
