#!/usr/bin/env bash
# Behavior tests for the local broad-sweep refusal in bin/fm-test-run.sh and
# bin/fm-sweep-config-lint.py.
#
# Invariant: outside CI (neither CI=true nor GITHUB_ACTIONS=true), executing any
# broad sweep selection mode (--all, --changed, --family, --lane,
# --proven-isolated) refuses before running any script, while inspection modes
# (--list, --check-coverage), explicit targeted script paths, CI runs, and
# FM_TEST_ALLOW_LOCAL_SWEEP=1 continue to work.
# Authority: D20/D35/D38/D54 in data/problem-statements/green-pr-merge-latency/decision-log.md
# and the no-mistakes test configuration policy in firstmate-coding-guidelines.
# Boundary: bin/fm-test-run.sh run from a disposable git checkout and
# bin/fm-sweep-config-lint.py against disposable config/brief fixtures.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-local-sweep-guard)
REPO="$TMP/repo"
mkdir -p "$REPO/bin" "$REPO/tests/manifests/families"
cp "$ROOT/bin/fm-test-run.sh" "$REPO/bin/fm-test-run.sh"
cp "$ROOT/bin/fm-duration.py" "$REPO/bin/fm-duration.py"
cp "$ROOT/bin/fm-duration-lib.sh" "$REPO/bin/fm-duration-lib.sh"
cp "$ROOT/tests/git-config-helpers.sh" "$REPO/tests/git-config-helpers.sh"
chmod +x "$REPO/bin/fm-test-run.sh" "$REPO/bin/fm-duration.py"

cat >"$REPO/bin/fm-probe.sh" <<'SH'
#!/usr/bin/env bash
echo probe
SH
chmod +x "$REPO/bin/fm-probe.sh"

cat >"$REPO/tests/fm-probe.test.sh" <<'SH'
#!/usr/bin/env bash
set -eu
echo "PROBE_RAN" >> "${PROBE_LOG:?}"
echo "ok - probe"
SH
chmod +x "$REPO/tests/fm-probe.test.sh"

printf 'fm-probe.test.sh\n' >"$REPO/tests/manifests/families/standalone.tests"
printf 'portable-serial\ttests/fm-probe.test.sh\t100\n' >"$REPO/tests/manifests/weight-hints.tsv"

gitc() { git -C "$REPO" -c user.name=fixture -c user.email=fixture@example.invalid "$@"; }
gitc init -q -b main
gitc add -A
gitc commit -q -m base
printf '# changed\n' >>"$REPO/tests/fm-probe.test.sh"

run_local() {
  RC=0
  OUT=$(cd "$REPO" && env -u CI -u GITHUB_ACTIONS -u FM_TEST_ALLOW_LOCAL_SWEEP \
    PROBE_LOG="$TMP/ran.log" bash bin/fm-test-run.sh "$@" 2>&1) || RC=$?
}

test_local_sweep_modes_refuse_without_running_scripts() {
  rm -f "$TMP/ran.log"
  local mode
  for mode in "--all" "--changed --base HEAD" "--family standalone" "--lane portable-family-parallel"; do
    # shellcheck disable=SC2086
    run_local $mode
    [ "$RC" -ne 0 ] || fail "local $mode must refuse outside CI, got rc=0: $OUT"
    case "$OUT" in
      *"refused: local broad test sweep"*"exact-head CI"*) ;;
      *) fail "local $mode refusal lacked expected guidance: $OUT" ;;
    esac
  done
  [ ! -e "$TMP/ran.log" ] || fail "refused local sweep must not run any test script"
  pass "local --all, --changed, --family, and --lane refuse outside CI without running scripts"
}

test_targeted_scripts_and_list_and_ci_and_override_pass() {
  rm -f "$TMP/ran.log"
  run_local --list --changed --base HEAD
  [ "$RC" -eq 0 ] || fail "--list --changed must remain allowed locally (rc=$RC): $OUT"
  [ ! -e "$TMP/ran.log" ] || fail "--list must not execute scripts"

  run_local tests/fm-probe.test.sh
  [ "$RC" -eq 0 ] || fail "explicit targeted script path must run locally (rc=$RC): $OUT"
  [ -f "$TMP/ran.log" ] || fail "targeted script did not execute"

  rm -f "$TMP/ran.log"
  RC=0
  OUT=$(cd "$REPO" && env -u GITHUB_ACTIONS -u FM_TEST_ALLOW_LOCAL_SWEEP CI=true \
    PROBE_LOG="$TMP/ran.log" bash bin/fm-test-run.sh --changed --base HEAD 2>&1) || RC=$?
  [ "$RC" -eq 0 ] || fail "CI=true --changed must run (rc=$RC): $OUT"
  [ -f "$TMP/ran.log" ] || fail "CI=true --changed did not execute"

  rm -f "$TMP/ran.log"
  RC=0
  OUT=$(cd "$REPO" && env -u CI -u GITHUB_ACTIONS FM_TEST_ALLOW_LOCAL_SWEEP=1 \
    PROBE_LOG="$TMP/ran.log" bash bin/fm-test-run.sh --changed --base HEAD 2>&1) || RC=$?
  [ "$RC" -eq 0 ] || fail "FM_TEST_ALLOW_LOCAL_SWEEP=1 --changed must run (rc=$RC): $OUT"
  [ -f "$TMP/ran.log" ] || fail "FM_TEST_ALLOW_LOCAL_SWEEP=1 --changed did not execute"
  pass "--list, explicit targeted scripts, CI=true, and FM_TEST_ALLOW_LOCAL_SWEEP=1 all pass"
}

test_sweep_config_lint_rejects_commands_test_and_sweep_briefs() {
  local cfg_dir="$TMP/cfg"
  mkdir -p "$cfg_dir"
  cat >"$cfg_dir/.no-mistakes.yaml" <<'YAML'
commands:
  lint: 'bin/fm-lint.sh'
YAML
  python3 "$ROOT/bin/fm-sweep-config-lint.py" --root "$cfg_dir" >/dev/null \
    || fail "clean .no-mistakes.yaml without commands.test must pass"

  cat >"$cfg_dir/.no-mistakes.yaml" <<'YAML'
commands:
  lint: 'bin/fm-lint.sh'
  test: 'bin/fm-test-run.sh --changed --base origin/main'
YAML
  RC=0
  OUT=$(python3 "$ROOT/bin/fm-sweep-config-lint.py" --root "$cfg_dir" 2>&1) || RC=$?
  [ "$RC" -eq 1 ] || fail "commands.test in .no-mistakes.yaml must fail with 1 (rc=$RC): $OUT"
  case "$OUT" in
    *"SWEEP_VIOLATION .no-mistakes.yaml:"*"commands.test"*) ;;
    *) fail "missing expected SWEEP_VIOLATION for commands.test: $OUT" ;;
  esac

  cat >"$cfg_dir/bad-brief.md" <<'MD'
Run `bin/fm-test-run.sh --changed --base origin/main` and `tests/fm-pr-merge*.test.sh` locally.
MD
  RC=0
  OUT=$(python3 "$ROOT/bin/fm-sweep-config-lint.py" --root "$ROOT" --brief "$cfg_dir/bad-brief.md" 2>&1) || RC=$?
  [ "$RC" -eq 1 ] || fail "brief with local sweep and wildcard must fail with 1 (rc=$RC): $OUT"
  case "$OUT" in
    *"--changed"*"tests/fm-pr-merge*.test.sh"*) ;;
    *) fail "brief check did not flag both violations: $OUT" ;;
  esac

  cat >"$cfg_dir/good-brief.md" <<'MD'
Inspect with `bin/fm-test-run.sh --list --changed --base origin/main`.
Run `bash bin/fm-test-run.sh tests/fm-local-sweep-guard.test.sh` locally; exact-head CI covers the rest.
MD
  python3 "$ROOT/bin/fm-sweep-config-lint.py" --root "$ROOT" --brief "$cfg_dir/good-brief.md" >/dev/null \
    || fail "targeted brief with --list and explicit test script must pass"
  pass "fm-sweep-config-lint rejects commands.test and broad brief sweeps while accepting targeted briefs"
}

test_explicit_multi_script_and_worker_override_refuse() {
  # Replays firstmate#718 (explicit multi-script sweep) and worker self-override.
  local i scripts=()
  for i in 1 2 3 4 5 6 7 8 9; do
    cp "$REPO/tests/fm-probe.test.sh" "$REPO/tests/fm-probe-$i.test.sh"
    scripts+=("tests/fm-probe-$i.test.sh")
  done

  rm -f "$TMP/ran.log"
  run_local "${scripts[@]}"
  [ "$RC" -ne 0 ] || fail "9 explicit scripts outside CI must refuse, got rc=0: $OUT"
  case "$OUT" in
    *"refused: local broad test sweep (9 explicit script(s))"*) ;;
    *) fail "explicit multi-script refusal lacked expected message: $OUT" ;;
  esac
  [ ! -e "$TMP/ran.log" ] || fail "refused multi-script sweep must not execute any script"

  # A spawned worker (FM_TASK_ID set) cannot self-grant local sweeps with FM_TEST_ALLOW_LOCAL_SWEEP=1.
  local wt="$TMP/wt-worker"
  gitc worktree add -q -b topic-worker "$wt" HEAD
  cp "$REPO/tests/fm-probe-"*.test.sh "$wt/tests/"
  rm -f "$TMP/ran.log"
  RC=0
  OUT=$(cd "$wt" && env -u CI -u GITHUB_ACTIONS FM_TASK_ID=worker-718 FM_TEST_ALLOW_LOCAL_SWEEP=1 \
    PROBE_LOG="$TMP/ran.log" bash bin/fm-test-run.sh --changed --base HEAD 2>&1) || RC=$?
  [ "$RC" -ne 0 ] || fail "worker FM_TASK_ID + FM_TEST_ALLOW_LOCAL_SWEEP=1 --changed must refuse, got rc=0: $OUT"
  case "$OUT" in
    *"FM_TEST_ALLOW_LOCAL_SWEEP=1"*"FM_TASK_ID=worker-718"*) ;;
    *) fail "worker refusal lacked worker-override denial message: $OUT" ;;
  esac
  [ ! -e "$TMP/ran.log" ] || fail "worker refused --changed must not execute any script"

  # Even a single explicit script must refuse when a worker sets FM_TEST_ALLOW_LOCAL_SWEEP=1.
  RC=0
  OUT=$(cd "$wt" && env -u CI -u GITHUB_ACTIONS FM_TASK_ID=worker-718 FM_TEST_ALLOW_LOCAL_SWEEP=1 \
    PROBE_LOG="$TMP/ran.log" bash bin/fm-test-run.sh tests/fm-probe.test.sh 2>&1) || RC=$?
  [ "$RC" -ne 0 ] || fail "worker FM_TASK_ID + FM_TEST_ALLOW_LOCAL_SWEEP=1 on 1 script must refuse, got rc=0: $OUT"
  [ ! -e "$TMP/ran.log" ] || fail "worker refused override on 1 script must not execute any script"

  RC=0
  OUT=$(cd "$wt" && env -u CI -u GITHUB_ACTIONS FM_TASK_ID=worker-718 FM_TEST_ALLOW_LOCAL_SWEEP=1 \
    PROBE_LOG="$TMP/ran.log" bash bin/fm-test-run.sh "${scripts[@]}" 2>&1) || RC=$?
  [ "$RC" -ne 0 ] || fail "worker FM_TASK_ID + FM_TEST_ALLOW_LOCAL_SWEEP=1 9 scripts must refuse, got rc=0: $OUT"
  [ ! -e "$TMP/ran.log" ] || fail "worker refused multi-script sweep must not execute any script"

  # Brief lint replays vernant#3754 (local Docker shard sweep) and FM_TEST_ALLOW_LOCAL_SWEEP=1.
  local cfg_dir="$TMP/cfg-3754"
  mkdir -p "$cfg_dir"
  cat >"$cfg_dir/bad-3754.md" <<'MD'
Run `FM_TEST_ALLOW_LOCAL_SWEEP=1 bash bin/fm-test-run.sh --all` or `docker compose run --rm app npm run test_ci` locally.
MD
  RC=0
  OUT=$(python3 "$ROOT/bin/fm-sweep-config-lint.py" --root "$ROOT" --brief "$cfg_dir/bad-3754.md" 2>&1) || RC=$?
  [ "$RC" -eq 1 ] || fail "brief with FM_TEST_ALLOW_LOCAL_SWEEP=1 and docker pytest sweep must fail with 1 (rc=$RC): $OUT"
  case "$OUT" in
    *"FM_TEST_ALLOW_LOCAL_SWEEP=1"*"local Docker test/shard sweep"*) ;;
    *) fail "brief check did not flag both override and Docker sweep: $OUT" ;;
  esac

  gitc worktree remove --force "$wt"
  pass "explicit multi-script sweeps, worker self-overrides, and Docker sweep briefs all refuse"
}

fm_test_run_cases \
  test_local_sweep_modes_refuse_without_running_scripts \
  test_targeted_scripts_and_list_and_ci_and_override_pass \
  test_sweep_config_lint_rejects_commands_test_and_sweep_briefs \
  test_explicit_multi_script_and_worker_override_refuse \
  -- "$@"
