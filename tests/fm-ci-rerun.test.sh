#!/usr/bin/env bash
# tests/fm-ci-rerun.test.sh - decision-matrix and fail-closed tests for bin/fm-ci-rerun.py.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RERUN_BIN="$ROOT/bin/fm-ci-rerun.py"
PR_GATE_BIN="$ROOT/ci/pr-gate.py"

make_rerun_world() {
  local name="$1"
  local w
  w=$(mktemp -d "${TMPDIR:-/tmp}/fm-ci-rerun-${name}.XXXXXX")
  CLEANUP_DIRS+=("$w")
  mkdir -p "$w/bin" "$w/artifacts"
  : > "$w/gh.log"
  : > "$w/rerun.log"
  cat > "$w/bin/gh" <<'SH'
#!/usr/bin/env bash
set -euo pipefail
printf '%s\n' "$*" >> "${MOCK_GH_LOG:?}"
if [ "${1:-}" = "run" ] && [ "${2:-}" = "rerun" ]; then
  printf '%s\n' "$*" >> "${MOCK_RERUN_LOG:?}"
  exit "${MOCK_RERUN_RC:-0}"
fi
if [ "${1:-}" = "api" ]; then
  case "${2:-}" in
    repos/*/actions/runs/*)
      printf '{"id":%s,"run_attempt":%s,"head_sha":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"}\n' \
        "${MOCK_RUN_ID:-123456}" "${MOCK_RUN_ATTEMPT:-1}"
      exit 0
      ;;
    repos/*/commits/*/check-runs)
      if [ "${MOCK_CHECK_RUN_OUTAGE:-0}" = "1" ]; then
        printf '{"check_runs":[{"name":"other-run","output":{"summary":"{\\"schema\\":\\"fm-ci-verdict.v1\\",\\"class\\":\\"CI_OUTAGE\\",\\"exit_code\\":30}"}}]}\n'
        exit 0
      fi
      printf '{"check_runs":[]}\n'
      exit 0
      ;;
  esac
fi
if [ "${1:-}" = "repo" ] && [ "${2:-}" = "view" ]; then
  printf 'example/firstmate\n'
  exit 0
fi
if [ "${1:-}" = "run" ] && [ "${2:-}" = "download" ]; then
  dest=""
  while [ "$#" -gt 0 ]; do
    if [ "$1" = "-D" ]; then
      dest="${2:-}"
      break
    fi
    shift
  done
  if [ -n "${MOCK_ARTIFACT_SRC:-}" ] && [ -f "$MOCK_ARTIFACT_SRC" ] && [ -n "$dest" ]; then
    cp "$MOCK_ARTIFACT_SRC" "$dest/verdict-final.json"
    exit 0
  fi
  printf 'artifact not found\n' >&2
  exit 1
fi
printf 'unexpected gh call: %s\n' "$*" >&2
exit 1
SH
  chmod 0755 "$w/bin/gh"
  printf '%s\n' "$w"
}

write_verdict() {
  local path="$1"
  local cls="$2"
  local code="$3"
  cat > "$path" <<JSON
{
  "schema": "fm-ci-verdict.v1",
  "generated_at": "2026-12-09T00:00:00Z",
  "os": "Linux",
  "lane": "pr-gate",
  "merge_eligible": $([ "$code" -eq 0 ] && printf 'true' || printf 'false'),
  "class": "$cls",
  "exit_code": $code,
  "duration_ms": 120,
  "git": {
    "head_commit": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "pr_head_sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "tested_tree": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    "base_sha": "cccccccccccccccccccccccccccccccccccccccc",
    "merge_base": "cccccccccccccccccccccccccccccccccccccccc",
    "is_merge_commit": "false"
  },
  "counts": {
    "PASS": 0,
    "PRODUCT_DEFECT": 0,
    "POLICY_REFUSAL": 0,
    "CI_OUTAGE": 0
  },
  "checks": []
}
JSON
}

count_lines() {
  local f="$1"
  if [ ! -s "$f" ]; then
    printf '0\n'
    return 0
  fi
  wc -l < "$f" | tr -d ' '
}

test_pass_verdict_no_rerun() {
  local w out rc rerun_calls
  w=$(make_rerun_world pass)
  write_verdict "$w/verdict.json" "PASS" 0

  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    python3 "$RERUN_BIN" --run-id 1001 --verdict "$w/verdict.json" --attempt 1 --dry-run --json 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "PASS verdict exited $rc, expected 0: $out"
  assert_contains "$out" '"action": "none"' "PASS verdict did not report action=none"
  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 0 ] || fail "PASS verdict issued $rerun_calls reruns, expected 0"
  pass "PASS (exit 0) triggers 0 reruns and exits 0"
}

test_product_defect_never_reruns() {
  local w out rc rerun_calls
  w=$(make_rerun_world defect)
  write_verdict "$w/verdict.json" "PRODUCT_DEFECT" 10

  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    python3 "$RERUN_BIN" --run-id 1002 --verdict "$w/verdict.json" --attempt 1 --dry-run --json 2>&1) || rc=$?
  [ "$rc" -eq 10 ] || fail "PRODUCT_DEFECT exited $rc, expected 10: $out"
  assert_contains "$out" '"action": "refuse-product-defect"' "PRODUCT_DEFECT did not report refuse-product-defect"
  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 0 ] || fail "PRODUCT_DEFECT issued $rerun_calls reruns, expected 0"
  pass "PRODUCT_DEFECT (exit 10) triggers 0 reruns and exits 10"
}

test_policy_refusal_never_reruns() {
  local w out rc rerun_calls
  w=$(make_rerun_world policy)
  write_verdict "$w/verdict.json" "POLICY_REFUSAL" 20

  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    python3 "$RERUN_BIN" --run-id 1003 --verdict "$w/verdict.json" --attempt 1 --dry-run --json 2>&1) || rc=$?
  [ "$rc" -eq 20 ] || fail "POLICY_REFUSAL exited $rc, expected 20: $out"
  assert_contains "$out" '"action": "refuse-policy"' "POLICY_REFUSAL did not report refuse-policy"
  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 0 ] || fail "POLICY_REFUSAL issued $rerun_calls reruns, expected 0"
  pass "POLICY_REFUSAL (exit 20) triggers 0 reruns and exits 20"
}

test_mixed_defect_and_outage_from_pr_gate_aggregate_never_reruns() {
  local w agg_rc out rc rerun_calls
  w=$(make_rerun_world mixed)
  mkdir -p "$w/verdicts"

  cat > "$w/plan.json" <<'JSON'
{
  "schema": "fm-ci-plan.v1",
  "generated_at": "2026-12-09T00:00:00Z",
  "git": {
    "head_commit": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "pr_head_sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "tested_tree": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    "base_sha": "cccccccccccccccccccccccccccccccccccccccc",
    "merge_base": "cccccccccccccccccccccccccccccccccccccccc",
    "is_merge_commit": "false"
  },
  "required_lanes": ["plan-policy", "contracts-linux", "contracts-macos"]
}
JSON

  cat > "$w/verdicts/verdict-plan-policy.json" <<'JSON'
{
  "schema": "fm-ci-verdict.v1",
  "generated_at": "2026-12-09T00:00:00Z",
  "os": "Linux",
  "lane": "plan-policy",
  "merge_eligible": true,
  "class": "PASS",
  "exit_code": 0,
  "duration_ms": 10,
  "git": {
    "head_commit": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "pr_head_sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "tested_tree": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    "base_sha": "cccccccccccccccccccccccccccccccccccccccc",
    "merge_base": "cccccccccccccccccccccccccccccccccccccccc"
  },
  "checks": [
    {"id": "policy:repo-invariants", "contract": "CC4", "class": "PASS", "exit_code": 0, "duration_ms": 10, "command": "ok", "message": "ok"}
  ]
}
JSON

  cat > "$w/verdicts/verdict-contracts-linux.json" <<'JSON'
{
  "schema": "fm-ci-verdict.v1",
  "generated_at": "2026-12-09T00:00:00Z",
  "os": "Linux",
  "lane": "contracts-linux",
  "merge_eligible": true,
  "class": "PRODUCT_DEFECT",
  "exit_code": 10,
  "duration_ms": 50,
  "git": {
    "head_commit": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "pr_head_sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "tested_tree": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    "base_sha": "cccccccccccccccccccccccccccccccccccccccc",
    "merge_base": "cccccccccccccccccccccccccccccccccccccccc"
  },
  "checks": [
    {"id": "contract:cc1-startup-platform", "contract": "CC1", "class": "PRODUCT_DEFECT", "exit_code": 10, "duration_ms": 50, "command": "cc1", "message": "planted regression"}
  ]
}
JSON

  cat > "$w/verdicts/verdict-contracts-macos.json" <<'JSON'
{
  "schema": "fm-ci-verdict.v1",
  "generated_at": "2026-12-09T00:00:00Z",
  "os": "Darwin",
  "lane": "contracts-macos",
  "merge_eligible": true,
  "class": "CI_OUTAGE",
  "exit_code": 30,
  "duration_ms": 50,
  "git": {
    "head_commit": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "pr_head_sha": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
    "tested_tree": "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
    "base_sha": "cccccccccccccccccccccccccccccccccccccccc",
    "merge_base": "cccccccccccccccccccccccccccccccccccccccc"
  },
  "checks": [
    {"id": "contract:cc1-startup-platform", "contract": "CC1", "class": "CI_OUTAGE", "exit_code": 30, "duration_ms": 50, "command": "cc1", "message": "runner stall"}
  ]
}
JSON

  agg_rc=0
  python3 "$PR_GATE_BIN" aggregate \
    --plan "$w/plan.json" \
    --verdicts-dir "$w/verdicts" \
    --expected-head "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" \
    --expected-tree "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" \
    --out "$w/final-verdict.json" >/dev/null 2>&1 || agg_rc=$?
  [ "$agg_rc" -eq 10 ] || fail "pr-gate.py aggregate on mixed 10+30 exited $agg_rc, expected 10"

  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    python3 "$RERUN_BIN" --run-id 1004 --verdict "$w/final-verdict.json" --attempt 1 --dry-run --json 2>&1) || rc=$?
  [ "$rc" -eq 10 ] || fail "mixed 10+30 verdict exited $rc, expected 10: $out"
  assert_contains "$out" '"action": "refuse-product-defect"' "mixed 10+30 did not refuse as product defect"
  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 0 ] || fail "mixed 10+30 issued $rerun_calls reruns, expected 0"
  pass "mixed 10+30 aggregated verdict resolves to exit 10 and triggers 0 reruns"
}

test_ci_outage_attempt1_reruns_once_and_attempt2_stops() {
  local w out rc rerun_calls rerun_line gh_log
  w=$(make_rerun_world outage-f5)
  write_verdict "$w/verdict.json" "CI_OUTAGE" 30

  # Dry-run on attempt 1 emits exact command without calling gh run rerun.
  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    MOCK_RUN_ID=2005 MOCK_RUN_ATTEMPT=1 \
    python3 "$RERUN_BIN" --run-id 2005 --verdict "$w/verdict.json" --dry-run 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "dry-run attempt 1 CI_OUTAGE exited $rc, expected 0: $out"
  assert_contains "$out" "gh run rerun 2005 --failed" "dry-run did not print exact rerun command"
  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 0 ] || fail "dry-run issued $rerun_calls reruns, expected 0"

  # Live attempt 1: downloads fm-gate-verdict-final, queries gh api run_attempt=1, issues 1 rerun.
  rc=0
  out=$(GITHUB_REPOSITORY="" PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    MOCK_RUN_ID=2005 MOCK_RUN_ATTEMPT=1 MOCK_ARTIFACT_SRC="$w/verdict.json" \
    python3 "$RERUN_BIN" --run-id 2005 --json 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "attempt 1 CI_OUTAGE exited $rc, expected 0: $out"
  assert_contains "$out" '"action": "rerun-issued"' "attempt 1 CI_OUTAGE did not report rerun-issued"
  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 1 ] || fail "attempt 1 CI_OUTAGE issued $rerun_calls reruns, expected 1"
  rerun_line=$(cat "$w/rerun.log")
  [ "$rerun_line" = "run rerun 2005 --failed --repo example/firstmate" ] || fail "unexpected rerun command: $rerun_line"
  gh_log=$(cat "$w/gh.log")
  assert_contains "$gh_log" "run download 2005 -n fm-gate-verdict-final-a1 " "wrong attempt 1 artifact"
  assert_contains "$gh_log" "api repos/example/firstmate/actions/runs/2005" "live attempt 1 did not query run metadata via gh api"

  # F5: Live attempt 2 on the same revision (gh api returns run_attempt=2) stops with cap-reached and 0 additional reruns.
  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    MOCK_RUN_ID=2005 MOCK_RUN_ATTEMPT=2 MOCK_ARTIFACT_SRC="$w/verdict.json" \
    python3 "$RERUN_BIN" --run-id 2005 --json 2>&1) || rc=$?
  [ "$rc" -eq 30 ] || fail "attempt 2 CI_OUTAGE exited $rc, expected 30: $out"
  assert_contains "$out" '"action": "cap-reached"' "attempt 2 CI_OUTAGE did not report cap-reached"
  assert_contains "$(cat "$w/gh.log")" "run download 2005 -n fm-gate-verdict-final-a2 " "wrong attempt 2 artifact"
  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 1 ] || fail "attempt 2 CI_OUTAGE increased total reruns to $rerun_calls, expected 1 total"
  pass "CI_OUTAGE (exit 30) live 2-attempt sequence reruns once on attempt 1 and stops with cap-reached on attempt 2 (F5)"
}

test_live_override_flags_rejected() {
  local w out rc rerun_calls
  w=$(make_rerun_world live-overrides)
  write_verdict "$w/verdict.json" "CI_OUTAGE" 30

  # Passing --attempt without --dry-run is rejected with exit 2 and 0 reruns.
  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    MOCK_RUN_ID=4001 MOCK_RUN_ATTEMPT=2 MOCK_ARTIFACT_SRC="$w/verdict.json" \
    python3 "$RERUN_BIN" --run-id 4001 --attempt 1 --json 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "--attempt without --dry-run exited $rc, expected 2: $out"
  assert_contains "$out" "--dry-run" "--attempt rejection did not mention --dry-run"

  # Passing --verdict without --dry-run is rejected with exit 2 and 0 reruns.
  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    MOCK_RUN_ID=4001 MOCK_RUN_ATTEMPT=1 \
    python3 "$RERUN_BIN" --run-id 4001 --verdict "$w/verdict.json" --json 2>&1) || rc=$?
  [ "$rc" -eq 2 ] || fail "--verdict without --dry-run exited $rc, expected 2: $out"
  assert_contains "$out" "--dry-run" "--verdict rejection did not mention --dry-run"

  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 0 ] || fail "rejected override flags triggered $rerun_calls reruns, expected 0"
  pass "live --attempt and --verdict overrides without --dry-run are rejected (exit 2, 0 reruns)"
}

test_missing_artifact_never_falls_back_to_check_runs() {
  local w out rc rerun_calls gh_log
  w=$(make_rerun_world no-checkrun-fallback)

  # Artifact missing for run 4002 while another check run on the same head SHA has CI_OUTAGE.
  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    MOCK_RUN_ID=4002 MOCK_RUN_ATTEMPT=1 MOCK_CHECK_RUN_OUTAGE=1 \
    python3 "$RERUN_BIN" --run-id 4002 --repo example/firstmate --json 2>&1) || rc=$?
  [ "$rc" -eq 30 ] || fail "missing artifact exited $rc, expected 30: $out"
  assert_contains "$out" '"action": "refuse-unreadable-verdict"' "missing artifact did not report refuse-unreadable-verdict"
  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 0 ] || fail "missing artifact triggered $rerun_calls reruns, expected 0"
  gh_log=$(cat "$w/gh.log")
  assert_not_contains "$gh_log" "check-runs" "handler queried unbound check-runs endpoint on missing artifact"
  pass "missing fm-gate-verdict-final refuses rerun and never falls back to other check runs on the SHA"
}

test_artifact_download_and_fail_closed_invalid_verdicts() {
  local w out rc rerun_calls
  w=$(make_rerun_world artifact-and-failclosed)
  write_verdict "$w/artifacts/verdict-final.json" "CI_OUTAGE" 30

  # Omitting --verdict downloads fm-gate-verdict-final via gh run download.
  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    MOCK_RUN_ID=3006 MOCK_RUN_ATTEMPT=1 MOCK_ARTIFACT_SRC="$w/artifacts/verdict-final.json" \
    python3 "$RERUN_BIN" --run-id 3006 --repo example/firstmate --json 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "artifact-backed attempt 1 CI_OUTAGE exited $rc, expected 0: $out"
  assert_contains "$out" '"action": "rerun-issued"' "artifact-backed CI_OUTAGE did not issue rerun"
  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 1 ] || fail "artifact-backed CI_OUTAGE issued $rerun_calls reruns, expected 1"

  # Artifact with mismatched run_id fails closed with 0 additional reruns.
  cat > "$w/wrong-run.json" <<'JSON'
{"schema": "fm-ci-verdict.v1", "class": "CI_OUTAGE", "exit_code": 30, "run_id": 9999}
JSON
  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    MOCK_RUN_ID=3007 MOCK_RUN_ATTEMPT=1 MOCK_ARTIFACT_SRC="$w/wrong-run.json" \
    python3 "$RERUN_BIN" --run-id 3007 --repo example/firstmate --json 2>&1) || rc=$?
  [ "$rc" -eq 20 ] || fail "mismatched run_id verdict exited $rc, expected 20: $out"
  assert_contains "$out" '"action": "refuse-invalid-verdict"' "mismatched run_id did not report refuse-invalid-verdict"

  # Wrong schema fails closed with 0 additional reruns.
  cat > "$w/bad-schema.json" <<'JSON'
{"schema": "other.v0", "class": "CI_OUTAGE", "exit_code": 30}
JSON
  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    python3 "$RERUN_BIN" --run-id 3008 --verdict "$w/bad-schema.json" --attempt 1 --dry-run --json 2>&1) || rc=$?
  [ "$rc" -eq 20 ] || fail "wrong-schema verdict exited $rc, expected 20: $out"
  assert_contains "$out" '"action": "refuse-invalid-verdict"' "wrong-schema did not report refuse-invalid-verdict"

  # Missing/unreadable verdict fails closed with 0 additional reruns.
  rc=0
  out=$(PATH="$w/bin:$PATH" MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    python3 "$RERUN_BIN" --run-id 3009 --verdict "$w/does-not-exist.json" --attempt 1 --dry-run --json 2>&1) || rc=$?
  [ "$rc" -eq 30 ] || fail "missing verdict exited $rc, expected 30: $out"
  assert_contains "$out" '"action": "refuse-unreadable-verdict"' "missing verdict did not report refuse-unreadable-verdict"

  rerun_calls=$(count_lines "$w/rerun.log")
  [ "$rerun_calls" -eq 1 ] || fail "invalid/unreadable verdicts triggered reruns (total=$rerun_calls, expected 1)"
  pass "artifact download enforces run binding and invalid or unreadable verdicts fail closed with 0 reruns"
}

test_env_resolved_repo_passed_to_rerun_command() {
  local w out rc rerun_line
  w=$(make_rerun_world env-resolved-repo)
  write_verdict "$w/artifacts/verdict-final.json" "CI_OUTAGE" 30

  rc=0
  out=$(PATH="$w/bin:$PATH" GITHUB_REPOSITORY="env-owner/env-repo" \
    MOCK_GH_LOG="$w/gh.log" MOCK_RERUN_LOG="$w/rerun.log" \
    MOCK_RUN_ID=3010 MOCK_RUN_ATTEMPT=1 MOCK_ARTIFACT_SRC="$w/artifacts/verdict-final.json" \
    python3 "$RERUN_BIN" --run-id 3010 --json 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "env-resolved repo attempt 1 CI_OUTAGE exited $rc, expected 0: $out"
  rerun_line=$(cat "$w/rerun.log")
  assert_contains "$rerun_line" "--repo env-owner/env-repo" "gh run rerun omitted GITHUB_REPOSITORY-resolved --repo: $rerun_line"
  pass "GITHUB_REPOSITORY-resolved repo is passed explicitly to gh run rerun"
}

fm_ci_rerun_test_cases=(
  test_pass_verdict_no_rerun
  test_product_defect_never_reruns
  test_policy_refusal_never_reruns
  test_mixed_defect_and_outage_from_pr_gate_aggregate_never_reruns
  test_ci_outage_attempt1_reruns_once_and_attempt2_stops
  test_live_override_flags_rejected
  test_missing_artifact_never_falls_back_to_check_runs
  test_artifact_download_and_fail_closed_invalid_verdicts
  test_env_resolved_repo_passed_to_rerun_command
)
fm_test_run_cases "${fm_ci_rerun_test_cases[@]}" -- "$@"
