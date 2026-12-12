#!/usr/bin/env bash
# Watcher behavior of the opt-in pause ceiling (config/pause-ceiling): an
# overdue declared `paused:` wait opens one keyed `paused-overdue-<task>`
# decision instead of the plain recheck, stays out of the wedge ladder, survives
# pane churn and unrelated events, and closes when the worker writes another
# status event (bin/fm-watch.sh pause_overdue_reconcile, bin/fm-classify-lib.sh
# status_pause_is_overdue). Daemon-side coverage lives in
# tests/fm-daemon-pause-ceiling.test.sh. Shared fixtures live in
# tests/fm-watch-triage-helpers.sh.
set -u

# shellcheck source=tests/fm-watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-watch-triage-helpers.sh"

test_pause_ceiling_dated_overdue_pause_opens_one_decision
test_pause_ceiling_absent_keeps_old_pauses_on_the_recheck
test_overdue_resume_race_uses_pause_snapshot
test_busy_overdue_pause_does_not_enter_wedge_ladder
test_overdue_marker_survives_reconcile_and_closes_on_working
test_overdue_terminal_status_ignores_pane_display_churn
test_reused_task_id_does_not_inherit_overdue_pause
test_malformed_dated_pause_is_not_undated_overdue
test_undated_pause_age_uses_the_pause_line
test_undated_pause_overdue_bound
test_task_retirement_removes_the_overdue_marker
