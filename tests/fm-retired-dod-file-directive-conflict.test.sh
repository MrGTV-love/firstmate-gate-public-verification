#!/usr/bin/env bash
# Retirement test for dod-file-directive-conflict: DoD file lines are inert text
# once a brief names its criteria on a contract= line, so two that disagree no
# longer hold a dispatch. The contract check that replaces it still refuses two
# contract= lines that name different contracts.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-retired-dod-file)
trap fm_test_cleanup EXIT

for kind in ship scout; do
  out=$(fm_test_spawn_contract_case "$TMP_ROOT/pass" "$kind" "dodfile-$kind" \
    "DoD file: $TMP_ROOT/criteria-a.md" "DoD file: $TMP_ROOT/criteria-b.md") \
    || fail "a $kind brief with two disagreeing DoD file lines did not spawn: $out"
  assert_contains "$out" "spawned dodfile-$kind" "$kind dispatcher did not finish launch"
  pass "$kind dispatch ignores disagreeing DoD file lines"

  out=$(fm_test_spawn_contract_case "$TMP_ROOT/block" "$kind" "two-$kind" "contract=$TMP_ROOT/other-contract.md") \
    && fail "a $kind naming two contracts spawned: $out"
  assert_contains "$out" "conflicting contract= lines" "the $kind refusal does not name the conflicting contracts"
  [ ! -e "$TMP_ROOT/block/$kind/home/state/two-$kind.meta" ] || fail "a refused $kind left a task record"
  pass "$kind dispatch refuses two contract= lines naming different contracts"
done
