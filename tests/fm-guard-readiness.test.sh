#!/usr/bin/env bash
# Tests for bin/fm-guard-readiness.py: Strict-tier pre-review guard readiness
# validation (structured scope, registry trigger, hashes, timing, pre-code
# different-family check, strict JSON criteria/decision-point trace, fail-closed
# handling, inputs_sha256, and sensitivity controls).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

GATE="$ROOT/bin/fm-guard-readiness.py"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-guard-readiness-tests)

rgit() {
  local repo=$1; shift
  git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

sha256_of() {
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

set_mtime() {
  python3 -c 'import os,sys; t=int(sys.argv[2]); os.utime(sys.argv[1], (t, t))' "$1" "$2"
}

expect_code() {
  local want=$1 got=$2 label=$3
  if [ "$got" -ne "$want" ]; then
    fail "$label: expected exit $want, got $got"
  fi
}

expect_ok() {
  local json=$1 want_scope=$2 label=$3
  # shellcheck disable=SC2016 # jq expression
  "$JQ_BIN" -e --argjson sc "$want_scope" '.schema == "fm-guard-readiness-result.v1" and .ok == true and .in_scope == $sc' <<<"$json" >/dev/null \
    || fail "$label: expected ok=true in_scope=$want_scope, got: $json"
}

rehash_plan() {
  local sha_mtime=${1:-1700000500} check_mtime=${2:-1700000600} jq_extra=${3:-} ps
  ps=$(sha256_of "$REC/case-plan.json")
  printf '%s  case-plan.json\n' "$ps" > "$REC/case-plan.sha256"
  sed -i.bak "s/^Plan-SHA256:.*/Plan-SHA256: $ps/" "$REC/pre-code-check.md"
  set_mtime "$REC/case-plan.sha256" "$sha_mtime"
  set_mtime "$REC/pre-code-check.md" "$check_mtime"
  # shellcheck disable=SC2016 # jq expression
  "$JQ_BIN" --arg p "$ps" ".plan_sha256 = \$p${jq_extra}" "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
}

expect_refused() {
  local json=$1 needle=$2 label=$3
  "$JQ_BIN" -e '.schema == "fm-guard-readiness-result.v1" and .ok == false' <<<"$json" >/dev/null \
    || fail "$label: expected ok=false, got: $json"
  if [ -n "$needle" ]; then
    printf '%s' "$json" | grep -qF "$needle" \
      || fail "$label: expected reason containing '$needle', got: $json"
  fi
}

make_ready_fixture() {
  local name=$1 scope_val=${2-strict}
  CASE_DIR="$TMP_ROOT/$name"
  REPO="$CASE_DIR/repo"
  REC="$CASE_DIR/record"
  CFG="$CASE_DIR/guard-design-skill.md"
  SCOPE_ARG="$scope_val"
  mkdir -p "$REPO/bin" "$REPO/docs/guards" "$REC"
  rgit "$REPO" init -q -b main
  printf '# baseline\n' > "$REPO/README.md"
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[]}
JSON
  rgit "$REPO" add README.md docs/guards/registry.json
  GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' \
    rgit "$REPO" commit -q -m 'base commit'
  BASE=$(rgit "$REPO" rev-parse HEAD)

  printf '# guard-design fixture skill\n' > "$CFG"
  CFG_SHA=$(sha256_of "$CFG")

  cat > "$REC/design.md" <<'MD'
# Demo guard design
Harm: irreversible data loss if bypassed.
MD
  cat > "$REC/case-plan.json" <<'JSON'
{
  "schema": "fm-case-plan.v1",
  "callers": ["bin/demo.py"], "routes": ["demo CLI"], "states": ["absent input"],
  "contract_criteria": [
    {"id": "C1", "description": "check_a rejects false"},
    {"id": "C2", "description": "check_b enforces strict bound"}
  ],
  "required_cases": [
    {"id": "R1", "source": "C1", "description": "check_a empty vs non-empty"},
    {"id": "R2", "source": "C2", "description": "check_b negative vs positive"}
  ],
  "decision_points": [
    {"id": "D1", "location": "bin/demo.py::check_a", "branch": "Rejects empty input"},
    {"id": "D2", "location": "bin/demo.py::check_b", "branch": "Rejects negative value"}
  ]
}
JSON
  PLAN_SHA=$(sha256_of "$REC/case-plan.json")
  DESIGN_SHA=$(sha256_of "$REC/design.md")
  printf '%s  case-plan.json\n' "$PLAN_SHA" > "$REC/case-plan.sha256"
  cat > "$REC/pre-code-check.md" <<MD
Model: openai-codex/gpt-6.1-terra
Verdict: PASS
Plan-SHA256: $PLAN_SHA
Design-SHA256: $DESIGN_SHA

Independent pre-code check passed.
MD
  set_mtime "$REC/case-plan.json" 1700000500
  set_mtime "$REC/case-plan.sha256" 1700000500
  set_mtime "$REC/design.md" 1700000500
  set_mtime "$REC/pre-code-check.md" 1700000600

  cat > "$REPO/bin/demo.py" <<'PY'
def check_a(x):
    return bool(x) and x != "bad"

def check_b(n):
    return isinstance(n, int) and n > 0
PY
  rgit "$REPO" add bin/demo.py
  GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' \
    rgit "$REPO" commit -q -m 'implement demo guard'
  HEAD=$(rgit "$REPO" rev-parse HEAD)

  cat > "$REC/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1",
  "tier": "strict",
  "base_sha": "$BASE",
  "head_sha": "$HEAD",
  "plan_sha256": "$PLAN_SHA",
  "config_sha256": "$CFG_SHA",
  "harm_record": "design.md:2",
  "author_models": ["claude-opus-5-5"],
  "late_plan": false,
  "late_reason": "",
  "pre_code_probe": {
    "command": "python3 bin/demo.py",
    "observed": "demo probe succeeded"
  },
  "criteria_trace": [
    {
      "id": "C1",
      "plan_row": "R1",
      "test_command": "bash tests/demo.test.sh test_a",
      "observed": "ok - empty rejected",
      "result": "pass"
    },
    {
      "id": "C2",
      "plan_row": "R2",
      "test_command": "bash tests/demo.test.sh test_b",
      "observed": "ok - negative rejected",
      "result": "pass"
    }
  ],
  "decision_point_faults": [
    {
      "decision_id": "D1",
      "location": "bin/demo.py::check_a",
      "branch": "Empty input refusal",
      "fault_kind": "absent",
      "test_command": "bash tests/demo.test.sh test_a_fault",
      "observed": "refused absent input",
      "result": "pass",
      "control_command": "bash tests/demo.test.sh test_a_ctrl",
      "control_observed": "bypassed assertion failed"
    },
    {
      "decision_id": "D2",
      "location": "bin/demo.py::check_b",
      "branch": "Negative count refusal",
      "fault_kind": "malformed",
      "test_command": "bash tests/demo.test.sh test_b_fault",
      "observed": "refused negative value",
      "result": "pass",
      "control_command": "bash tests/demo.test.sh test_b_ctrl",
      "control_observed": "bypassed assertion failed"
    }
  ]
}
JSON
}

run_gate() {
  local extra=("$@")
  local args=(python3 "$GATE" check --json --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --config-file "$CFG")
  if [ -n "${SCOPE_ARG:-}" ]; then
    args+=(--scope "$SCOPE_ARG")
  fi
  "${args[@]}" "${extra[@]}"
}

PWD_HOME_SHIM="$TMP_ROOT/pwd-home-shim.py"
cat > "$PWD_HOME_SHIM" <<'PY'
import os, pwd, runpy, sys
from pathlib import Path
from types import SimpleNamespace

home = Path(os.environ["FM_TEST_FAKE_PWD_HOME"])
pwd.getpwuid = lambda uid: SimpleNamespace(pw_dir=str(home))
# Model a private filesystem rooted at the fixture. Its host temp directory
# can be world-writable. Keep real ownership/mode checks from the fixture down.
outside = set(Path(__file__).resolve().parent.parents)
lstat = os.lstat
def fixture_lstat(path, **kwargs):
    if isinstance(path, str) and Path(path) in outside:
        return lstat("/")
    return lstat(path, **kwargs)
os.lstat = fixture_lstat
gate = sys.argv[1]
sys.argv = [gate] + sys.argv[2:]
runpy.run_path(gate, run_name="__main__")
PY

# Test-side substitution of the OS account home: the product reads pwd, never
# FM_TEST_FAKE_PWD_HOME or $HOME, for its design-closure receipt path.
run_gate_home() {
  local home=$1; shift
  local args=(check --json --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --config-file "$CFG")
  if [ -n "${SCOPE_ARG:-}" ]; then
    args+=(--scope "$SCOPE_ARG")
  fi
  FM_TEST_FAKE_PWD_HOME="$home" python3 "$PWD_HOME_SHIM" "$GATE" "${args[@]}" "$@"
}

make_closure_fixture() {
  local name=$1 design_sha
  # The repo, record and plan are constant; isolate only the operator homes.
  FAKE_HOME="$CASE_DIR/$name"
  mkdir -p "$FAKE_HOME"
  chmod 700 "$FAKE_HOME"
  design_sha=$(sha256_of "$REC/design.md")
  cat > "$REC/pre-code-check.md" <<MD
Round: 1/2
Model: openai-codex/gpt-6.1-terra
Verdict: FAIL
Plan-SHA256: $PLAN_SHA

First design review failed: unresolved enforcement boundary.

Round: 2/2
Model: openai-codex/gpt-6.1-terra
Verdict: FAIL
Plan-SHA256: $PLAN_SHA

Second design review failed: same unresolved boundary.

Round: 3/3
Model: openai-codex/gpt-6.1-terra
Verdict: PASS
Plan-SHA256: $PLAN_SHA
Design-SHA256: $design_sha

Owner-authorized targeted closure review passed.
MD
  set_mtime "$REC/pre-code-check.md" 1700000600
}

write_closure_receipt() {
  local home=$1 approval=${2-operator-approved-2026-12-12} dir review_sha rec_real plan_sha design_sha
  review_sha=$(sha256_of "$REC/pre-code-check.md")
  rec_real=$(cd -P "$REC" && pwd -P)
  plan_sha=$(awk '{print $1}' "$REC/case-plan.sha256")
  design_sha=$(sha256_of "$REC/design.md")
  dir="$home/.config/firstmate/design-closures"
  mkdir -p "$dir"
  chmod 700 "$home/.config" "$home/.config/firstmate" "$dir"
  # shellcheck disable=SC2016 # jq variables, not shell expansions.
  "$JQ_BIN" -n --arg sx fm-design-closure.v1 --arg rec "$rec_real" --arg rev "$review_sha" \
    --arg plan "$plan_sha" --arg design "$design_sha" --arg appr "$approval" \
    '{schema:$sx,record_dir:$rec,review_sha256:$rev,plan_sha256:$plan,design_sha256:$design,approval_reference:$appr}' \
    > "$dir/$review_sha.json"
  printf '%s\n' "$dir/$review_sha.json"
}

alter_receipt() {
  local path=$1 filter=$2
  "$JQ_BIN" "$filter" "$path" > "$path.tmp" && mv "$path.tmp" "$path"
}

test_valid_strict_fixture_passes_and_emits_inputs_sha() {
  local out rc
  make_ready_fixture valid-strict
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "valid Strict fixture must pass: $out"
  expect_ok "$out" true "valid Strict fixture"
  "$JQ_BIN" -e '(.inputs_sha256 | length) == 64 and (.plan_sha256 | length) == 64 and (.input_digests.case_plan_sha | contains(":")) and (.input_digests.pre_code_check | contains(":"))' <<<"$out" >/dev/null \
    || fail "expected inputs_sha256, plan_sha256, and mtime_ns markers, got: $out"

  # Text output mode also succeeds cleanly
  rc=0
  out=$(python3 "$GATE" check --auto --record-dir "$REC" --repo-dir "$REPO" --base "$BASE" --head "$HEAD" --scope "$SCOPE_ARG" --config-file "$CFG") || rc=$?
  expect_code 0 "$rc" "valid Strict text mode"
  assert_equals "guard-readiness: ready" "$out" "text mode output"
  pass "valid Strict fixture passes in JSON and text modes with mtime_ns digests"
}

test_scope_conflicts_and_invalid_tokens_refuse() {
  local out rc
  # R4: unrecognized scope token refuses
  make_ready_fixture r4-bogus bogus
  rm -f "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "unrecognized scope token must refuse"
  expect_refused "$out" "unrecognized value" "r4 bogus"

  # R4: standard scope conflicts with irreversible registry diff
  make_ready_fixture r4-std-vs-reg standard
  rm -f "$REC/readiness.json"
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"new-guard","tier":"B","harm":"irreversible"}]}
JSON
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' \
    rgit "$REPO" commit -q -m 'add irreversible guard'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "standard vs irreversible registry diff must refuse"
  expect_refused "$out" "conflicting scope" "r4 standard vs registry"

  # Duplicate guard IDs in registry.json refuse fail-closed
  make_ready_fixture r4-dup-reg ''
  rm -f "$REC/readiness.json"
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"dup","tier":"B","harm":"irreversible"},{"id":"dup","tier":"C","harm":"reversible"}]}
JSON
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' \
    rgit "$REPO" commit -q -m 'duplicate guard id'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "duplicate guard id in registry.json must refuse"
  expect_refused "$out" "duplicate guard id" "r4 dup reg"

  # Order-independent validation: missing harm AFTER a valid Strict guard still refuses fail-closed
  make_ready_fixture r4-missing-harm-order ''
  rm -f "$REC/readiness.json"
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"g-valid-first","tier":"B","harm":"irreversible"},{"id":"g-missing-harm","tier":"B"}]}
JSON
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' \
    rgit "$REPO" commit -q -m 'valid strict guard followed by missing harm'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "missing harm after valid Strict guard must refuse fail-closed"
  expect_refused "$out" "missing or invalid harm" "r4 order-independent registry"

  # Cross-home --require-scope without scope or readiness refuses; case-insensitive STANDARD passes
  make_ready_fixture r4-cross-home ''
  rm -f "$REC/readiness.json"
  rc=0; out=$(run_gate --auto --require-scope) || rc=$?
  expect_code 1 "$rc" "cross-home --require-scope without scope or readiness must refuse"
  expect_refused "$out" "cross-home landing requires" "r4 cross-home missing"
  SCOPE_ARG="STANDARD"
  rc=0; out=$(run_gate --auto --require-scope) || rc=$?
  expect_code 0 "$rc" "cross-home --require-scope with case-insensitive STANDARD must pass: $out"
  expect_ok "$out" false "r4 cross-home standard"
  pass "R4 structured scope conflicts, invalid tokens, order-independent registry validation, and cross-home provenance hold"
}

test_hash_missing_symlink_and_config_digest_refuse() {
  local out rc
  # R5: modified case-plan.json
  make_ready_fixture r5-plan-drift
  printf '\n' >> "$REC/case-plan.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "modified case-plan.json must refuse"
  expect_refused "$out" "does not match" "r5 plan drift"

  # R5: missing case-plan.sha256
  make_ready_fixture r5-missing-sha
  rm -f "$REC/case-plan.sha256"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "missing case-plan.sha256 must refuse"
  expect_refused "$out" "case-plan.sha256" "r5 missing sha"

  # R5: symlinked readiness.json
  make_ready_fixture r5-symlink
  mv "$REC/readiness.json" "$CASE_DIR/real-readiness.json"
  ln -s "$CASE_DIR/real-readiness.json" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "symlinked readiness.json must refuse"
  expect_refused "$out" "readiness.json unavailable" "r5 symlink"

  # R5: mismatched config_sha256
  make_ready_fixture r5-cfg-drift
  printf '\nextra config rule\n' >> "$CFG"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "config digest mismatch must refuse"
  expect_refused "$out" "config_sha256 does not match" "r5 cfg mismatch"

  # R5: unreadable explicit config file
  make_ready_fixture r5-cfg-missing
  rm -f "$CFG"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "missing explicit config file must refuse"
  expect_refused "$out" "effective config file unavailable" "r5 cfg missing"
  pass "R5 hash mismatch, missing files, symlinks, and config digest mismatches all refuse"
}

test_timing_late_plan_rebase_and_unrelated_base_commit() {
  local out rc ps
  # R6(a): late case-plan.sha256 with late_plan=false refuses
  make_ready_fixture r6-late-refuse
  set_mtime "$REC/case-plan.sha256" 1700002000
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "late case-plan.sha256 without late_plan=true must refuse"
  expect_refused "$out" "after earliest commit author time" "r6a"

  # R6(b): late_plan=true without late_plan_disclosed in case-plan.json refuses
  "$JQ_BIN" '.late_plan = true | .late_reason = "retroactive fix"' "$REC/readiness.json" > "$REC/r.tmp"
  mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "late_plan=true without case-plan.json disclosure must refuse"
  expect_refused "$out" "late_plan_disclosed: true" "r6b"

  # R6(c): late_plan=true + late_reason + late_plan_disclosed: true passes
  "$JQ_BIN" '.late_plan_disclosed = true' "$REC/case-plan.json" > "$REC/p.tmp" && mv "$REC/p.tmp" "$REC/case-plan.json"
  rehash_plan 1700002000 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "late_plan=true with reason and JSON disclosure must pass: $out"
  expect_ok "$out" true "r6c"

  # R6(f): late pre-code-check.md passes only under the full late_plan disclosure
  set_mtime "$REC/pre-code-check.md" 1700002000
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "late pre-code-check.md with full late_plan disclosure must pass: $out"
  expect_ok "$out" true "r6f disclosed"
  "$JQ_BIN" '.late_plan = false' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  set_mtime "$REC/case-plan.sha256" 1700000500
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "late pre-code-check.md with late_plan=false must refuse"
  expect_refused "$out" "pre-code-check.md mtime" "r6f"

  # R6(d) & R6(e): unrelated earlier commit on base does NOT cause false-late refusal; rebase preserves author date
  make_ready_fixture r6-rebase-and-base
  rgit "$REPO" checkout -q -b base-move "$BASE"
  printf 'unrelated base change\n' >> "$REPO/README.md"
  rgit "$REPO" add README.md
  GIT_AUTHOR_DATE='1600000000 +0000' GIT_COMMITTER_DATE='1600000000 +0000' \
    rgit "$REPO" commit -q -m 'unrelated old base commit'
  local new_base
  new_base=$(rgit "$REPO" rev-parse HEAD)
  rgit "$REPO" checkout -q main
  rgit "$REPO" rebase -q "$new_base"
  BASE="$new_base"
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  # shellcheck disable=SC2016 # jq expression
  "$JQ_BIN" --arg b "$BASE" --arg h "$HEAD" '.base_sha = $b | .head_sha = $h' "$REC/readiness.json" > "$REC/r.tmp"
  mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "rebased branch with unrelated older base commit must pass: $out"
  expect_ok "$out" true "r6de"
  pass "R6 timing, late-plan JSON disclosure, disclosed late pre-code-check, rebase, and unrelated base commit hold"
}

test_pre_code_check_family_verdict_digests_and_authors() {
  local out rc
  # R7(a): same family refuses
  make_ready_fixture r7-same-fam
  sed -i.bak 's/^Model:.*/Model: claude-sonnet-5-5/' "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "same-family pre-code check must refuse"
  expect_refused "$out" "outside all known author families" "r7a"

  # R7(b): unknown reviewer model refuses
  make_ready_fixture r7-unknown-rev
  sed -i.bak 's/^Model:.*/Model: mystery-llm-9000/' "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "unknown reviewer model must refuse"
  expect_refused "$out" "unknown model family" "r7b"

  # R7(c): Verdict: FAIL refuses
  make_ready_fixture r7-fail-verdict
  sed -i.bak 's/^Verdict:.*/Verdict: FAIL/' "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "Verdict: FAIL must refuse"
  expect_refused "$out" "invalid or conflicting Verdict" "r7c"

  # R7(d): duplicate conflicting Verdict refuses
  make_ready_fixture r7-dup-verdict
  python3 - "$REC/pre-code-check.md" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read().replace("Verdict: PASS", "Verdict: PASS\nVerdict: FAIL")
open(p, "w").write(t)
PY
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "conflicting Verdict headers must refuse"
  expect_refused "$out" "invalid or conflicting Verdict" "r7d"

  # R7(d2): fenced header block at top + unfenced Verdict: FAIL later MUST refuse (Review 5 P1)
  make_ready_fixture r7-fenced-header
  python3 - "$REC/pre-code-check.md" <<'PY'
import sys
p = sys.argv[1]
orig = open(p).read()
body = "```markdown\n" + orig + "\n```\n\nActual review:\nVerdict: FAIL\n"
open(p, "w").write(body)
PY
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "fenced header example + later unfenced Verdict: FAIL must refuse"
  expect_refused "$out" "missing Model: header" "r7d2"

  # R7(d3): any unfenced standalone conflicting Verdict: line in the body refuses (strict attestation rule);
  # inline prose mention (`Verdict: FAIL` inside a sentence) passes cleanly.
  make_ready_fixture r7-later-unfenced-fail
  printf '\nSummary:\nVerdict: FAIL\n' >> "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "later standalone Verdict: FAIL must refuse"
  expect_refused "$out" "invalid or conflicting Verdict" "r7d3"

  make_ready_fixture r7-inline-prose-mention
  # shellcheck disable=SC2016 # Backticks are literal Markdown.
  printf '\nNote: a blocking finding would have returned `Verdict: FAIL` instead.\n' >> "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "inline prose mention of Verdict: FAIL after valid headers must pass: $out"

  # R7(d4): Verdict: FAIL after a nested-list fence, under a list heading, or indented ALL refuse (strict attestation rule)
  make_ready_fixture r7-nested-list-and-fence-fail
  python3 - "$REC/pre-code-check.md" <<'PY'
import sys
p = sys.argv[1]
with open(p, "a") as f:
    f.write("\n- Outer\n  - Inner\n    ```\n    example\n    ```\nVerdict: FAIL\n")
PY
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "nested list fence followed by Verdict: FAIL must refuse"
  expect_refused "$out" "invalid or conflicting Verdict" "r7d4"

  make_ready_fixture r7-list-heading-and-indented-fail
  printf '\n- Analysis:\n  ## Findings\n    Verdict: FAIL\n' >> "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "list-heading indented Verdict: FAIL must refuse"
  expect_refused "$out" "invalid or conflicting Verdict" "r7d5"

  # R7(d5b): a Verdict: FAIL inside a list-marker fence still refuses (no fence exemption)
  make_ready_fixture r7-list-fence-fail
  # shellcheck disable=SC2016 # Backticks are literal Markdown.
  printf '\n- Example:\n  ```text\n  Verdict: FAIL\n  ```\n' >> "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600; rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "list-marker fence followed by Verdict: FAIL must refuse"
  expect_refused "$out" "invalid or conflicting Verdict" "r7d5b"

  # R7(d6): missing Verdict: header cannot be supplied by body Verdict: PASS
  make_ready_fixture r7-body-only-verdict
  python3 - "$REC/pre-code-check.md" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read().replace("Verdict: PASS\n", "")
open(p, "w").write(t + "\nExample:\nVerdict: PASS\n")
PY
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "body-only Verdict: PASS must not satisfy missing Verdict: header"
  expect_refused "$out" "missing Verdict: header" "r7d6"

  # R7(d7): leading ATX heading + indented continuation header line passes; all-4-space indented header refuses
  make_ready_fixture r7-heading-and-cont-header
  python3 - "$REC/pre-code-check.md" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read().replace("Verdict: PASS", "    Verdict: PASS", 1)
open(p, "w").write("# Independent pre-code review\n\n" + t + "\nAll checks passed.\n")
PY
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "leading ATX heading with indented continuation header must pass: $out"

  make_ready_fixture r7-all-indented-header
  python3 - "$REC/pre-code-check.md" <<'PY'
import sys
p = sys.argv[1]
lines = open(p).read().splitlines()
open(p, "w").write("\n".join("    " + l if l.strip() else l for l in lines) + "\n")
PY
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "4-space indented code-block header must refuse"
  expect_refused "$out" "missing Model: header" "r7d9"

  # R7(e): stale Design-SHA256 refuses
  make_ready_fixture r7-stale-design
  printf '\nmore design detail\n' >> "$REC/design.md"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "stale Design-SHA256 must refuse"
  expect_refused "$out" "Design-SHA256" "r7e"

  # R7(f): omitted derived author family refuses
  make_ready_fixture r7-derived-omit
  rc=0; out=$(run_gate --auto --derived-author-families "claude,openai") || rc=$?
  expect_code 1 "$rc" "omitted derived author family must refuse"
  expect_refused "$out" "omits derived author family" "r7f"

  # R7(g) & R7(i): unknown author requires 2 distinct known reviewer families
  make_ready_fixture r7-unknown-author
  "$JQ_BIN" '.author_models = ["mystery-author-1"]' "$REC/readiness.json" > "$REC/r.tmp"
  mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "unknown author with 1 reviewer must refuse"
  expect_refused "$out" "at least two distinct known" "r7g"

  python3 - "$REC/pre-code-check.md" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read().replace("Model: openai-codex/gpt-6.1-terra", "Model: openai-codex/gpt-6.1-terra\nModel: google/gemini-4-neon")
open(p, "w").write(t)
PY
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "unknown author with 2 distinct known reviewer families must pass: $out"
  expect_ok "$out" true "r7i"

  # R7(h): PASS WITH NOTES passes
  make_ready_fixture r7-pass-notes
  sed -i.bak 's/^Verdict:.*/Verdict: PASS WITH NOTES/' "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "Verdict: PASS WITH NOTES must pass: $out"
  expect_ok "$out" true "r7h"
  pass "R7 pre-code check family, verdict, plan+design digests, derived authors, and unknown-author rule hold"
}

test_criteria_trace_reconciliation() {
  local out rc
  make_ready_fixture r8-empty
  "$JQ_BIN" '.criteria_trace = []' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "empty criteria_trace must refuse"
  expect_refused "$out" "criteria_trace must be a non-empty list" "r8a"

  make_ready_fixture r8-fail-res
  "$JQ_BIN" '.criteria_trace[0].result = "fail"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "result=fail must refuse"
  expect_refused "$out" "must be 'pass'" "r8b"

  make_ready_fixture r8-omit-c2
  "$JQ_BIN" '.criteria_trace = [.criteria_trace[0]]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "omitted C2 and R2 must refuse"
  expect_refused "$out" "omits declared contract criteria: C2" "r8c"
  expect_refused "$out" "omits declared required case rows: R2" "r8d"

  make_ready_fixture r8-undeclared-row
  "$JQ_BIN" '.criteria_trace[1].plan_row = "R99"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "undeclared plan_row must refuse"
  expect_refused "$out" "undeclared plan_row 'R99'" "r8e"

  make_ready_fixture r8-dup
  "$JQ_BIN" '.criteria_trace += [.criteria_trace[0]]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "duplicate pair must refuse"
  expect_refused "$out" "duplicate (id, plan_row)" "r8f"

  # Malformed contract_criteria entry in case-plan.json refuses cleanly
  make_ready_fixture r8-bad-json-id
  "$JQ_BIN" '.contract_criteria += [{"id": "bad id", "description": "invalid"}]' "$REC/case-plan.json" > "$REC/p.tmp" && mv "$REC/p.tmp" "$REC/case-plan.json"
  rehash_plan
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "malformed JSON criterion id must refuse"
  expect_refused "$out" "has invalid id" "r8 bad id"

  # R8(g): callers, routes, and states must each be a non-empty list (missing or empty refuses)
  local k f n=0
  for k in callers routes states; do for f in "del(.$k)" ".$k = []" ".$k = [\"\"]" ".$k = [\" \"]" ".$k = [true]" ".$k = [123]" ".$k = [{}]"; do
    n=$((n + 1)); make_ready_fixture "r8-inv-$n"
    "$JQ_BIN" "$f" "$REC/case-plan.json" > "$REC/p.tmp" && mv "$REC/p.tmp" "$REC/case-plan.json"
    rehash_plan; rc=0; out=$(run_gate --auto) || rc=$?
    expect_code 1 "$rc" "case-plan.json $f must refuse"
    expect_refused "$out" "case-plan.json $k must be a non-empty list" "r8g $f"
  done; done
  pass "R8 full JSON contract criteria and required-case inventory reconciliation holds"
}

test_decision_point_fault_reconciliation_and_symbol_check() {
  local out rc
  make_ready_fixture r9-empty
  "$JQ_BIN" '.decision_point_faults = []' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "empty decision_point_faults must refuse"

  make_ready_fixture r9-bad-kind
  "$JQ_BIN" '.decision_point_faults[0].fault_kind = "typo"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "invalid fault_kind must refuse"
  expect_refused "$out" "fault_kind" "r9b"

  make_ready_fixture r9-no-ctrl
  "$JQ_BIN" '.decision_point_faults[0].control_command = ""' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "missing control_command must refuse"
  expect_refused "$out" "control_command" "r9c"

  make_ready_fixture r9-omit-d2
  "$JQ_BIN" '.decision_point_faults = [.decision_point_faults[0]]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "omitted sibling decision_id must refuse"
  expect_refused "$out" "omits declared decision points: D2" "r9d"

  make_ready_fixture r9-fail-result
  "$JQ_BIN" '.decision_point_faults[0].result = "fail"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "failed decision_point_faults result must refuse"
  expect_refused "$out" "must be 'pass'" "r9-fail-res"

  make_ready_fixture r9-missing-result
  "$JQ_BIN" 'del(.decision_point_faults[0].result)' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "missing decision_point_faults result must refuse"
  expect_refused "$out" "must be 'pass'" "r9-miss-res"

  make_ready_fixture r9-missing-branch
  "$JQ_BIN" 'del(.decision_point_faults[0].branch)' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "missing decision_point_faults branch must refuse"
  expect_refused "$out" "decision_point_faults[0].branch must be a non-empty string" "r9-miss-branch"

  make_ready_fixture r9-undeclared
  "$JQ_BIN" '.decision_point_faults += [{"decision_id":"D99","location":"bin/demo.py::check_a","branch":"extra","fault_kind":"absent","test_command":"t","observed":"o","result":"pass","control_command":"c","control_observed":"co"}]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "undeclared decision_id must refuse"
  expect_refused "$out" "undeclared decision_id 'D99'" "r9e"

  make_ready_fixture r9-loc-mismatch
  "$JQ_BIN" '.decision_point_faults[0].location = "bin/demo.py::check_b"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "mismatched location must refuse"
  expect_refused "$out" "does not match declared" "r9f"

  make_ready_fixture r9-bad-sym
  "$JQ_BIN" '.decision_points[0].location = "bin/demo.py::ghost_fn"' "$REC/case-plan.json" > "$REC/p.tmp" && mv "$REC/p.tmp" "$REC/case-plan.json"
  rehash_plan 1700000500 1700000600 ' | .decision_point_faults[0].location = "bin/demo.py::ghost_fn"'
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "missing symbol in head blob must refuse"
  expect_refused "$out" "symbol 'ghost_fn' not found" "r9g"
  pass "R9 decision-point branch fault reconciliation and head blob symbol verification hold"
}

test_git_and_json_failures_fail_closed() {
  local out rc
  make_ready_fixture r10-unreachable
  rc=0; out=$(python3 "$GATE" check --auto --json --record-dir "$REC" --repo-dir "$REPO" \
    --base "$BASE" --head "0000000000000000000000000000000000000000" --scope strict --config-file "$CFG") || rc=$?
  expect_code 1 "$rc" "unreachable head must refuse"
  expect_refused "$out" "not reachable" "r10 unreachable"

  make_ready_fixture r10-empty-range
  HEAD="$BASE"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "empty commit range must refuse"
  expect_refused "$out" "is empty" "r10 empty range"

  make_ready_fixture r10-bad-json
  printf '{not valid json\n' > "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "malformed JSON must refuse"
  expect_refused "$out" "unavailable or invalid" "r10 bad json"

  # R10(d): duplicate JSON keys in case-plan.json (rehashed) refuse (strict RFC 8259 JSON)
  make_ready_fixture r10-dup-json-keys
  cat > "$REC/case-plan.json" <<'JSON'
{
  "schema": "fm-case-plan.v1",
  "contract_criteria": [{"id": "C1"}, {"id": "C2"}, {"id": "C3"}],
  "contract_criteria": [{"id": "C1"}, {"id": "C2"}],
  "required_cases": [{"id": "R1", "source": "C1"}, {"id": "R2", "source": "C2"}],
  "decision_points": [
    {"id": "D1", "location": "bin/demo.py::check_a", "branch": "empty"},
    {"id": "D2", "location": "bin/demo.py::check_b", "branch": "negative"}
  ]
}
JSON
  rehash_plan
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "duplicate JSON keys in case-plan.json must refuse"
  expect_refused "$out" "duplicate JSON object key" "r10 dup keys"

  # R10(e): bare NaN in case-plan.json (rehashed) refuses (strict RFC 8259 JSON)
  make_ready_fixture r10-nan-json
  cat > "$REC/case-plan.json" <<'JSON'
{
  "schema": "fm-case-plan.v1",
  "score": NaN,
  "contract_criteria": [{"id": "C1"}, {"id": "C2"}],
  "required_cases": [{"id": "R1", "source": "C1"}, {"id": "R2", "source": "C2"}],
  "decision_points": [
    {"id": "D1", "location": "bin/demo.py::check_a", "branch": "empty"},
    {"id": "D2", "location": "bin/demo.py::check_b", "branch": "negative"}
  ]
}
JSON
  rehash_plan
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "non-standard NaN constant in case-plan.json must refuse"
  expect_refused "$out" "non-standard JSON constant" "r10 nan"

  if [ "$(id -u)" -ne 0 ]; then
    make_ready_fixture r10-chmod000
    chmod 000 "$REC/readiness.json"
    rc=0; out=$(run_gate --auto) || rc=$?
    chmod 600 "$REC/readiness.json"
    expect_code 1 "$rc" "chmod 000 readiness.json must refuse"
    expect_refused "$out" "unavailable or invalid" "r10 chmod000"
  fi
  pass "R10 unreachable git commits, empty strict range, malformed/strict JSON, and unreadable readiness fail closed"
}

test_scope_normalization_and_unknown_schema_fail_closed() {
  local out rc
  make_ready_fixture r12-case "  STRICT  "
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "case-insensitive trimmed STRICT scope must pass: $out"
  expect_ok "$out" true "r12 case"

  "$JQ_BIN" '.schema = "fm-guard-readiness.v2"' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "unknown schema version must refuse"
  expect_refused "$out" "must be 'fm-guard-readiness.v1'" "r12 schema"
  pass "R12 scope normalization enforces and unknown schema fails closed"
}

registry_case() {
  local name=$1 base_reg=$2 head_reg=$3
  make_ready_fixture "$name" ''
  rm -f "$REC/readiness.json"
  printf '%s\n' "$base_reg" > "$REPO/docs/guards/registry.json"
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001050 +0000' GIT_COMMITTER_DATE='1700001050 +0000' rgit "$REPO" commit -q --allow-empty -m 'seed base registry'
  BASE=$(rgit "$REPO" rev-parse HEAD)
  if [ -n "$head_reg" ]; then
    printf '%s\n' "$head_reg" > "$REPO/docs/guards/registry.json"
    rgit "$REPO" add docs/guards/registry.json
  else
    rgit "$REPO" rm -q docs/guards/registry.json
  fi
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' rgit "$REPO" commit -q -m 'change registry'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
}

test_registry_strict_diff_triggers_automatically() {
  local out rc
  # R16(a): unmarked task adding an irreversible guard to docs/guards/registry.json triggers Strict automatically
  make_ready_fixture r16-unmarked ''
  rm -f "$REC/readiness.json"
  cat > "$REPO/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"auto-strict","tier":"B","harm":"irreversible"}]}
JSON
  rgit "$REPO" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' \
    rgit "$REPO" commit -q -m 'add irreversible guard'
  HEAD=$(rgit "$REPO" rev-parse HEAD)
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "unmarked irreversible guard diff must trigger Strict and refuse"
  expect_refused "$out" "readiness.json unavailable" "r16a"

  # R16(b): exempt-p12 opts out immediately BEFORE reading any readiness file (zero watch keys, zero delay)
  SCOPE_ARG="exempt-p12"
  rm -f "$REC/case-plan.json"
  mkfifo "$REC/case-plan.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  rm -f "$REC/case-plan.json"
  expect_code 0 "$rc" "exempt-p12 must opt out immediately without reading case-plan.json: $out"
  expect_ok "$out" false "r16b"
  "$JQ_BIN" -e '.input_digests == {}' <<<"$out" >/dev/null || fail "exempt-p12 should watch 0 readiness files: $out"
  # Also prove snapshot_input is called 0 times for exempt-p12 via direct Python probe
  python3 - "$GATE" "$REC" "$REPO" "$BASE" "$HEAD" "$CFG" <<'PY' || fail "exempt-p12 must perform 0 readiness file reads"
import argparse, importlib.util, sys
spec = importlib.util.spec_from_file_location("fm_gr", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
calls = []
orig = mod.snapshot_input
def spy(*a, **kw):
    calls.append(a)
    return orig(*a, **kw)
mod.snapshot_input = spy
args = argparse.Namespace(record_dir=sys.argv[2], repo_dir=sys.argv[3], base=sys.argv[4], head=sys.argv[5],
                          scope="exempt-p12", require_scope=False, config_file=sys.argv[6],
                          derived_author_families="", auto=True, json=True)
res = mod.run_check(args)
if not (res["ok"] is True and res["in_scope"] is False and res["input_digests"] == {}):
    raise SystemExit(f"unexpected exempt-p12 result: {res}")
if calls:
    raise SystemExit(f"expected 0 snapshot_input calls on exempt-p12, got {calls}")
PY

  # R16(f): unparseable base registry (duplicate keys) + valid head registry deleting a Strict guard MUST fail closed (Review 6 P2)
  registry_case r16-bad-base-registry '{"schema_version":1,"guards":[{"id":"base-strict","tier":"A","harm":"irreversible","note":"a","note":"b"}]}' '{"schema_version":1,"guards":[]}'
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "unparseable base registry must fail closed even when head registry is valid"
  expect_refused "$out" "base docs/guards/registry.json at merge-base could not be parsed" "r16f"

  # R16(d): deleting docs/guards/registry.json when base held an irreversible tier-A guard triggers Strict
  registry_case r16-delete-registry '{"schema_version":1,"guards":[{"id":"base-strict","tier":"A","harm":"irreversible"}]}' ''
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "deleting registry containing a Strict guard must trigger Strict and refuse"
  expect_refused "$out" "readiness.json unavailable" "r16d"

  # R16(c): adding a reversible tier-C guard stays out of scope
  registry_case r16-reversible '{"schema_version":1,"guards":[]}' '{"schema_version":1,"guards":[{"id":"soft-guard","tier":"C","harm":"reversible"}]}'
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "reversible tier-C guard without Strict scope must stay out of scope: $out"
  expect_ok "$out" false "r16c"

  # R16(g): routine bookkeeping edits (sites, test, layer_note, version) to an existing irreversible guard stay out of scope
  local reg_base mut i=0
  reg_base='{"schema_version":1,"guards":[{"id":"g","version":"1","tier":"B","harm":"irreversible","decision":"deny","remedy":"r","trigger":"t","source":"s","exemptions":[],"budget":1,"test":"tests/a.test.sh","layer_note":"x","sites":["a"]}]}'
  registry_case r16-routine "$reg_base" "$("$JQ_BIN" -c '.guards[0].sites += ["b"] | .guards[0].test = "tests/b.test.sh" | .guards[0].layer_note = "y" | .guards[0].version = "2"' <<<"$reg_base")"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "routine bookkeeping edit to an irreversible guard must stay out of scope: $out"
  expect_ok "$out" false "r16g"

  # R16(e)/(h): downgrade, contract-field changes (including budget 1 -> true beside a sites edit), deletion, or a new Strict guard trigger Strict
  for mut in '.guards[0].tier = "C" | .guards[0].harm = "reversible"' '.guards[0].tier = "A"' '.guards[0].harm = "reversible"' \
    '.guards[0].remedy = "r2"' '.guards[0].trigger = "t2"' '.guards[0].source = "s2"' '.guards[0].exemptions = ["p12"]' \
    '.guards[0].decision = "warn"' '.guards[0].budget = true | .guards[0].sites += ["b"]' '.guards = []' \
    '.guards += [{"id":"g2","tier":"A","harm":"reversible"}]'; do
    i=$((i + 1))
    registry_case "r16-contract-$i" "$reg_base" "$("$JQ_BIN" -c "$mut" <<<"$reg_base")"
    rc=0; out=$(run_gate --auto) || rc=$?
    expect_code 1 "$rc" "registry change '$mut' on a Strict guard must trigger Strict and refuse"
    expect_refused "$out" "readiness.json unavailable" "r16 contract $mut"
  done
  pass "R16 unmarked Strict registry diff triggers automatically, exempt-p12 exempts with zero watch files, reversible tier-C stays out of scope"
}

test_freshness_and_inputs_sha256_covers_all_inputs() {
  local out1 out2 sha1 sha2 rc fake_home
  make_ready_fixture r17-fresh
  rc=0; out1=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "baseline fresh fixture"
  sha1=$("$JQ_BIN" -r .inputs_sha256 <<<"$out1")

  # Changing pre-code-check.md mtime alone changes inputs_sha256
  set_mtime "$REC/pre-code-check.md" 1700000700
  rc=0; out2=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "mtime-adjusted early pre-code-check still valid"
  sha2=$("$JQ_BIN" -r .inputs_sha256 <<<"$out2")
  if [ "$sha1" = "$sha2" ]; then
    fail "inputs_sha256 did not change when pre-code-check.md mtime changed"
  fi

  # Absent default config reports real non-None path and detects later creation
  fake_home="$CASE_DIR/fake-home"
  mkdir -p "$fake_home"
  rc=0
  out1=$(HOME="$fake_home" python3 "$GATE" check --auto --json --record-dir "$REC" --repo-dir "$REPO" \
    --base "$BASE" --head "$HEAD" --scope strict) || rc=$?
  expect_code 0 "$rc" "absent default config passes with valid readiness: $out1"
  "$JQ_BIN" -e '.config_path != "None" and (.config_path | endswith("guard-design/SKILL.md")) and .input_digests.config == "absent"' <<<"$out1" >/dev/null \
    || fail "absent default config must serialize real path (never None): $out1"

  # Stale head_sha refuses; then, from the pristine readiness.json, a stale base_sha alone refuses independently.
  cp "$REC/readiness.json" "$REC/r.orig"; "$JQ_BIN" '.head_sha = "1111111111111111111111111111111111111111"' "$REC/r.orig" > "$REC/readiness.json"
  rc=0; out2=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "stale head_sha must refuse"
  expect_refused "$out2" "head_sha" "r17a head"
  "$JQ_BIN" '.base_sha = "2222222222222222222222222222222222222222"' "$REC/r.orig" > "$REC/readiness.json"
  rc=0; out2=$(run_gate --auto) || rc=$?; expect_code 1 "$rc" "stale base_sha alone must refuse"
  expect_refused "$out2" "does not match merge-base" "r17a base"; [[ $out2 != *"does not match target head"* ]] || fail "r17a base: head must stay valid: $out2"
  pass "R17a freshness bindings, mtime_ns tracking, and non-None absent default config path hold"
}

test_sensitivity_controls_prove_enforcement() {
  local out rc
  # Behavioral sensitivity controls (no source-byte pinning): each control disables one named
  # validation function via Python module override and verifies the refusal flips to pass.

  # R13(a): bypass scope resolution
  make_ready_fixture r13-scope strict
  rm -f "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "R13(a) baseline must refuse"
  python3 - "$GATE" "$REC" "$REPO" "$BASE" "$HEAD" "$CFG" <<'PY' || fail "R13(a) control failed"
import argparse, importlib.util, sys
spec = importlib.util.spec_from_file_location("fm_gr", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.parse_scope_token = lambda _raw: (None, None)
args = argparse.Namespace(record_dir=sys.argv[2], repo_dir=sys.argv[3], base=sys.argv[4], head=sys.argv[5],
                          scope="strict", require_scope=False, config_file=sys.argv[6],
                          derived_author_families="", auto=True, json=True)
res = mod.run_check(args)
if not (res["ok"] is True and res["in_scope"] is False):
    raise SystemExit(f"expected bypass to pass out-of-scope: {res}")
PY

  # R13(b): bypass plan hash check
  make_ready_fixture r13-hash
  printf '\n' >> "$REC/case-plan.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "R13(b) baseline must refuse"
  python3 - "$GATE" "$REC" "$REPO" "$BASE" "$HEAD" "$CFG" <<'PY' || fail "R13(b) control failed"
import argparse, importlib.util, sys
spec = importlib.util.spec_from_file_location("fm_gr", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
orig_vph = mod.verify_plan_hash
def bypass_vph(record_dir, readiness, plan_snap=None, sha_snap=None):
    _r, plan_obj, _sha, sha_mtime = orig_vph(record_dir, readiness, plan_snap=plan_snap, sha_snap=sha_snap)
    return [], plan_obj, readiness["plan_sha256"], sha_mtime
mod.verify_plan_hash = bypass_vph
args = argparse.Namespace(record_dir=sys.argv[2], repo_dir=sys.argv[3], base=sys.argv[4], head=sys.argv[5],
                          scope="strict", require_scope=False, config_file=sys.argv[6],
                          derived_author_families="", auto=True, json=True)
res = mod.run_check(args)
if not (res["ok"] is True and res["in_scope"] is True):
    raise SystemExit(f"expected bypass to pass in-scope: {res}")
PY

  # R13(c): bypass family independence check
  make_ready_fixture r13-family
  sed -i.bak 's/^Model:.*/Model: claude-sonnet-5-5/' "$REC/pre-code-check.md"
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "R13(c) baseline must refuse"
  python3 - "$GATE" "$REC" "$REPO" "$BASE" "$HEAD" "$CFG" <<'PY' || fail "R13(c) control failed"
import argparse, importlib.util, sys
spec = importlib.util.spec_from_file_location("fm_gr", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.verify_reviewer_independence = lambda *_a, **_kw: []
args = argparse.Namespace(record_dir=sys.argv[2], repo_dir=sys.argv[3], base=sys.argv[4], head=sys.argv[5],
                          scope="strict", require_scope=False, config_file=sys.argv[6],
                          derived_author_families="", auto=True, json=True)
res = mod.run_check(args)
if not (res["ok"] is True and res["in_scope"] is True):
    raise SystemExit(f"expected bypass to pass in-scope: {res}")
PY

  # R13(d): bypass omitted decision-point branch check
  make_ready_fixture r13-dp
  "$JQ_BIN" '.decision_point_faults = [.decision_point_faults[0]]' "$REC/readiness.json" > "$REC/r.tmp" && mv "$REC/r.tmp" "$REC/readiness.json"
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 1 "$rc" "R13(d) baseline must refuse"
  python3 - "$GATE" "$REC" "$REPO" "$BASE" "$HEAD" "$CFG" <<'PY' || fail "R13(d) control failed"
import argparse, importlib.util, sys
spec = importlib.util.spec_from_file_location("fm_gr", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.check_decision_faults = lambda *_a, **_kw: []
args = argparse.Namespace(record_dir=sys.argv[2], repo_dir=sys.argv[3], base=sys.argv[4], head=sys.argv[5],
                          scope="strict", require_scope=False, config_file=sys.argv[6],
                          derived_author_families="", auto=True, json=True)
res = mod.run_check(args)
if not (res["ok"] is True and res["in_scope"] is True):
    raise SystemExit(f"expected bypass to pass in-scope: {res}")
PY
  pass "R13 sensitivity controls prove scope, hash, family, and omitted-branch protections actively enforce"
}

test_design_closure_round3_authorization() {
  local out rc receipt field filter
  # Ordinary single-round PASS is untouched and consults no receipt.
  make_ready_fixture closure-single
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "ordinary 1/2 PASS unchanged: $out"
  expect_ok "$out" true "closure single round"

  # Ordinary append-only 2/2 PASS is untouched and consults no receipt.
  make_ready_fixture closure-two-round
  cat > "$REC/pre-code-check.md" <<MD
Round: 1/2
Model: openai-codex/gpt-6.1-terra
Verdict: FAIL
Plan-SHA256: $PLAN_SHA

First review failed.

Round: 2/2
Model: openai-codex/gpt-6.1-terra
Verdict: PASS
Plan-SHA256: $PLAN_SHA
Design-SHA256: $(sha256_of "$REC/design.md")

Second review passed.
MD
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate --auto) || rc=$?
  expect_code 0 "$rc" "ordinary 1/2 FAIL -> 2/2 PASS unchanged without receipt: $out"
  expect_ok "$out" true "closure ordinary two round"

  # Default denial: exact FAIL,FAIL,PASS with no detached authorization refuses.
  make_closure_fixture closure-denied
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 1 "$rc" "3/3 without operator receipt must refuse"
  expect_refused "$out" "design closure receipt" "closure denied"

  # A receipt installed under another account home must not be consulted.
  make_closure_fixture closure-wrong-home
  mkdir -p "$CASE_DIR/other-home"
  write_closure_receipt "$CASE_DIR/other-home" >/dev/null
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 1 "$rc" "receipt outside the OS account home must not authorize"
  expect_refused "$out" "design closure receipt" "closure wrong home"

  # Green: the exact receipt under the pwd home authorizes the closure.
  make_closure_fixture closure-green
  receipt=$(write_closure_receipt "$FAKE_HOME")
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 0 "$rc" "authorized exact 3/3 closure must pass: $out"
  expect_ok "$out" true "closure green"
  "$JQ_BIN" -e '.input_digests.closure_receipt | length > 0' <<<"$out" >/dev/null \
    || fail "closure green result must bind the detached receipt in inputs: $out"

  chmod 777 "$FAKE_HOME/.config/firstmate"
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 1 "$rc" "writable operator ancestry must refuse"
  expect_refused "$out" "ownership/ancestry" "closure writable parent"
  chmod 700 "$FAKE_HOME/.config/firstmate"

  # Every binding field must match the evidence, including the canonical record directory.
  for field in plan_sha256 design_sha256 review_sha256 record_dir schema; do
    case $field in
      plan_sha256) filter='.plan_sha256 = ("0" * 64)' ;;
      design_sha256) filter='.design_sha256 = ("1" * 64)' ;;
      review_sha256) filter='.review_sha256 = ("2" * 64)' ;;
      record_dir) filter='.record_dir = "/tmp/not-the-record"' ;;
      schema) filter='.schema = "fm-design-closure.v2"' ;;
    esac
    make_closure_fixture "closure-altered-$field"
    receipt=$(write_closure_receipt "$FAKE_HOME")
    alter_receipt "$receipt" "$filter"
    rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
    expect_code 1 "$rc" "altered $field receipt must refuse"
    expect_refused "$out" "design closure receipt" "closure altered $field"
  done

  # Blank approval, extra field, and missing field refuse.
  make_closure_fixture closure-blank-approval
  receipt=$(write_closure_receipt "$FAKE_HOME" '   ')
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 1 "$rc" "blank approval reference must refuse"
  expect_refused "$out" "approval_reference" "closure blank approval"

  make_closure_fixture closure-extra-field
  receipt=$(write_closure_receipt "$FAKE_HOME")
  alter_receipt "$receipt" '. + {extra: true}'
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 1 "$rc" "extra receipt field must refuse"
  expect_refused "$out" "must carry exactly" "closure extra field"

  make_closure_fixture closure-missing-key
  receipt=$(write_closure_receipt "$FAKE_HOME")
  alter_receipt "$receipt" 'del(.approval_reference)'
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 1 "$rc" "missing receipt field must refuse"
  expect_refused "$out" "must carry exactly" "closure missing key"

  # Unreadable and symlinked receipts refuse fail-closed.
  make_closure_fixture closure-unreadable
  receipt=$(write_closure_receipt "$FAKE_HOME")
  if [ "$(id -u)" != 0 ]; then
    chmod 000 "$receipt"
    rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
    expect_code 1 "$rc" "unreadable receipt must refuse"
    expect_refused "$out" "design closure receipt" "closure unreadable"
    chmod 600 "$receipt"
  fi

  make_closure_fixture closure-symlink
  receipt=$(write_closure_receipt "$FAKE_HOME")
  mv "$receipt" "$receipt.real"
  ln -s "$receipt.real" "$receipt"
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 1 "$rc" "symlinked receipt must refuse"
  expect_refused "$out" "design closure receipt" "closure symlink"

  # Removal after a green run invalidates the repeated readiness check.
  make_closure_fixture closure-removed
  receipt=$(write_closure_receipt "$FAKE_HOME")
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 0 "$rc" "baseline receipt must pass before removal: $out"
  rm -f "$receipt"
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 1 "$rc" "removed receipt must invalidate recheck"
  expect_refused "$out" "design closure receipt" "closure removed"

  # History that is not exactly FAIL,FAIL,PASS refuses even with a matching receipt.
  make_closure_fixture closure-bad-history
  python3 - "$REC/pre-code-check.md" <<'PY'
import sys
p = sys.argv[1]
t = open(p).read()
open(p, "w").write(t.replace("Verdict: FAIL", "Verdict: PASS", 1))
PY
  set_mtime "$REC/pre-code-check.md" 1700000600
  receipt=$(write_closure_receipt "$FAKE_HOME")
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 1 "$rc" "PASS,FAIL,PASS history must refuse"
  expect_refused "$out" "requires Round 1 verdict exactly FAIL" "closure bad history"

  # A fourth round refuses as an unauthorized extra block.
  make_closure_fixture closure-fourth
  cat >> "$REC/pre-code-check.md" <<MD

Round: 4/4
Model: openai-codex/gpt-6.1-terra
Verdict: PASS
Plan-SHA256: $PLAN_SHA
MD
  set_mtime "$REC/pre-code-check.md" 1700000600
  rc=0; out=$(run_gate_home "$FAKE_HOME" --auto) || rc=$?
  expect_code 1 "$rc" "fourth round must refuse"
  expect_refused "$out" "append-only Round 1/2 followed by Round 2/2" "closure fourth round"

  pass "R14 authorized design closure requires exact FAIL,FAIL,PASS history plus a detached pwd-home operator receipt binding record, review, plan, design, schema, and approval"
}

fm_test_run_cases \
  test_valid_strict_fixture_passes_and_emits_inputs_sha \
  test_scope_conflicts_and_invalid_tokens_refuse \
  test_hash_missing_symlink_and_config_digest_refuse \
  test_timing_late_plan_rebase_and_unrelated_base_commit \
  test_pre_code_check_family_verdict_digests_and_authors \
  test_criteria_trace_reconciliation \
  test_decision_point_fault_reconciliation_and_symbol_check \
  test_git_and_json_failures_fail_closed \
  test_scope_normalization_and_unknown_schema_fail_closed \
  test_registry_strict_diff_triggers_automatically \
  test_freshness_and_inputs_sha256_covers_all_inputs \
  test_sensitivity_controls_prove_enforcement \
  test_design_closure_round3_authorization \
  -- "$@"
