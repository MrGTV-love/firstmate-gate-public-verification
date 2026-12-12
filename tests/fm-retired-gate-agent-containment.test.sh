#!/usr/bin/env bash
# Retirement test for gate-agent-containment: no-mistakes pipeline mode and
# bin/fm-gate-refuse-lib.sh are retired, so NO_MISTAKES_GATE no longer gates
# fleet lifecycle entrypoints while bin/fm-lab-home.sh retains its lab marker.
set -u
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-retired-gate-agent)
trap fm_test_cleanup EXIT

[ ! -e "$ROOT/bin/fm-gate-refuse-lib.sh" ] || fail "bin/fm-gate-refuse-lib.sh must be removed"
[ ! -e "$ROOT/.no-mistakes.yaml" ] || fail ".no-mistakes.yaml must be removed"
pass "retired gate-agent-containment library and .no-mistakes.yaml are absent"

lab=$("$ROOT/bin/fm-lab-home.sh" create "$TMP_ROOT/lab") || fail "fm-lab-home.sh create failed"
[ "$(sed -n '1p' "$lab/.fm-lab-home" 2>/dev/null || true)" = "fm-lab-home v1" ] \
  || fail "fm-lab-home.sh did not stamp the lab marker"
pass "bin/fm-lab-home.sh still creates marked disposable lab homes"
