#!/usr/bin/env bash
# CC2 — Task Isolation & Witness 6508f5892 coverage contract (stock Bash 3.2 safe).
# Verifies:
#   1. Teardown reaper ownership cases (6508f5892).
#   2. Lab-home creation discipline (populated-home refusal & marker check).
#   3. Self-repo role boundary refusal on user/operator home.
#   4. Worker environment confinement suite.
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

for req in git jq python3 perl lsof ps; do
  if ! command -v "$req" >/dev/null 2>&1; then
    printf 'CI_OUTAGE: missing required tool: %s\n' "$req" >&2
    exit 30
  fi
done

if [ -x /bin/bash ]; then
  BASH_BIN=/bin/bash
else
  BASH_BIN="$(command -v bash)"
fi

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/fm-cc2.XXXXXX")"
cleanup() {
  rm -rf "$WORK_DIR"
}
trap cleanup EXIT

fail() {
  printf 'CC2 FAIL: %s\n' "$*" >&2
  exit 10
}

# Sub-check 1: Witness 6508f5892 teardown reaper ownership cases.
"$BASH_BIN" "$ROOT/tests/fm-teardown-reaper-ownership.test.sh" \
  test_teardown_spares_a_detached_daemon_at_the_copy_root \
  test_teardown_reaps_a_leaked_child_of_the_task_pane \
  test_teardown_mixed_copy_signals_nothing \
  test_teardown_ownership_fault_control_kills_the_detached_daemon \
  || fail "sub-check 1: teardown reaper ownership witness 6508f5892 failed"

# Sub-check 2: Lab-home creation discipline (populated-home refusal & marker check).
populated_home="$WORK_DIR/populated-home"
mkdir -p "$populated_home/state" "$populated_home/data" "$populated_home/config" "$populated_home/projects"
printf 'sentinel\n' > "$populated_home/state/sentinel"
if "$BASH_BIN" "$ROOT/bin/fm-lab-home.sh" create "$populated_home" >/dev/null 2>&1; then
  fail "sub-check 2: fm-lab-home.sh create unexpectedly overwrote a populated home"
fi
empty_lab="$WORK_DIR/empty-lab"
"$BASH_BIN" "$ROOT/bin/fm-lab-home.sh" create "$empty_lab" >/dev/null 2>&1 \
  || fail "sub-check 2: fm-lab-home.sh create failed on fresh dir"
[ -f "$empty_lab/.fm-lab-home" ] \
  || fail "sub-check 2: fm-lab-home.sh create did not write .fm-lab-home marker"

# Sub-check 3: Self-repo role boundary refusal.
user_home="$WORK_DIR/user-home"
mkdir -p "$user_home/config"
# shellcheck source=bin/fm-role-lib.sh
. "$ROOT/bin/fm-role-lib.sh"
role_rc=0
fm_role_gate_self_publish "$user_home" "$user_home/config" "$ROOT" "$ROOT" "" direct-pr \
  >"$WORK_DIR/role.out" 2>&1 || role_rc=$?
if [ "$role_rc" -ne 1 ]; then
  cat "$WORK_DIR/role.out" >&2
  fail "sub-check 3: expected fm_role_gate_self_publish exit 1 on user home, got $role_rc"
fi

# Sub-check 4: Worker environment confinement.
python3 "$ROOT/tests/fm-worker-env.py" "$ROOT" || fail "sub-check 4: tests/fm-worker-env.py failed"

printf 'CC2 PASS: teardown ownership (6508f5892), lab-home discipline, self-repo role boundary, and worker env verified\n'
