#!/usr/bin/env bash
# Behavior tests for bin/fm-prepush-check.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-prepush-check)

init_repo() {
  local dir=$1
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "Test"
  git -C "$dir" remote add origin "https://example.com/owner/repo.git"
  printf 'base\n' > "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "base"
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
}

add_branch_commit() {
  local dir=$1
  git -C "$dir" checkout -q -b feature/test
  printf 'change\n' >> "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "feature commit"
}

run_check() {
  local dir=$1 path=$2
  shift 2
  (cd "$dir" && PATH="$path" /bin/bash "$ROOT/bin/fm-prepush-check.sh" "$@" 2>&1)
}

make_runner_bin() {
  local bin=$1 log=$2
  mkdir -p "$bin"
  cat > "$bin/pre-commit" <<EOF
#!/usr/bin/env bash
printf '%s\n' "\$*" >> "$log"
exit "\${FAKE_PRECOMMIT_RC:-0}"
EOF
  printf '#!/usr/bin/env bash\nexit 1\n' > "$bin/uv"
  chmod +x "$bin/pre-commit" "$bin/uv"
}

test_help_and_parse() {
  local out rc
  out=$(bash -n "$ROOT/bin/fm-prepush-check.sh" 2>&1); rc=$?
  expect_code 0 "$rc" "bash -n bin/fm-prepush-check.sh must succeed (got: $out)"
  out=$(bash "$ROOT/bin/fm-prepush-check.sh" --help 2>&1); rc=$?
  expect_code 0 "$rc" "--help must exit 0"
  assert_contains "$out" "Usage: fm-prepush-check.sh" "help should show usage"
  pass "fm-prepush-check: parse and --help"
}

test_non_git_dir_fails_closed() {
  local dir="$TMP_ROOT/not-a-repo" out rc
  mkdir -p "$dir"
  out=$(GIT_CEILING_DIRECTORIES="$TMP_ROOT" run_check "$dir" "$PATH"); rc=$?
  expect_code 1 "$rc" "non-git directory must fail closed"
  assert_contains "$out" "not a git repository" "non-git diagnostic should be clear"
  pass "fm-prepush-check: non-git directory fails closed"
}

test_no_precommit_config_exits_zero() {
  local dir="$TMP_ROOT/no-config" out rc
  init_repo "$dir"
  add_branch_commit "$dir"
  out=$(run_check "$dir" "$PATH"); rc=$?
  expect_code 0 "$rc" "repo without .pre-commit-config.yaml should exit 0 (got: $out)"
  assert_contains "$out" "no .pre-commit-config.yaml" "skip message should explain why"
  pass "fm-prepush-check: missing .pre-commit-config.yaml skips cleanly"
}

test_head_matches_base_exits_zero() {
  local dir="$TMP_ROOT/clean-base" out rc
  init_repo "$dir"
  printf 'repos: []\n' > "$dir/.pre-commit-config.yaml"
  git -C "$dir" add .pre-commit-config.yaml
  git -C "$dir" commit -q -m "add config"
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
  out=$(run_check "$dir" "$PATH"); rc=$?
  expect_code 0 "$rc" "HEAD == base should exit 0 (got: $out)"
  assert_contains "$out" "HEAD matches merge-base" "clean-base message should be printed"
  pass "fm-prepush-check: HEAD matching merge-base skips cleanly"
}

test_missing_runner_with_default_stage_hooks_fails_closed() {
  local dir="$TMP_ROOT/missing-runner" fakebin="$TMP_ROOT/empty-bin" out rc tool
  init_repo "$dir"
  add_branch_commit "$dir"
  printf 'repos:\n  - repo: local\n    hooks:\n      - id: sample\n        name: sample\n        entry: "true"\n        language: system\n' > "$dir/.pre-commit-config.yaml"
  mkdir -p "$fakebin"
  for tool in git awk sort; do ln -s "$(command -v "$tool")" "$fakebin/$tool"; done
  out=$(run_check "$dir" "$fakebin"); rc=$?
  expect_code 1 "$rc" "missing runner must fail closed (got: $out)"
  assert_contains "$out" "neither 'uv run pre-commit' nor 'pre-commit' is available" "missing runner diagnostic should name both"
  pass "fm-prepush-check: missing runner fails closed for hooks with default stages"
}

test_runner_receives_push_metadata_and_propagates_status() {
  local dir="$TMP_ROOT/with-runner" fakebin="$TMP_ROOT/fake-bin" log="$TMP_ROOT/runner.log"
  local base_sha head_sha out rc
  init_repo "$dir"
  git -C "$dir" remote set-url --push origin "https://example.com/owner/push.git"
  base_sha=$(git -C "$dir" rev-parse HEAD)
  add_branch_commit "$dir"
  head_sha=$(git -C "$dir" rev-parse HEAD)
  printf 'repos: []\n' > "$dir/.pre-commit-config.yaml"
  make_runner_bin "$fakebin" "$log"

  out=$(run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 0 "$rc" "passing pre-commit must exit 0 (got: $out)"
  [ "$(cat "$log")" = "run --hook-stage pre-push --from-ref $base_sha --to-ref $head_sha --local-branch refs/heads/feature/test --remote-branch refs/heads/feature/test --remote-name origin --remote-url https://example.com/owner/push.git" ] \
    || fail "runner must receive push-equivalent pre-push args once (got: $(cat "$log"))"

  out=$(FAKE_PRECOMMIT_RC=1 run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 1 "$rc" "failing hook must exit 1 (got: $out)"
  pass "fm-prepush-check: push metadata and failure propagation"
}

test_uv_runner_is_preferred_without_project_files() {
  local dir="$TMP_ROOT/uv-runner" fakebin="$TMP_ROOT/uv-bin" log="$TMP_ROOT/uv.log" direct="$TMP_ROOT/uv-direct.log"
  local out rc
  init_repo "$dir"
  add_branch_commit "$dir"
  printf 'repos: []\n' > "$dir/.pre-commit-config.yaml"
  make_runner_bin "$fakebin" "$direct"
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\n' "$log" > "$fakebin/uv"

  out=$(run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 0 "$rc" "uv runner must succeed (got: $out)"
  assert_contains "$(cat "$log")" "run pre-commit run --hook-stage pre-push" "hooks must run through uv"
  [ ! -f "$direct" ] || fail "direct pre-commit must not run when uv run pre-commit works"
  pass "fm-prepush-check: uv run pre-commit is preferred"
}

test_explicit_base_ref() {
  local dir="$TMP_ROOT/explicit-base" fakebin="$TMP_ROOT/fake-bin-base" log="$TMP_ROOT/base.log"
  local parent_sha out rc
  init_repo "$dir"
  git -C "$dir" checkout -q -b stacked/parent
  printf 'parent\n' >> "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" commit -q -m "parent seam"
  parent_sha=$(git -C "$dir" rev-parse HEAD)

  git -C "$dir" checkout -q -b stacked/child
  printf 'child\n' > "$dir/child.txt"
  git -C "$dir" add child.txt
  git -C "$dir" commit -q -m "child seam"
  printf 'repos:\n  - repo: local\n    hooks:\n      - id: sample\n        stages: [pre-push]\n' > "$dir/.pre-commit-config.yaml"

  make_runner_bin "$fakebin" "$log"

  out=$(run_check "$dir" "$fakebin:$PATH" --base stacked/parent); rc=$?
  expect_code 0 "$rc" "--base stacked/parent must succeed (got: $out)"
  assert_contains "$(cat "$log")" "--from-ref $parent_sha --to-ref $(git -C "$dir" rev-parse HEAD)" "--base must compute merge-base against explicit parent branch"
  pass "fm-prepush-check: explicit --base resolves stacked parent merge-base"
}

# Writes <lines> numbered lines to <file> and commits it.
commit_lines() {  # <dir> <file> <lines>
  awk -v n="$3" 'BEGIN { for (i = 1; i <= n; i++) print "line " i }' > "$1/$2"
  git -C "$1" add -- "$2"
  git -C "$1" commit -q -m "add $2"
}

# Size is reported for the reviewer and never fails the check: the count and
# the 10 largest files print and hooks still run, including for a diff far above
# the retired 3000-line ceiling run with the --brief path a brief scaffolded
# under that budget still passes.
test_size_is_reported_and_never_fails() {
  local dir="$TMP_ROOT/size" fakebin="$TMP_ROOT/size-bin" log="$TMP_ROOT/size.log" brief="$TMP_ROOT/old-brief.md" out rc i total
  init_repo "$dir"
  git -C "$dir" checkout -q -b feature/size
  for i in 1 2 3 4 5 6 7 8 9 10 11 12; do commit_lines "$dir" "f$i.txt" "$i"; done
  printf 'changed\n' > "$dir/README.md"
  git -C "$dir" commit -qam "edit readme"
  total=$(git -C "$dir" diff --numstat origin/main HEAD | awk '{ t += $1 + $2 } END { print t }')
  [ "$total" = 80 ] || fail "fixture should change 80 lines (got $total)"
  printf 'repos: []\n' > "$dir/.pre-commit-config.yaml"
  make_runner_bin "$fakebin" "$log"

  out=$(run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 0 "$rc" "a reported diff must pass (got: $out)"
  assert_contains "$out" "changed lines 80 (" "the changed-line count must be printed"
  assert_contains "$out" "f12.txt" "the largest file must be listed"
  assert_contains "$out" "f3.txt" "the tenth largest file must be listed"
  assert_not_contains "$out" "f2.txt" "only the 10 largest files may be listed"
  [ -s "$log" ] || fail "hooks must run after the size report"

  rm -f "$log"
  commit_lines "$dir" big.txt 4000
  printf '# Task\n## Definition Of Done (task)\nPR size budget: 5 changed lines\n' > "$brief"
  out=$(run_check "$dir" "$fakebin:$PATH" --brief "$brief"); rc=$?
  expect_code 0 "$rc" "an oversized diff must still pass (got: $out)"
  assert_contains "$out" "changed lines 4080 (" "the oversized count must be printed"
  assert_contains "$out" "big.txt" "the oversized file must be listed"
  assert_not_contains "$out" "FAIL" "size must never fail the check"
  [ -s "$log" ] || fail "hooks must run after an oversized diff"
  pass "fm-prepush-check: size is reported with the largest files and never fails"
}

# The merge check uses the base tip, not the merge-base: a base that moved in
# conflict fails with the paths, and a clean merge prints the merged tree.
test_merge_with_current_base() {
  local dir="$TMP_ROOT/merge" fakebin="$TMP_ROOT/merge-bin" log="$TMP_ROOT/merge.log" out rc tree
  init_repo "$dir"
  git -C "$dir" checkout -q -b feature/merge
  printf 'feature\n' > "$dir/README.md"
  git -C "$dir" commit -qam "feature edit"
  git -C "$dir" checkout -q main
  printf 'main\n' > "$dir/README.md"
  git -C "$dir" commit -qam "main edit"
  commit_lines "$dir" other.txt 2
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
  git -C "$dir" checkout -q feature/merge
  printf 'repos: []\n' > "$dir/.pre-commit-config.yaml"
  make_runner_bin "$fakebin" "$log"

  out=$(run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 1 "$rc" "a merge conflict with current base must fail (got: $out)"
  assert_contains "$out" "FAIL: HEAD conflicts with origin/main" "the conflict must name the base"
  assert_contains "$out" "  README.md" "the conflict must list the conflicting path"
  assert_contains "$out" "changed lines 2 (" "the size report must still print beside a conflict"
  [ ! -e "$log" ] || fail "hooks must not run after a merge conflict"

  git -C "$dir" checkout -q main
  git -C "$dir" reset -q --hard HEAD~2
  commit_lines "$dir" other.txt 2
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
  git -C "$dir" checkout -q feature/merge
  out=$(run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 0 "$rc" "a clean merge with current base must pass (got: $out)"
  tree=$(printf '%s\n' "$out" | sed -n 's/^merge_tree=//p')
  [ -n "$tree" ] || fail "a clean merge must print merge_tree=<tree-id> (got: $out)"
  [ "$(git -C "$dir" show "$tree:README.md")" = feature ] || fail "the merge tree must carry the branch change"
  [ "$(git -C "$dir" show "$tree:other.txt" | wc -l | tr -d ' ')" = 2 ] || fail "the merge tree must carry the base change"
  [ -s "$log" ] || fail "hooks must run after a clean merge"
  pass "fm-prepush-check: merge conflict with current base fails; clean merge prints its tree"
}

# The preflight a direct-PR brief renders reports the diff size against the
# base, runs the merge check, and passes without any budget.
test_rendered_direct_pr_preflight_reports_size_against_base() {
  local home="$TMP_ROOT/render-home" origin="$TMP_ROOT/render-origin.git" dir="$TMP_ROOT/render-work"
  local brief preflight out rc
  git init -q --bare -b main "$origin"
  git clone -q "$origin" "$dir" 2>/dev/null
  git -C "$dir" config user.email "test@example.com"
  git -C "$dir" config user.name "Test"
  commit_lines "$dir" base.txt 1
  git -C "$dir" push -q origin main
  git -C "$dir" checkout -q -b feature/render
  commit_lines "$dir" work.txt 5
  mkdir -p "$home/data"
  FM_HOME="$home" bash "$ROOT/bin/fm-brief.sh" render-preflight demo --mode direct-PR >/dev/null \
    || fail "fm-brief.sh direct-PR scaffold failed"
  brief="$home/data/render-preflight/brief.md"
  # shellcheck disable=SC2016 # Backticks are literal markdown in the brief.
  preflight=$(sed -n 's/^Run `\(.*fm-prepush-check\.sh\)` (when present).*/\1/p' "$brief")
  [ -n "$preflight" ] || fail "the brief rendered no preflight command"
  out=$(cd "$dir" && bash "$ROOT/$preflight" 2>&1); rc=$?
  expect_code 0 "$rc" "the rendered preflight must pass (got: $out)"
  assert_contains "$out" "changed lines 5 (" "the rendered preflight must report the diff size"
  assert_contains "$out" "merge_tree=" "the rendered preflight must run the merge check"
  pass "fm-prepush-check: the rendered direct-PR preflight reports size against the base"
}

# A repository that ships the fast CI guards gets each one run against the
# merge-base before its hooks; one failing guard still lets the others run, then
# refuses the push before any hook.
test_ci_guards_run_against_merge_base() {
  local dir="$TMP_ROOT/ci-guards" fakebin="$TMP_ROOT/ci-guards-bin" log="$TMP_ROOT/ci-guards.log"
  local hooks="$TMP_ROOT/ci-guards-hooks.log" base_sha script out rc
  init_repo "$dir"
  mkdir -p "$dir/bin"
  for script in fm-pr-guards.sh fm-test-run.sh fm-lint.sh; do
    cat > "$dir/bin/$script" <<EOF
#!/usr/bin/env bash
printf '%s %s\n' "\${0##*/}" "\$*" >> "$log"
[ "\${FAIL_GUARD:-}" != "\${0##*/}" ] || { echo "CI says no"; exit 1; }
EOF
    chmod +x "$dir/bin/$script"
  done
  git -C "$dir" add bin
  git -C "$dir" commit -q -m "ship guards"
  git -C "$dir" update-ref refs/remotes/origin/main HEAD
  base_sha=$(git -C "$dir" rev-parse HEAD)
  add_branch_commit "$dir"
  printf 'repos: []\n' > "$dir/.pre-commit-config.yaml"
  make_runner_bin "$fakebin" "$hooks"

  out=$(run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 0 "$rc" "passing CI guards must pass (got: $out)"
  [ "$(cat "$log")" = "fm-pr-guards.sh --base $base_sha
fm-test-run.sh --check-coverage
fm-lint.sh --changed-base $base_sha" ] || fail "each guard must run once against the merge-base (got: $(cat "$log"))"
  assert_contains "$out" "CI_GUARD bin/fm-test-run.sh rc=0 secs=" "each guard must report its status and time"
  [ -s "$hooks" ] || fail "hooks must run after the CI guards pass"

  rm -f "$log" "$hooks"
  out=$(FAIL_GUARD=fm-pr-guards.sh run_check "$dir" "$fakebin:$PATH"); rc=$?
  expect_code 1 "$rc" "a failing CI guard must refuse the push (got: $out)"
  assert_contains "$out" "CI says no" "the guard's own CI message must be printed"
  assert_contains "$out" "CI_GUARD bin/fm-pr-guards.sh rc=1" "the failing guard must be named"
  [ "$(wc -l < "$log" | tr -d ' ')" = 3 ] || fail "every guard must run after one fails (got: $(cat "$log"))"
  [ ! -e "$hooks" ] || fail "hooks must not run after a CI guard failure"
  pass "fm-prepush-check: CI guards run against the merge-base and refuse the push on failure"
}

test_help_and_parse
test_non_git_dir_fails_closed
test_no_precommit_config_exits_zero
test_head_matches_base_exits_zero
test_missing_runner_with_default_stage_hooks_fails_closed
test_runner_receives_push_metadata_and_propagates_status
test_uv_runner_is_preferred_without_project_files
test_explicit_base_ref
test_size_is_reported_and_never_fails
test_merge_with_current_base
test_rendered_direct_pr_preflight_reports_size_against_base
test_ci_guards_run_against_merge_base

test_direct_pr_preflight_and_caller_grep() {
  local brief_home="$TMP_ROOT/brief-home" default_brief stacked_brief
  mkdir -p "$brief_home/data"
  FM_HOME="$brief_home" bash "$ROOT/bin/fm-brief.sh" preflight-default demo --mode direct-PR >/dev/null \
    || fail "fm-brief.sh default direct-PR scaffold failed"
  default_brief="$brief_home/data/preflight-default/brief.md"
  assert_contains "$(cat "$default_brief")" "bin/fm-prepush-check.sh" "direct-PR brief should require local pre-push check"
  assert_contains "$(cat "$default_brief")" "grep all callers and tests for any changed contract" "direct-PR brief should require caller and test grep before pushing"

  FM_HOME="$brief_home" bash "$ROOT/bin/fm-brief.sh" preflight-stacked demo --mode direct-PR --base-branch feat/seam-1 >/dev/null \
    || fail "fm-brief.sh stacked direct-PR scaffold failed"
  stacked_brief="$brief_home/data/preflight-stacked/brief.md"
  assert_contains "$(cat "$stacked_brief")" "bin/fm-prepush-check.sh" "stacked direct-PR brief should require local pre-push check"
  assert_contains "$(cat "$stacked_brief")" "--base feat/seam-1" "stacked direct-PR brief should target its base branch"
  pass "fm-prepush-check: direct-PR briefs include local pre-push check, caller grep, and stacked base"
}

test_direct_pr_preflight_and_caller_grep
