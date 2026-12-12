#!/usr/bin/env bash
# Contract tests for bin/fm-test-run.sh - the single owner of behavior suite
# selection, portable lane composition, bounded concurrency, budgets, timing
# markers, JSON artifacts, coverage guard, and aggregate exit status.
#
# These tests intentionally exercise the runner with fixtures, --list, and
# focused scheduler checks, not the complete Firstmate suite.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"

POOL_TMP=$(fm_test_tmproot fm-test-run-pool)
REAL_PYTHON=$(python3 -c 'import sys; print(sys.executable)')
mkdir -p "$POOL_TMP/bin"
printf '#!%s\n' "$REAL_PYTHON" >"$POOL_TMP/bin/python3"
cat >>"$POOL_TMP/bin/python3" <<'PY'
import os, runpy, sys
if len(sys.argv) > 1 and os.path.basename(sys.argv[1]) == "fm-cpu-pass.py":
    os.cpu_count = lambda: 4
    sys.argv = sys.argv[1:]
    runpy.run_path(sys.argv[0], run_name="__main__")
else:
    os.execv(sys.executable, [sys.executable] + sys.argv[1:])
PY
chmod +x "$POOL_TMP/bin/python3"
export PATH="$POOL_TMP/bin:$PATH"

init_changed_fixture_repo() {
  local repo=$1 script
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh" && cp -R "$ROOT/tests/manifests" "$repo/tests/"
  cp "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  for script in \
    fm-brief.test.sh \
    fm-ask-user-authority.test.sh \
    fm-documentation-audiences.test.sh \
    fm-test-isolation-proof.test.sh \
    fm-test-run.test.sh \
    fm-test-fixtures.test.sh \
    fm-arm-pretool-check.test.sh \
    fm-daemon.test.sh \
    fm-harness-adapter-instructions-live-e2e.test.sh \
    fm-harness-adapter-references.test.sh \
    fm-backend-herdr-smoke.test.sh \
    fm-secondmate-safety.test.sh \
    fm-session-start.test.sh \
    fm-supervision-events.test.sh \
    fm-omp-reboot-live-e2e.test.sh \
    fm-omp-composer-box-live-e2e.test.sh \
    fm-composer-native-band.test.sh \
    fm-composer-native-continuation.test.sh \
    fm-composer-native-idle-hint.test.sh \
    fm-task-inbox.test.sh \
    fm-wake-queue.test.sh \
    fm-afk-pi-herdr-return-e2e.test.sh \
    fm-backend.test.sh \
    fm-pr-merge.test.sh \
    fm-procevent-quota.test.sh \
    fm-quota-choose.test.sh \
    fm-pi-watch-extension.test.sh \
    fm-pi-windows-shell-invocation.test.sh \
    fm-afk-return.test.sh \
    fm-bearings-snapshot.test.sh \
    fm-backend-cmux.test.sh \
    fm-backend-zellij.test.sh \
    fm-control-herdr-smoke.test.sh \
    fm-backend-orca.test.sh; do
    printf '#!/usr/bin/env bash\n# tests/lib.sh\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  : >"$repo/tests/lib.sh"
  : >"$repo/tests/fm-backend-herdr-eventwait.test.py"
  : >"$repo/bin/fm-supervisor-target-lib.sh"
  : >"$repo/bin/fm-control-lib.sh"
  : >"$repo/bin/fm-timeout-lib.sh"
  : >"$repo/bin/fm-launch-proof-lib.sh"
  : >"$repo/bin/fm-reboot-recover.sh"
  : >"$repo/bin/fm-composer-lib.sh"
  : >"$repo/bin/fm-procevent-quota.sh"
  : >"$repo/bin/fm-quota-axi-lib.sh"
  : >"$repo/bin/fm-quota-choose.sh"
  : >"$repo/bin/unmapped-source.sh"
  # A shared top-level test fixture read by two suites in different families,
  # beside a tests/ file nothing reads at all.
  : >"$repo/tests/shared-probe-fixture.sh"
  : >"$repo/tests/unread-thing.sh"
  printf '# shared-probe-fixture.sh\n' >>"$repo/tests/fm-pr-merge.test.sh"
  printf '# shared-probe-fixture.sh\n' >>"$repo/tests/fm-secondmate-safety.test.sh"
  # A nested fixture whose consuming suite names only the fixture directory,
  # the shape the tests/fixtures/<dir>/ arm is keyed for.
  mkdir -p "$repo/tests/fixtures/demo"
  : >"$repo/tests/fixtures/demo/demo-fixture.sh"
  printf '# tests/fixtures/demo\n' >>"$repo/tests/fm-backend-orca.test.sh"
  # A shared helper with no curated family of its own, named by exactly ONE
  # script of the expensive real-Herdr family and consumed by one curated
  # watcher script. This is the shape that made a one-line helper change select
  # every real-Herdr E2E.
  : >"$repo/bin/shared-probe-lib.sh"
  printf '# shared-probe-lib.sh\n' >>"$repo/tests/fm-backend-herdr-smoke.test.sh"
  # shellcheck disable=SC2016  # literal fixture text: the reference must reach
  # the file verbatim so the changed-file scan can find it, not expand here.
  printf '. "$ROOT/bin/shared-probe-lib.sh"\n' >"$repo/bin/fm-watch-probe.sh"
  printf '# .claude/settings.json\n# .pi/extensions/fm-primary-turnend-guard.ts\n' \
    >>"$repo/tests/fm-arm-pretool-check.test.sh"
  printf '# .pi/extensions/fm-primary-pi-watch.ts\n' >>"$repo/tests/fm-pi-watch-extension.test.sh"
  mkdir -p \
    "$repo/.agents/skills/example" \
    "$repo/.agents/skills/harness-adapters/references/common" \
    "$repo/.claude" "$repo/.pi/extensions" "$repo/docs" "$repo/src"
  : >"$repo/.agents/skills/example/SKILL.md"
  : >"$repo/.agents/skills/harness-adapters/SKILL.md"
  : >"$repo/.agents/skills/harness-adapters/references/common/dispatch.md"
  : >"$repo/.claude/settings.json"
  : >"$repo/.pi/extensions/fm-primary-pi-watch.ts"
  : >"$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  mkdir -p "$repo/.pi/extensions/lib"
  : >"$repo/.pi/extensions/lib/fm-operational-input.ts"
  : >"$repo/docs/fm-test-isolation-proof.md"
  : >"$repo/CONTRIBUTING.md"
  : >"$repo/src/unmapped.ts"
  git -C "$repo" init -q
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
}

# The real-Treehouse cases were moved out of backend-dispatch and pr-forge scripts, so every owner change that selected
# them there must still select them; a change no moved case ever depended on must not.
test_changed_owners_of_the_moved_real_treehouse_cases_select_them() {
  local tmp repo listed source script
  local -a scripts=(fm-spawn-real-treehouse fm-spawn-acquisition-real-treehouse fm-control-relaunch-real-treehouse fm-teardown-pool-real-treehouse)
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-real-treehouse-selection.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  mkdir -p "$repo/bin/backends"
  for script in "${scripts[@]}"; do
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$script.test.sh"
    chmod +x "$repo/tests/$script.test.sh"
  done
  for source in backends/tmux.sh backends/herdr.sh fm-control-lib.sh fm-teardown-nested-lib.sh fm-teardown.sh fm-spawn.sh fm-model-index.sh fm-watch.sh; do
    : >"$repo/bin/$source"
  done
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm real-treehouse-selection-fixture

  for source in backends/tmux.sh backends/herdr.sh fm-control-lib.sh fm-teardown-nested-lib.sh fm-teardown.sh fm-spawn.sh fm-model-index.sh fm-watch.sh; do
    printf '\n' >"$repo/bin/$source"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$source changed selection failed"
    for script in "${scripts[@]}"; do
      if [ "$source" = fm-watch.sh ]; then
        assert_not_contains "$listed" "tests/$script.test.sh" "$source does not select $script"
      elif [ "$source" = fm-model-index.sh ]; then
        [ "$script" != fm-control-relaunch-real-treehouse ] \
          || assert_contains "$listed" "tests/$script.test.sh" "$source selects $script, as it selected its old host script"
      else
        assert_contains "$listed" "tests/$script.test.sh" "$source selects $script"
      fi
    done
    : >"$repo/bin/$source"
  done

  rm -rf "$tmp"
  pass "every owner change that selected a moved real-Treehouse case still selects it, and an unrelated change does not"
}
# A helper that a suite loads with a real `.` line, and that sources a helper of its own, is followed by both helper
# rules: a bin path on a code line of the helper (by source edge) or only in its comment (by name) selects every suite
# that sources it. A path named only by a helper of the base library (tests/lib.sh sources it) is not followed, so it
# stays unmapped and the plan is the complete suite rather than a reference selection.
test_changed_selection_follows_a_really_sourced_helper() {
  local tmp repo listed rc script probe
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-real-source.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  # shellcheck disable=SC2016  # literal fixture text: the source lines must reach the files verbatim.
  printf '. "$ROOT/tests/git-config-helpers.sh"\n' >"$repo/tests/lib.sh"
  printf '# bin/fm-demo-base-probe.sh\n' >>"$repo/tests/git-config-helpers.sh"
  # The helper sources a helper of its own, so it is the from end of a source edge as well as the to end.
  # shellcheck disable=SC2016  # literal fixture text, as above.
  printf '. "$ROOT/tests/fm-demo-inner-helpers.sh"\nprobe=bin/fm-demo-code-probe.sh\n# bin/fm-demo-comment-probe.sh\n' \
    >"$repo/tests/fm-demo-real-helpers.sh"
  : >"$repo/tests/fm-demo-inner-helpers.sh"
  for script in fm-demo-real.test.sh fm-demo-real-edge.test.sh; do
    # shellcheck disable=SC2016  # literal fixture text, as above.
    printf '#!/usr/bin/env bash\n. "$ROOT/tests/lib.sh"\n. "$ROOT/tests/fm-demo-real-helpers.sh"\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  # shellcheck disable=SC2016  # literal fixture text, as above.
  printf '#!/usr/bin/env bash\n. "$ROOT/tests/lib.sh"\n' >"$repo/tests/fm-demo-real-unrelated.test.sh"
  chmod +x "$repo/tests/fm-demo-real-unrelated.test.sh"
  for probe in code comment base; do : >"$repo/bin/fm-demo-$probe-probe.sh"; done
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm real-source-fixture

  for probe in code comment; do
    printf '\n' >>"$repo/bin/fm-demo-$probe-probe.sh"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "bin/fm-demo-$probe-probe.sh, named on a $probe line of a sourced helper, failed changed selection"
    for script in fm-demo-real.test.sh fm-demo-real-edge.test.sh; do
      assert_contains "$listed" "tests/$script" "bin/fm-demo-$probe-probe.sh selects $script through its sourced helper"
    done
    assert_not_contains "$listed" "tests/fm-demo-real-unrelated.test.sh" "bin/fm-demo-$probe-probe.sh must not widen to a suite that does not source the helper"
    git -C "$repo" checkout -q -- bin
  done
  printf '\n' >>"$repo/bin/fm-demo-base-probe.sh"
  rc=0
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD 2>"$tmp/err") || rc=$?
  [ "$rc" -eq 0 ] || fail "a path named only by a base-library helper failed changed selection: $(cat "$tmp/err")"
  assert_grep 'no changed-test mapping for source path: bin/fm-demo-base-probe.sh' "$tmp/err" \
    "a path named only by a base-library helper must stay unmapped, not be followed through the base library"
  rm -rf "$tmp"
  pass "a really sourced helper is followed by both rules, and a base-library helper is not"
}

# A case moved out of a script into the real-treehouse family is selected wherever that former host script is: by the
# host's --family, by a change to the host itself, and by a path that selects the host. A reference that moved from the
# host into a helper the host sources still selects the host (the reference scan follows sourced helpers).
test_moved_real_treehouse_cases_follow_their_former_host() {
  local tmp repo listed entry host moved family trigger
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-moved-host.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  mkdir -p "$repo/bin/backends"
  local -a pairs=(
    'fm-spawn-pool-base-freshen fm-spawn-real-treehouse standalone tests/skip-clock.sh'
    'fm-spawn-acquisition-cleanup fm-spawn-acquisition-real-treehouse backend-dispatch bin/backends/tmux.sh'
    'fm-control-relaunch-backends fm-control-relaunch-real-treehouse backend-dispatch bin/fm-model-index.sh'
    'fm-teardown-pool fm-teardown-pool-real-treehouse pr-forge bin/fm-teardown-nested-lib.sh'
  )
  for entry in "${pairs[@]}"; do
    read -r host moved family trigger <<<"$entry"
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$host.test.sh"
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$moved.test.sh"
    chmod +x "$repo/tests/$host.test.sh" "$repo/tests/$moved.test.sh"
  done
  # The freshen host names the clock only through the helper it sources, as at the moved head.
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  printf '. "$(dirname "${BASH_SOURCE[0]}")/fm-spawn-pool-helpers.sh"\n' >>"$repo/tests/fm-spawn-pool-base-freshen.test.sh"
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  printf '# shared pool helpers\nSKIP_CLOCK="$ROOT/tests/skip-clock.sh"\n' >"$repo/tests/fm-spawn-pool-helpers.sh"
  printf '# a clock\n' >"$repo/tests/skip-clock.sh"
  for trigger in backends/tmux.sh fm-model-index.sh fm-teardown-nested-lib.sh fm-watch.sh; do : >"$repo/bin/$trigger"; done
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm moved-host-fixture

  for entry in "${pairs[@]}"; do
    read -r host moved family trigger <<<"$entry"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --family "$family") || fail "--family $family listing failed"
    assert_contains "$listed" "tests/$host.test.sh" "--family $family lists the host $host"
    assert_contains "$listed" "tests/$moved.test.sh" "--family $family lists $moved, whose cases came from $host"
    printf '\n' >>"$repo/tests/$host.test.sh"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || fail "$host changed selection failed"
    assert_contains "$listed" "tests/$moved.test.sh" "a change to $host selects $moved"
    git -C "$repo" checkout -q -- "tests/$host.test.sh"
    printf '\n' >>"$repo/$trigger"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || fail "$trigger changed selection failed"
    assert_contains "$listed" "tests/$host.test.sh" "a change to $trigger selects $host"
    assert_contains "$listed" "tests/$moved.test.sh" "a change to $trigger selects $moved, as it selects $host"
    git -C "$repo" checkout -q -- "$trigger"
  done
  printf '\n' >>"$repo/bin/fm-watch.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || fail "fm-watch.sh changed selection failed"
  for entry in "${pairs[@]}"; do
    read -r host moved family trigger <<<"$entry"
    assert_not_contains "$listed" "tests/$moved.test.sh" "an unrelated change does not select $moved"
  done
  git -C "$repo" checkout -q -- bin/fm-watch.sh

  # The base library is not followed: a script named only in tests/lib.sh's code, which every test sources, selects
  # the test that names it, not every test.
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  printf '. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"\n' | tee -a "$repo/tests/fm-teardown-pool.test.sh" >>"$repo/tests/fm-spawn-acquisition-cleanup.test.sh"
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  printf 'BASE_TOOL="$ROOT/bin/fm-base-only.sh"\n' >"$repo/tests/lib.sh"
  # shellcheck disable=SC2016 # the fixture line is written literally, not expanded here
  printf '#!/usr/bin/env bash\n"$ROOT/bin/fm-base-only.sh"\n' >"$repo/tests/fm-base-only.test.sh"
  : >"$repo/bin/fm-base-only.sh"
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm base-library-fixture
  printf '\n' >>"$repo/bin/fm-base-only.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || fail "fm-base-only.sh changed selection failed"
  assert_contains "$listed" "tests/fm-base-only.test.sh" "a change to a script selects the test that names it"
  assert_not_contains "$listed" "tests/fm-teardown-pool.test.sh" "a script named only in tests/lib.sh does not select every test"

  rm -rf "$tmp"
  pass "a moved real-Treehouse case is selected by its former host's family, its host's change and its host's triggers"
}
# A concurrency-safe family run under an explicit --jobs still runs the script that holds cases moved out of one of its
# members: that script entered only through the moved-case mapping, so it is not refused for lacking a concurrency
# proof; it runs in the serial phase after every concurrent phase, and the output names it. Named directly, the same
# unproven script keeps the explicit --jobs refusal.
test_inherited_moved_script_runs_serially_under_explicit_jobs() {
  local tmp repo entry family host moved rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-inherited-jobs.XXXXXX")
  repo="$tmp/repo"
  mkdir -p "$repo/bin" "$repo/tests"
  cp "$RUNNER" "$repo/bin/fm-test-run.sh" && cp -R "$ROOT/tests/manifests" "$repo/tests/"
  cp "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$ROOT/bin/fm-timeout-lib.sh" "$repo/bin/"
  cp "$ROOT/tests/git-config-helpers.sh" "$repo/tests/"
  chmod +x "$repo/bin/fm-test-run.sh"
  for entry in 'standalone fm-spawn-pool-base-freshen fm-spawn-real-treehouse' \
    'pr-forge fm-teardown-pool fm-teardown-pool-real-treehouse'; do
    read -r family host moved <<<"$entry"
    for s in "$host" "$moved" fm-teardown; do
      printf '#!/usr/bin/env bash\necho "ok - %s ran"\n' "$s" >"$repo/tests/$s.test.sh"
      chmod +x "$repo/tests/$s.test.sh"
    done
  done
  for entry in 'standalone fm-spawn-pool-base-freshen fm-spawn-real-treehouse' \
    'pr-forge fm-teardown-pool fm-teardown-pool-real-treehouse'; do
    read -r family host moved <<<"$entry"
    rc=0
    (cd "$repo" && FM_TEST_ALLOW_LOCAL_SWEEP=1 bin/fm-test-run.sh --family "$family" --jobs 2) >"$tmp/out" 2>"$tmp/err" || rc=$?
    [ "$rc" -eq 0 ] || fail "--family $family --jobs 2 refused or failed: $(cat "$tmp/err")"
    assert_grep "ok - $host ran" "$tmp/out" "--family $family --jobs 2 did not run $host"
    assert_grep "ok - $moved ran" "$tmp/out" "--family $family --jobs 2 did not run the inherited $moved"
    assert_grep "tests/$moved.test.sh entered this selection only as the holder of cases moved out of a selected script" \
      "$tmp/err" "--family $family --jobs 2 did not name the inherited $moved as serial"
    python3 - "$tmp/out" "tests/$moved.test.sh" <<'PY' || fail "--family $family --jobs 2 ran $moved beside another script: $(cat "$tmp/out")"
import sys
active, moved, beside = set(), sys.argv[2], False
for line in open(sys.argv[1], encoding="utf-8"):
    parts = line.split()
    if line.startswith("FM_TEST_BEGIN "):
        path = parts[2]
        if active and (path == moved or moved in active):
            beside = True
        active.add(path)
    elif line.startswith("FM_TEST_END "):
        active.discard(parts[2])
sys.exit(1 if beside else 0)
PY
    rc=0
    (cd "$repo" && bin/fm-test-run.sh "tests/$moved.test.sh" "tests/$host.test.sh" --jobs 2) >"$tmp/out" 2>"$tmp/err" || rc=$?
    [ "$rc" -ne 0 ] || fail "naming the unproven $moved directly under --jobs 2 was not refused"
    assert_grep "--jobs 2 refused: tests/$moved.test.sh is not in the proven-isolated set" "$tmp/err" \
      "naming $moved directly did not keep the explicit --jobs refusal"
  done
  # A --changed --jobs 2 run for a former owner (bin/fm-teardown.sh) must also admit inherited real-treehouse scripts
  # into the serial phase, while changing a real-treehouse script itself keeps the explicit --jobs refusal.
  : >"$repo/bin/fm-teardown.sh"
  git -C "$repo" init -q
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm inherited-changed-fixture
  printf '\n' >>"$repo/bin/fm-teardown.sh"
  rc=0
  (cd "$repo" && FM_TEST_ALLOW_LOCAL_SWEEP=1 FM_DURATION_FILE="$tmp/durations.jsonl" PYTHONDONTWRITEBYTECODE=1 \
    bin/fm-test-run.sh --changed --base HEAD --jobs 2) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "--changed --jobs 2 for bin/fm-teardown.sh refused or failed: $(cat "$tmp/err")"
  assert_grep "ok - fm-teardown-pool ran" "$tmp/out" "--changed --jobs 2 for bin/fm-teardown.sh did not run fm-teardown-pool"
  assert_grep "ok - fm-teardown-pool-real-treehouse ran" "$tmp/out" "--changed --jobs 2 for bin/fm-teardown.sh did not run inherited real-treehouse"
  git -C "$repo" checkout -q -- bin/fm-teardown.sh
  printf '\n' >>"$repo/tests/fm-teardown-pool-real-treehouse.test.sh"
  rc=0
  (cd "$repo" && FM_TEST_ALLOW_LOCAL_SWEEP=1 FM_DURATION_FILE="$tmp/durations.jsonl" PYTHONDONTWRITEBYTECODE=1 \
    bin/fm-test-run.sh --changed --base HEAD --jobs 2) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -ne 0 ] || fail "--changed --jobs 2 when real-treehouse script itself changed was not refused"
  assert_grep "--jobs 2 refused: tests/fm-teardown-pool-real-treehouse.test.sh is not in the proven-isolated set" "$tmp/err" \
    "direct change to real-treehouse script did not keep explicit --jobs refusal"
  rm -rf "$tmp"
  pass "an inherited moved-case script runs in the serial phase under an explicit --jobs, and a directly named one is still refused"
}

test_changed_owners_of_the_moved_real_treehouse_cases_select_them
test_moved_real_treehouse_cases_follow_their_former_host
test_inherited_moved_script_runs_serially_under_explicit_jobs
test_changed_selection_follows_a_really_sourced_helper
