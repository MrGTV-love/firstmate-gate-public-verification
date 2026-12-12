#!/usr/bin/env bash
# Retirement test for spawn-brief-dod-placeholders: the inline Definition of
# Done scaffold tokens it refused are inert text once a brief names an adopted
# task contract, so a brief that still carries them dispatches. The contract
# check that replaces it still refuses a contract whose review has not exited.
set -u
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"
TMP_ROOT=$(fm_test_tmproot fm-retired-dod-tokens)
trap fm_test_cleanup EXIT

pending_exit() {
  sed 's/^- Exit and basis: .*/- Exit and basis: pending/' "$1" > "$1.new" && mv "$1.new" "$1"
}

for kind in ship scout; do
  out=$(fm_test_spawn_contract_case "$TMP_ROOT/pass" "$kind" "tokens-$kind" \
    'Capability in plain words: {DOD_CAPABILITY}' '{DOD_MANDATORY_ITEMS}' '{DOD_HONESTY_RULE}') \
    || fail "a $kind brief carrying old Definition of Done tokens did not spawn: $out"
  assert_contains "$out" "spawned tokens-$kind" "$kind dispatcher did not finish launch"
  pass "$kind dispatch ignores old inline Definition of Done tokens"

  out=$(FM_TEST_CONTRACT_EDIT=pending_exit fm_test_spawn_contract_case "$TMP_ROOT/block" "$kind" "pending-$kind") \
    && fail "a $kind whose contract review is pending spawned: $out"
  assert_contains "$out" "its Exit is pending" "the $kind refusal does not name the pending Exit"
  [ ! -e "$TMP_ROOT/block/$kind/home/state/pending-$kind.meta" ] || fail "a refused $kind left a task record"
  pass "$kind dispatch refuses a contract whose review is still pending"
done
