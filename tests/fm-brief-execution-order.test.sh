#!/usr/bin/env bash
# Behavior tests for the shared worker anti-drift execution-order rules in
# bin/fm-brief.sh across ship and scout scaffolds.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

TMP_ROOT=$(fm_test_tmproot fm-brief-execution-order)

RULE_11='11. Tracer bullet first: complete the core deliverable and verify one end-to-end case before adding multi-case harnesses, extra review passes, or auxiliary tooling.'
RULE_12='12. Reset the plan on a steering redirect rather than patching rules onto superseded steps.'

rules_section_of() {
  local file=$1
  awk '
    /^# Rules$/ { in_rules = 1; next }
    in_rules && /^# / { exit }
    in_rules { print }
  ' "$file"
}

test_ship_and_scout_briefs_emit_execution_order_rules() {
  local home id mode brief rules_body em_dash
  home="$TMP_ROOT/home"
  mkdir -p "$home/data"
  em_dash=$(printf '\xe2\x80\x94')

  for mode in no-mistakes direct-PR local-only; do
    id="exec-order-ship-$mode"
    FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" demo-repo --mode "$mode" >/dev/null \
      || fail "fm-brief.sh failed for ship mode=$mode"
    brief="$home/data/$id/brief.md"
    rules_body=$(rules_section_of "$brief")
    assert_contains "$rules_body" "10. Mark every Docker object you start with your task id" \
      "ship ($mode) lost rule 10 before execution-order rules"
    assert_contains "$rules_body" "$RULE_11" \
      "ship ($mode) # Rules missing rule 11 tracer-bullet execution order"
    assert_contains "$rules_body" "$RULE_12" \
      "ship ($mode) # Rules missing rule 12 steering-reset anti-drift rule"
    assert_not_contains "$(cat "$brief")" "$em_dash" \
      "ship ($mode) brief must use plain ASCII hyphens only"
  done

  id="exec-order-scout"
  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" "$id" demo-repo --scout >/dev/null \
    || fail "fm-brief.sh failed for --scout"
  brief="$home/data/$id/brief.md"
  rules_body=$(rules_section_of "$brief")
  assert_contains "$rules_body" "10. Mark every Docker object you start with your task id" \
    "scout lost rule 10 before execution-order rules"
  assert_contains "$rules_body" "$RULE_11" \
    "scout # Rules missing rule 11 tracer-bullet execution order"
  assert_contains "$rules_body" "$RULE_12" \
    "scout # Rules missing rule 12 steering-reset anti-drift rule"
  assert_not_contains "$(cat "$brief")" "$em_dash" \
    "scout brief must use plain ASCII hyphens only"

  FM_HOME="$home" FM_SECONDMATE_CHARTER="domain charter" \
    "$ROOT/bin/fm-brief.sh" exec-order-sm --secondmate --no-projects >/dev/null \
    || fail "fm-brief.sh failed for --secondmate"
  assert_no_grep "11\\. Tracer bullet first:" "$home/data/exec-order-sm/brief.md" \
    "secondmate charter must not carry crewmate # Rules numbering"

  pass "fm-brief.sh: ship and scout # Rules include tracer-bullet and redirect-reset execution order rules"
}

fm_test_run_cases \
  test_ship_and_scout_briefs_emit_execution_order_rules \
  -- "$@"
