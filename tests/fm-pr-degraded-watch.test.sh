#!/usr/bin/env bash
# The opt-in degraded ready-PR watch (config/pr-degraded-watch): the flag gates
# every extra forge read, the watcher refreshes it each sweep and honors it in a
# home reached through FM_ROOT_OVERRIDE, the GitHub poll emits one degraded line
# per failing rollup, and the watcher wakes once per degraded transition.
set -u

# shellcheck disable=SC2034 # Read by make_case in the sourced helper.
FM_TEST_DEGRADED_WATCH=1
# shellcheck source=tests/fm-pr-check-security-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-check-security-helpers.sh"

test_degraded_watch_opt_in_absent_preserves_merged_only_behavior() {
  local dir state out url
  url=https://github.com/o/r/pull/1
  dir=$(make_case degraded-opt-in-absent-github)
  state="$dir/home/state"
  rm -f "$dir/home/config/pr-degraded-watch"
  make_poll_fixture "$dir"
  : > "$dir/gh.log"
  out=$(FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ -z "$out" ] || fail "flag-absent GitHub poll emitted a degraded line"
  grep -qF 'pr view https://github.com/o/r/pull/1 --json state' "$dir/gh.log" \
    || fail "flag-absent GitHub poll did not use the merged-only query"
  ! grep -q 'statusCheckRollup' "$dir/gh.log" || fail "flag-absent GitHub poll requested rollup data"

  rm -f "$state/task-a.check.sh" "$state/task-a.pr-poll"
  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a github "$url" github.com o/r 1 "$POLL" \
    || fail "could not prepare flag-absent GitHub poll"
  fm_pr_poll_publish_prepared || fail "could not publish flag-absent GitHub poll"
  add_stop_custom_check "$dir"
  : > "$dir/gh.log"
  FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/github-watch.out" 2> "$dir/github-watch.err" \
    || fail "flag-absent GitHub watcher failed: $(cat "$dir/github-watch.err")"
  ! grep -q 'degraded after ready' "$dir/github-watch.out" || fail "flag-absent GitHub watcher woke on degradation"
  ! grep -q 'statusCheckRollup' "$dir/gh.log" || fail "flag-absent GitHub watcher made an extra rollup read"

  dir=$(make_case degraded-opt-in-absent-gitlab)
  state="$dir/home/state"
  rm -f "$dir/home/config/pr-degraded-watch"
  write_poll_meta "$state" task-a https://gitlab.example/group/subgroup/project/-/merge_requests/7
  fm_pr_poll_prepare "$state" task-a gitlab \
    https://gitlab.example/group/subgroup/project/-/merge_requests/7 \
    gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare flag-absent GitLab poll"
  fm_pr_poll_publish_prepared || fail "could not publish flag-absent GitLab poll"
  : > "$dir/glab.log"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ -z "$out" ] || fail "flag-absent GitLab poll emitted a degraded line"
  grep -qF 'mr view 7 -R https://gitlab.example/group/subgroup/project' "$dir/glab.log" \
    || fail "flag-absent GitLab poll did not use the merged-only query"
  ! grep -qE '(-F json| api .*merge_trains|api .*pipelines)' "$dir/glab.log" \
    || fail "flag-absent GitLab poll made an extra JSON, pipeline, or train read"
  add_stop_custom_check "$dir"
  : > "$dir/glab.log"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/gitlab-watch.out" 2> "$dir/gitlab-watch.err" \
    || fail "flag-absent GitLab watcher failed: $(cat "$dir/gitlab-watch.err")"
  ! grep -qE 'degraded after ready|ontrain' "$dir/gitlab-watch.out" \
    || fail "flag-absent GitLab watcher processed an opt-in result"
  ! grep -qE '(-F json| api .*merge_trains|api .*pipelines)' "$dir/glab.log" \
    || fail "flag-absent GitLab watcher made an extra JSON, pipeline, or train read"

  dir=$(make_case degraded-opt-in-absent-registration)
  rm -f "$dir/home/config/pr-degraded-watch"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_check_entry "$dir" task-a https://gitlab.example/group/subgroup/project/-/merge_requests/7 \
      > "$dir/register.out" 2> "$dir/register.err" \
    || fail "flag-absent GitLab registration failed: $(cat "$dir/register.err")"
  [ ! -s "$dir/glab.log" ] || fail "flag-absent registration performed a GitLab baseline read"
  [ -e "$dir/home/state/task-a.check.sh" ] || fail "flag-absent registration did not preserve the merged poll"
  pass "degraded wake reads are opt-in; absent flag keeps GitHub and GitLab polls merged-only, silent, and baseline-free"
}

test_degraded_watch_flag_refreshes_each_sweep() {
  local dir state url pid
  dir=$(make_case degraded-watch-flag-refresh)
  state="$dir/home/state"
  url=https://github.com/o/r/pull/1
  write_task_meta "$dir" task-a
  FM_TEST_GH_STATE=OPEN run_check_entry "$dir" task-a "$url" >/dev/null 2>/dev/null \
    || fail "could not seed the opt-in PR watch"
  rm -f "$dir/home/config/pr-degraded-watch" "$state/.last-check"
  FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch.out" 2> "$dir/watch.err" &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- test -e "$state/.last-check" || fail "watcher did not finish its first disabled sweep: $(cat "$dir/watch.err") $(cat "$dir/watch.out") $(cat "$dir/gh.log")"
  : > "$dir/home/config/pr-degraded-watch"
  wait "$pid" || fail "watcher failed after the opt-in flag was enabled: $(cat "$dir/watch.err") $(cat "$dir/watch.out")"
  [ "$(grep -c 'degraded after ready' "$dir/watch.out")" -eq 1 ] \
    || fail "watcher did not refresh opt-in before its next sweep: $(cat "$dir/watch.out")"
  ! grep -q 'check: task-a.check.sh:' "$dir/watch.out" \
    || fail "disabled degraded result fell through to a generic wake: $(cat "$dir/watch.out")"
  pass "watcher refreshes the degraded-watch flag each sweep and drops disabled poll results"
}

test_degraded_watch_flag_in_an_overridden_home() {
  local dir home state code url failing new_head
  dir=$(make_case degraded-overridden-home)
  home="$dir/home"
  state="$home/state"
  code="$dir/code"
  url=https://github.com/o/r/pull/1
  failing='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]'
  new_head=fedcba9876543210fedcba9876543210fedcba98
  # The opt-in flag exists only in a home reached through FM_ROOT_OVERRIDE
  # with FM_HOME unset; the code checkout the scripts run from has none.
  mkdir -p "$code/config" "$home/bin"
  cp -R "$ROOT/bin" "$code/bin"
  cp "$dir/root/bin/fm-guard.sh" "$home/bin/fm-guard.sh"
  write_task_meta "$dir" task-a
  env -u FM_HOME -u FM_CONFIG_OVERRIDE FM_ROOT_OVERRIDE="$home" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" FM_TEST_JQ="$REAL_JQ" \
    FM_TEST_GH_ROLLUP="$failing" PATH="$dir/fakebin:$BASE_PATH" \
    "$code/bin/fm-pr-check.sh" task-a "$url" > "$dir/register.out" 2> "$dir/register.err" \
    || fail "registration in an overridden home failed: $(cat "$dir/register.err")"
  [ -f "$state/task-a.pr-poll-degraded" ] \
    || fail "the registration baseline read ignored the overridden home's flag: $(cat "$dir/gh.log")"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_HOME_VIA_ROOT=1 FM_TEST_WATCH_SCRIPT="$code/bin/fm-watch.sh" \
    FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GH_ROLLUP="$failing" \
    run_watcher_bounded "$home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || true
  [ "$(grep -c 'degraded after ready' "$dir/watch-1.out")" -eq 0 ] \
    || fail "watcher in an overridden home woke for a head already failing at registration: $(cat "$dir/watch-1.out")"
  ack_watcher_cycle "$state" || fail "overridden-home baseline cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_HOME_VIA_ROOT=1 FM_TEST_WATCH_SCRIPT="$code/bin/fm-watch.sh" \
    FM_TEST_GH_HEAD="$new_head" FM_TEST_GH_ROLLUP="$failing" \
    run_watcher_bounded "$home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err" || true
  [ "$(grep -c "degraded after ready: degraded head=$new_head" "$dir/watch-2.out")" -eq 1 ] \
    || fail "watcher's validated poll ignored the overridden home's flag: $(cat "$dir/watch-2.out") $(cat "$dir/watch-2.err")"
  pass "a degraded-watch flag only in a home reached through FM_ROOT_OVERRIDE arms the baseline and wakes"
}

test_github_degraded_poll() {
  local dir out
  dir=$(make_case github-degraded-poll)
  make_poll_fixture "$dir"

  # A failing check after the ready report emits exactly one degraded line
  # naming the head; the same line for every failing conclusion shape.
  for shape in \
    'CheckRun|FAILURE' \
    'CheckRun|TIMED_OUT' \
    'CheckRun|STARTUP_FAILURE' \
    'StatusContext|FAILURE' \
    'StatusContext|ERROR'; do
    typename=${shape%%|*}
    verdict=${shape#*|}
    if [ "$typename" = CheckRun ]; then
      rollup="[{\"__typename\":\"CheckRun\",\"name\":\"ci\",\"status\":\"COMPLETED\",\"conclusion\":\"$verdict\"}]"
    else
      rollup="[{\"__typename\":\"StatusContext\",\"context\":\"ci\",\"state\":\"$verdict\"}]"
    fi
    out=$(FM_TEST_GH_ROLLUP="$rollup" run_poll "$dir")
    [ "$out" = "degraded head=0123456789abcdef0123456789abcdef01234567 jobs=ci:$verdict" ] \
      || fail "GitHub poll did not emit exactly one degraded line for rollup $rollup: $out"
  done
  out=$(FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"SUCCESS"},{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ "$out" = 'degraded head=0123456789abcdef0123456789abcdef01234567 jobs=ci:FAILURE' ] \
    || fail "GitHub poll did not skip a green check beside a failing one: $out"
  out=$(FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE","detailsUrl":"https://ci.example/run/1"},{"__typename":"CheckRun","name":"lint","status":"COMPLETED","conclusion":"TIMED_OUT"}]' run_poll "$dir")
  [ "$out" = 'degraded head=0123456789abcdef0123456789abcdef01234567 jobs=ci:FAILURE,lint:TIMED_OUT url=https://ci.example/run/1' ] \
    || fail "GitHub poll did not name every failing check and the first check's URL: $out"

  # A merged, pending, skipped, or green rollup, a non-open pull request, an
  # unreadable head, and a gh failure all stay silent.
  for rollup in \
    '[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SUCCESS"}]' \
    '[{"__typename":"CheckRun","name":"ci","status":"IN_PROGRESS","conclusion":null}]' \
    '[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"SKIPPED"}]' \
    '[]'; do
    out=$(FM_TEST_GH_ROLLUP="$rollup" run_poll "$dir")
    [ -z "$out" ] || fail "GitHub poll emitted for a non-failing rollup $rollup"
  done
  out=$(FM_TEST_GH_POLL_STATE=MERGED FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ "$out" = merged ] || fail "GitHub poll did not keep the merged wake unchanged"
  out=$(FM_TEST_GH_POLL_STATE=CLOSED FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitHub poll emitted a degraded line for a closed pull request"
  out=$(FM_TEST_GH_HEAD=not-a-head FM_TEST_GH_ROLLUP='[{"__typename":"CheckRun","name":"ci","status":"COMPLETED","conclusion":"FAILURE"}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitHub poll emitted a degraded line for an unreadable head"
  out=$(FM_TEST_GH_FAIL=1 run_poll "$dir")
  [ -z "$out" ] || fail "GitHub poll emitted after a gh failure"
  pass "GitHub poll emits one degraded line per failing rollup and stays silent otherwise"
}

test_degraded_poll_wakes_once_per_transition() {
  local dir state out rc url
  dir=$(make_case degraded-dedupe)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7

  # The identity the poll emits is the only thing the dedupe marker may hold.
  fm_pr_poll_degraded_identity_valid 'head=0123456789abcdef0123456789abcdef01234567' \
    || fail "the identity validator rejected a GitHub head"
  fm_pr_poll_degraded_identity_valid 'pipeline=941' \
    || fail "the identity validator rejected a GitLab pipeline"
  for identity in 'head=0123456789abcdef0123456789abcdef0123456' 'head=0123456789ABCDEF0123456789abcdef01234567' \
    'head=' 'pipeline=0' 'pipeline=00941' 'pipeline=941x' 'pipeline=' 'merged' 'degraded' \
    'head=0123456789abcdef0123456789abcdef01234567
injected'; do
    fm_pr_poll_degraded_identity_valid "$identity" 2>/dev/null \
      && fail "the identity validator accepted $identity"
  done

  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gitlab "$url" gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare the degraded dedupe poll"
  fm_pr_poll_publish_prepared || fail "could not publish the degraded dedupe poll"

  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err"
  rc=$?
  [ "$rc" -eq 0 ] || fail "bounded watcher did not complete through the degraded poll"
  [ "$(grep -c 'degraded after ready: degraded pipeline=941' "$dir/watch-1.out")" -eq 1 ] \
    || fail "watcher did not convert the degraded poll into exactly one wake"
  [ -f "$state/task-a.pr-poll-degraded" ] || fail "degraded dedupe marker missing after the wake"
  ack_watcher_cycle "$state" || fail "degraded wake acknowledgement failed"

  # The same degraded head/pipeline on a later poll stays silent.
  rm -f "$state/.last-check"
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err" || rc=$?
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-2): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-2.out")" -eq 0 ] \
    || fail "watcher woke again for the same degraded transition"
  ack_watcher_cycle "$state" || fail "duplicate cycle acknowledgement failed"

  # A new failing pipeline is a new transition and wakes again.
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=942 \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-3.out" 2> "$dir/watch-3.err"
  rc=$?
  [ "$rc" -eq 0 ] || fail "bounded watcher did not complete through a changed degraded poll"
  [ "$(grep -c 'degraded after ready: degraded pipeline=942' "$dir/watch-3.out")" -eq 1 ] \
    || fail "watcher did not wake again for a changed degraded pipeline"
  ack_watcher_cycle "$state" || fail "changed degraded wake acknowledgement failed"

  # A merge-train drop wakes only after the car was seen on the train, once
  # per drop, and a re-queue arms the next drop.
  rm -f "$state/task-a.pr-poll-degraded"
  rm -f "$state/.last-check"
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-4.out" 2> "$dir/watch-4.err" || rc=$?
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-4): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-4.out")" -eq 0 ] \
    || fail "watcher woke for a drop it never saw on the train"
  grep -F 'reported a train drop it never saw on the train' "$state/.watch-triage.log" >/dev/null \
    || fail "the unseen-drop step never polled the drop"
  ack_watcher_cycle "$state" || fail "unseen drop cycle acknowledgement failed"
  rm -f "$state/.last-check"
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-5.out" 2> "$dir/watch-5.err" || rc=$?
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-5): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-5.out")" -eq 0 ] \
    || fail "watcher woke for a merge request that is on its train"
  ack_watcher_cycle "$state" || fail "on-train cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone FM_TEST_GLAB_DETAIL=need_rebase \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-6.out" 2> "$dir/watch-6.err"
  [ "$(grep -c 'degraded after ready: degraded train=dropped url=.* reason=need_rebase' "$dir/watch-6.out")" -eq 1 ] \
    || fail "watcher did not wake once for a train drop"
  ack_watcher_cycle "$state" || fail "drop cycle acknowledgement failed"
  rm -f "$state/.last-check"
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-7.out" 2> "$dir/watch-7.err" || rc=$?
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-7): rc=$rc"
  [ "$(grep -c 'degraded after ready' "$dir/watch-7.out")" -eq 0 ] \
    || fail "watcher woke again for the same train drop"
  ack_watcher_cycle "$state" || fail "repeat drop cycle acknowledgement failed"
  rm -f "$state/.last-check"
  rc=0
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-8.out" 2> "$dir/watch-8.err" || rc=$?
  [ "$rc" -eq 124 ] || fail "watcher ended before its bound on a step meant to stay silent (watch-8): rc=$rc"
  ack_watcher_cycle "$state" || fail "re-queue cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-9.out" 2> "$dir/watch-9.err"
  [ "$(grep -c 'degraded after ready: degraded train=dropped' "$dir/watch-9.out")" -eq 1 ] \
    || fail "watcher did not wake for a second drop after a re-queue"
  pass "a degraded ready PR wakes once per head/pipeline transition and stays silent on a repeat"
}

test_degraded_wake_survives_an_unsaved_marker() {
  local dir state rc url
  dir=$(make_case degraded-unsaved-marker)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7
  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gitlab "$url" gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare the unsaved-marker poll"
  fm_pr_poll_publish_prepared || fail "could not publish the unsaved-marker poll"
  # A directory where the marker belongs makes the marker save fail after
  # the poll reported a new degraded transition.
  mkdir "$state/task-a.pr-poll-degraded"
  rm -f "$state/.last-check"
  rc=0
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "watcher reported success although the degraded marker could not be saved"
  [ "$(grep -c 'degraded after ready: degraded pipeline=941' "$state/.wake-queue" 2>/dev/null || true)" = 1 ] \
    || fail "a degraded transition whose marker could not be saved was not queued as a wake"
  pass "a degraded wake is queued before its dedupe marker, so a failed marker save never silences it"
}

fm_test_only

test_degraded_watch_opt_in_absent_preserves_merged_only_behavior
test_degraded_watch_flag_refreshes_each_sweep
test_degraded_watch_flag_in_an_overridden_home
test_github_degraded_poll
test_degraded_poll_wakes_once_per_transition
test_degraded_wake_survives_an_unsaved_marker
