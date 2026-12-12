#!/usr/bin/env bash
# Retirement test for verification-plan-dod-shape: no verification plan is built
# from inline criteria any more, so a no-mistakes ship whose brief still carries
# a malformed inline item dispatches and hands its run the adopted contract as
# intent. The contract check that replaces it still refuses an untiered
# criterion in the contract itself.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-retired-plan-shape)
trap fm_test_cleanup EXIT

untier_c2() {
  sed 's/^- \*\*C2\*\* \(.*\) \*(mandatory)\*$/- **C2** \1/' "$1" > "$1.new" && mv "$1.new" "$1"
}

home="$TMP_ROOT/pass/ship/home"
out=$(fm_test_spawn_contract_case "$TMP_ROOT/pass" ship shape-ship '### Mandatory items' 'M1. Source: the task text.') \
  || fail "a no-mistakes ship with a malformed inline item did not spawn: $out"
assert_contains "$(cat "$home/data/shape-ship/launch-brief.md")" "contract=$home/data/shape-ship/contract.md" \
  "the ship launch brief does not carry its adopted contract"
pass "a no-mistakes ship with a malformed inline item dispatches with its contract as intent"

for kind in ship scout; do
  out=$(FM_TEST_CONTRACT_EDIT=untier_c2 fm_test_spawn_contract_case "$TMP_ROOT/block" "$kind" "untiered-$kind") \
    && fail "a $kind with an untiered criterion spawned: $out"
  assert_contains "$out" "criterion C2 has no tier" "the $kind refusal does not name the untiered criterion"
  [ ! -e "$TMP_ROOT/block/$kind/home/state/untiered-$kind.meta" ] || fail "a refused $kind left a task record"
  pass "$kind dispatch refuses a contract criterion without a tier"
done
