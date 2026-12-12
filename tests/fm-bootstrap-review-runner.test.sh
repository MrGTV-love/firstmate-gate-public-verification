#!/usr/bin/env bash
# bin/fm-bootstrap.sh's REVIEW_RUNNER diagnostic.
#
# Automatic review is a per-home opt-in, so a home that never named a runner,
# or wrote `off`, stays silent at session start; when a named runner is
# relative, unreadable, or not executable while a registered ship PR exists,
# every session start prints one REVIEW_RUNNER line naming the reason and the
# tasks, and naming a usable runner (or removing the broken setting) silences it.
# bin/fm-pr-auto-review.py runner-check owns the rule; this suite drives it
# through the bootstrap detect-only pass a session start runs.
set -u

# shellcheck source=tests/lib.sh disable=SC1091
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-bootstrap-review-runner)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)
fm_git_identity fmtest fmtest@example.invalid

# A home with its own state, config and data, and a clean Firstmate root on its
# default branch, so only this suite's subject can differ between runs.
make_home() {  # <case_dir>
  mkdir -p "$1/home/state" "$1/home/config" "$1/home/data"
  git init -q -b main "$1/root"
  git -C "$1/root" commit -q --allow-empty -m initial
}

# Only REVIEW_RUNNER lines are this suite's subject; missing tools on a host
# print their own lines.
review_runner_lines() {  # <case_dir> [env options and assignments...]
  local case_dir=$1
  shift
  env "$@" FM_HOME="$case_dir/home" FM_ROOT_OVERRIDE="$case_dir/root" \
    FM_STATE_OVERRIDE="$case_dir/home/state" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_DATA_OVERRIDE="$case_dir/home/data" FM_BOOTSTRAP_DETECT_ONLY=1 FM_BOOTSTRAP_NETWORK=skip \
    bash "$ROOT/bin/fm-bootstrap.sh" 2>/dev/null | grep '^REVIEW_RUNNER:' || true
}

test_only_a_named_runner_that_cannot_run_is_reported_at_session_start() {
  local case_dir out
  case_dir="$TMP_ROOT/review-runner"
  make_home "$case_dir"
  out=$(review_runner_lines "$case_dir" -u FM_REVIEW_RUNNER)
  [ -z "$out" ] || fail "a home with no registered ship PR must stay silent, got: $out"
  printf '%s\n' kind=ship mode=direct-PR pr=https://github.com/example/repo/pull/7 > "$case_dir/home/state/ship-a.meta"
  printf '%s\n' kind=scout mode=no-mistakes pr=https://github.com/example/repo/pull/8 > "$case_dir/home/state/scout-b.meta"
  out=$(review_runner_lines "$case_dir" -u FM_REVIEW_RUNNER)
  [ -z "$out" ] || fail "a home that never opted in to automatic review must stay silent, got: $out"
  printf '%s\n' off > "$case_dir/home/config/review-runner"
  out=$(review_runner_lines "$case_dir" -u FM_REVIEW_RUNNER)
  [ -z "$out" ] || fail "config/review-runner off is a deliberate opt-out and must stay silent, got: $out"
  printf '%s\n' relative/run-review.sh > "$case_dir/home/config/review-runner"
  out=$(review_runner_lines "$case_dir" -u FM_REVIEW_RUNNER)
  [ "$out" = "REVIEW_RUNNER: review runner unavailable: relative/run-review.sh is not an absolute path; 1 registered ship PR(s) get no automatic review (ship-a); name an absolute executable runner in FM_REVIEW_RUNNER or config/review-runner" ] \
    || fail "a relative runner with a registered ship PR must be one REVIEW_RUNNER line naming the task, got: $out"
  printf '#!/bin/sh\nexit 0\n' > "$case_dir/run-review.sh"
  chmod +x "$case_dir/run-review.sh"
  printf '%s\n' "$case_dir/run-review.sh" > "$case_dir/home/config/review-runner"
  out=$(review_runner_lines "$case_dir" -u FM_REVIEW_RUNNER)
  [ -z "$out" ] || fail "a usable config/review-runner must silence the diagnostic, got: $out"
  rm -f "$case_dir/home/config/review-runner"
  out=$(review_runner_lines "$case_dir" FM_REVIEW_RUNNER="$case_dir/run-review.sh")
  [ -z "$out" ] || fail "a usable FM_REVIEW_RUNNER must silence the diagnostic, got: $out"
  pass "only a named runner that cannot run is a REVIEW_RUNNER line at session start while a registered ship PR exists; unset and off stay silent"
}

test_only_a_named_runner_that_cannot_run_is_reported_at_session_start
