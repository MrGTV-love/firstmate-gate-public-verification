#!/usr/bin/env bash
# The secondmate charter asks for child results on correlated replies only when
# the home opted in through config/reply-child-state (bin/fm-brief.sh): the
# default charter and a home with only other existing settings stay unchanged.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-brief-reply-child-state)

test_child_results_in_the_charter_are_opt_in() {
  local home brief
  home="$TMP_ROOT/child-results-home"
  mkdir -p "$home/data"
  FM_HOME="$home" FM_SECONDMATE_CHARTER='Handle routed domain work.' \
    "$ROOT/bin/fm-brief.sh" default-charter --secondmate --no-projects >/dev/null 2>&1
  brief="$home/data/default-charter/brief.md"
  [ -f "$brief" ] || fail "fixture: the default charter was not generated"
  assert_no_grep '--task <child>' "$brief" \
    "default charter must not request opt-in child results"

  mkdir -p "$home/config"
  touch "$home/config/wait-no-turns-off" "$home/config/fleet-ledger"
  FM_HOME="$home" FM_SECONDMATE_CHARTER='Handle routed domain work.' \
    "$ROOT/bin/fm-brief.sh" existing-settings --secondmate --no-projects >/dev/null 2>&1
  assert_no_grep '--task <child>' "$home/data/existing-settings/brief.md" \
    "pre-existing settings must not enable child results"

  touch "$home/config/reply-child-state"
  FM_HOME="$home" FM_SECONDMATE_CHARTER='Handle routed domain work.' \
    "$ROOT/bin/fm-brief.sh" child-results --secondmate --no-projects >/dev/null 2>&1
  brief="$home/data/child-results/brief.md"
  # shellcheck disable=SC2016 # Backticks are literal generated brief text.
  assert_grep 'run `bin/fm-secondmate-report.sh --task <child> <verb> <corr_id> <note>` with `--task <child>` before the verb' "$brief" \
    "opted-in charter lost the child-report invocation"
  assert_grep 'reads the overall result from that verdict, never from your verb' "$brief" \
    "opted-in charter lost the child verdict rule"
  assert_grep 'When this home also has' "$brief" \
    "charter must require the mate to opt in separately"
  pass "fm-brief.sh: child results in the secondmate charter are opt-in"
}

test_child_results_in_the_charter_are_opt_in
