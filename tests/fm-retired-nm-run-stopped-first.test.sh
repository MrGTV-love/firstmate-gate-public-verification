#!/usr/bin/env bash
# Retirement test for nm-run-stopped-first: --mode no-mistakes and
# bin/fm-nm-run-lib.sh are retired, so bin/fm-teardown.sh no longer aborts or
# refuses on parked no-mistakes runs, and ship dispatch refuses --mode no-mistakes.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

[ ! -e "$ROOT/bin/fm-nm-run-lib.sh" ] || fail "bin/fm-nm-run-lib.sh must be removed"
[ ! -e "$ROOT/bin/fm-pipeline-spend.sh" ] || fail "bin/fm-pipeline-spend.sh must be removed"
pass "retired no-mistakes run-lib and pipeline-spend scripts are absent"

TMP_ROOT=$(fm_test_tmproot fm-retired-nm-run)
trap fm_test_cleanup EXIT
FM_HOME="$TMP_ROOT/home" "$ROOT/bin/fm-brief.sh" t1 proj --mode no-mistakes >/dev/null \
  || fail "fm-brief.sh failed to collapse legacy --mode no-mistakes to direct-PR"
assert_grep "Delivery contract: mode=direct-PR" "$TMP_ROOT/home/data/t1/brief.md" \
  "legacy --mode no-mistakes must collapse to Delivery contract: mode=direct-PR"
pass "fm-brief.sh collapses legacy --mode no-mistakes to direct-PR"
