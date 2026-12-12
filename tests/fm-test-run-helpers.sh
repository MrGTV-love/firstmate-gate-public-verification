#!/usr/bin/env bash
# Shared setup for the contract tests of bin/fm-test-run.sh - the single owner
# of behavior suite selection, portable lane composition, bounded concurrency,
# budgets, timing markers, JSON artifacts, coverage guard, and aggregate exit
# status. The tests intentionally exercise the runner with fixtures, --list, and
# focused scheduler checks, not the complete Firstmate suite.
#
# Each group sources this file, defines its cases, registers them in
# runner_test_cases, and hands its arguments to runner_cases_run. No partition
# check judges these groups: the scanner in tests/fm-test-run-splits.test.sh
# fails closed on the heredoc openers that its own fixtures print.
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
export FM_CPU_POOL_DIR="$POOL_TMP/pool"
unset FM_CPU_PASS_HELD

assert_present "$RUNNER" "bin/fm-test-run.sh is missing"
[ -x "$RUNNER" ] || fail "bin/fm-test-run.sh must be executable"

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
  for script in "$ROOT"/tests/fm-test-run*.test.sh; do
    printf '#!/usr/bin/env bash\n# tests/lib.sh\n' >"$repo/tests/${script##*/}"
    chmod +x "$repo/tests/${script##*/}"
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
  printf '# .agents/skills/harness-adapters/SKILL.md\n' | tee -a "$repo/tests/fm-harness-adapter-references.test.sh" \
    >>"$repo/tests/fm-harness-adapter-instructions-live-e2e.test.sh"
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
  git -C "$repo" init -q && printf '__pycache__/\n' >>"$repo/.git/info/exclude"
  git -C "$repo" add .
  git -C "$repo" -c user.name=test -c user.email=test@example.invalid commit -qm baseline
}

# shard_fixture_init <dir> [copy-sweep-weight] [filler-weight]: a fixture runner
# checkout with the real manifests, seeded portable-serial hints, and an empty
# copy of every suite.
shard_fixture_init() {
  local dir=$1 name weight=${2:-1} filler_weight=${3:-1}
  mkdir -p "$dir/bin" "$dir/tests"
  cp "$RUNNER" "$dir/bin/fm-test-run.sh" && cp -R "$ROOT/tests/manifests" "$dir/tests/"
  # Keep coverage fixtures independent of production duration growth.
  python3 - "$dir/tests/manifests/weight-hints.tsv" "$weight" "$filler_weight" <<'PY' \
    || fail "could not seed the fixture's measured timing input"
from pathlib import Path
import sys
hints = Path(sys.argv[1])
out = []
for line in hints.read_text(encoding="utf-8").splitlines():
    if line.startswith("portable-serial	"):
        lane, script, _ = line.split("	", 2)
        val = sys.argv[2] if script == "tests/fm-copy-sweep.test.sh" else sys.argv[3]
        out.append(f"{lane}	{script}	{val}")
    else:
        out.append(line)
hints.write_text("\n".join(out) + "\n", encoding="utf-8")
PY
  chmod +x "$dir/bin/fm-test-run.sh"
  for name in "$ROOT"/tests/*.test.sh; do
    : >"$dir/tests/${name##*/}"
  done
}

# Run one group's registered cases in order; tests/lib.sh's fm_test_run_cases
# owns the selection and refuses an unknown name. FM_TEST_ONLY still runs one
# case by name.
runner_cases_run() {
  fm_test_only
  # shellcheck disable=SC2154 # Each group assigns runner_test_cases before calling this.
  fm_test_run_cases "${runner_test_cases[@]}" -- "$@"
}
