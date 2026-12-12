#!/usr/bin/env bash
# Contract tests for bin/fm-test-run.sh --changed selection: a test that names a
# changed file is selected as that script, never widened to its family; doc and
# skill paths select the tests that read them; and a changed path with no
# mapping makes the plan the complete suite instead of refusing.
#
# Every case runs the real runner on a fixture repository whose stand-in tests
# carry real basenames, so the real family manifests apply to them.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RUNNER="$ROOT/bin/fm-test-run.sh"
TMP_ROOT=$(fm_test_tmproot fm-test-run-selection)

# Joined at run time so this file never names these paths itself: a literal
# would make this suite one of their readers through the selector's reference
# scan.
join() { printf '%s' "$@"; }
PRECOMMIT=$(join .pre-commit-config .yaml)
CONTRIBUTING=$(join CONTRIBUTING .md)
VISION=$(join VISION .md)
PROTOCOLS=$(join docs/supervision- protocols)
ADAPTERS=$(join .agents/skills/harness- adapters)
REGISTRY=$(join docs/guards/ registry.json)

# Stand-in suites, by family: pure-contract-unit (brief, ask-user-authority,
# arm-pretool-check, dod-lib, harness-adapter-references), pr-forge (pr-merge,
# check-unregister), watcher-wake-lock (daemon, wake-queue), live-harness-optin
# (harness-adapter-instructions-live-e2e), and two with no family.
SUITES=(
  fm-brief.test.sh fm-ask-user-authority.test.sh fm-arm-pretool-check.test.sh fm-dod-lib.test.sh
  fm-harness-adapter-references.test.sh fm-pr-merge.test.sh fm-check-unregister.test.sh fm-daemon.test.sh
  fm-wake-queue.test.sh fm-harness-adapter-instructions-live-e2e.test.sh
  fm-zz-selection-probe.test.sh fm-zz-selection-other.test.sh
)

REPO="$TMP_ROOT/repo"

commit_all() {
  git -C "$REPO" add -A
  git -C "$REPO" -c user.name=test -c user.email=test@example.invalid commit -qm "$1"
}

init_repo() {
  local script
  mkdir -p "$REPO/bin" "$REPO/tests/fixtures/demo" "$REPO/src" "$REPO/$PROTOCOLS" \
    "$REPO/.agents/skills/example" "$REPO/$ADAPTERS/references/common"
  cp "$RUNNER" "$REPO/bin/fm-test-run.sh" && cp -R "$ROOT/tests/manifests" "$REPO/tests/"
  cp "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$REPO/bin/"
  chmod +x "$REPO/bin/fm-test-run.sh"
  for script in "${SUITES[@]}"; do
    printf '#!/usr/bin/env bash\n' >"$REPO/tests/$script"
    chmod +x "$REPO/tests/$script"
  done
  # The base library sources a helper and puts a fake-tool directory on PATH;
  # one suite names each, so a name scan alone would select only that suite.
  # shellcheck disable=SC2016  # the library's own unexpanded text
  printf '. "$(dirname "${BASH_SOURCE[0]}")/base-helpers.sh"\nPATH="$ROOT/tests/assets/fake-bin:$PATH"\n' >"$REPO/tests/lib.sh"
  : >"$REPO/tests/base-helpers.sh"
  mkdir -p "$REPO/tests/assets/fake-bin" && : >"$REPO/tests/assets/fake-bin/df"
  printf '# base-helpers.sh tests/assets/fake-bin/df\n' >>"$REPO/tests/fm-zz-selection-other.test.sh"
  # A fixture one suite names whole and another builds from its directory.
  : >"$REPO/tests/fixtures/zz-built.jsonl"
  printf '# tests/fixtures/zz-built.jsonl\n' >>"$REPO/tests/fm-zz-selection-probe.test.sh"
  # shellcheck disable=SC2016  # the reader's own unexpanded text
  printf 'fixtures=$ROOT/tests/fixtures\ncat "$fixtures/zz-built.jsonl"\n' >>"$REPO/tests/fm-check-unregister.test.sh"
  # A guard registry that names a file, read by one suite.
  mkdir -p "$REPO/docs/guards" && printf '{"test": "tests/zz_guarded_test.py"}\n' >"$REPO/$REGISTRY"
  : >"$REPO/tests/zz_guarded_test.py"
  printf '# %s\n' "$REGISTRY" >>"$REPO/tests/fm-ask-user-authority.test.sh"
  : >"$REPO/tests/git-config-helpers.sh"
  : >"$REPO/tests/probe-helpers.sh"
  : >"$REPO/tests/fixtures/demo/capture.txt"
  : >"$REPO/src/unmapped.ts"
  mkdir -p "$REPO/conf" && : >"$REPO/conf/probe.yml" && : >"$REPO/conf/noted.yml"
  # A script that loads one config file and only mentions another in a comment.
  # shellcheck disable=SC2016  # the script's own unexpanded text
  printf '# conf/noted.yml is documented elsewhere.\ncfg="$ROOT/conf/probe.yml"\n' >"$REPO/bin/fm-probe-reader.sh"
  printf '# fm-probe-reader.sh\n' >>"$REPO/tests/fm-zz-selection-other.test.sh"
  # A plugin library one suite names directly and another reads only through
  # the plugin that imports it.
  mkdir -p "$REPO/.opencode/plugins/lib" && : >"$REPO/.opencode/plugins/lib/probe-lib.js"
  printf 'import { probe } from "./lib/probe-lib.js";\n' >"$REPO/.opencode/plugins/probe-plugin.js"
  printf '# .opencode/plugins/lib/probe-lib.js\n' >>"$REPO/tests/fm-zz-selection-other.test.sh"
  printf '# probe-plugin.js\n' >>"$REPO/tests/fm-zz-selection-probe.test.sh"
  : >"$REPO/$PRECOMMIT"
  : >"$REPO/$CONTRIBUTING"
  : >"$REPO/$VISION"
  : >"$REPO/$PROTOCOLS/claude.md"
  : >"$REPO/.agents/skills/example/SKILL.md"
  : >"$REPO/$ADAPTERS/SKILL.md"
  : >"$REPO/$ADAPTERS/references/common/dispatch.md"
  # One reader per changed file, each in a family with other members that do
  # not read it.
  printf '# %s\n' "$PRECOMMIT" >>"$REPO/tests/fm-pr-merge.test.sh"
  printf '# %s\n' "$CONTRIBUTING" >>"$REPO/tests/fm-arm-pretool-check.test.sh"
  printf '# probe-helpers.sh\n' >>"$REPO/tests/fm-zz-selection-probe.test.sh"
  printf '# tests/fixtures/demo\n' >>"$REPO/tests/fm-daemon.test.sh"
  printf '# %s/claude.md\n' "$PROTOCOLS" >>"$REPO/tests/fm-dod-lib.test.sh"
  # shellcheck disable=SC2016  # the reader's own unexpanded text
  printf 'ROUTER="$ROOT/%s/SKILL.md"\n' "$ADAPTERS" \
    | tee -a "$REPO/tests/fm-harness-adapter-references.test.sh" \
    >>"$REPO/tests/fm-harness-adapter-instructions-live-e2e.test.sh"
  git -C "$REPO" init -q && printf '__pycache__/\n' >>"$REPO/.git/info/exclude"
  commit_all baseline
}

# changed_list <path>...: append a line to each path, list the --changed
# selection against the last commit into LISTED (sorted), with its exit status
# in RC and stderr in "$TMP_ROOT/err", then commit the change.
changed_list() {
  local path
  for path in "$@"; do printf '\n' >>"$REPO/$path"; done
  RC=0
  LISTED=$(cd "$REPO" && bin/fm-test-run.sh --list --changed --base HEAD 2>"$TMP_ROOT/err") || RC=$?
  LISTED=$(printf '%s\n' "$LISTED" | sed '/^$/d' | LC_ALL=C sort)
  commit_all "change $*"
}

expect_selection() {  # <label> <expected tests/ paths, sorted, newline-separated>
  [ "$RC" -eq 0 ] || fail "$1: selector exited $RC: $(cat "$TMP_ROOT/err")"
  [ "$LISTED" = "$2" ] || fail "$1: selected [$LISTED], expected [$2]"
}

test_pr_554_files_select_only_the_tests_naming_them() {
  changed_list "$PRECOMMIT" "$CONTRIBUTING"
  expect_selection "a hook config and a contributor doc" \
    "$(printf 'tests/%s\n' fm-arm-pretool-check.test.sh fm-pr-merge.test.sh)"
  pass "a referenced config and a contributor doc select only the tests naming them, not their families"
}

test_helper_and_fixture_select_only_their_readers() {
  changed_list tests/probe-helpers.sh
  expect_selection "a helper named by one unclassified suite" "tests/fm-zz-selection-probe.test.sh"
  changed_list tests/fixtures/demo/capture.txt
  expect_selection "a fixture directory named by one watcher suite" "tests/fm-daemon.test.sh"
  # The runner itself sources the fixture Git helper around every suite.
  changed_list tests/git-config-helpers.sh
  expect_selection "the fixture Git helper no suite names" "$(cd "$REPO" && bin/fm-test-run.sh --list --all | LC_ALL=C sort)"
  # A config file is read through the script that loads it.
  changed_list conf/probe.yml
  expect_selection "a config file a script loads" "tests/fm-zz-selection-other.test.sh"
  changed_list conf/noted.yml
  expect_selection "a config file a script only mentions" "$(cd "$REPO" && bin/fm-test-run.sh --list --all | LC_ALL=C sort)"
  pass "a shared helper, fixture or loaded config selects its readers, not their families, and the runner's own helper every suite"
}

test_base_library_reach_selects_every_suite() {
  local all
  all=$(cd "$REPO" && bin/fm-test-run.sh --list --all | LC_ALL=C sort)
  changed_list tests/assets/fake-bin/df
  expect_selection "a fake tool the base library puts on PATH" "$all"
  changed_list tests/base-helpers.sh
  expect_selection "a helper the base library sources" "$all"
  changed_list tests/fixtures/zz-built.jsonl
  expect_selection "a fixture a suite builds from its directory" \
    "$(printf 'tests/%s\n' fm-check-unregister.test.sh fm-zz-selection-probe.test.sh)"
  rm "$REPO/tests/zz_guarded_test.py"
  changed_list
  expect_selection "a removed file the guard registry names" "tests/fm-ask-user-authority.test.sh"
  pass "what the base library sources or puts on PATH selects every suite, a built-up fixture path its builder, and a removed registry file the registry's readers"
}

test_imported_library_selects_its_importers_readers() {
  changed_list .opencode/plugins/lib/probe-lib.js
  expect_selection "a plugin library" \
    "$(printf 'tests/%s\n' fm-zz-selection-other.test.sh fm-zz-selection-probe.test.sh)"
  pass "a source library selects the suites naming it and the suites naming the files that import it"
}

test_skill_and_protocol_paths_select_their_readers() {
  changed_list .agents/skills/example/SKILL.md
  expect_selection "a skill no test reads" ""
  changed_list "$ADAPTERS/references/common/dispatch.md"
  expect_selection "a file of a skill two suites read" \
    "$(printf 'tests/%s\n' fm-harness-adapter-instructions-live-e2e.test.sh fm-harness-adapter-references.test.sh)"
  changed_list "$PROTOCOLS/claude.md"
  expect_selection "a supervision protocol" "tests/fm-dod-lib.test.sh"
  pass "skill and protocol docs select the suites that read them, and nothing when none does"
}

test_unmapped_path_makes_the_plan_full() {
  local all
  all=$(cd "$REPO" && bin/fm-test-run.sh --list --all | LC_ALL=C sort)
  changed_list src/unmapped.ts
  expect_selection "an unmapped source" "$all"
  assert_grep 'no changed-test mapping for source path: src/unmapped.ts' "$TMP_ROOT/err" \
    "the full plan does not name the unmapped path"
  changed_list "$VISION"
  expect_selection "a project-vision doc" ""
  pass "an unmapped changed path selects the complete suite instead of refusing, and a vision doc still selects nothing"
}

# Runs last: the link-check suite and the references it adds would join the
# earlier cases' selections.
test_doc_check_helper_stem_and_running_suite_readers() {
  printf '# bin/fm-doc-audience-check.sh\n' >"$REPO/tests/fm-documentation-audiences.test.sh"
  # shellcheck disable=SC2016  # the reader's own unexpanded text
  printf 'for h in zz-stem-helpers; do . "$h.sh"; done\n' >>"$REPO/tests/fm-wake-queue.test.sh"
  mkdir -p "$REPO/docs" && printf '[cfg](../conf/linked.yml)\n' >"$REPO/docs/guide.md"
  : >"$REPO/conf/linked.yml" && : >"$REPO/tests/zz-stem-helpers.sh"
  commit_all doc-check-fixture
  changed_list docs/guide.md
  expect_selection "a doc the link check reads" "tests/fm-documentation-audiences.test.sh"
  rm "$REPO/conf/linked.yml"
  changed_list
  expect_selection "a removed file a doc links to" "tests/fm-documentation-audiences.test.sh"
  changed_list tests/zz-stem-helpers.sh
  expect_selection "a helper sourced by its stem" "tests/fm-wake-queue.test.sh"
  # A suite that runs another suite from the real tree reads what it reads.
  # shellcheck disable=SC2016  # the runner's own unexpanded text
  printf '"$ROOT/tests/%s" >/dev/null\n' fm-zz-selection-probe.test.sh >>"$REPO/tests/fm-brief.test.sh"
  commit_all suite-runs-suite
  changed_list tests/probe-helpers.sh
  expect_selection "a helper of a suite another suite runs" \
    "$(printf 'tests/%s\n' fm-brief.test.sh fm-zz-selection-probe.test.sh)"
  pass "the link check reads every doc and every removed file, a helper sourced by its stem selects its reader, and a suite that runs a selected suite joins it"
}

init_repo
test_pr_554_files_select_only_the_tests_naming_them
test_helper_and_fixture_select_only_their_readers
test_base_library_reach_selects_every_suite
test_imported_library_selects_its_importers_readers
test_skill_and_protocol_paths_select_their_readers
test_unmapped_path_makes_the_plan_full
test_doc_check_helper_stem_and_running_suite_readers
