#!/usr/bin/env bash
# Behavior tests for bin/fm-defaults-lint.py and docs/defaults/registry.json.
#
# Invariant: any new or changed operational default (cap, timeout, retry
# back-off, slot count, ceiling, or opt-in gate) in bin/, .github/workflows/,
# or .no-mistakes.yaml fails unless ratified with matching value, owner_quote,
# and owner_date in docs/defaults/registry.json or covered by an unexpired
# approved inline exception.
# Authority: D25, D28 in data/problem-statements/green-pr-merge-latency/decision-log.md
# and data/captain.md ("Agent-set defaults are void until the owner rules").
# Boundary: bin/fm-defaults-lint.py run against disposable git repositories.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-defaults-lint)
LINT="$ROOT/bin/fm-defaults-lint.py"

make_repo() {
  local dir="$TMP/$1"
  mkdir -p "$dir/bin" "$dir/docs/defaults" "$dir/.github/workflows"
  cat >"$dir/docs/defaults/registry.json" <<'JSON'
{
  "schema_version": 1,
  "system": "fixture",
  "defaults": []
}
JSON
  cat >"$dir/bin/sample.py" <<'PY'
#!/usr/bin/env python3
import os
PY
  git -C "$dir" init -q -b main
  git -C "$dir" add -A
  git -C "$dir" -c user.name=f -c user.email=f@example.invalid commit -q -m base
  git -C "$dir" checkout -q -b topic
  printf '%s\n' "$dir"
}

test_unratified_defaults_fail_across_python_shell_yaml() {
  local repo
  repo=$(make_repo unratified)
  cat >>"$repo/bin/sample.py" <<'PY'
MAX_FAIL_ROUNDS = int(os.environ.get("FM_PR_AUTO_REVIEW_MAX_FAIL_ROUNDS", "3") or 0)
ABSOLUTE_LIMIT = 6 * 3600
PY
  cat >"$repo/bin/sample.sh" <<'SH'
#!/usr/bin/env bash
FM_PR_SIZE_CEILING=3000
RETRY=${FM_CUSTOM_RETRY_SECS:-600}
SH
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
jobs:
  build:
    timeout-minutes: 60
YAML
  cat >"$repo/.no-mistakes.yaml" <<'YAML'
protected_paths:
  - .gitignore
YAML
  git -C "$repo" add -A
  git -C "$repo" -c user.name=f -c user.email=f@example.invalid commit -q -m "add agent-set defaults"

  local rc=0 out
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "unratified agent-set defaults must fail with 1 (rc=$rc): $out"
  for token in \
    "FM_PR_AUTO_REVIEW_MAX_FAIL_ROUNDS=3" \
    "ABSOLUTE_LIMIT=21600" \
    "FM_PR_SIZE_CEILING=3000" \
    "FM_CUSTOM_RETRY_SECS=600" \
    "timeout-minutes=60" \
    "protected_paths=configured"; do
    case "$out" in
      *"$token"*) ;;
      *) fail "defaults lint missed expected violation '$token': $out" ;;
    esac
  done
  pass "unratified defaults in Python, shell, workflow YAML, and .no-mistakes.yaml all fail"
}

test_ratified_default_passes_and_value_drift_or_agent_provenance_fails() {
  local repo
  repo=$(make_repo ratified)
  cat >>"$repo/bin/sample.py" <<'PY'
NO_PROGRESS_LIMIT = 900
PY
  cat >"$repo/docs/defaults/registry.json" <<'JSON'
{
  "schema_version": 1,
  "system": "fixture",
  "defaults": [
    {
      "id": "no-progress",
      "file": "bin/sample.py",
      "name": "NO_PROGRESS_LIMIT",
      "value": "900",
      "provenance": "owner-approved",
      "owner_quote": "keep the 15-minute no-progress stop",
      "owner_date": "2026-12-06"
    }
  ]
}
JSON
  git -C "$repo" add -A
  git -C "$repo" -c user.name=f -c user.email=f@example.invalid commit -q -m "add ratified default"
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "owner-ratified default with matching value must pass"

  # Changing the code value without updating the ratified registry fails.
  sed -i.bak 's/900/1800/' "$repo/bin/sample.py" && rm -f "$repo/bin/sample.py.bak"
  local rc=0 out
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "drifted value must fail (rc=$rc): $out"
  case "$out" in *"differs from owner-ratified value '900'"*) ;; *) fail "missing drift reason: $out" ;; esac

  # Setting provenance to agent-set fails registry validation.
  sed -i.bak 's/1800/900/' "$repo/bin/sample.py" && rm -f "$repo/bin/sample.py.bak"
  sed -i.bak 's/owner-approved/agent-set/' "$repo/docs/defaults/registry.json" && rm -f "$repo/docs/defaults/registry.json.bak"
  rc=0
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "agent-set provenance in registry must fail (rc=$rc): $out"
  case "$out" in *"provenance must be 'owner-set' or 'owner-approved'"*) ;; *) fail "missing provenance error: $out" ;; esac

  pass "owner-ratified default passes, value drift fails, and agent-set provenance fails"
}

test_inline_exception_honors_expiry() {
  local repo
  repo=$(make_repo inline)
  cat >>"$repo/bin/sample.py" <<'PY'
# defaults-lint: allow reason=temporary-probe expires=2026-12-31 approved-by=charles
TEMP_RETRY_LIMIT = 5
PY
  python3 "$LINT" --root "$repo" --base main --today 2026-12-06 >/dev/null \
    || fail "unexpired approved inline exception must pass"

  local rc=0 out
  out=$(python3 "$LINT" --root "$repo" --base main --today 2027-01-01 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "expired inline exception must fail (rc=$rc): $out"
  case "$out" in *"expired on 2026-12-31"*) ;; *) fail "missing expiry message: $out" ;; esac

  pass "inline exception passes before expiry and fails once expired"
}

test_yaml_workflow_structural_context_prevents_swapping_timeouts() {
  local repo
  repo=$(make_repo yaml-ctx)
  cat >"$repo/docs/defaults/registry.json" <<'JSON'
{
  "schema_version": 1,
  "system": "fixture",
  "defaults": [
    {
      "id": "cancel-job",
      "file": ".github/workflows/ci.yml",
      "name": "timeout-minutes",
      "context": "jobs.cancel-on-failure",
      "value": "360",
      "provenance": "owner-approved",
      "owner_quote": "cancel watcher 360m backstop",
      "owner_date": "2026-12-07"
    },
    {
      "id": "matrix-job",
      "file": ".github/workflows/ci.yml",
      "name": "timeout-minutes",
      "context": "jobs.full-matrix",
      "value": "120",
      "provenance": "owner-approved",
      "owner_quote": "full-matrix 120m backstop",
      "owner_date": "2026-12-07"
    },
    {
      "id": "matrix-step",
      "file": ".github/workflows/ci.yml",
      "name": "timeout-minutes",
      "context": "jobs.full-matrix.steps",
      "value": "60",
      "provenance": "owner-approved",
      "owner_quote": "full-matrix 60m step tripwire",
      "owner_date": "2026-12-07"
    }
  ]
}
JSON
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
jobs:
  full-matrix:
    timeout-minutes: 120
    steps:
      - name: Run shard
        timeout-minutes: 60
        run: echo ok
  cancel-on-failure:
    timeout-minutes: 360
    steps:
      - run: echo cancel
YAML
  python3 "$LINT" --root "$repo" --base main >/dev/null \
    || fail "structurally matched job and step timeouts must pass"

  # Swapping cancel-on-failure's 360 onto full-matrix must fail even if annotated.
  cat >"$repo/.github/workflows/ci.yml" <<'YAML'
name: CI
jobs:
  full-matrix:
    timeout-minutes: 360 # defaults-context: jobs.cancel-on-failure
    steps:
      - name: Run shard
        timeout-minutes: 60
        run: echo ok
YAML
  local rc=0 out
  out=$(python3 "$LINT" --root "$repo" --base main 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "swapping 360 onto jobs.full-matrix must fail (rc=$rc): $out"
  case "$out" in *"structural context 'jobs.full-matrix'"*) ;; *) fail "missing structural context failure: $out" ;; esac
  pass "YAML workflow structural context binds each timeout to its exact job or step and rejects swapped values"
}

fm_test_run_cases \
  test_unratified_defaults_fail_across_python_shell_yaml \
  test_ratified_default_passes_and_value_drift_or_agent_provenance_fails \
  test_inline_exception_honors_expiry \
  test_yaml_workflow_structural_context_prevents_swapping_timeouts \
  -- "$@"
