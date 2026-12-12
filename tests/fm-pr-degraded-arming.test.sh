#!/usr/bin/env bash
# The opt-in degraded ready-PR watch at arming and on GitLab: registration
# baselines an already degraded or on-train change and keeps the previous watch
# on a failed or interrupted re-arm, the GitLab poll emits degraded pipeline and
# merge-train drop lines with bounded detail reads, arming refuses without jq,
# and teardown refuses unsafe degraded and train markers.
set -u

# shellcheck disable=SC2034 # Read by make_case in the sourced helper.
FM_TEST_DEGRADED_WATCH=1
# shellcheck source=tests/fm-pr-check-security-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-check-security-helpers.sh"

test_arming_baselines_an_already_degraded_change() {
  local dir state url url1 fail_env value
  dir=$(make_case degraded-baseline)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch with a failed head pipeline failed"
  [ -f "$state/task-a.pr-poll-degraded" ] || fail "arming did not baseline the already failing pipeline"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || true
  [ "$(grep -c 'degraded after ready' "$dir/watch-1.out")" -eq 0 ] \
    || fail "watcher woke for a pipeline that was already failing at the ready report"
  ack_watcher_cycle "$state" || fail "baseline cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=942 \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-2.out" 2> "$dir/watch-2.err" || true
  [ "$(grep -c 'degraded after ready: degraded pipeline=942' "$dir/watch-2.out")" -eq 1 ] \
    || fail "watcher did not wake for a pipeline that failed after the ready report"
  pass "arming baselines an already degraded change so only a later failure wakes"

  # The baseline is read before the poll is published and under the task's
  # control lock, so a watcher read can never fall between the two.
  dir=$(make_case degraded-baseline-order)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_ARMING_PROBE="$state" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch for the baseline order failed"
  [ "$(cat "$dir/glab.log.probe")" = 'published=no locked=yes' ] \
    || fail "the arming baseline was not read before publishing under the control lock: $(cat "$dir/glab.log.probe")"
  [ -f "$state/task-a.check.sh" ] || fail "arming did not publish the poll after its baseline"
  [ ! -e "$state/.control-task-a.lock" ] || fail "arming left the task's control lock held"
  fm_pr_poll_degraded_already_notified "$state" task-a gitlab gitlab.example group/subgroup/project 7 pipeline=941 \
    || fail "arming did not record the failing pipeline as its baseline"

  # Re-arming on a green change replaces the previous watch's marker.
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "re-arming a GitLab watch on a green change failed"
  [ ! -e "$state/task-a.pr-poll-degraded" ] || fail "re-arming on a green change kept the previous watch's marker"

  # A merge request already on its merge train at arming records that, so a
  # drop before the watcher's first poll still wakes once.
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch on a merge train failed"
  fm_pr_poll_degraded_already_notified "$state" task-a gitlab gitlab.example group/subgroup/project 7 train=on \
    || fail "arming did not record a merge request already on its train"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=943 FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-failed.out" 2> "$dir/watch-failed.err" || true
  [ "$(grep -c 'degraded after ready: degraded pipeline=943' "$dir/watch-failed.out")" -eq 1 ] \
    || fail "watcher did not wake for a pipeline failure while on train"
  ack_watcher_cycle "$state" || fail "pipeline-failure wake acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_WATCH_STOP_WHEN="$state/.last-check" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-recovered.out" 2> "$dir/watch-recovered.err" || true
  ack_watcher_cycle "$state" || fail "recovery poll cycle acknowledgement failed"
  rm -f "$state/.last-check"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=gone \
    run_watcher_bounded "$dir/home" "$dir/fakebin" > "$dir/watch-1.out" 2> "$dir/watch-1.err" || true
  [ "$(grep -c 'degraded after ready: degraded train=dropped' "$dir/watch-1.out")" -eq 1 ] \
    || fail "watcher did not wake for a merge request dropped from the train it was on at arming"
  pass "arming records its baseline, including an on-train merge request, before publishing the poll"

  # A stalled baseline read fails registration and leaves no lock or poll.
  dir=$(make_case degraded-baseline-timeout)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  if FM_CHECK_TIMEOUT=1 FM_TEST_GLAB_SLEEP=3 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
      run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/timeout.err"; then
    fail "arming succeeded although its baseline read timed out"
  fi
  grep -q 'baseline read.*timed out' "$dir/timeout.err" || fail "arming did not name the timed-out baseline read"
  [ ! -e "$state/.control-task-a.lock" ] || fail "a timed-out baseline read left the control lock held"
  [ ! -e "$state/task-a.check.sh" ] || fail "a timed-out baseline read published a poll"
  pass "a stalled baseline read fails arming without a lock or poll"

  # A stalled re-arm to another PR leaves the task armed on the previous one.
  dir=$(make_case degraded-rearm-timeout)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  url1=https://gitlab.example/group/subgroup/project/-/merge_requests/1
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success run_check_entry "$dir" task-a "$url1" >/dev/null 2>&1 \
    || fail "arming the first GitLab watch failed"
  if FM_CHECK_TIMEOUT=1 FM_TEST_GLAB_SLEEP=3 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success \
      run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/rearm.err"; then
    fail "re-arming succeeded although its baseline read timed out"
  fi
  grep -q "^pr=$url1\$" "$state/task-a.meta" || fail "a failed re-arm replaced the task's PR metadata"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "a failed re-arm left the previous poll no longer matching its metadata"
  [ ! -e "$state/.control-task-a.lock" ] || fail "a failed re-arm left the control lock held"
  pass "a stalled re-arm leaves the previous watch and metadata intact"

  # An unreadable forge read is an unknown baseline, not a clean one: arming
  # fails like a timeout, and a failed re-arm keeps the previous watch.
  dir=$(make_case degraded-baseline-unreadable)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_FAIL=1 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/unreadable.err" \
    || fail "arming failed although the unreadable baseline should be unknown"
  [ ! -e "$state/.control-task-a.lock" ] || fail "an unreadable baseline read left the control lock held"
  [ -e "$state/task-a.check.sh" ] || fail "an unreadable baseline read did not publish a poll"
  for fail_env in FM_TEST_GLAB_API_FAIL FM_TEST_GLAB_TRAIN; do
    rm -f "$state/task-a.check.sh" "$state/task-a.pr-poll-degraded"
    if [ "$fail_env" = FM_TEST_GLAB_TRAIN ]; then value=fail; else value=1; fi
    if (export "$fail_env=$value" FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success
      [ "$fail_env" = FM_TEST_GLAB_TRAIN ] || export FM_TEST_GLAB_TRAIN=car
      run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/unreadable.err"); then
      fail "arming accepted an unknown merge-train baseline ($fail_env)"
    fi
    [ ! -f "$state/task-a.check.sh" ] || fail "an unknown train baseline published a poll ($fail_env)"
  done
  rm -f "$state/task-a.check.sh"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming an on-train merge request failed"
  [ -f "$state/task-a.pr-poll-train" ] || fail "arming did not persist the train baseline"
  if FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=fail \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1; then
    fail "re-arming accepted an unreadable merge-train baseline"
  fi
  grep -q '^train=on$' "$state/task-a.pr-poll-train" \
    || fail "an unreadable train re-arm cleared the previous train baseline"
  rm -f "$state/task-a.check.sh"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success run_check_entry "$dir" task-a "$url1" >/dev/null 2>&1 \
    || fail "arming the first GitLab watch for the unreadable case failed"
  FM_TEST_GLAB_FAIL=1 run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "re-arming failed although an unreadable baseline should be unknown"
  grep -q "^pr=$url\$" "$state/task-a.meta" || fail "an unreadable re-arm did not publish the new PR metadata"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "an unreadable re-arm left the new poll mismatched with its metadata"
  dir=$(make_case degraded-baseline-unreadable-gh)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GH_FAIL=1 run_check_entry "$dir" task-a https://github.com/o/r/pull/9 >/dev/null 2>"$dir/unreadable.err" \
    || fail "arming failed although an unreadable baseline should be unknown"
  [ -e "$state/task-a.check.sh" ] || fail "an unreadable GitHub baseline read did not publish a poll"
  pass "an unreadable baseline read permits arming with an unknown baseline"

  # The merge-time re-record makes no forge read of its own, so an unreadable
  # forge cannot fail it before the merge's own live reads, and the watch's
  # marker for that same PR stays exactly as the watcher left it.
  dir=$(make_case degraded-baseline-merge-record)
  state="$dir/home/state"
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url" >/dev/null 2>&1 \
    || fail "arming a GitLab watch with a failed head pipeline failed before the merge-time re-record"
  "$REAL_CP" "$state/task-a.pr-poll-degraded" "$dir/marker.before"
  : > "$dir/glab.log"
  FM_PR_CHECK_MERGE=1 FM_TEST_GLAB_FAIL=1 run_check_entry "$dir" task-a "$url" >/dev/null 2>"$dir/merge-record.err" \
    || fail "the merge-time re-record failed on an unreadable forge: $(cat "$dir/merge-record.err")"
  [ ! -s "$dir/glab.log" ] || fail "the merge-time re-record read the forge: $(cat "$dir/glab.log")"
  cmp -s "$dir/marker.before" "$state/task-a.pr-poll-degraded" \
    || fail "the merge-time re-record changed the watch's degraded marker"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "the merge-time re-record did not republish a valid poll"
  pass "the merge-time re-record skips the baseline read and keeps the watch's marker"
}

test_rearm_failure_after_partial_publish_restores_watch_identities() {
  local dir state url1 url2 artifact before rc
  dir=$(make_case rearm-partial-publish-rollback)
  state="$dir/home/state"
  url1=https://gitlab.example/group/subgroup/project/-/merge_requests/1
  url2=https://gitlab.example/group/subgroup/project/-/merge_requests/2
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url1" >/dev/null 2> "$dir/initial.err" \
    || fail "could not publish initial watched MR: $(cat "$dir/initial.err")"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" || fail "initial watch was invalid"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    [ -e "$state/$artifact" ] || fail "initial watch omitted $artifact"
    printf '%s %s\n' "$artifact" "$(fm_pr_file_identity "$state/$artifact")" >> "$dir/identities.before"
  done
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
if [ "${!#}" = "$FM_TEST_FAIL_REG_DEST" ] && [ ! -e "$FM_TEST_FAIL_REG_ONCE" ]; then
  : > "$FM_TEST_FAIL_REG_ONCE"
  exit 1
fi
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  rc=0
  FM_TEST_FAIL_REG_DEST="$state/task-a.pr-poll-registration" \
    FM_TEST_FAIL_REG_ONCE="$dir/fail-once" FM_TEST_REAL_MV="$REAL_MV" \
    FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url2" > "$dir/rearm.out" 2> "$dir/rearm.err" || rc=$?
  [ "$rc" -ne 0 ] || fail "re-arm succeeded despite the forced registration publication failure"
  [ -e "$dir/fail-once" ] || fail "publication failure was not forced after a file had been published"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "the previous watch failed artifact validation after partial publication: $(cat "$dir/rearm.err")"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    before=$(awk -v a="$artifact" '$1 == a { print $2 }' "$dir/identities.before")
    [ "$(fm_pr_file_identity "$state/$artifact")" = "$before" ] \
      || fail "rollback changed the registered identity for $artifact"
    [ "$(fm_pr_file_link_count "$state/$artifact")" = 1 ] \
      || fail "rollback left a non-single-link artifact: $artifact"
  done
  pass "partial poll publication failure restores the prior watch and registered file identities"
}

test_term_during_pr_baseline_move_restores_registration() {
  local dir state url1 url2 artifact before pid rc
  dir=$(make_case term-during-pr-baseline-move)
  state="$dir/home/state"
  url1=https://gitlab.example/group/subgroup/project/-/merge_requests/1
  url2=https://gitlab.example/group/subgroup/project/-/merge_requests/2
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  write_task_meta "$dir" task-a
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=car \
    run_check_entry "$dir" task-a "$url1" >/dev/null 2>/dev/null \
    || fail "could not seed the original PR registration"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    before=$(fm_pr_file_identity "$state/$artifact")
    printf '%s %s\n' "$artifact" "$before" >> "$dir/identities.before"
  done
  cat > "$dir/fakebin/mv" <<'SH'
#!/usr/bin/env bash
case "${!#}" in
  */.fm-pr-baseline.*/task-a.meta)
    "$FM_TEST_REAL_MV" "$@" || exit 1
    : > "$FM_TEST_BASELINE_MOVE_STARTED"
    while [ ! -e "$FM_TEST_BASELINE_MOVE_RELEASE" ]; do sleep 0.01; done
    exit 0
    ;;
esac
exec "$FM_TEST_REAL_MV" "$@"
SH
  chmod +x "$dir/fakebin/mv"
  FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" FM_CONFIG_OVERRIDE="$dir/home/config" \
    FM_TEST_GUARD_LOG="$dir/guard.log" FM_TEST_GH_LOG="$dir/gh.log" \
    FM_TEST_GH_AXI_LOG="$dir/gh-axi.log" FM_TEST_GLAB_LOG="$dir/glab.log" \
    FM_TEST_GERRIT_AXI_LOG="$dir/gerrit-axi.log" FM_TEST_JQ="$REAL_JQ" \
    FM_TEST_BASELINE_MOVE_STARTED="$dir/move-started" \
    FM_TEST_BASELINE_MOVE_RELEASE="$dir/move-release" FM_TEST_REAL_MV="$REAL_MV" \
    FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success \
    PATH="$dir/fakebin:$BASE_PATH" "$PR_CHECK" task-a "$url2" \
      > "$dir/rearm.out" 2> "$dir/rearm.err" &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- test -e "$dir/move-started" || fail "re-arm did not enter baseline preservation"
  kill -TERM "$pid" || fail "could not interrupt re-arm during baseline preservation"
  : > "$dir/move-release"
  rc=0
  wait "$pid" || rc=$?
  [ "$rc" -ne 0 ] || fail "TERM-interrupted re-arm unexpectedly succeeded"
  fm_pr_poll_artifacts_valid "$state" task-a "$POLL" \
    || fail "TERM cleanup did not restore a valid prior registration: $(cat "$dir/rearm.err")"
  for artifact in task-a.meta task-a.pr-poll-degraded task-a.pr-poll-train task-a.check.sh task-a.pr-poll task-a.pr-poll-registration; do
    before=$(awk -v a="$artifact" '$1 == a { print $2 }' "$dir/identities.before")
    [ "$(fm_pr_file_identity "$state/$artifact")" = "$before" ] \
      || fail "TERM cleanup changed the old registered identity for $artifact"
  done
  pass "TERM during PR registration restores the old poll and its registered identities"
}


hung_read_gone() { case "$(ps -p "$1" -o stat= 2>/dev/null)" in ''|Z*) return 0 ;; esac; return 1; }  # a zombie counts as gone
test_gitlab_degraded_poll() {
  local dir state out rc url nojq noperl entry bindir name wide train poll_pid hung pipeline
  dir=$(make_case gitlab-degraded-poll)
  state="$dir/home/state"
  # The poll reads the merge request as JSON, so the fixture's search path
  # carries the real jq the way arming requires it.
  ln -sf "$REAL_JQ" "$dir/fakebin/jq"
  url=https://gitlab.example/group/subgroup/project/-/merge_requests/7
  write_poll_meta "$state" task-a "$url"
  fm_pr_poll_prepare "$state" task-a gitlab "$url" gitlab.example group/subgroup/project 7 "$POLL" \
    || fail "could not prepare a GitLab poll"
  fm_pr_poll_publish_prepared || fail "could not publish a GitLab poll"
  out=$(FM_TEST_GLAB_STATE=merged run_poll "$dir")
  [ "$out" = merged ] || fail "GitLab JSON poll did not emit exactly one merged line"

  # A still-open merge request whose head pipeline failed is the readable
  # trace of a merge train dropping it, and emits exactly one degraded line
  # naming the pipeline and its URL. A green or pending head pipeline, a
  # closed merge request, and a pipeline without a readable id all stay
  # silent.
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941' ] || fail "GitLab poll did not emit exactly one degraded line for a failed head pipeline: $out"
  out=$(FM_TEST_GLAB_STATE=locked FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941' ] || fail "GitLab poll did not treat a locked merge request as still open"

  # The degraded line names the failed jobs with their forge failure reasons,
  # following a failed bridge into its child pipeline, and a failed detail
  # fetch only shortens the line.
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"},{"name":"lint","status":"success"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure' ] \
    || fail "GitLab poll did not name the failed job and its reason: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
    FM_TEST_GLAB_BRIDGES='[{"name":"child","status":"failed","downstream_pipeline":{"id":77}}]' \
    FM_TEST_GLAB_CHILD_JOBS='[{"name":"e2e test","status":"failed","failure_reason":"script_failure"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure,e2e test:script_failure' ] \
    || fail "GitLab poll did not follow a failed bridge into its child pipeline: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_CHILD_PROJECT=555 \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
    FM_TEST_GLAB_BRIDGES='[{"name":"child","status":"failed","downstream_pipeline":{"id":77,"project_id":555}}]' \
    FM_TEST_GLAB_CHILD_JOBS='[{"name":"e2e test","status":"failed","failure_reason":"script_failure"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure,e2e test:script_failure' ] \
    || fail "GitLab poll did not read a cross-project child pipeline through its own project: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure\nnewline"}]' \
    run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure newline' ] \
    || fail "GitLab poll did not flatten a newline inside a job name: $out"
  # A wide failed pipeline graph spends a bounded detail budget and still
  # emits the known failure with the detail read so far.
  wide='[{"name":"c1","status":"failed","downstream_pipeline":{"id":101}},{"name":"c2","status":"failed","downstream_pipeline":{"id":102}},{"name":"c3","status":"failed","downstream_pipeline":{"id":103}},{"name":"c4","status":"failed","downstream_pipeline":{"id":104}},{"name":"c5","status":"failed","downstream_pipeline":{"id":105}},{"name":"c6","status":"failed","downstream_pipeline":{"id":106}},{"name":"c7","status":"failed","downstream_pipeline":{"id":107}},{"name":"c8","status":"failed","downstream_pipeline":{"id":108}}]'
  for train in '' gone; do
    : > "$dir/glab.log"
    rm -f "$dir/glab.log.train"
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$([ -n "$train" ] && echo success || echo failed)" \
      FM_TEST_GLAB_TRAIN="$train" FM_TEST_GLAB_BRIDGES="$wide" \
      FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
      run_poll "$dir")
    case $out in
      'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941 jobs=ruby:script_failure'*) [ -z "$train" ] || fail "GitLab train drop emitted a pipeline line: $out" ;;
      "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941") [ -n "$train" ] || fail "GitLab failed pipeline emitted a train line: $out" ;;
      *) fail "GitLab poll lost the known failure under the detail budget (train=$train): $out" ;;
    esac
    [ "$(grep -c 'api projects/.*/pipelines/' "$dir/glab.log")" -le 8 ] \
      || fail "GitLab detail reads exceeded their budget (train=$train): $(grep -c 'api projects/.*/pipelines/' "$dir/glab.log")"
  done
  # A hung detail read is cut by its own time limit, so both paths still
  # emit the known failure.
  for train in '' gone; do
    rm -f "$dir/glab.log.train"
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$([ -n "$train" ] && echo success || echo failed)" \
      FM_TEST_GLAB_TRAIN="$train" FM_TEST_GLAB_DETAIL_HANG=1 run_poll "$dir")
    case $out in
      'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941') [ -z "$train" ] || fail "GitLab train drop emitted a pipeline line under a hung detail read: $out" ;;
      "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941") [ -n "$train" ] || fail "GitLab failed pipeline emitted a train line under a hung detail read: $out" ;;
      *) fail "GitLab poll lost the known failure under a hung detail read (train=$train): $out" ;;
    esac
  done
  # A poll stopped mid-read, as the watcher's check timeout stops it with
  # TERM to the poll's process group, takes the hung read's own process
  # group down with it rather than leaving glab running after the watcher.
  rm -f "$dir/glab.log.train" "$dir/glab.log.hangpid"
  FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_DETAIL_HANG=1 \
    FM_TEST_GH_LOG="$dir/gh.log" FM_TEST_GLAB_LOG="$dir/glab.log" FM_TEST_JQ="$REAL_JQ" \
    PATH="$dir/fakebin:$BASE_PATH" \
    perl -e 'setpgrp(0, 0) or die "setpgrp: $!"; exec @ARGV or die "exec: $!"' \
    bash "$dir/home/state/task-a.check.sh" > /dev/null 2>&1 &
  poll_pid=$!
  fm_test_wait_until --while-alive "$poll_pid" -- test -s "$dir/glab.log.hangpid" || true
  hung=$(cat "$dir/glab.log.hangpid" 2>/dev/null)
  if [ -z "$hung" ] || ! kill -0 "$hung" 2>/dev/null; then
    fail "the hung GitLab detail read never started"
  fi
  kill -TERM -- "-$poll_pid" 2>/dev/null
  wait "$poll_pid" 2>/dev/null || true
  if ! fm_test_wait_until --while-alive "$hung" -- hung_read_gone "$hung"; then
    kill -KILL "$hung" 2>/dev/null
    fail "a stopped GitLab poll left its hung detail read running"
  fi
  rm -f "$dir/glab.log.hangpid"
  # Without perl no detail read can be bounded, so none is made: both paths
  # emit the known failure at once, with no job names, even when every detail
  # read would hang.
  noperl="$dir/noperl"
  mkdir -p "$noperl"
  while IFS= read -r bindir; do
    [ -d "$bindir" ] || continue
    for entry in "$bindir"/*; do
      [ -e "$entry" ] || continue
      name=$(basename "$entry")
      case $name in perl|perl5*) continue ;; esac
      [ -e "$noperl/$name" ] || ln -s "$entry" "$noperl/$name" 2>/dev/null
    done
  done <<EOF
$dir/fakebin
$(printf '%s\n' "$BASE_PATH" | tr ':' '\n')
EOF
  # Forget perl's hashed location from earlier watcher runs in this shell, so
  # the lookup below searches only the perl-free path.
  hash -r
  ! PATH="$noperl" command -v perl >/dev/null 2>&1 \
    || fail "the perl-free search path still resolved perl"
  for train in '' gone; do
    rm -f "$dir/glab.log.train"
    : > "$dir/glab.log"
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$([ -n "$train" ] && echo success || echo failed)" \
      FM_TEST_GLAB_TRAIN="$train" FM_TEST_GLAB_DETAIL_HANG=1 FM_TEST_GLAB_LOG="$dir/glab.log" \
      FM_TEST_JQ="$REAL_JQ" PATH="$noperl" bash "$dir/home/state/task-a.check.sh")
    case $out in
      'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941') [ -z "$train" ] || fail "GitLab train drop emitted a pipeline line without perl: $out" ;;
      '') [ -n "$train" ] || fail "GitLab pipeline failure was lost without perl: $out" ;;
      *) fail "GitLab poll emitted an unbounded train drop without perl (train=$train): $out" ;;
    esac
    ! grep -q 'api projects/.*/pipelines/' "$dir/glab.log" \
      || fail "GitLab poll made an unbounded detail read without perl (train=$train)"
  done
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed \
    FM_TEST_GLAB_API_FAIL=1 run_poll "$dir")
  [ "$out" = 'degraded pipeline=941 url=https://gitlab.example/group/subgroup/project/-/pipelines/941' ] \
    || fail "GitLab poll lost the degraded wake when only the detail fetch failed: $out"
  for pipeline in success running pending canceled ''; do
    out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE="$pipeline" run_poll "$dir")
    [ -z "$out" ] || fail "GitLab poll emitted for a non-failed head pipeline"
  done
  out=$(FM_TEST_GLAB_STATE=closed FM_TEST_GLAB_PIPELINE=failed run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted a degraded line for a closed merge request"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_PIPELINE_ID=0 run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted a degraded line for a pipeline without a readable id"

  # A missing-car response is ambiguous and stays silent; only a present car
  # is sufficient evidence for ontrain.
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car run_poll "$dir")
  [ "$out" = ontrain ] || fail "GitLab poll did not report a merge request on its train: $out"
  out=$(FM_TEST_GLAB_STDERR_NOTICE=1 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=car run_poll "$dir")
  [ "$out" = ontrain ] || fail "a stderr notice on a good car read spoiled the on-train report: $out"
  out=$(FM_TEST_GLAB_STDERR_NOTICE=1 FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=gone \
    FM_TEST_GLAB_TRAINS='[{"cars":[{"merge_request":{"iid":7}}]}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll treated an ambiguous car-endpoint 404 as a train drop: $out"
  out=$(FM_TEST_GLAB_STATE=locked FM_TEST_GLAB_PIPELINE=canceled FM_TEST_GLAB_TRAIN=gone FM_TEST_GLAB_DETAIL=need_rebase \
    FM_TEST_GLAB_TRAINS='[{"cars":[{"merge_request":{"iid":7}}]}]' run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll treated an ambiguous car-endpoint 404 as a train drop: $out"
  # A train drop names only the pipeline link, so a merge request never on a
  # train costs no pipeline detail reads on each poll.
  : > "$dir/glab.log"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=success FM_TEST_GLAB_TRAIN=gone \
    FM_TEST_GLAB_JOBS='[{"name":"ruby","status":"failed","failure_reason":"script_failure"}]' \
    FM_TEST_GLAB_BRIDGES='[{"name":"child","status":"failed","downstream_pipeline":{"id":77}}]' \
    FM_TEST_GLAB_CHILD_JOBS='[{"name":"e2e test","status":"failed","failure_reason":"script_failure"}]' \
    run_poll "$dir")
  [ "$out" = "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941" ] \
    || fail "GitLab train drop did not name only the pipeline link: $out"
  ! grep -q 'api projects/.*/pipelines/' "$dir/glab.log" \
    || fail "GitLab train drop read pipeline details: $(cat "$dir/glab.log")"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=merged FM_TEST_GLAB_TRAIN=gone FM_TEST_GLAB_TRAINS='[]' run_poll "$dir")
  [ "$out" = merged ] || fail "a merged MR missing from the active train list was not reported as merged: $out"
  rm -f "$dir/glab.log.train"
  : > "$dir/glab.log"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_STATE_AFTER=merged FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ "$out" = merged ] || fail "a merge between the initial MR read and a missing train car was not reported as merged: $out"
  [ "$(grep -F -c 'api projects/group%2Fsubgroup%2Fproject/merge_requests/7' "$dir/glab.log")" -eq 1 ] \
    || fail "the missing-car path did not make exactly one bounded MR-state recheck"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_STATE_AFTER=closed FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ -z "$out" ] || fail "a closed MR recheck was reported as a train drop: $out"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_RECHECK_FAIL=1 FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ "$out" = "degraded train=dropped url=$url reason=mergeable pipeline_url=https://gitlab.example/group/subgroup/project/-/pipelines/941 mr_state=unconfirmed" ] \
    || fail "an unreadable MR recheck did not preserve the drop with an unconfirmed state: $out"
  rm -f "$dir/glab.log.train"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=fail run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll emitted after a failed merge-train read"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_TRAIN=neterr run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll read a transport error mentioning 404 as a train drop: $out"
  out=$(FM_TEST_GLAB_STATE=closed FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  [ -z "$out" ] || fail "GitLab poll reported a train drop for a closed merge request"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_TRAIN=gone run_poll "$dir")
  case $out in
    'degraded pipeline=941 '*) ;;
    *) fail "a failed head pipeline did not take precedence over a train drop: $out" ;;
  esac

  # The poll reads JSON, so arming refuses without jq the same way, naming the
  # missing tool rather than arming a watch that can only stay silent.
  nojq="$dir/nojq"
  mkdir -p "$nojq"
  while IFS= read -r bindir; do
    [ -d "$bindir" ] || continue
    for entry in "$bindir"/*; do
      [ -e "$entry" ] || continue
      name=$(basename "$entry")
      [ "$name" = jq ] && continue
      [ -e "$nojq/$name" ] || ln -s "$entry" "$nojq/$name" 2>/dev/null
    done
  done <<EOF
$dir/fakebin
$(printf '%s\n' "$BASE_PATH" | tr ':' '\n')
EOF
  ! PATH="$nojq" command -v jq >/dev/null 2>&1 \
    || fail "the jq-free search path still resolved jq"
  # A poll armed before jq was required keeps its merged wake from the plain
  # state field and stays silent on everything else.
  printf '%s\n%s\n%s\n%s\n%s\n' gitlab "$url" gitlab.example group/subgroup/project 7 \
    > "$state/task-a.pr-poll"
  out=$(FM_TEST_GLAB_STATE=merged FM_TEST_GLAB_LOG="$dir/glab.log" PATH="$nojq" \
    bash "$state/task-a.check.sh")
  [ "$out" = merged ] || fail "GitLab poll lost its merged wake without jq: $out"
  out=$(FM_TEST_GLAB_STATE=opened FM_TEST_GLAB_PIPELINE=failed FM_TEST_GLAB_LOG="$dir/glab.log" PATH="$nojq" \
    bash "$state/task-a.check.sh")
  [ -z "$out" ] || fail "GitLab poll emitted a non-merged line without jq: $out"
  write_task_meta "$dir" task-b
  rc=0
  out=$(FM_ROOT_OVERRIDE="$dir/root" FM_HOME="$dir/home" \
    FM_TEST_GUARD_LOG="$dir/guard.log" PATH="$nojq" \
    "$PR_CHECK" task-b "$url" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "arming a GitLab watch succeeded with jq absent"
  case "$out" in
    *"requires jq on PATH"*) ;;
    *) fail "arming a GitLab watch with jq absent did not report the missing tool: $out" ;;
  esac
  [ ! -e "$state/task-b.check.sh" ] || fail "refused GitLab arming left a poll armed"

  pass "GitLab polls report failed head pipelines and merge-train drops with bounded detail, and arming refuses without jq"
}

test_teardown_refuses_unsafe_degraded_markers() {
  local dir artifact rc
  for artifact in pr-poll-degraded pr-poll-train; do
    dir=$(make_case "teardown-symlink-marker-$artifact")
    fm_write_meta "$dir/home/state/task-a.meta" \
      'window=firstmate:fm-task-a' 'endpoint_task_id=task-a' \
      "worktree=$dir/missing-worktree" "project=$dir/project" 'kind=ship' 'mode=local-only'
    printf 'marker target\n' > "$dir/target"
    ln -s "$dir/target" "$dir/home/state/task-a.$artifact"
    cat > "$dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "${FM_FAKE_TMUX_LOG:?}"
SH
    chmod +x "$dir/fakebin/tmux"
    rc=0
    FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$ROOT" FM_FAKE_TMUX_LOG="$dir/tmux.log" \
      PATH="$dir/fakebin:$BASE_PATH" "$TEARDOWN" task-a --force --drop-file "$(fm_test_drop_file)" \
      > "$dir/teardown.out" 2> "$dir/teardown.err" || rc=$?
    [ "$rc" -ne 0 ] || fail "teardown accepted a symlink-shaped $artifact"
    [ -e "$dir/home/state/task-a.meta" ] || fail "teardown removed metadata before $artifact refusal"
    ! grep -F 'kill-window' "$dir/tmux.log" >/dev/null 2>&1 \
      || fail "teardown killed the endpoint before $artifact refusal"
  done

  pass "teardown refuses unsafe degraded and train markers before lifecycle cleanup"
}

fm_test_only

test_arming_baselines_an_already_degraded_change
test_rearm_failure_after_partial_publish_restores_watch_identities
test_term_during_pr_baseline_move_restores_registration
test_gitlab_degraded_poll
test_teardown_refuses_unsafe_degraded_markers
