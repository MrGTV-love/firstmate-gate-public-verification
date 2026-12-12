#!/usr/bin/env bash
# Declared waits, paused records, restated waits, and resurface throttles.
# The wedge-threshold and bounded-recheck cases live in
# tests/fm-watch-triage-waits-wedge.test.sh; stale/wedge/write-deferral cases
# live in tests/fm-watch-triage-waits.test.sh; captain-call and secondmate
# pause cases live in tests/fm-watch-triage-waits-pauses.test.sh; away/quiet
# cases live in tests/fm-watch-triage-waits-away.test.sh.
set -u

# shellcheck source=tests/fm-watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-watch-triage-helpers.sh"

test_own_work_wait_keeps_first_alert_then_long_cadence
test_absorbed_replacement_wait_does_not_inherit_the_old_throttle
test_live_declared_wait_churn_honors_the_resurface_throttle
test_live_keyed_wait_restatement_is_not_a_new_wait
test_restated_wait_recheck_uses_last_surface_time
test_restated_wait_preserves_fired_deadline_phase
test_live_paused_until_controls_recheck_time
test_paused_until_near_future_is_quiet_before_the_cadence
