#!/usr/bin/env bash
# Wedge-threshold deferral to declared waits or parked gates and bounded
# recheck of passed or out-of-range paused_until timestamps.
# Companion to tests/fm-watch-triage-waits-declared.test.sh.
set -u

# shellcheck source=tests/fm-watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-watch-triage-helpers.sh"

test_wedge_threshold_defers_to_a_declared_wait_under_a_working_verdict
test_wedge_threshold_keeps_a_wait_past_a_default_key_answer
test_wedge_threshold_recheck_names_the_captain_for_a_held_lane
test_wedge_threshold_defers_to_a_parked_gate_awaiting_a_human
test_wedge_threshold_parked_gate_needs_an_unanswered_decision
test_wedge_threshold_parked_gate_is_off_until_armed
test_wedge_defer_refuses_a_half_filled_wait_record
test_paused_until_wrong_year_is_bounded_by_the_cadence
test_paused_until_that_passed_is_rechecked_before_the_cadence
