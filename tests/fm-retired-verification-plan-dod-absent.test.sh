#!/usr/bin/env bash
# Retirement test for verification-plan-dod-absent: no verification plan is
# built, so a no-mistakes ship whose task section holds no inline criteria
# dispatches on its adopted contract alone. The contract check that replaces it
# still refuses a brief that names no contract.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-retired-plan-absent)
trap fm_test_cleanup EXIT

drop_contract_line() {
  local brief
  brief="$(dirname "$1")/brief.md"
  grep -v '^contract=' "$brief" > "$brief.new" && mv "$brief.new" "$brief"
}

home="$TMP_ROOT/pass/ship/home"
out=$(fm_test_spawn_contract_case "$TMP_ROOT/pass" ship bare-ship) \
  || fail "a no-mistakes ship with no inline criteria did not spawn: $out"
assert_contains "$(cat "$home/data/bare-ship/launch-brief.md")" "contract=$home/data/bare-ship/contract.md" \
  "the ship launch brief does not carry its adopted contract"
pass "a no-mistakes ship with no inline criteria dispatches on its contract"

for kind in ship scout; do
  out=$(FM_TEST_CONTRACT_EDIT=drop_contract_line fm_test_spawn_contract_case "$TMP_ROOT/block" "$kind" "nocontract-$kind") \
    && fail "a $kind naming no contract spawned: $out"
  assert_contains "$out" "names no contract=<absolute path>" "the $kind refusal does not name the missing contract"
  [ ! -e "$TMP_ROOT/block/$kind/home/state/nocontract-$kind.meta" ] || fail "a refused $kind left a task record"
  pass "$kind dispatch refuses a brief that names no contract"
done
