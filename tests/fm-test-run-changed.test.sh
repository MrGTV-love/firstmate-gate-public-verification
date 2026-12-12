#!/usr/bin/env bash
# The changed-file map of bin/fm-test-run.sh: which suites a change to a
# runner, library, helper or fixture path selects, and the refusal of an
# unmapped live source.
# Shared setup: tests/fm-test-run-helpers.sh.

# shellcheck source=tests/fm-test-run-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-test-run-helpers.sh"

test_changed_runner_surfaces_select_their_family() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-owner-scope.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  # A change to the runner selects the WHOLE pure-contract-unit family, not
  # just its own contract test. The runner executes every script in that
  # family, so its own test passing proves its logic is right, not that the
  # suite it drives still runs. Narrowing this to the contract owners would
  # also make any wall-clock claim about the changed suite trivially true by
  # not running the work.
  printf '\n' >>"$repo/bin/fm-test-run.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD | LC_ALL=C sort)
  case "$listed" in
    *tests/fm-test-run.test.sh*) ;;
    *) fail "runner change did not select its own contract test: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-brief.test.sh*) ;;
    *) fail "runner change did not select its pure-contract-unit family: $listed" ;;
  esac
  case "$listed" in
    *tests/fm-ask-user-authority.test.sh*) ;;
    *) fail "runner change did not select its pure-contract-unit family: $listed" ;;
  esac
  # The suite that proves the runner's per-suite fixture Git isolation lives in
  # the standalone family, which pure-contract-unit never reaches.
  case "$listed" in
    *tests/fm-test-fixtures.test.sh*) ;;
    *) fail "runner change did not select its fixture-isolation regression: $listed" ;;
  esac
  git -C "$repo" add bin/fm-test-run.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm runner-change

  # The surfaces that document that contract are prose: they select the
  # suites that read them, and no fixture suite does.
  printf '\n' >>"$repo/docs/fm-test-isolation-proof.md"
  printf '\n' >>"$repo/CONTRIBUTING.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD | LC_ALL=C sort)
  [ -z "$listed" ] || fail "documentation surfaces no suite reads selected suites: $listed"

  rm -rf "$tmp"
  pass "the runner selects its curated family, and its documentation surfaces only their readers"
}

test_shell_line_ending_policy_selects_runner_contract() {
  local tmp repo listed script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-attributes.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '*.sh text eol=lf\n' >"$repo/.gitattributes"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  for script in "$ROOT"/tests/fm-test-run*.test.sh; do
    printf '%s\n' "$listed" | grep -Fxq "tests/${script##*/}" \
      || fail "shell line-ending policy did not select runner contract group tests/${script##*/}: $listed"
  done
  rm -rf "$tmp"
  pass "shell line-ending policy selects every runner contract group"
}

test_changed_wake_classifier_selects_both_consumers() {
  local tmp repo listed script expected
  tmp=$(fm_test_tmproot fm-test-run-wake-classifier)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for script in fm-omp-wake-turns.test.sh fm-omp-stale-wake-live-e2e.test.sh; do
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm wake-classifier-consumers
  : >"$repo/tests/omp_wake_turns.py"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "wake classifier changed selection failed"
  listed=$(printf '%s\n' "$listed" | LC_ALL=C sort)
  expected=$(printf '%s\n' tests/fm-omp-stale-wake-live-e2e.test.sh tests/fm-omp-wake-turns.test.sh)
  [ "$listed" = "$expected" ] || fail "wake classifier must select exactly both consumers: $listed"
  rm -rf "$tmp"
  pass "wake classifier changes select both consuming suites without broadening coverage"
}

test_changed_spawn_selects_picker_without_broadening_siblings() {
  local tmp repo listed source
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-spawn-selection.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-skill-pick.test.sh"
  chmod +x "$repo/tests/fm-skill-pick.test.sh"
  for source in fm-spawn.sh fm-send.sh fm-harness.sh fm-peek.sh fm-composer.sh fm-composer-lib.sh; do
    : >"$repo/bin/$source"
  done
  git -C "$repo" add bin tests/fm-skill-pick.test.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm spawn-selection-fixture

  for source in fm-spawn.sh fm-send.sh fm-harness.sh fm-peek.sh fm-composer.sh fm-composer-lib.sh; do
    printf '\n' >"$repo/bin/$source"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$source changed selection failed"
    assert_contains "$listed" "tests/fm-backend.test.sh" "$source retains backend-dispatch coverage"
    assert_contains "$listed" "tests/fm-brief.test.sh" "$source retains pure-contract-unit coverage"
    if [ "$source" = fm-spawn.sh ]; then
      assert_contains "$listed" "tests/fm-skill-pick.test.sh" "spawn selects worker picker coverage"
    else
      assert_not_contains "$listed" "tests/fm-skill-pick.test.sh" "$source does not select worker picker coverage"
    fi
    : >"$repo/bin/$source"
  done

  rm -rf "$tmp"
  pass "spawn changes select picker coverage without broadening sibling commands"
}

test_changed_task_copy_lib_selects_retained_and_secondmate() {
  local tmp repo listed path family expected
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-allocation.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-spawn-retained-copy.test.sh"
  chmod +x "$repo/tests/fm-spawn-retained-copy.test.sh"
  : >"$repo/bin/fm-task-copy-lib.sh"
  : >"$repo/bin/fm-spawn.sh"
  : >"$repo/bin/fm-wake-lib.sh"
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm allocation-fixture

  listed=$("$repo/bin/fm-test-run.sh" --list --family backend-dispatch)
  assert_contains "$listed" "tests/fm-spawn-retained-copy.test.sh" \
    "retained-spawn belongs to backend-dispatch"

  for path in bin/fm-task-copy-lib.sh bin/fm-spawn.sh bin/fm-wake-lib.sh; do
    printf '\n' >>"$repo/$path"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD | LC_ALL=C sort) \
      || fail "$path production-only selection failed"
    case "$path" in
      bin/fm-task-copy-lib.sh) set -- backend-dispatch pr-forge session-bootstrap secondmate ;;
      bin/fm-spawn.sh) set -- backend-dispatch pure-contract-unit ;;
      bin/fm-wake-lib.sh) set -- watcher-wake-lock ;;
    esac
    expected=$(
      for family in "$@"; do
        "$repo/bin/fm-test-run.sh" --list --family "$family"
      done | LC_ALL=C sort -u
    )
    [ "$listed" = "$expected" ] \
      || fail "$path must select exactly its consuming families: $listed"
    git -C "$repo" add "$path"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm allocation-owner
  done
  rm -rf "$tmp"
  pass "a task-copy change selects retained-spawn and secondmate safety; spawn and wake changes keep their own families"
}

test_changed_dependency_selection_and_unmapped_failure() {
  local tmp repo listed rc source script
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  : >"$repo/bin/fm-env-lib.sh"
  for script in fm-dispatch-resolve.test.sh fm-skill-pick.test.sh; do
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  git -C "$repo" add bin/fm-env-lib.sh tests/fm-dispatch-resolve.test.sh tests/fm-skill-pick.test.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm typesafe-fixture
  printf '\n' >>"$repo/bin/fm-env-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "environment accessor retains pr-forge coverage"
  assert_contains "$listed" "tests/fm-dispatch-resolve.test.sh" "environment accessor selects dispatch coverage"
  assert_contains "$listed" "tests/fm-skill-pick.test.sh" "environment accessor selects picker coverage"
  assert_not_contains "$listed" "tests/fm-daemon.test.sh" "environment accessor selection stays focused"
  git -C "$repo" add bin/fm-env-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm environment-change

  printf '\n' >>"$repo/tests/lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "shared helper selects pr-forge dependents"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" "shared helper selects secondmate dependents"
  assert_contains "$listed" "tests/fm-bearings-snapshot.test.sh" "shared helper selects snapshot dependents"
  git -C "$repo" add tests/lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm helper-change

  printf '\n' >>"$repo/tests/git-config-helpers.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" "git-config helper selects lib.sh dependents"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" "git-config helper selects secondmate dependents"
  assert_contains "$listed" "tests/fm-bearings-snapshot.test.sh" "git-config helper selects snapshot dependents"
  git -C "$repo" add tests/git-config-helpers.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm git-config-helper-change

  printf '\n' >>"$repo/tests/fm-backend-herdr-eventwait.test.py"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend-herdr-smoke.test.sh" "eventwait test selects Herdr coverage"
  assert_contains "$listed" "tests/fm-backend.test.sh" "eventwait test selects backend coverage"
  git -C "$repo" add tests/fm-backend-herdr-eventwait.test.py
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm eventwait-change

  printf '\n' >>"$repo/bin/fm-supervisor-target-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-daemon.test.sh" "supervisor target selects daemon coverage"
  assert_contains "$listed" "tests/fm-afk-return.test.sh" "supervisor target selects afk coverage"
  git -C "$repo" add bin/fm-supervisor-target-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm supervisor-change

  printf '\n' >>"$repo/.agents/skills/example/SKILL.md"
  printf '\n' >>"$repo/.claude/settings.json"
  printf '\n' >>"$repo/.pi/extensions/fm-primary-pi-watch.ts"
  printf '\n' >>"$repo/.pi/extensions/fm-primary-turnend-guard.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_not_contains "$listed" "tests/fm-ask-user-authority.test.sh" "a skill no suite reads selects no family"
  assert_contains "$listed" "tests/fm-pi-watch-extension.test.sh" "Pi source selects watcher coverage"
  assert_contains "$listed" "tests/fm-pi-windows-shell-invocation.test.sh" \
    "turn-end extension selects native-Windows shell coverage"
  git -C "$repo" add .agents .claude .pi
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm non-bin-source-change

  printf '\n' >>"$repo/.pi/extensions/lib/fm-operational-input.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pi-windows-shell-invocation.test.sh" \
    "operational-input extension selects native-Windows shell coverage"
  git -C "$repo" add .pi/extensions/lib/fm-operational-input.ts
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm operational-input-source-change

  printf '\n' >>"$repo/.agents/skills/harness-adapters/references/common/dispatch.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-harness-adapter-references.test.sh" "harness adapter reference selects portable structural coverage"
  assert_contains "$listed" "tests/fm-harness-adapter-instructions-live-e2e.test.sh" "harness adapter reference selects opt-in instruction coverage"
  git -C "$repo" add .agents/skills/harness-adapters
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm harness-adapter-reference-change

  printf '\n' >>"$repo/.agents/skills/harness-adapters/SKILL.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-harness-adapter-references.test.sh" "harness adapter router selects portable structural coverage"
  assert_contains "$listed" "tests/fm-harness-adapter-instructions-live-e2e.test.sh" "harness adapter router selects opt-in instruction coverage"
  git -C "$repo" add .agents/skills/harness-adapters/SKILL.md
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm harness-adapter-router-change

  mkdir -p "$repo/.agents/skills/hyper-jev/cookbook" "$repo/.agents/skills/hyper-jev/templates/starter/src/core"
  : >"$repo/.agents/skills/hyper-jev/LICENSE"
  : >"$repo/.agents/skills/hyper-jev/cookbook/README.md"
  : >"$repo/.agents/skills/hyper-jev/templates/starter/src/core/client.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "vendored skill files were refused as unmapped changed sources"
  assert_not_contains "$listed" "tests/fm-ask-user-authority.test.sh" "vendored skill files select no suite"
  git -C "$repo" add .agents/skills/hyper-jev
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm vendored-skill-change

  mkdir -p "$repo/.agents/skills/verify-task-lifecycle/variants" && : >"$repo/.agents/skills/verify-task-lifecycle/variants/dead-endpoint.cfg"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) || fail "task lifecycle model files were refused as unmapped changed sources"
  [ -z "$listed" ] || fail "task lifecycle model files must select no suite: $listed"
  git -C "$repo" add .agents/skills/verify-task-lifecycle && git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm task-lifecycle-model-change

  mkdir -p "$repo/bin/ten-levels/extensions" "$repo/tests/assets"
  : >"$repo/bin/ten-levels/extensions/report.ts"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-jev-guard.test.sh"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-jev-guard-audit.test.sh"
  chmod +x "$repo/tests/fm-jev-guard.test.sh" "$repo/tests/fm-jev-guard-audit.test.sh"
  : >"$repo/tests/assets/retired-asset.mjs"
  git -C "$repo" add tests/fm-jev-guard.test.sh tests/fm-jev-guard-audit.test.sh tests/assets/retired-asset.mjs
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm guard-fixture
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-jev-guard.test.sh" "vendored jev-guard files select the jev-guard suite"
  assert_contains "$listed" "tests/fm-jev-guard-audit.test.sh" "a report.ts-only change selects the audit-row suite"
  git -C "$repo" add bin/ten-levels
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm vendored-guard-change
  git -C "$repo" rm -q tests/assets/retired-asset.mjs
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "a retired test asset was refused as an unmapped changed source"
  [ -z "$listed" ] || fail "an unreferenced retired test asset must select no suite: $listed"
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm retired-asset-change

  mkdir -p "$repo/bin/ten-levels/src/levels/level05"
  : >"$repo/bin/ten-levels/src/levels/level05/model-router.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-dispatch-resolve.test.sh" "vendored Level 5 routers select the typed dispatch resolver suite"
  assert_contains "$listed" "tests/fm-jev-guard.test.sh" "vendored Level 5 routers keep the jev-guard suite"
  git -C "$repo" add bin/ten-levels
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm vendored-level5-change

  mkdir -p "$repo/tests/assets"
  : >"$repo/tests/assets/board-render-harness.mjs"
  printf '#!/usr/bin/env bash\nnode tests/assets/board-render-harness.mjs\n' >"$repo/tests/fm-bearings-board-render.test.sh"
  chmod +x "$repo/tests/fm-bearings-board-render.test.sh"
  git -C "$repo" add tests/assets/board-render-harness.mjs tests/fm-bearings-board-render.test.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm board-render-fixture
  git -C "$repo" rm -q tests/assets/board-render-harness.mjs
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "a referenced deleted test asset must select its consumer"
  assert_contains "$listed" "tests/fm-bearings-board-render.test.sh" "a deleted board-render harness selects its surviving consumer"
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm referenced-asset-deletion

  printf '\n' >>"$repo/bin/fm-procevent-quota.sh"
  printf '\n' >>"$repo/bin/fm-quota-choose.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "quota process-event source selects its focused test"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "quota chooser source selects its focused test"
  git -C "$repo" add bin/fm-procevent-quota.sh bin/fm-quota-choose.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm quota-source-change

  printf '\n' >>"$repo/bin/fm-quota-axi-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "shared quota validator selects process-event coverage"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "shared quota validator selects chooser coverage"
  git -C "$repo" add bin/fm-quota-axi-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm quota-validator-change

  printf '\n' >>"$repo/bin/fm-control-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend.test.sh" \
    "control library keeps backend coverage"
  assert_contains "$listed" "tests/fm-session-start.test.sh" \
    "control library keeps session coverage"
  assert_contains "$listed" "tests/fm-quota-choose.test.sh" \
    "control library selects chooser coverage"
  git -C "$repo" add bin/fm-control-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm control-lib-change
  for source in fm-launch-proof-lib.sh fm-reboot-recover.sh; do
    printf '\n' >>"$repo/bin/$source"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
    assert_contains "$listed" "tests/fm-backend.test.sh" \
      "$source keeps backend coverage"
    assert_contains "$listed" "tests/fm-session-start.test.sh" \
      "$source keeps session coverage"
    assert_contains "$listed" "tests/fm-supervision-events.test.sh" \
      "$source selects supervision event coverage"
    assert_contains "$listed" "tests/fm-omp-reboot-live-e2e.test.sh" \
      "$source selects live reboot coverage"
    assert_contains "$listed" "tests/fm-omp-composer-box-live-e2e.test.sh" \
      "$source selects live composer recovery coverage"
    assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" \
      "$source selection stays focused"
    git -C "$repo" add "bin/$source"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm "$source-change"
  done

  printf '\n' >>"$repo/bin/fm-composer-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend.test.sh" \
    "composer library keeps backend coverage"
  assert_contains "$listed" "tests/fm-ask-user-authority.test.sh" \
    "composer library keeps pure contract coverage"
  assert_contains "$listed" "tests/fm-omp-composer-box-live-e2e.test.sh" \
    "composer library keeps live coverage"
  for script in fm-composer-native-band.test.sh fm-composer-native-continuation.test.sh fm-composer-native-idle-hint.test.sh fm-task-inbox.test.sh fm-wake-queue.test.sh; do
    assert_contains "$listed" "tests/$script" \
      "composer library selects $script"
  done
  assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" \
    "composer library selection stays focused"
  git -C "$repo" add bin/fm-composer-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm composer-lib-change

  printf '\n' >>"$repo/bin/fm-timeout-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-procevent-quota.test.sh" \
    "timeout library selects quota polling coverage"
  git -C "$repo" add bin/fm-timeout-lib.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm timeout-lib-change

  printf '\n' >>"$repo/src/unmapped.ts"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "unmapped source must select the complete suite, got exit $rc"
  grep -Fxq tests/fm-backend-orca.test.sh "$tmp/out" || fail "unmapped source did not select the complete suite"
  grep -Fq 'no changed-test mapping for source path: src/unmapped.ts' "$tmp/err" \
    || fail "the complete-suite selection does not name the unmapped source: $(cat "$tmp/err")"

  rm -f "$repo/src/unmapped.ts"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  [ -z "$listed" ] || fail "a retired unmapped source without consumers selected tests: $listed"
  rm -rf "$tmp"
  pass "changed selection covers dependents, takes the complete suite for live unmapped source, and accepts retired unconsumed source"
}

test_changed_fleet_snapshot_selects_only_its_exact_ledger_consumer() {
  local tmp repo owner script listed expected family
  local consumers=(fm-open-loops.test.sh fm-open-loops-silence.test.sh fm-open-loops-inbox.test.sh fm-open-loops-drain.test.sh fm-open-loops-batch.test.sh fm-open-loops-delivery.test.sh)
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-fleet-snapshot.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  for script in "${consumers[@]}" fm-fleet-snapshot-view.test.sh; do
    printf '#!/usr/bin/env bash\n' >"$repo/tests/$script"
    chmod +x "$repo/tests/$script"
  done
  for owner in fm-bearings-snapshot.sh fm-fleet-snapshot.sh fm-fleet-view.sh fm-contributions.sh fm-contributions.jq fm-home-summary-refresh.sh; do
    : >"$repo/bin/$owner"
  done
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fleet-snapshot-fixture
  family=$(cd "$repo" && bin/fm-test-run.sh --list --family snapshot-bearings)
  [ -n "$family" ] || fail "snapshot fixture family is empty"
  for owner in fm-fleet-snapshot.sh fm-bearings-snapshot.sh fm-fleet-view.sh fm-contributions.sh fm-contributions.jq fm-home-summary-refresh.sh; do
    printf '\n' >>"$repo/bin/$owner"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$owner changed selection failed"
    expected=$(printf '%s\n' "$family" | LC_ALL=C sort)
    if [ "$owner" = fm-fleet-snapshot.sh ]; then
      expected=$(printf '%s\n' "$family" "${consumers[@]/#/tests/}" | LC_ALL=C sort)
    fi
    [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
      || fail "$owner selected unrelated suites, omitted a consumer, or duplicated a suite: $listed"
    assert_not_contains "$listed" "tests/fm-pr-merge.test.sh" "$owner must not select unrelated pr-forge coverage"
    git -C "$repo" add "bin/$owner"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm "$owner-change"
  done
  rm -rf "$tmp"
  pass "fleet snapshot selects its exact ledger consumers without widening snapshot siblings"
}

test_changed_watch_helpers_select_runnable_consumers() {
  local tmp repo listed expected path out status
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-watch-helpers.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cp -R "$ROOT/bin/." "$repo/bin/"
  cp "$ROOT/tests/fm-pi-watch-loader-live.test.sh" "$repo/tests/"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-omp-harness.test.sh"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-omp-harness-watch.test.sh"
  : >"$repo/tests/fm-pi-watch-loader-live.test.mjs"
  : >"$repo/tests/watch-lifecycle-expiry.mjs"
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm watch-fixture
  for path in fm-pi-watch-loader-live.test.mjs watch-lifecycle-expiry.mjs; do
    printf '\n' >>"$repo/tests/$path"
    listed=$("$repo/bin/fm-test-run.sh" --list --changed --base HEAD) \
      || fail "$path failed changed-test selection"
    case "$path" in
      fm-pi-watch-loader-live.test.mjs) expected=tests/fm-pi-watch-loader-live.test.sh ;;
      watch-lifecycle-expiry.mjs) expected=$(printf '%s\n' tests/fm-omp-harness-watch.test.sh tests/fm-omp-harness.test.sh tests/fm-pi-watch-extension.test.sh) ;;
    esac
    [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] || fail "$path selected incorrect consumers: $listed"
    git -C "$repo" add "tests/$path"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm helper-change
  done
  listed=$("$repo/bin/fm-test-run.sh" --list --family live-harness-optin)
  assert_contains "$listed" tests/fm-pi-watch-loader-live.test.sh "loader regression must belong to the opt-in family"
  cp "$ROOT/tests/lib.sh" "$repo/tests/"
  out=$(FM_LIVE=0 FM_PI_WATCH_LOADER_LIVE_E2E=0 "$repo/bin/fm-test-run.sh" --jobs 1 tests/fm-pi-watch-loader-live.test.sh 2>&1) && status=0 || status=$?
  expect_code 0 "$status" "disabled Pi loader regression: $out"
  assert_contains "$out" "skip: live: disabled by FM_PI_WATCH_LOADER_LIVE_E2E=0" "loader must skip before requiring the SDK"
  assert_contains "$out" "expected_gate_skip=live-capability" "loader skip must use the live capability class"
  assert_contains "$out" "skipped_gate=1" "runner must record the disabled loader regression"
  rm -rf "$tmp"
  pass "watch JavaScript helpers select runnable consumers and the loader regression is gated"
}

test_changed_status_owners_select_all_consuming_tests() {
  local tmp repo listed expected family script owner
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-status-record.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  cp -R "$ROOT/bin/." "$repo/bin/"
  cp -R "$ROOT/tests/." "$repo/tests/"
  git -C "$repo" add bin tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm status-owner-fixture

  for owner in \
    fm-status-record-lib.sh \
    fm-status-decision-lib.sh \
    fm-status-event-lib.sh \
    fm-status-wake-lib.sh \
    fm-status-io-lib.sh \
    fm-file-identity-lib.sh \
    fm-utc-lib.sh; do
    printf '\n' >>"$repo/bin/$owner"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "$owner owner-only change failed selection"
    expected=$(
      {
        for family in pure-contract-unit standalone secondmate session-bootstrap afk watcher-wake-lock backend-dispatch pr-forge snapshot-bearings real-treehouse; do
          "$repo/bin/fm-test-run.sh" --list --family "$family"
        done
        printf '%s\n' \
          tests/fm-afk-pi-herdr-return-e2e.test.sh \
          tests/fm-backend-orca.test.sh \
          tests/fm-backend-zellij.test.sh \
          tests/fm-stat-shadowing.test.sh
        if [ "$owner" = fm-utc-lib.sh ]; then
          printf '%s\n' tests/fm-afk-launch.test.sh
        fi
      } | LC_ALL=C sort -u
    )
    # A suite that runs a selected suite from the real tree joins it.
    expected=$({ printf '%s\n' "$expected"; for p in guard-audit-closure:guard-lint guard-audit-closure:guard-telemetry skill-turn-security:skill-turn skill-turn-security:skill-turn-adapters test-fixtures:gitignore-config; do
      grep -Fxq "tests/fm-${p#*:}.test.sh" <<<"$expected" && printf 'tests/fm-%s.test.sh\n' "${p%%:*}"; done; } | LC_ALL=C sort -u)
    [ "$(printf '%s\n' "$listed" | LC_ALL=C sort)" = "$expected" ] \
      || fail "$owner change must select exactly its ten consuming families and owner-specific scripts: $listed"
    for script in \
      fm-classify-corr-token.test.sh \
      fm-pending-reply.test.sh \
      fm-remote-transport-lanes.test.sh \
      fm-afk-return.test.sh \
      fm-gotmp.test.sh \
      fm-pi-branch-extension.test.sh \
      fm-send-resolve-key.test.sh \
      fm-pr-merge.test.sh \
      fm-pr-check-security.test.sh \
      fm-fleet-snapshot-view.test.sh \
      fm-afk-pi-herdr-return-e2e.test.sh \
      fm-backend-orca.test.sh \
      fm-backend-zellij.test.sh \
      fm-stat-shadowing.test.sh; do
      assert_contains "$listed" "tests/$script" "$owner change missed $script"
    done
    if [ "$owner" = fm-utc-lib.sh ]; then
      assert_contains "$listed" "tests/fm-afk-launch.test.sh" "$owner change missed away-contract launch coverage"
    fi
    git -C "$repo" add "bin/$owner"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm "$owner-change"
  done
  rm -rf "$tmp"
  pass "all status, identity, and UTC owner-only changes select consuming families and exact additional consumers"
}

# A direct test reference is per-script evidence. Widening it to the referencing
# test's whole family is what turned a one-line change to a shared helper into
# every real-Herdr E2E, including scripts with no dependency on it at all.
# Consumer bin/ scripts must still resolve through the curated map, so recorded
# family-level coupling is not lost along the way.
test_changed_bin_reference_selects_per_script_not_per_family() {
  local tmp repo listed
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-changed-scope.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/bin/shared-probe-lib.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)

  assert_contains "$listed" "tests/fm-backend-herdr-smoke.test.sh" \
    "the one gated script that names the helper must still be selected"
  case "$listed" in
    *tests/fm-control-herdr-smoke.test.sh*)
      fail "a single gated script's reference dragged in its whole family: $listed"
      ;;
  esac
  # The curated consumer keeps its family-level coupling.
  assert_contains "$listed" "tests/fm-daemon.test.sh" \
    "a curated consumer of the helper must still select its whole family"
  assert_contains "$listed" "tests/fm-pi-watch-extension.test.sh" \
    "a curated consumer of the helper must still select its whole family"

  rm -rf "$tmp"
  pass "a bin reference selects the referencing scripts, and consumers still select their curated families"
}

test_changed_shared_fixture_selects_its_readers() {
  local tmp repo listed rc
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run-fixture.XXXXXX")
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"

  printf '\n' >>"$repo/tests/shared-probe-fixture.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-pr-merge.test.sh" \
    "shared test fixture selects its pr-forge reader"
  assert_contains "$listed" "tests/fm-secondmate-safety.test.sh" \
    "shared test fixture selects its secondmate reader"
  case "$listed" in
    *fm-backend-orca.test.sh*)
      fail "shared test fixture selection widened past its readers: $listed" ;;
  esac
  git -C "$repo" add tests/shared-probe-fixture.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm fixture-change

  printf '\n' >>"$repo/tests/unread-thing.sh"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" || rc=$?
  [ "$rc" -eq 0 ] || fail "an unread tests/ path must select the complete suite, got exit $rc"
  grep -Fxq tests/fm-backend-orca.test.sh "$tmp/out" || fail "an unread tests/ path did not select the complete suite"
  grep -Fq 'no changed-test mapping for source path: tests/unread-thing.sh' "$tmp/err" \
    || fail "the complete-suite selection did not name the unread tests/ path: $(cat "$tmp/err")"
  git -C "$repo" checkout -q -- tests/unread-thing.sh

  # A nested tests/fixtures/<dir>/<name>-fixture.sh still reaches the
  # directory-scan arm rather than the top-level fixture arm's basename scan.
  printf '\n' >>"$repo/tests/fixtures/demo/demo-fixture.sh"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD)
  assert_contains "$listed" "tests/fm-backend-orca.test.sh" \
    "a nested fixture selects the suite that reads its directory"

  rm -rf "$tmp"
  pass "a changed shared test fixture selects its readers while an unread tests/ path selects the complete suite"
}

test_changed_omp_composer_captures_select_their_consumers() {
  local tmp repo fixture listed expected rc
  tmp=$(fm_test_tmproot fm-test-run-omp-captures)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  printf '#!/usr/bin/env bash\n' >"$repo/tests/fm-composer-lib.test.sh"
  chmod +x "$repo/tests/fm-composer-lib.test.sh"
  mkdir -p "$repo/tests/fixtures"
  for fixture in omp-bordered-empty omp-bordered-pending omp-native-band-empty omp-native-band-pending \
    omp-native-band-18.8.1-empty omp-native-band-18.8.1-worktree-empty; do
    : >"$repo/tests/fixtures/$fixture.ansi"
  done
  git -C "$repo" add tests
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm capture-baseline

  for fixture in omp-bordered-empty omp-bordered-pending omp-native-band-empty omp-native-band-pending \
    omp-native-band-18.8.1-empty omp-native-band-18.8.1-worktree-empty; do
    printf '\n' >>"$repo/tests/fixtures/$fixture.ansi"
    listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
      || fail "changed omp capture was refused: $fixture"
    case "$fixture" in
      omp-bordered-*) expected=tests/fm-composer-lib.test.sh ;;
      omp-native-band-*) expected=tests/fm-composer-native-band.test.sh ;;
    esac
    [ "$listed" = "$expected" ] \
      || fail "$fixture must select exactly its consumer, got: $listed"
    git -C "$repo" add "tests/fixtures/$fixture.ansi"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm capture-change
  done

  : >"$repo/tests/fixtures/unmapped.ansi"
  rc=0
  (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    >"$tmp/out" 2>"$tmp/err" || rc=$?
  expect_code 0 "$rc" "an unrelated flat capture must select the complete suite"
  assert_contains "$(cat "$tmp/err")" "tests/fixtures/unmapped.ansi" \
    "the complete-suite selection must identify the unrelated capture"
  rm -rf "$tmp"
  pass "changed omp captures select their exact consumers, and an unrelated capture the complete suite"
}

test_changed_verify_vernant_dispatch_routing_and_prose_readers() {
  local tmp repo listed rel
  tmp=$(fm_test_tmproot fm-test-run-vernant-dispatch)
  repo="$tmp/repo"
  init_changed_fixture_repo "$repo"
  mkdir -p "$repo/.agents/skills/verify-vernant-dispatch/variants"
  : >"$repo/.agents/skills/verify-vernant-dispatch/VernantDispatch.tla"
  : >"$repo/.agents/skills/verify-vernant-dispatch/VernantDispatch.cfg"
  : >"$repo/.agents/skills/verify-vernant-dispatch/variants/broken-lock.cfg"
  : >"$repo/.agents/skills/verify-vernant-dispatch/check.sh"
  : >"$repo/.agents/skills/verify-vernant-dispatch/view.mjs"
  : >"$repo/.agents/skills/verify-vernant-dispatch/SKILL.md"
  printf '#!/usr/bin/env bash\n# reads .agents/skills/verify-vernant-dispatch/\n' \
    >"$repo/tests/fm-vernant-dispatch-doc-reader.test.sh"
  chmod +x "$repo/tests/fm-vernant-dispatch-doc-reader.test.sh"
  git -C "$repo" add .agents/skills/verify-vernant-dispatch tests/fm-vernant-dispatch-doc-reader.test.sh
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm vernant-dispatch-baseline

  for rel in \
    VernantDispatch.tla \
    VernantDispatch.cfg \
    variants/broken-lock.cfg \
    check.sh \
    view.mjs; do
    printf '\n' >>"$repo/.agents/skills/verify-vernant-dispatch/$rel"
    (cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) >"$tmp/out" 2>"$tmp/err" \
      || fail "verify-vernant-dispatch/$rel failed changed selection"
    [ ! -s "$tmp/out" ] \
      || fail "verify-vernant-dispatch/$rel must select zero shell suites, got: $(cat "$tmp/out")"
    assert_not_contains "$(cat "$tmp/err")" "no changed-test mapping" \
      "verify-vernant-dispatch/$rel logged an unmapped fallback"
    assert_not_contains "$(cat "$tmp/err")" "selecting the complete suite" \
      "verify-vernant-dispatch/$rel triggered select_all"
    git -C "$repo" add ".agents/skills/verify-vernant-dispatch/$rel"
    git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm "touch-$rel"
  done

  printf '\n' >>"$repo/.agents/skills/verify-vernant-dispatch/SKILL.md"
  listed=$(cd "$repo" && bin/fm-test-run.sh --list --changed --base HEAD) \
    || fail "verify-vernant-dispatch/SKILL.md failed prose_readers selection"
  assert_contains "$listed" "tests/fm-vernant-dispatch-doc-reader.test.sh" \
    "verify-vernant-dispatch/SKILL.md did not select its prose_readers consumer"
  assert_not_contains "$listed" "tests/fm-backend-orca.test.sh" \
    "verify-vernant-dispatch/SKILL.md widened past its prose_readers consumer"
  rm -rf "$tmp"
  pass "verify-vernant-dispatch model/runner edits avoid select_all while SKILL.md keeps prose_readers"
}

runner_test_cases=(
test_changed_runner_surfaces_select_their_family
test_shell_line_ending_policy_selects_runner_contract
test_changed_task_copy_lib_selects_retained_and_secondmate
test_changed_dependency_selection_and_unmapped_failure
test_changed_wake_classifier_selects_both_consumers
test_changed_fleet_snapshot_selects_only_its_exact_ledger_consumer
test_changed_watch_helpers_select_runnable_consumers
test_changed_spawn_selects_picker_without_broadening_siblings
test_changed_status_owners_select_all_consuming_tests
test_changed_bin_reference_selects_per_script_not_per_family
test_changed_shared_fixture_selects_its_readers
test_changed_omp_composer_captures_select_their_consumers
test_changed_verify_vernant_dispatch_routing_and_prose_readers
)
runner_cases_run "$@"
