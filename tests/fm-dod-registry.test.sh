#!/usr/bin/env bash
# Behavior tests for bin/fm-dod-registry.py, standalone bin/fm-review-runner.py --dod mode,
# automatic Criterion 6 failure/override regression-fixture serialization, and exact-tree
# carry-over into bin/fm-pr-auto-review.py without duplicate LLM review.
#
# Contracts:
# - Invariant: register fails closed on export-invalid or pending contracts and never overwrites
#   an existing revision; resolve detects any 1-byte post-registration drift with
#   CONTRACT_DRIFT_UNREGISTERED; standalone --dod --target runs the same TMPDIR-isolated,
#   read-only-staged, skill-receipt-verified cross-family review and appends event="assessed";
#   FAIL and override_reason automatically serialize regression fixtures; exact
#   (contract_sha256, surface_tree_sha) PASS carries over into fm-pr-auto-review.py without
#   invoking the LLM reviewer a second time.
# - Authority: PR-V0 universal DoD registry spec and Starting and agentic system.md Criteria 6 & 22.
# - Boundary: bin/fm-dod-registry.py, bin/fm-review-runner.py, bin/fm-review-record.py,
#   and bin/fm-pr-auto-review.py public CLIs and JSONL records.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

REPO=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)
unset CLAUDE_CONFIG_DIR

write_valid_contract() {  # <path> [exit-line] [extra-line]
  local dest=$1 exit_line=${2:-"pass - reviewed by openai-codex/gpt-6.1-terra"} extra=${3:-}
  cat > "$dest" <<EOF
# Acceptance Contract

## Definition Of Done

### User Outcome Achieved

- Problem: Sample deliverable requires verifiable behavior.
- Required change: Add sample output file and test.
- Scope: Limited to sample.txt.

- **D1** Sample output file exists and contains greeting *(mandatory)*
  - Basis: Operator request [inferred: A1].
  - Expected: \`sample.txt\` contains \`hello\`.
  - Verify: \`grep -q hello sample.txt\`
  - Edge/negative: Empty file fails grep with exit 1.
  - Evidence: \`sample.txt\`
  - Authority: gate

## Assumptions

- **A1** [inferred] Sample greeting is lowercase ASCII. Source: Operator request. Invalidated if: Caller requires localized greeting.

## How You're Graded

Every mandatory criterion must pass; supporting criteria never offset a mandatory failure.

## Contract Review

- Revision: r1
- Reviewer: openai-codex/gpt-6.1-terra
- Exit and basis: ${exit_line}
- Budget: 1 round
${extra}
EOF
}

write_stub_claude() {  # <case-dir> <verdict> <target-sha> [extra-finding] [d1-grade] [skip-report]
  local case_dir=$1 verdict=$2 target_sha=$3 extra_finding=${4:-} d1_grade=${5:-} skip_report=${6:-}
  mkdir -p "$case_dir/fakebin" "$case_dir/home/.claude/projects/review"
  python3 -c 'import json,sys; open(sys.argv[1],"w").write(json.dumps({"verdict":sys.argv[2],"target":sys.argv[3],"extra":sys.argv[4],"d1_grade":sys.argv[5],"skip_report":bool(sys.argv[6])}))' \
    "$case_dir/stub.json" "$verdict" "$target_sha" "$extra_finding" "$d1_grade" "$skip_report"
  cat > "$case_dir/fakebin/claude" <<'PY'
#!/usr/bin/env python3
import json, os, sys
from pathlib import Path

args = sys.argv[1:]
sid = args[args.index("--session-id") + 1]
prompt_text = args[args.index("-p") + 1] if "-p" in args else ""
case = Path(os.environ["HOME"]).parent
cfg = json.loads((case / "stub.json").read_text(encoding="utf-8"))
count_file = case / "claude.calls"
calls = int(count_file.read_text().strip()) if count_file.exists() else 0
count_file.write_text(str(calls + 1))

verdict = cfg["verdict"]
target = cfg["target"]
extra = cfg["extra"]
d1_grade = cfg.get("d1_grade") or ("Passed" if verdict == "PASS" else "Failed")
skip_report = bool(cfg.get("skip_report"))

# Verify cold-verifier-constitution.md was staged read-only.
const_path = Path.cwd() / "cold-verifier-constitution.md"
if not const_path.is_file():
    sys.stderr.write("missing cold-verifier-constitution.md in scratch\n")
    sys.exit(9)

skill_dir = str((Path.cwd() / ".claude/skills/assess-done-and-grade").resolve())
proj = Path(os.environ["HOME"]) / ".claude/projects/review"
proj.mkdir(parents=True, exist_ok=True)
rec = proj / f"{sid}.jsonl"
rows = [
    {"type": "user", "message": {"content": prompt_text}},
    {
        "type": "assistant",
        "message": {
            "model": "claude-sonnet-5-5[1m]",
            "content": [{"type": "tool_use", "id": "t1", "name": "Skill", "input": {"skill": "assess-done-and-grade"}}],
        },
    },
    {
        "type": "user",
        "sourceToolUseID": "t1",
        "message": {"content": f"Base directory for this skill: {skill_dir}\n"},
    },
]
rec.write_text("\n".join(json.dumps(r) for r in rows) + "\n", encoding="utf-8")

if not skip_report:
    report_lines = [
        f"VERDICT: {verdict} head={target}",
        f"DoD D1: {d1_grade} - verified sample.txt against contract",
        "Assumption A1: held - lowercase ASCII observed",
        "loosens a deny or allow list: no",
        "widens what a guard permits: no",
        "touches customer data, billing or spend: no",
        "Protected class: no - isolated sample change",
    ]
    if extra:
        report_lines.append(extra)
    report_lines.append(f"VERDICT: {verdict}")
    (Path.cwd() / "review.md").write_text("\n".join(report_lines) + "\n", encoding="utf-8")
PY
  chmod +x "$case_dir/fakebin/claude"
}

run_case() {
  local case_dir
  case_dir=$(mktemp -d "${TMPDIR:-/tmp}/fm-dod-reg.XXXXXX")
  mkdir -p "$case_dir/home/state" "$case_dir/home/config" "$case_dir/home/data" "$case_dir/repo" "$case_dir/fakebin"

  git -C "$case_dir/repo" init -q -b main
  git -C "$case_dir/repo" config user.email "test@example.com"
  git -C "$case_dir/repo" config user.name "Test"
  echo "base" > "$case_dir/repo/README.md"
  git -C "$case_dir/repo" add README.md
  git -C "$case_dir/repo" commit -q -m "init"
  local base_sha head_sha tree_sha
  base_sha=$(git -C "$case_dir/repo" rev-parse HEAD)
  echo "hello" > "$case_dir/repo/sample.txt"
  git -C "$case_dir/repo" add sample.txt
  git -C "$case_dir/repo" commit -q -m "add sample"
  head_sha=$(git -C "$case_dir/repo" rev-parse HEAD)
  tree_sha=$(git -C "$case_dir/repo" rev-parse 'HEAD^{tree}')

  cat > "$case_dir/home/config/crew-dispatch.json" <<'JSON'
{
  "rules": [
    {
      "when": "Isolated independent quality review",
      "use": [
        {"harness": "claude", "model": "claude-sonnet-5-5[1m]", "effort": "medium"}
      ],
      "fallback": []
    }
  ]
}
JSON
  printf '%s\n' "$REPO/bin/fm-review-runner.py" > "$case_dir/home/config/review-runner"

  # 1. Register rejects pending/invalid contract (fail closed).
  write_valid_contract "$case_dir/pending.md" "pending - not reviewed"
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" register \
      --dod-id DOD-BAD-r1 --contract "$case_dir/pending.md" --stage implementation --repo sample --repo-root "$case_dir/repo" --json >"$case_dir/bad.json" 2>&1; then
    fail "register should reject pending contract"
  fi
  grep -q '"CONTRACT_EXPORT_INVALID"' "$case_dir/bad.json" || fail "expected CONTRACT_EXPORT_INVALID, got $(cat "$case_dir/bad.json")"
  [ ! -e "$case_dir/home/data/dod/DOD-BAD-r1.md" ] || fail "invalid registration must not write contract file"

  # 2. Register accepts valid Tier-0 contract with --tier0 (Exit: NOT RUN).
  write_valid_contract "$case_dir/tier0.md" "NOT RUN - Tier-0 unambiguous fix"
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" register \
    --dod-id DOD-T0-r1 --contract "$case_dir/tier0.md" --stage implementation --repo sample --repo-root "$case_dir/repo" --tier0 --json >"$case_dir/t0.json" \
    || fail "Tier-0 registration failed: $(cat "$case_dir/t0.json")"

  # 3. Register valid contract and verify immutable revision + resolve + 1-byte drift detection.
  write_valid_contract "$case_dir/good.md"
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" register \
    --dod-id DOD-SAMPLE-r1 --contract "$case_dir/good.md" --stage implementation --repo sample \
    --linear-id GRE-900 --task-id sample-task --capability-ids cap-1,cap-2 --slice-id s1 \
    --approved-by charles --repo-root "$case_dir/repo" --json >"$case_dir/reg.json" \
    || fail "register failed: $(cat "$case_dir/reg.json")"

  # Duplicate registration refuses overwrite.
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" register \
      --dod-id DOD-SAMPLE-r1 --contract "$case_dir/good.md" --stage implementation --repo sample --repo-root "$case_dir/repo" --json >"$case_dir/dup.json" 2>&1; then
    fail "register must refuse overwriting existing DOD-ID"
  fi
  grep -q '"DOD_ALREADY_REGISTERED"' "$case_dir/dup.json" || fail "expected DOD_ALREADY_REGISTERED"

  # Resolve succeeds cleanly before drift.
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" resolve DOD-SAMPLE-r1 --json >"$case_dir/res1.json" \
    || fail "resolve failed on clean contract"

  # 1-byte edit triggers CONTRACT_DRIFT_UNREGISTERED.
  chmod 644 "$case_dir/home/data/dod/DOD-SAMPLE-r1.md"
  printf ' ' >> "$case_dir/home/data/dod/DOD-SAMPLE-r1.md"
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" resolve DOD-SAMPLE-r1 --json >"$case_dir/drift.json" 2>&1; then
    fail "resolve must fail closed on 1-byte drift"
  fi
  grep -q '"CONTRACT_DRIFT_UNREGISTERED"' "$case_dir/drift.json" || fail "expected CONTRACT_DRIFT_UNREGISTERED, got $(cat "$case_dir/drift.json")"

  # Register -r2 amendment superseding -r1.
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" register \
    --dod-id DOD-SAMPLE-r2 --contract "$case_dir/good.md" --stage implementation --repo sample \
    --task-id sample-task --supersedes-dod-id DOD-SAMPLE-r1 --approved-by charles \
    --repo-root "$case_dir/repo" --json >"$case_dir/reg2.json" \
    || fail "register -r2 failed: $(cat "$case_dir/reg2.json")"
  local csha2
  csha2=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["record"]["contract_sha256"])' "$case_dir/reg2.json")

  # 4. Standalone fm-review-runner.py --dod FAIL auto-serializes regression fixture (Criterion 6).
  write_stub_claude "$case_dir" "FAIL" "$head_sha" "Triggered CV-01 unassessed widening"
  if FM_HOME="$case_dir/home" HOME="$case_dir/home" PATH="$case_dir/fakebin:$PATH" \
      python3 "$REPO/bin/fm-review-runner.py" --dod DOD-SAMPLE-r2 --target "$head_sha" --base "$base_sha" \
        --repo "$case_dir/repo" --author-families openai --round 1 >"$case_dir/fail.out" 2>"$case_dir/fail.err"; then
    fail "standalone FAIL review must exit non-zero"
  fi
  grep -q '^verdict: FAIL$' "$case_dir/fail.out" || fail "expected verdict: FAIL in $(cat "$case_dir/fail.out") / err: $(cat "$case_dir/fail.err")"
  local fixture_path
  fixture_path=$(awk -F': ' '/^regression-fixture-path: /{print $2}' "$case_dir/fail.out")
  [ -f "$fixture_path" ] || fail "FAIL must serialize regression_fixture_path, got '$fixture_path'"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert d["schema_version"]=="fm-regression-fixture.v1" and "CV-01" in d["bad_output"]["failure_fingerprints"]' "$fixture_path" \
    || fail "regression fixture missing expected schema or CV-01 fingerprint"

  # Carryover must refuse while FAIL is newest.
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" verify-carryover \
      --dod-id DOD-SAMPLE-r2 --surface-tree-sha "$tree_sha" --author-families openai --json >"$case_dir/cov_fail.json"; then
    fail "verify-carryover must refuse when FAIL is latest"
  fi
  grep -q '"CARRYOVER_STANDING_FAIL"' "$case_dir/cov_fail.json" || fail "expected CARRYOVER_STANDING_FAIL"

  # 5. Standalone fm-review-runner.py --dod PASS records isolated PASS and enables carryover.
  write_stub_claude "$case_dir" "PASS" "$head_sha" ""
  FM_HOME="$case_dir/home" HOME="$case_dir/home" PATH="$case_dir/fakebin:$PATH" \
    python3 "$REPO/bin/fm-review-runner.py" --dod DOD-SAMPLE-r2 --target "$head_sha" --base "$base_sha" \
      --repo "$case_dir/repo" --author-families openai --round 2 >"$case_dir/pass.out" 2>"$case_dir/pass.err" \
    || fail "standalone PASS review failed: $(cat "$case_dir/pass.err")"
  grep -q '^verdict: PASS$' "$case_dir/pass.out" || fail "expected verdict: PASS"
  grep -q "^surface-tree-sha: ${tree_sha}$" "$case_dir/pass.out" || fail "expected exact surface-tree-sha"

  # verify-carryover accepts exact (contract_sha256, surface_tree_sha) for author family openai (reader is anthropic).
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" verify-carryover \
    --contract-sha256 "$csha2" --surface-tree-sha "$tree_sha" --author-families openai --json >"$case_dir/cov_ok.json" \
    || fail "verify-carryover should succeed on exact tree PASS: $(cat "$case_dir/cov_ok.json")"

  # verify-carryover refuses same-family author (anthropic).
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" verify-carryover \
      --contract-sha256 "$csha2" --surface-tree-sha "$tree_sha" --author-families anthropic --json >"$case_dir/cov_same.json"; then
    fail "verify-carryover must refuse same-family reader"
  fi
  grep -q '"CARRYOVER_UNCOVERED_FAMILY"' "$case_dir/cov_same.json" || fail "expected CARRYOVER_UNCOVERED_FAMILY"

  # verify-carryover refuses missing --author-families (CV-02).
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" verify-carryover \
      --contract-sha256 "$csha2" --surface-tree-sha "$tree_sha" --json >"$case_dir/cov_no_af.json"; then
    fail "verify-carryover must refuse missing --author-families"
  fi
  grep -q '"CARRYOVER_AUTHOR_FAMILIES_MISSING"' "$case_dir/cov_no_af.json" || fail "expected CARRYOVER_AUTHOR_FAMILIES_MISSING"

  # verify-carryover refuses mutated/unknown tree SHA and drifted contract (CV-12).
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" verify-carryover \
      --dod-id DOD-SAMPLE-r2 --surface-tree-sha "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" --author-families openai --json >"$case_dir/cov_tree.json"; then
    fail "verify-carryover must refuse unknown tree SHA"
  fi
  grep -q '"CARRYOVER_NOT_FOUND"' "$case_dir/cov_tree.json" || fail "expected CARRYOVER_NOT_FOUND"
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" verify-carryover \
      --dod-id DOD-SAMPLE-r1 --surface-tree-sha "$tree_sha" --author-families openai --json >"$case_dir/cov_drift.json"; then
    fail "verify-carryover must refuse drifted contract"
  fi
  grep -q '"CONTRACT_DRIFT_UNREGISTERED"' "$case_dir/cov_drift.json" || fail "expected CONTRACT_DRIFT_UNREGISTERED"

  # Forged isolated PASS via record-outcome without real report + session-record.jsonl MUST be rejected (F1).
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" record-outcome \
      --dod-id DOD-SAMPLE-r2 --verdict PASS --repo acme/sample --commit-sha "$head_sha" \
      --surface-tree-sha "$tree_sha" --reader-model claude-sonnet-5-5 --author-families openai \
      --isolated --skill-receipt-sha256 "bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb" \
      --criteria-grades '{"D1":"Passed"}' --json >"$case_dir/forge.json"; then
    fail "record-outcome must reject forged isolated PASS lacking report + session-record.jsonl"
  fi
  grep -q '"CARRYOVER_UNVERIFIED_RECEIPT"' "$case_dir/forge.json" || fail "expected CARRYOVER_UNVERIFIED_RECEIPT on forged isolated PASS"

  # Tampering review.md or session-record.jsonl AFTER isolated PASS MUST invalidate verify-carryover (F1).
  local pass_report pass_receipt
  pass_report=$(awk -F': ' '/^report-path: /{print $2}' "$case_dir/pass.out")
  pass_receipt="$(dirname "$pass_report")/session-record.jsonl"
  cp "$pass_report" "$case_dir/pass_report.bak"
  cp "$pass_receipt" "$case_dir/pass_receipt.bak"

  printf '\n<!-- tampered -->\n' >> "$pass_report"
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" verify-carryover \
      --dod-id DOD-SAMPLE-r2 --surface-tree-sha "$tree_sha" --author-families openai --json >"$case_dir/cov_rep_tamp.json"; then
    fail "verify-carryover must reject tampered review.md"
  fi
  grep -q '"CARRYOVER_REPORT_TAMPERED"' "$case_dir/cov_rep_tamp.json" || fail "expected CARRYOVER_REPORT_TAMPERED"
  cp "$case_dir/pass_report.bak" "$pass_report"

  printf '{"type":"tampered"}\n' >> "$pass_receipt"
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" verify-carryover \
      --dod-id DOD-SAMPLE-r2 --surface-tree-sha "$tree_sha" --author-families openai --json >"$case_dir/cov_rec_tamp.json"; then
    fail "verify-carryover must reject tampered session-record.jsonl"
  fi
  grep -q '"CARRYOVER_RECEIPT_MISMATCH"' "$case_dir/cov_rec_tamp.json" || fail "expected CARRYOVER_RECEIPT_MISMATCH"
  cp "$case_dir/pass_receipt.bak" "$pass_receipt"

  # Repair-lane exemption skips LLM review cleanly.
  local before_calls after_calls
  before_calls=$(cat "$case_dir/claude.calls")
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-review-runner.py" --dod DOD-SAMPLE-r2 --target "$head_sha" --repair-lane >"$case_dir/rl.out" \
    || fail "repair-lane exemption failed"
  after_calls=$(cat "$case_dir/claude.calls")
  [ "$before_calls" = "$after_calls" ] || fail "repair-lane must not invoke LLM"

  # 6. End-to-end carry-over into fm-pr-auto-review.py without duplicate LLM review!
  mkdir -p "$case_dir/home/data/sample-task"
  cp "$case_dir/home/data/dod/DOD-SAMPLE-r2.md" "$case_dir/home/data/sample-task/contract.md"
  cat > "$case_dir/home/data/sample-task/brief.md" <<EOF
# Task
## Captain's intent
Add sample.txt greeting.
## Firstmate spec
Add sample.txt.
## Definition Of Done (task)
contract=$case_dir/home/data/sample-task/contract.md
EOF
  cat > "$case_dir/home/state/sample-task.meta" <<EOF
kind=ship
mode=direct-PR
project=$case_dir/repo
worktree=$case_dir/repo
branch=fm/sample-task
model=openai-codex/gpt-6.1-terra
pr=https://github.com/acme/sample/pull/42
dod_id=DOD-SAMPLE-r2
contract=$case_dir/home/data/sample-task/contract.md@$csha2
EOF

  # Stub gh so fm-pr-auto-review.py sees green PR at exact head_sha and base_sha.
  cat > "$case_dir/fakebin/gh" <<PY
#!/usr/bin/env python3
import json, sys
args = sys.argv[1:]
if args[:2] == ["pr", "view"]:
    print(json.dumps({
        "state": "OPEN", "isDraft": False, "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN",
        "headRefOid": "$head_sha", "baseRefName": "main", "baseRefOid": "$base_sha",
        "statusCheckRollup": [{"__typename": "CheckRun", "name": "ci", "status": "COMPLETED", "conclusion": "SUCCESS", "startedAt": "2026-12-10T00:00:00Z"}],
        "title": "feat: add sample", "body": "sample", "labels": []
    }))
    sys.exit(0)
if args[:1] == ["api"] and "rules/branches" in " ".join(args):
    print("[]")
    sys.exit(0)
if args[:1] == ["api"] and "branches/main" in " ".join(args):
    print(json.dumps({"protected": False}))
    sys.exit(0)
sys.exit(1)
PY
  chmod +x "$case_dir/fakebin/gh"

  # Call try_dod_registry_carryover + verify directly through fm-pr-auto-review.py step (mocking merge refusal so it stops cleanly after carry-over without mutating remote).
  before_calls=$(cat "$case_dir/claude.calls")
  FM_HOME="$case_dir/home" HOME="$case_dir/home" PATH="$case_dir/fakebin:$PATH" \
    python3 "$REPO/bin/fm-pr-auto-review.py" step sample-task >"$case_dir/step.out" 2>"$case_dir/step.err" \
    || fail "fm-pr-auto-review.py step failed: $(cat "$case_dir/step.err")"
  after_calls=$(cat "$case_dir/claude.calls")
  [ "$before_calls" = "$after_calls" ] || fail "PR auto-review must NOT invoke duplicate LLM review when exact surface_tree_sha PASS carries over (calls $before_calls -> $after_calls)"

  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-pr-auto-review.py" events sample-task >"$case_dir/events.out"
  local st_out
  st_out=$(FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-pr-auto-review.py" state sample-task)
  grep -q "carried PASS from dod-registry DOD-SAMPLE-r2" "$case_dir/events.out" \
    || fail "expected carried PASS event; state='$st_out' events='$(cat "$case_dir/events.out")' err='$(cat "$case_dir/step.err")'"
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-review-record.py" verify \
    --pr https://github.com/acme/sample/pull/42 --head "$head_sha" --task sample-task --base "$base_sha" --json >"$case_dir/ver.json" \
    || fail "fm-review-record verify failed after carryover: $(cat "$case_dir/ver.json")"
  grep -q '"ok":true' "$case_dir/ver.json" || fail "expected ok:true from verify"

  # 7. Override reason capture on captain-word fails loudly on unregistered DOD-ID and captures real overridden FAIL.
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-review-record.py" captain-word \
      --pr https://github.com/acme/sample/pull/42 --head "$head_sha" \
      --words "bad dod" --dod-id DOD-UNREGISTERED-r1 --override-reason "should fail" --surface-tree-sha "$tree_sha" >"$case_dir/cw_bad.out" 2>&1; then
    fail "captain-word with unregistered --dod-id must fail loudly"
  fi

  # Record a FAIL review for PR #42 first so captain-word override captures the real overridden FAIL output.
  local fail_report
  fail_report=$(awk -F': ' '/^report-path: /{print $2}' "$case_dir/fail.out")
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-review-record.py" review \
    --pr https://github.com/acme/sample/pull/42 --head "$head_sha" --verdict FAIL \
    --reader-model claude-sonnet-5-5 --author-groups '{"ship":["openai-codex/gpt-6.1-terra"]}' \
    --report "$fail_report" --loosens-deny-allow-list no --widens-guard yes --customer-data-billing-spend no \
    --dod-id DOD-SAMPLE-r2 --surface-tree-sha "$tree_sha" >"$case_dir/fail_rec.out" \
    || fail "recording prior FAIL review failed"

  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-review-record.py" captain-word \
    --pr https://github.com/acme/sample/pull/42 --head "$head_sha" \
    --words "override approved" --dod-id DOD-SAMPLE-r2 --override-reason "emergency hotfix override" \
    --surface-tree-sha "$tree_sha" >"$case_dir/cw.out" \
    || fail "captain-word with override-reason failed: $(cat "$case_dir/cw.out")"
  grep -q '"override_reason":"emergency hotfix override"' "$case_dir/home/state/review-records.jsonl" \
    || fail "override_reason not persisted in review-records.jsonl"
  grep -q '"override_reason":"emergency hotfix override"' "$case_dir/home/data/dod/dod-registry.jsonl" \
    || fail "override_reason not recorded in dod-registry.jsonl"

  # Verify override fixture holds the REAL overridden FAIL output, real tree SHA, repo slug, and non-empty diff/report excerpts (F3).
  python3 - "$case_dir/home/data/dod/dod-registry.jsonl" "$tree_sha" <<'PY'
import json, pathlib, sys
rows = [json.loads(line) for line in pathlib.Path(sys.argv[1]).read_text().splitlines() if line.strip()]
ovr = [r for r in rows if r.get("override_reason") == "emergency hotfix override"][-1]
assert ovr["verdict"] == "FAIL", f"override row must record overridden FAIL verdict, got {ovr['verdict']}"
fx = json.loads(pathlib.Path(ovr["regression_fixture_path"]).read_text())
assert fx["override_reason"] == "emergency hotfix override"
assert fx["input_state"]["repo"] == "acme/sample", fx["input_state"]
assert fx["input_state"]["surface_tree_sha"] == sys.argv[2], fx["input_state"]
assert fx["input_state"]["diff_excerpt"].strip(), "override fixture missing diff_excerpt"
assert fx["bad_output"]["verdict"] == "FAIL", fx["bad_output"]
assert fx["bad_output"]["reader_model"] == "claude-sonnet-5-5", fx["bad_output"]
assert "CV-01" in fx["bad_output"]["report_excerpt"], fx["bad_output"]
PY

  # 8. Render produces receipt-computed status table (showing FAIL (overridden) cleanly).
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" render >"$case_dir/render.md" \
    || fail "render failed"
  grep -q 'DOD-SAMPLE-r1.*CONTRACT_DRIFT_UNREGISTERED' "$case_dir/render.md" || fail "render must flag drifted r1"
  grep -q 'DOD-SAMPLE-r2.*clean.*FAIL (overridden)' "$case_dir/render.md" || fail "render must show clean FAIL (overridden) for r2"

  # 9. Additional security & drift regression probes (F1..F11):
  # F8: Repo-scope stores repo-relative contract_path so a second checkout B detects 1-byte drift even when A is untouched/moved.
  local repo_a="$case_dir/repoA" repo_b="$case_dir/repoB"
  mkdir -p "$repo_a"
  git -C "$repo_a" init -q -b main
  git -C "$repo_a" config user.email "t@example.com"
  git -C "$repo_a" config user.name "T"
  echo "x" > "$repo_a/x.txt"
  git -C "$repo_a" add x.txt && git -C "$repo_a" commit -q -m "init"
  write_valid_contract "$case_dir/repo-contract.md"
  python3 "$REPO/bin/fm-dod-registry.py" register --scope repo --repo-root "$repo_a" \
    --dod-id DOD-REPO-r1 --contract "$case_dir/repo-contract.md" --stage implementation --repo acme/repo --json >"$case_dir/repo_reg.json" \
    || fail "repo-scope register failed: $(cat "$case_dir/repo_reg.json")"
  python3 -c 'import json,sys; d=json.load(open(sys.argv[1])); assert not d["record"]["contract_path"].startswith("/"), d["record"]' "$case_dir/repo_reg.json" \
    || fail "repo-scope must store repo-relative contract_path"
  cp -R "$repo_a" "$repo_b"
  rm -rf "$repo_a"
  python3 "$REPO/bin/fm-dod-registry.py" resolve DOD-REPO-r1 --scope repo --repo-root "$repo_b" --json >"$case_dir/repo_b_ok.json" \
    || fail "clean clone B must resolve even after checkout A is removed"
  chmod 644 "$repo_b/docs/canon/.build-ledger/dod/DOD-REPO-r1.md"
  printf ' ' >> "$repo_b/docs/canon/.build-ledger/dod/DOD-REPO-r1.md"
  if python3 "$REPO/bin/fm-dod-registry.py" resolve DOD-REPO-r1 --scope repo --repo-root "$repo_b" --json >"$case_dir/repo_b_drift.json"; then
    fail "clone B must detect 1-byte drift on repo-scope contract"
  fi
  grep -q '"CONTRACT_DRIFT_UNREGISTERED"' "$case_dir/repo_b_drift.json" || fail "expected CONTRACT_DRIFT_UNREGISTERED in clone B"

  # F3: Standalone PASS with Failed mandatory criterion must NOT be recorded as PASS.
  write_stub_claude "$case_dir" "PASS" "$head_sha" "" "Failed"
  if FM_HOME="$case_dir/home" HOME="$case_dir/home" PATH="$case_dir/fakebin:$PATH" \
      python3 "$REPO/bin/fm-review-runner.py" --dod DOD-SAMPLE-r2 --target "$head_sha" --base "$base_sha" \
        --repo "$case_dir/repo" --author-families openai --round 3 >"$case_dir/bad_grade.out" 2>"$case_dir/bad_grade.err"; then
    fail "PASS with Failed mandatory criterion must fail"
  fi
  grep -q '^verdict: UNVERIFIED$' "$case_dir/bad_grade.out" || fail "expected verdict downgraded to UNVERIFIED when mandatory item Failed"

  # F4: Reused --review-dir with stale review.md must fail when second read produces no review.md.
  mkdir -p "$case_dir/stale-rev"
  cp "$pass_report" "$case_dir/stale-rev/review.md"
  cp "$pass_receipt" "$case_dir/stale-rev/session-record.jsonl"
  write_stub_claude "$case_dir" "PASS" "$head_sha" "" "Passed" "1"
  if FM_HOME="$case_dir/home" HOME="$case_dir/home" PATH="$case_dir/fakebin:$PATH" \
      python3 "$REPO/bin/fm-review-runner.py" --dod DOD-SAMPLE-r2 --target "$head_sha" --base "$base_sha" \
        --repo "$case_dir/repo" --author-families openai --review-dir "$case_dir/stale-rev" --round 4 >"$case_dir/stale.out" 2>"$case_dir/stale.err"; then
    fail "reused review-dir with no new review.md must fail instead of reusing stale PASS"
  fi

  # F5: Standalone review omitting --author-families must refuse.
  if FM_HOME="$case_dir/home" HOME="$case_dir/home" PATH="$case_dir/fakebin:$PATH" \
      python3 "$REPO/bin/fm-review-runner.py" --dod DOD-SAMPLE-r2 --target "$head_sha" --base "$base_sha" \
        --repo "$case_dir/repo" >"$case_dir/no_af.out" 2>"$case_dir/no_af.err"; then
    fail "standalone review omitting --author-families must refuse"
  fi

  # F6: Replaying a FAIL report to record-outcome --verdict PASS must be refused.
  local fail_rec_sha
  fail_rec_sha=$(shasum -a 256 "$(dirname "$fail_report")/session-record.jsonl" | awk '{print $1}')
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" record-outcome \
      --dod-id DOD-SAMPLE-r2 --verdict PASS --repo acme/sample --commit-sha "$head_sha" \
      --surface-tree-sha "$tree_sha" --reader-model claude-sonnet-5-5 --author-families openai \
      --isolated --skill-receipt-sha256 "$fail_rec_sha" --criteria-grades '{"D1":"Passed"}' \
      --report-path "$fail_report" --json >"$case_dir/replay_fail.json"; then
    fail "replaying FAIL report as PASS must be refused"
  fi
  grep -q '"CARRYOVER_UNVERIFIED_RECEIPT"' "$case_dir/replay_fail.json" || fail "expected CARRYOVER_UNVERIFIED_RECEIPT on FAIL replay"

  # F10: Nonexistent --regression-fixture-path on FAIL must be refused.
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-dod-registry.py" record-outcome \
      --dod-id DOD-SAMPLE-r2 --verdict FAIL --repo acme/sample --commit-sha "$head_sha" \
      --surface-tree-sha "$tree_sha" --reader-model claude-sonnet-5-5 --author-families openai \
      --no-isolated --skill-receipt-sha256 "$fail_rec_sha" --regression-fixture-path "/nonexistent/fake.json" \
      --json >"$case_dir/bad_fx.json"; then
    fail "nonexistent --regression-fixture-path must be refused"
  fi
  grep -q '"FILE_NOT_FOUND"' "$case_dir/bad_fx.json" || fail "expected FILE_NOT_FOUND on nonexistent fixture path"

  # F11: captain-word --override-reason with NO exact-head FAIL must refuse, while without --dod-id after exact-head FAIL STILL writes a fixture.
  if FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-review-record.py" captain-word \
      --pr https://github.com/acme/sample/pull/999 --head "$head_sha" \
      --words "no fail exists" --override-reason "invented override" >"$case_dir/cw_nofail.out" 2>&1; then
    fail "captain-word --override-reason with no exact-head FAIL review must refuse"
  fi
  local fx_before fx_after
  fx_before=$(find "$case_dir/home/data/regression-fixtures" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-review-record.py" captain-word \
    --pr https://github.com/acme/sample/pull/42 --head "$head_sha" \
    --words "override no dod" --override-reason "standalone override without dod id" >"$case_dir/cw_nodod.out" \
    || fail "captain-word --override-reason without --dod-id after exact-head FAIL failed: $(cat "$case_dir/cw_nodod.out")"
  fx_after=$(find "$case_dir/home/data/regression-fixtures" -maxdepth 1 -name '*.json' | wc -l | tr -d ' ')
  [ "$fx_after" -gt "$fx_before" ] || fail "captain-word --override-reason without --dod-id must still serialize a regression fixture"

  # F1: Editing task contract.md after standalone PASS MUST prevent PR carry-over!
  write_stub_claude "$case_dir" "PASS" "$head_sha" "" "Passed"
  FM_HOME="$case_dir/home" HOME="$case_dir/home" PATH="$case_dir/fakebin:$PATH" \
    python3 "$REPO/bin/fm-review-runner.py" --dod DOD-SAMPLE-r2 --target "$head_sha" --base "$base_sha" \
      --repo "$case_dir/repo" --author-families openai --round 5 >"$case_dir/pass5.out" 2>"$case_dir/pass5.err" \
    || fail "fresh PASS round 5 failed"
  mkdir -p "$case_dir/home/data/drift-task"
  cp "$case_dir/home/data/dod/DOD-SAMPLE-r2.md" "$case_dir/home/data/drift-task/contract.md"
  chmod 644 "$case_dir/home/data/drift-task/contract.md"
  printf '\n# drifted task contract after standalone review\n' >> "$case_dir/home/data/drift-task/contract.md"
  cat > "$case_dir/home/data/drift-task/brief.md" <<EOF
# Task
## Captain's intent
Add sample.txt greeting.
## Firstmate spec
Add sample.txt.
## Definition Of Done (task)
contract=$case_dir/home/data/drift-task/contract.md
EOF
  cat > "$case_dir/home/state/drift-task.meta" <<EOF
kind=ship
mode=direct-PR
project=$case_dir/repo
worktree=$case_dir/repo
branch=fm/sample-task
model=openai-codex/gpt-6.1-terra
pr=https://github.com/acme/sample/pull/43
dod_id=DOD-SAMPLE-r2
contract=$case_dir/home/data/drift-task/contract.md@$csha2
EOF
  FM_HOME="$case_dir/home" HOME="$case_dir/home" PATH="$case_dir/fakebin:$PATH" \
    python3 "$REPO/bin/fm-pr-auto-review.py" step drift-task >"$case_dir/drift_step.out" 2>"$case_dir/drift_step.err" || true
  FM_HOME="$case_dir/home" python3 "$REPO/bin/fm-pr-auto-review.py" events drift-task >"$case_dir/drift_events.out"
  if grep -q "carried PASS from dod-registry" "$case_dir/drift_events.out"; then
    fail "PR lane MUST NOT carry over PASS when task contract.md drifted from pin"
  fi

  rm -rf "$case_dir"
  echo "PASS: fm-dod-registry + standalone runner + carryover + fixture flywheel"
}

run_case
