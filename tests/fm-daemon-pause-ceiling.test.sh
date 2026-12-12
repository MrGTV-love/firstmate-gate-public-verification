#!/usr/bin/env bash
# Away-mode daemon behavior of the opt-in pause ceiling (config/pause-ceiling):
# housekeeping opens one keyed `paused-overdue-<task>` decision for an overdue
# declared pause under an away or quiet record, reports it once, keeps it open
# across a failed enqueue and unrelated events, and closes it when the worker
# writes another status event (bin/fm-supervise-daemon.sh reconcile_overdue_pause
# and overdue_delivered_key). Watcher-side coverage lives in
# tests/fm-watch-pause-ceiling.test.sh.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DAEMON="$ROOT/bin/fm-supervise-daemon.sh"
# Source the daemon's pure functions once; its main loop is skipped under sourcing.
if [ -z "${FM_TEST_DAEMON_SOURCED:-}" ]; then
  export FM_TEST_DAEMON_SOURCED=1
  # shellcheck source=bin/fm-supervise-daemon.sh
  . "$DAEMON"
fi

TMP_ROOT=$(fm_test_tmproot fm-daemon-pause-ceiling-tests)
FM_DAEMON_PRIMARY_HARNESS=claude
export FM_DAEMON_PRIMARY_HARNESS

# Byte size of a status log, the position the daemon records escalation progress at.
log_size() { LC_ALL=C wc -c < "$1" | tr -d '[:space:]'; }

# The pause ceiling is opt-in; a case that exercises it arms the home's presence flag.
arm_pause_ceiling() {  # <home-dir>
  mkdir -p "$1/config" && : > "$1/config/pause-ceiling"
}

test_housekeeping_overdue_pause_opens_one_decision_in_away_mode() {
  local dir state fakebin task win pane key statusf marker identity offset blocked actual_identity rc pause_size
  dir=$(make_supercase overdue-pause-away-mode)
  arm_pause_ceiling "$dir"
  state="$dir/state"; fakebin="$dir/fakebin"
  task=overdue-away; win="sess:fm-$task"; pane="$dir/pane.txt"; statusf="$state/$task.status"
  key=$(printf '%s' "$task" | tr ':/.' '___')
  printf 'paused: waiting for dependency\n' > "$statusf"
  pause_size=$(log_size "$statusf")
  printf 'idle prompt $\n' > "$pane"
  fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  printf '%s\n' "$(( $(date +%s) - 5000 ))" > "$state/.subsuper-paused-$key"
  sleep 2
  FM_STATE_OVERRIDE="$state" . "$ROOT/bin/fm-wake-lib.sh"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=1 \
    FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
  ! grep -Fq "blocked [key=paused-overdue-$task]" "$statusf" \
    || fail "attended housekeeping opened an away-only overdue decision"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-afk-contract.sh" enter --words 'fixture words' >/dev/null 2>&1 \
    || fail "fixture: could not record the away posture"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=1 \
    FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"

  blocked="blocked [key=paused-overdue-$task]"
  [ "$(grep -cF "$blocked" "$statusf")" -eq 1 ] \
    || fail "away-mode housekeeping did not append exactly one overdue decision: $(cat "$statusf")"
  marker="$state/.paused-overdue-$task"
  [ -f "$marker" ] || fail "away-mode housekeeping did not preserve the overdue marker"
  IFS=: read -r identity offset < "$marker"
  if [ "$(uname)" = Darwin ]; then
    actual_identity=$(/usr/bin/stat -f '%d %i' "$statusf")
  else
    actual_identity=$(stat -c '%d %i' "$statusf")
  fi
  [ "$identity" = "$actual_identity" ] \
    || fail "away-mode marker is not bound to the status-log identity"
  [ "$offset" = "$pause_size" ] \
    || fail "away-mode marker does not retain the original pause snapshot"
  [ "$(status_seen_offset "$state" "$task")" = "$(log_size "$statusf")" ] \
    || fail "away-mode overdue event was not recorded as reported through its own line"
  [ "$(grep -cF "stale: $win (paused " "$state/.subsuper-escalations")" -eq 1 ] \
    || fail "away-mode overdue recheck did not queue exactly one stale escalation"
  status_open_decisions "$statusf" | grep -F "paused-overdue-$task" >/dev/null \
    || fail "away-mode overdue decision is absent from the open-decision fold"

  printf 'resolved [key=unrelated]: unrelated answer\n' >> "$statusf"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" housekeeping "$state" \
    || fail "daemon housekeeping failed to reconcile unrelated resolution"
  [ -f "$marker" ] || fail "unrelated resolution removed the overdue marker"
  status_open_decisions "$statusf" | grep -F "paused-overdue-$task" >/dev/null \
    || fail "unrelated resolution closed the overdue decision"

  printf 'needs-decision: dependency needs captain input\n' >> "$statusf"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" housekeeping "$state"
  rc=$?
  [ "$rc" -eq 0 ] || fail "daemon housekeeping failed to reconcile a later worker status event (rc=$rc)"
  [ ! -e "$marker" ] || fail "worker resume retained the overdue marker"
  status_open_decisions "$statusf" | grep -F "paused-overdue-$task" >/dev/null \
    && fail "worker resume left the overdue decision open"
  pass "away-mode housekeeping opens one overdue decision and worker resume closes it"
}

test_housekeeping_pause_ceiling_absent_keeps_the_pause_recheck() {
  local dir state fakebin task win pane key statusf before
  dir=$(make_supercase overdue-pause-flag-absent)
  state="$dir/state"; fakebin="$dir/fakebin"
  task=overdue-off; win="sess:fm-$task"; pane="$dir/pane.txt"; statusf="$state/$task.status"
  key=$(printf '%s' "$task" | tr ':/.' '___')
  printf 'paused: waiting for dependency\n' > "$statusf"
  printf 'idle prompt $\n' > "$pane"
  fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-afk-contract.sh" enter --words 'fixture words' >/dev/null 2>&1 \
    || fail "fixture: could not record the away posture"
  printf '%s\n' "$(( $(date +%s) - 5000 ))" > "$state/.subsuper-paused-$key"
  sleep 2
  before=$(cat "$statusf")
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=1 FM_PAUSE_RESURFACE_SECS=3600 \
    FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
  [ "$(cat "$statusf")" = "$before" ] || fail "without config/pause-ceiling housekeeping wrote to the status log: $(cat "$statusf")"
  [ ! -e "$state/.paused-overdue-$task" ] || fail "without config/pause-ceiling housekeeping created an overdue marker"
  [ "$(grep -c . "$state/.subsuper-escalations")" -eq 1 ] \
    || fail "without config/pause-ceiling the pause recheck was not queued exactly once: $(cat "$state/.subsuper-escalations")"
  grep -F "wait overdue" "$state/.subsuper-escalations" >/dev/null \
    && fail "without config/pause-ceiling the recheck asked for an overdue decision"
  pass "without config/pause-ceiling an old away-mode pause keeps the plain pause recheck"
}

test_housekeeping_overdue_queue_failure_leaves_decision_open() {
  local dir state fakebin task win pane statusf
  dir=$(make_supercase overdue-queue-retry)
  arm_pause_ceiling "$dir"
  state="$dir/state"; fakebin="$dir/fakebin"
  task=overdue-retry; win="sess:fm-$task"; pane="$dir/pane.txt"; statusf="$state/$task.status"
  printf 'paused: waiting for dependency\n' > "$statusf"
  printf 'idle prompt $\\n' > "$pane"
  fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-afk-contract.sh" enter --words 'fixture words' >/dev/null 2>&1 || fail "fixture: could not record away posture"
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$task"
  sleep 2
  FM_STATE_OVERRIDE="$state" . "$ROOT/bin/fm-wake-lib.sh"
  real_escalate_add=$(declare -f escalate_add)
  escalate_add() { return 1; }
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=1 housekeeping "$state"
  [ -z "$(overdue_delivered_key "$state" "$task")" ] || fail "failed queue was recorded as delivered"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" bash -c '. "$1" && reconcile_overdue_pauses' _ "$ROOT/bin/fm-watch.sh" \
    || fail "watcher overdue reconciliation failed"
  [ -e "$state/.paused-overdue-$task" ] || fail "a watcher poll discarded the overdue marker"
  eval "$real_escalate_add"
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-last-scan"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=1 FM_HEARTBEAT_SCAN_SECS=0 housekeeping "$state"
  [ "$(grep -cF "blocked [key=paused-overdue-$task]" "$statusf")" -eq 1 ] || fail "the failed queue opened a second decision"
  [ "$(grep -cF "paused-overdue-$task" "$state/.subsuper-escalations")" -eq 1 ] || fail "the next housekeeping pass did not raise the open decision once"
  [ "$(grep -cF "stale: $win (paused " "$state/.subsuper-escalations")" -eq 0 ] || fail "a failed alert was retried"
  pass "a failed overdue queue stays an open decision the next housekeeping pass raises"
}

test_watcher_overdue_marker_does_not_hide_blocker_from_daemon() {
  local dir state task win statusf size identity
  dir=$(make_supercase overdue-watcher-marker)
  arm_pause_ceiling "$dir"
  state="$dir/state"; task=overdue-shared; win="sess:fm-$task"; statusf="$state/$task.status"
  printf 'paused: waiting for dependency\n' > "$statusf"
  size=$(wc -c < "$statusf" | tr -d ' ')
  printf 'blocked [key=paused-overdue-%s]: paused 90s, wait overdue - decide or release\n' "$task" >> "$statusf"
  fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  (
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_ESCALATE_BATCH_SECS=999999 . "$ROOT/bin/fm-wake-lib.sh"
    if [ "$(uname)" = Darwin ]; then identity=$(/usr/bin/stat -f '%d %i' "$statusf"); else identity=$(stat -c '%d %i' "$statusf"); fi
    printf '%s:%s\n' "$identity" "$size" > "$state/.paused-overdue-$task"
    [ -z "$(overdue_delivered_key "$state" "$task")" ] || fail "an undelivered marker hid its blocker"
    handle_wake "stale: $win (paused 90s, wait overdue - decide or release)" "$state"
    grep -F "paused-overdue-$task" "$state/.subsuper-escalations" >/dev/null \
      || fail "the daemon never escalated a blocker only the watcher had reported"
  ) || fail "watcher marker hid the blocker"
  pass "a watcher-written overdue marker leaves the blocker to ordinary escalation"
}

test_overdue_open_decision_without_marker_is_not_repeated() {
  local dir state task statusf
  dir=$(make_supercase overdue-open-no-marker)
  arm_pause_ceiling "$dir"
  state="$dir/state"; task=overdue-crash; statusf="$state/$task.status"
  printf 'paused: waiting for dependency\nblocked [key=paused-overdue-%s]: paused 9s, wait overdue - decide or release\n' "$task" > "$statusf"
  fm_write_meta "$state/$task.meta" "window=sess:fm-$task" "worktree=$dir/wt" "kind=ship" "harness=pi"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-afk-contract.sh" enter --words fixture >/dev/null 2>&1 || fail "fixture: away"
  printf '%s\n' "$(( $(date +%s) - 5000 ))" > "$state/.subsuper-paused-$task"
  sleep 2
  (
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=1 FM_ESCALATE_BATCH_SECS=999999 . "$ROOT/bin/fm-wake-lib.sh"
    housekeeping "$state"
    [ "$(grep -cF "blocked [key=paused-overdue-$task]" "$statusf")" -eq 1 ] || fail "an interrupted emission opened a second decision"
  ) || fail "open decision without a marker was repeated"
  pass "an open overdue decision with no marker is not opened again"
}

test_housekeeping_overdue_queue_failure_resume_discards() {
  local event route dir state fakebin task win pane statusf original_enqueue original_append undated
  original_enqueue=$(declare -f escalate_add)
  for event in working paused; do
    for route in housekeeping signal stale; do
      (
        dir=$(make_supercase "overdue-resume-$event-$route")
        arm_pause_ceiling "$dir"
        state="$dir/state"; fakebin="$dir/fakebin"
        task=overdue-resume; win="sess:fm-$task"; pane="$dir/pane.txt"; statusf="$state/$task.status"
        printf 'paused: waiting for dependency\n' > "$statusf"
        printf 'idle prompt $\n' > "$pane"
        fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
        FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-afk-contract.sh" enter --words fixture >/dev/null 2>&1 || fail "fixture: away posture"
        printf '%s\n' "$(( $(date +%s) - 5000 ))" > "$state/.subsuper-paused-$task"
        sleep 2
        . "$ROOT/bin/fm-wake-lib.sh"
        # Prefix assignments on a sourced file last only while it is sourced, so each
        # daemon call carries the fixture environment itself.
        undated=1
        fixture() { PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
          FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=$undated FM_ESCALATE_BATCH_SECS=999999 "$@"; }
        original_append=$(declare -f fm_wake_status_append_self_announced)
        # shellcheck disable=SC2329 # bin/fm-supervise-daemon.sh calls it.
        escalate_add() { return 1; }
        fixture housekeeping "$state"
        [ -e "$state/.paused-overdue-$task" ] || fail "failed queue lost the overdue marker"
        undated=86400
        printf '%s: worker changed wait\n' "$event" >> "$statusf"
        eval "$original_enqueue"
        # shellcheck disable=SC2329 # bin/fm-supervise-daemon.sh calls it.
        fm_wake_status_append_self_announced() { return 2; }
        case "$route" in
          housekeeping) fixture housekeeping "$state" ;;
          signal) fixture handle_wake "signal: $statusf" "$state" ;;
          stale) fixture handle_wake "stale: $win" "$state" ;;
        esac
        [ -e "$state/.paused-overdue-$task" ] || fail "failed resolution lost the overdue marker ($event/$route)"
        : > "$state/.subsuper-escalations"
        eval "$original_append"
        case "$route" in
          housekeeping) fixture housekeeping "$state" ;;
          signal) fixture handle_wake "signal: $statusf" "$state"; fixture housekeeping "$state" ;;
          stale) fixture handle_wake "stale: $win" "$state"; fixture housekeeping "$state" ;;
        esac
        [ ! -s "$state/.subsuper-escalations" ] || fail "resumed worker queued an obsolete alert ($event/$route)"
        [ ! -e "$state/.paused-overdue-$task" ] || fail "resume retained the overdue marker"
        FM_HOME="$dir" status_open_decisions "$statusf" | grep -F "paused-overdue-$task" >/dev/null \
          && fail "resume left the overdue decision open ($event/$route)"
        grep -Fq "resolved [key=paused-overdue-$task]" "$statusf" || fail "resume did not record resolution"
      ) || fail "pending resume reconciliation failed ($event/$route)"
    done
  done
  pass "failed enqueue followed by a worker event closes without an obsolete alert, retaining failed resolutions"
}

test_overdue_reconcile_ignores_unrelated_and_repeated_pause() {
  local dir state task statusf identity offset event
  for event in blocked repeated prose custom "done" merged configured-resolve; do
    dir=$(make_supercase "overdue-reconcile-$event"); state="$dir/state"
    arm_pause_ceiling "$dir"
    task=overdue-reconcile; statusf="$state/$task.status"
    if [ "$event" = custom ]; then printf 'holding [at=100]: waiting for dependency\n' > "$statusf"; else printf 'paused [at=100]: waiting for dependency\n' > "$statusf"; fi
    offset=$(wc -c < "$statusf" | tr -d ' ')
    printf 'blocked [key=paused-overdue-%s]: overdue\n' "$task" >> "$statusf"
    if [ "$(uname)" = Darwin ]; then identity=$(/usr/bin/stat -f '%d %i' "$statusf"); else identity=$(stat -c '%d %i' "$statusf"); fi
    printf '%s:%s\n' "$identity" "$offset" > "$state/.paused-overdue-$task"
    case "$event" in
      blocked) printf 'blocked [key=other]: another decision\n' >> "$statusf" ;;
      repeated) printf 'paused [at=200]: waiting for dependency\n' >> "$statusf" ;;
      prose) printf 'Still waiting for the dependency\n' >> "$statusf" ;;
      custom) printf 'holding [at=200]: waiting for dependency\n' >> "$statusf" ;;
      done) printf 'done: finished\n' >> "$statusf" ;;
      merged) printf 'merged\n' >> "$statusf" ;;
      configured-resolve) printf 'working: resumed\n' >> "$statusf" ;;
    esac
    (
      FM_HOME="$dir" FM_STATE_OVERRIDE="$state" . "$ROOT/bin/fm-wake-lib.sh"
      if [ "$event" = custom ]; then
        FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CLASSIFY_PAUSED_VERB=holding reconcile_overdue_pause "$state" "$task"
      elif [ "$event" = configured-resolve ]; then
        FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_CLASSIFY_RESOLVE_VERB=answered reconcile_overdue_pause "$state" "$task"
      else
        FM_HOME="$dir" FM_STATE_OVERRIDE="$state" reconcile_overdue_pause "$state" "$task"
      fi
      if [ "$event" = "done" ] || [ "$event" = merged ] || [ "$event" = configured-resolve ]; then
        [ ! -e "$state/.paused-overdue-$task" ] || fail "$event left the overdue marker"
        if [ "$event" = configured-resolve ]; then
          ! FM_CLASSIFY_RESOLVE_VERB=answered status_open_decisions "$statusf" | grep -Fq "paused-overdue-$task" || fail "$event left the overdue decision open"
          grep -Fq "answered [key=paused-overdue-$task]" "$statusf" || fail "$event did not record configured resolution"
        else
          ! status_open_decisions "$statusf" | grep -Fq "paused-overdue-$task" || fail "$event left the overdue decision open"
        fi
      else
        [ -e "$state/.paused-overdue-$task" ] || fail "$event removed the overdue marker"
        status_open_decisions "$statusf" | grep -Fq "paused-overdue-$task" || fail "$event closed the overdue decision"
      fi
    ) || fail "overdue reconciliation accepted $event as resume"
  done
  pass "unrelated blockers and repeated pauses preserve overdue decisions"
}

test_housekeeping_overdue_initial_publication_reconciles_resume() {
  local timing dir state task statusf original_append
  for timing in before after; do
    (
      dir=$(make_supercase "overdue-initial-resume-$timing"); state="$dir/state"
      arm_pause_ceiling "$dir"
      task=overdue-initial; statusf="$state/$task.status"
      printf 'paused: waiting for dependency\n' > "$statusf"
      fm_write_meta "$state/$task.meta" "window=sess:fm-$task" "worktree=$dir/wt" "kind=ship" "harness=pi"
      FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-afk-contract.sh" enter --words fixture >/dev/null 2>&1 || fail "fixture: away posture"
      printf '%s\n' "$(( $(date +%s) - 5000 ))" > "$state/.subsuper-paused-$task"
      sleep 2
      FM_HOME="$dir" FM_STATE_OVERRIDE="$state" . "$ROOT/bin/fm-wake-lib.sh"
      original_append=$(declare -f fm_wake_status_append_self_announced)
      eval "${original_append/fm_wake_status_append_self_announced ()/original_append_impl ()}"
      # shellcheck disable=SC2329 # bin/fm-supervise-daemon.sh calls it.
      fm_wake_status_append_self_announced() {
        case "$3" in blocked*)
          [ "$timing" != before ] || printf 'working: resumed\n' >> "$2"
          original_append_impl "$@"
          [ "$timing" != after ] || printf 'working: resumed\n' >> "$2"
          return 1 ;;
        esac
        original_append_impl "$@"
      }
      PATH="$dir/fakebin:$PATH" FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=1 \
        FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
      [ ! -s "$state/.subsuper-escalations" ] || fail "initial publication queued an obsolete alert ($timing)"
      [ -z "$(status_open_decisions "$statusf")" ] || fail "initial publication left an obsolete decision ($timing)"
      grep -Fq "resolved [key=paused-overdue-$task]" "$statusf" || fail "initial race was not reconciled"
    ) || fail "initial resume race failed ($timing)"
  done
  pass "initial overdue publication reconciles resumes on either side of its blocker append"
}

test_housekeeping_quiet_overdue_pause_opens_decision() {
  local dir state fakebin task win pane statusf
  dir=$(make_supercase quiet-overdue-pause)
  arm_pause_ceiling "$dir"
  state="$dir/state"; fakebin="$dir/fakebin"
  task=overdue-quiet; win="sess:fm-$task"; pane="$dir/pane.txt"; statusf="$state/$task.status"
  printf 'paused: waiting for dependency\n' > "$statusf"
  printf 'idle prompt $\n' > "$pane"
  fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$task"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_AFK_MODE=quiet "$ROOT/bin/fm-afk-contract.sh" enter --words 'fixture words' >/dev/null 2>&1 \
    || fail "fixture: could not record the quiet posture"
  sleep 2
  FM_STATE_OVERRIDE="$state" . "$ROOT/bin/fm-wake-lib.sh"
  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=1 \
    FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
  [ "$(grep -cF "blocked [key=paused-overdue-$task]" "$statusf")" -eq 1 ] \
    || fail "quiet-mode housekeeping did not open one overdue decision"
  [ "$(grep -cF "stale: $win (paused " "$state/.subsuper-escalations")" -eq 1 ] \
    || fail "quiet-mode housekeeping did not queue one stale escalation"
  pass "quiet-mode housekeeping applies the overdue pause ceiling"
}

test_housekeeping_overdue_pause_preserves_prior_actionable_event() {
  local dir state fakebin task win pane statusf blocked
  dir=$(make_supercase overdue-pause-unread-event)
  arm_pause_ceiling "$dir"
  state="$dir/state"; fakebin="$dir/fakebin"
  task=overdue-unread; win="sess:fm-$task"; pane="$dir/pane.txt"; statusf="$state/$task.status"
  printf 'done: prior actionable event\npaused: waiting for dependency\n' > "$statusf"
  printf 'idle prompt $\n' > "$pane"
  fm_write_meta "$state/$task.meta" "window=$win" "worktree=$dir/wt" "kind=ship" "harness=pi"
  FM_HOME="$dir" FM_STATE_OVERRIDE="$state" "$ROOT/bin/fm-afk-contract.sh" enter --words 'fixture words' >/dev/null 2>&1 \
    || fail "fixture: could not record the away posture"
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-paused-$task"
  echo $(( $(date +%s) - 5000 )) > "$state/.subsuper-last-scan"
  sleep 2
  FM_STATE_OVERRIDE="$state" . "$ROOT/bin/fm-wake-lib.sh"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=1 \
    FM_HEARTBEAT_SCAN_SECS=0 FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"

  blocked="blocked [key=paused-overdue-$task]"
  [ "$(grep -cF "$blocked" "$statusf")" -eq 1 ] || fail "overdue blocker was not appended once"
  [ "$(grep -cF 'prior actionable event (catch-all scan)' "$state/.subsuper-escalations")" -eq 1 ] \
    || fail "the prior unread status event was not presented once"
  [ "$(grep -cF "stale: $win (paused " "$state/.subsuper-escalations")" -eq 1 ] \
    || fail "the overdue pause was not queued once"
  ! grep -Fq "paused-overdue-$task (catch-all scan)" "$state/.subsuper-escalations" \
    || fail "the self-announced overdue blocker was re-reported by heartbeat"

  PATH="$fakebin:$PATH" FM_FAKE_TMUX_WINDOW="$win" FM_FAKE_TMUX_CAPTURE="$pane" \
    FM_HOME="$dir" FM_STATE_OVERRIDE="$state" FM_PAUSE_UNDATED_MAX_SECS=1 \
    FM_HEARTBEAT_SCAN_SECS=0 FM_ESCALATE_BATCH_SECS=999999 housekeeping "$state"
  [ "$(grep -cF 'prior actionable event (catch-all scan)' "$state/.subsuper-escalations")" -eq 1 ] \
    || fail "the prior actionable event was presented more than once"
  [ "$(grep -cF "stale: $win (paused " "$state/.subsuper-escalations")" -eq 1 ] \
    || fail "the overdue pause was queued more than once"
  pass "overdue self-announcement preserves prior unread events without duplicate heartbeat"
}


fm_test_only

test_housekeeping_overdue_pause_opens_one_decision_in_away_mode
test_housekeeping_pause_ceiling_absent_keeps_the_pause_recheck
test_housekeeping_overdue_queue_failure_leaves_decision_open
test_housekeeping_overdue_queue_failure_resume_discards
test_watcher_overdue_marker_does_not_hide_blocker_from_daemon
test_overdue_open_decision_without_marker_is_not_repeated
test_overdue_reconcile_ignores_unrelated_and_repeated_pause
test_housekeeping_overdue_initial_publication_reconciles_resume
test_housekeeping_overdue_pause_preserves_prior_actionable_event
test_housekeeping_quiet_overdue_pause_opens_decision
