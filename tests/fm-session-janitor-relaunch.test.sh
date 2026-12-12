#!/usr/bin/env bash
# fm-control.sh relaunch restores a worker whose Herdr pane the session janitor
# closed. The retained tmux pane case lives in tests/fm-session-janitor.test.sh.
# Shared fixtures: tests/fm-control-relaunch-helpers.sh.

# shellcheck source=tests/fm-control-relaunch-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-relaunch-helpers.sh"
trap relaunch_cleanup EXIT

test_relaunch_restores_a_janitor_closed_herdr_pane() {
  local dir id ses out rc=0
  recovery_case_or_skip janitor-closed-herdr rl90janitor '' '%none' || {
    echo "skip - herdr relaunch needs jq (the herdr adapter parses JSON with it)"
    return 0
  }
  dir=$HERDR_CASE_DIR id=$HERDR_CASE_ID ses=$HERDR_CASE_SESSION
  # The server is running and the closed pane is structurally gone.
  rm -f "$dir/fake/herdr-stopped"
  printf 'gen=g1\n' > "$dir/home/state/$id.control-exit"
  printf 'task=%s\ngen=g1\nspawn_gen=%s\nwindow=%s:%%7\nstage=pane-closed\nts=1\n' \
    "$id" "$(meta_field "$dir" "$id" spawn_gen)" "$ses" > "$dir/home/state/$id.janitor-exit"

  out=$(run_control "$dir" "$id" relaunch --note "post-janitor resume") || rc=$?
  expect_code 0 "$rc" "relaunch must restore a janitor-closed Herdr pane"$'\n'"$out"
  assert_present "$dir/fake/herdr-created-tabs" "relaunch did not create a replacement Herdr pane"
  [ "$(meta_field "$dir" "$id" window)" = "$ses:%9" ] \
    || fail "the record should name the replacement pane, got $(meta_field "$dir" "$id" window)"
  pass "relaunch restores a worker whose Herdr pane the janitor closed"
}

test_ordinary_exit_and_live_relaunch_never_call_janitor_helpers() {
  local dir verb out rc
  for verb in exit relaunch; do
    set -- "$verb"
    [ "$verb" = exit ] || set -- "$verb" --note "plain resume"
    dir=$(new_case "plain-$verb" "rl91$verb")
    add_ship_task "$dir" "rl91$verb" claude
    rc=0
    out=$(run_control "$dir" "rl91$verb" "$@") || rc=$?
    expect_code 0 "$rc" "an ordinary $verb of a live worker must succeed"$'\n'"$out"
    assert_not_contains "$out" "command not found" "an ordinary $verb must not call janitor-only helpers"
  done
  pass "ordinary exit and live relaunch succeed without the janitor library"
}

janitor_relaunch_test_cases=(
  test_ordinary_exit_and_live_relaunch_never_call_janitor_helpers
  test_relaunch_restores_a_janitor_closed_herdr_pane
)

fm_test_run_cases "${janitor_relaunch_test_cases[@]}" -- "$@"
