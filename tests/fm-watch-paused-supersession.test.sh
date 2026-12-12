#!/usr/bin/env bash
# Watcher behavior of the opt-in superseded declared-wait wake
# (config/paused-wait-supersession): a `paused:` wait whose run is parked at an
# unreported human-owed gate, or whose run is terminal, surfaces once per
# declaration and run ahead of the recheck cadence on the idle and busy paths,
# and the flag-absent and away-mode watchers keep the unchanged cadence and
# spend no crew-state read (bin/fm-watch.sh paused_wait_superseded). Shared
# fixtures live in tests/fm-watch-triage-helpers.sh.
set -u

# shellcheck source=tests/fm-watch-triage-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-watch-triage-helpers.sh"

test_declared_wait_surfaces_superseding_state
test_superseded_wait_check_is_opt_in
test_superseded_wait_check_skips_away_mode
