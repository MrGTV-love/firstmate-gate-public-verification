#!/usr/bin/env bash
# Guard-readiness integration tests for bin/fm-review-record.py (extracted from
# tests/fm-review-record.test.sh to respect the 1,000-line test file cap).
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RECORD="$ROOT/bin/fm-review-record.py"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-guard-readiness-review-tests)
URL=https://github.com/example/repo/pull/9
NM_FIXTURE="$TMP_ROOT/nm-home"
fm_test_empty_pipeline_db "$NM_FIXTURE"

TEMPLATE_WT="$TMP_ROOT/template-wt"
fm_git_init_commit "$TEMPLATE_WT"
BASE=$(git -C "$TEMPLATE_WT" rev-parse HEAD)
git -C "$TEMPLATE_WT" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
  commit -q --allow-empty -m 'ship implementation'
HEAD1=$(git -C "$TEMPLATE_WT" rev-parse HEAD)

sha256_of() {
  if command -v shasum >/dev/null 2>&1; then
    shasum -a 256 "$1" | awk '{print $1}'
  else
    sha256sum "$1" | awk '{print $1}'
  fi
}

make_case() {
  local name=$1 author=${2:-gpt-5.1} case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/home/state"
  cp -R "$TEMPLATE_WT" "$case_dir/wt"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=$author" "branch=fm/fixture" "mode=direct-PR"
  printf '%s\n' "$case_dir"
}

cgit() {
  local case_dir=$1
  shift
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

make_carry_case() {
  local case_dir
  case_dir=$(make_case "$1")
  cgit "$case_dir" checkout -q -b pr "$BASE"
  printf 'one\ntwo\nthree\n' > "$case_dir/wt/app.txt"
  cgit "$case_dir" add app.txt
  cgit "$case_dir" commit -qm 'ship change'
  cgit "$case_dir" checkout -q -b trunk "$BASE"
  printf 'other\n' > "$case_dir/wt/other.txt"
  cgit "$case_dir" add other.txt
  cgit "$case_dir" commit -qm 'base moves'
  printf '%s\n' "$case_dir"
}

merge_trunk_into_pr() {
  cgit "$1" checkout -q pr
  cgit "$1" merge -q --no-edit trunk
  cgit "$1" rev-parse HEAD
}

record_review() {
  local case_dir=$1 head=$2 verdict=$3 reader=$4 authors=$5
  shift 5
  printf 'VERDICT: %s head=%s\nIndependent reader evidence.\n' "$verdict" "$head" > "$case_dir/report.md"
  FM_HOME="$case_dir/home" "$RECORD" review --pr "$URL" --head "$head" --verdict "$verdict" \
    --reader-model "$reader" --author-groups "$authors" \
    --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no \
    --dod-grades-verified --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 --report "$case_dir/report.md" "$@"
}

record_word() {
  local case_dir=$1 head=$2 words=$3
  FM_HOME="$case_dir/home" "$RECORD" captain-word --pr "$URL" --head "$head" --words "$words"
}

verify_with() {
  local script=$1 case_dir head base
  local -a envs=()
  shift
  while [ "$1" != -- ]; do envs+=("$1"); shift; done
  shift
  case_dir=$1 head=$2 base=$3
  shift 3
  env ${envs[@]+"${envs[@]}"} NM_HOME="$NM_FIXTURE" FM_HOME="$case_dir/home" "$script" verify --pr "$URL" --head "$head" \
    --task task-x1 --base "$base" "$@"
}

verify_on() {
  verify_with "$RECORD" -- "$@"
}

run_verify() {
  local case_dir=$1 head=$2
  shift 2
  verify_on "$case_dir" "$head" "$BASE" "$@"
}

expect_not_qualified() {
  local out=$1 needle=$2 label=$3
  # shellcheck disable=SC2016  # jq program; single quotes are intended.
  "$JQ_BIN" -e --arg needle "$needle" '
    .schema == "fm-review-verification.v1" and .ok == false
    and .error.kind == "not-qualified"
    and (.error.message | contains($needle))
    and (has("basis") | not) and (has("reader_model") | not)' <<<"$out" >/dev/null \
    || fail "$label: expected a typed not-qualified envelope mentioning '$needle': $out"
}

write_strict_readiness_dir() {
  local dir=$1 cfg=$2 base=$3 head=$4 author=$5 reviewer=$6 rel_file=$7 sym=$8
  local plan_sha design_sha cfg_sha
  mkdir -p "$dir"
  cfg_sha=$(sha256_of "$cfg")
  printf '# Design\nHarm: irreversible.\n' > "$dir/design.md"
  cat > "$dir/case-plan.json" <<JSON
{
  "schema": "fm-case-plan.v1",
  "callers": ["bin/demo.py"], "routes": ["demo CLI"], "states": ["absent input"],
  "contract_criteria": [{"id": "C1", "description": "Enforces guard"}],
  "required_cases": [{"id": "R1", "source": "C1", "description": "Guard pair"}],
  "decision_points": [{"id": "D1", "location": "$rel_file::$sym", "branch": "Main guard check"}]
}
JSON
  plan_sha=$(sha256_of "$dir/case-plan.json")
  design_sha=$(sha256_of "$dir/design.md")
  printf '%s  case-plan.json\n' "$plan_sha" > "$dir/case-plan.sha256"
  cat > "$dir/pre-code-check.md" <<MD
Model: $reviewer
Verdict: PASS
Plan-SHA256: $plan_sha
Design-SHA256: $design_sha
MD
  python3 - "$dir/case-plan.json" "$dir/case-plan.sha256" "$dir/design.md" "$dir/pre-code-check.md" <<'PY'
import os, sys
for p in sys.argv[1:]:
    os.utime(p, (1600000000, 1600000000))
PY
  local home_root st_dir task_name pre_sha sess_file sess_sha
  home_root=$(dirname "$(dirname "$dir")")
  st_dir="$home_root/state"
  task_name=$(basename "$dir")
  if [ -f "$st_dir/$task_name.meta" ]; then
    pre_sha=$(sha256_of "$dir/pre-code-check.md")
    sess_file="$st_dir/$task_name.pre-code-session-r1.jsonl"
    python3 - "$sess_file" "$task_name" "$plan_sha" "$design_sha" "$reviewer" <<'PY'
import json, sys
p, tid, psha, dsha, rev = sys.argv[1:6]
rows = [
    {"type": "user", "message": {"role": "user", "content": f"task={tid} Plan-SHA256: {psha} Design-SHA256: {dsha}"}},
    {"type": "assistant", "message": {"role": "assistant", "model": rev, "content": [{"type": "text", "text": "Verdict: PASS"}]}},
]
open(p, "w", encoding="utf-8").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
    sess_sha=$(sha256_of "$sess_file")
    cat > "$st_dir/$task_name.pre-code-seal.json" <<JSON
{
  "schema": "fm-pre-code-seal.v1",
  "task_id": "$task_name",
  "seal_kind": "pre-code",
  "base_sha_at_seal": "$base",
  "head_commits_at_seal": 0,
  "pre_code_clean_worktree": true,
  "sealed_epoch": 1600000600,
  "case_plan_sha256": "$plan_sha",
  "eval_plan_sha256": "",
  "design_sha256": "$design_sha",
  "pre_code_check_sha256": "$pre_sha",
  "round": 1,
  "pre_code_verdict": "PASS",
  "authenticated_served_models": ["$reviewer"],
  "session_receipt_path": "$sess_file",
  "session_receipt_sha256": "$sess_sha"
}
JSON
  fi
  cat > "$dir/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1",
  "tier": "strict",
  "base_sha": "$base",
  "head_sha": "$head",
  "plan_sha256": "$plan_sha",
  "config_sha256": "$cfg_sha",
  "harm_record": "design.md:2",
  "author_models": ["$author"],
  "late_plan": false,
  "late_reason": "",
  "pre_code_probe": {"command": "true", "observed": "ok"},
  "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "bash t.sh", "observed": "ok - passed", "result": "pass"}],
  "decision_point_faults": [{
    "decision_id": "D1",
    "location": "$rel_file::$sym",
    "branch": "Main guard check",
    "fault_kind": "malformed",
    "test_command": "bash t.sh",
    "observed": "refused malformed input",
    "result": "pass",
    "control_command": "bash t-ctrl.sh",
    "control_observed": "failed on bypass"
  }]
}
JSON
}

test_verify_enforces_guard_readiness_and_cross_home_rules() {
  # R15(a)-(g) and R13(e) sensitivity control.
  local case_dir cfg out rc copy live base_head subcase REVIEWED TRUNK
  # R15(a): Strict ship task without readiness refuses verify even with independent PASS;
  # R15(e): captain-word still passes; R15(f): FAIL recording is never refused.
  case_dir=$(make_case r15-strict-ship)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/home/data/task-x1"
  printf 'guard_design_scope=strict\n' >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$HEAD1" FAIL sonnet '{"ship":["gpt-5.1"]}' >/dev/null \
    || fail "R15(f): FAIL recording must never be refused"
  record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null \
    || fail "record independent PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 1 "$rc" "R15(a): Strict ship without readiness must refuse verify: $out"
  expect_not_qualified "$out" "guard readiness gate failed" "R15(a)"

  # R13(e) behavioral sensitivity control (no source-byte pinning, quote-safe path passing via sidecar file):
  # bypassing check_readiness_for_verify flips refusal to pass.
  copy="$TMP_ROOT/r13e-no-readiness-bin"
  mkdir -p "$copy"
  printf '%s' "$ROOT/bin/fm-review-record.py" > "$copy/real.path"
  cat > "$copy/fm-review-record.py" <<'PY2'
#!/usr/bin/env python3
import importlib.util, pathlib, sys
real_path = pathlib.Path(__file__).with_name("real.path").read_text(encoding="utf-8")
spec = importlib.util.spec_from_file_location("fm_rr_real", real_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
mod.check_readiness_for_verify = lambda *_a, **_kw: None
sys.exit(mod.main())
PY2
  chmod +x "$copy/fm-review-record.py"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" verify_with "$copy/fm-review-record.py" -- "$case_dir" "$HEAD1" "$BASE" --json) || rc=$?
  expect_code 0 "$rc" "R13(e) control: bypassing verify readiness hook must flip refusal to pass: $out"

  # R15(e): captain-word passes without readiness
  record_word "$case_dir" "$HEAD1" 'Merge despite missing readiness.' >/dev/null || fail "record captain-word"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1") || rc=$?
  expect_code 0 "$rc" "R15(e): captain-word must pass: $out"
  assert_equals "review: captain-word" "$out" "R15(e) text"

  # R15(b): cross-home kind=scout WITHOUT readiness_dir/guard_design_scope refuses;
  # empty readiness_dir without readiness.json ALSO refuses; explicit case-insensitive STANDARD passes.
  case_dir=$(make_case r15-cross-home-no-fallback)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/home/data/task-x1" "$case_dir/empty-rdir"
  record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 1 "$rc" "R15(b): cross-home kind=scout without readiness_dir or scope must refuse: $out"
  expect_not_qualified "$out" "cross-home landing requires originating readiness_dir" "R15(b)"
  printf 'readiness_dir=%s\n' "$case_dir/empty-rdir" >> "$case_dir/home/state/task-x1.meta"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 1 "$rc" "R15(b2): cross-home kind=scout with empty readiness_dir (no readiness.json) must refuse: $out"
  expect_not_qualified "$out" "cross-home landing requires originating readiness_dir" "R15(b2)"
  printf 'guard_design_scope=STANDARD\n' >> "$case_dir/home/state/task-x1.meta"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 0 "$rc" "R15(b3): cross-home kind=scout with case-insensitive guard_design_scope=STANDARD passes: $out"

  # R15(b5): a task meta with no kind= line is the default ship kind, not a cross-home landing.
  case_dir=$(make_case r15-missing-kind-is-ship)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  sed -i.bak '/^kind=ship$/d' "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 0 "$rc" "R15(b5): a task meta without kind= must verify as a ship task: $out"

  # R15(b4): readiness_dir containing .. segments MUST refuse immediately (preventing symlink+.. origin evasion; Review 6/9 P1).
  case_dir=$(make_case r15-cross-home-dotdot-refused)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/origin-home/storage/task-orig" "$case_dir/origin-home/state"
  ln -s "$case_dir/origin-home/storage" "$case_dir/origin-home/data"
  printf 'guard_design_scope=strict\n' > "$case_dir/origin-home/state/task-orig.meta"
  printf 'readiness_dir=%s\n' "$case_dir/origin-home/data/task-orig/../task-orig" >> "$case_dir/home/state/task-x1.meta"
  printf 'guard_design_scope=standard\n' >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 1 "$rc" "R15(b4): readiness_dir with .. segments must refuse: $out"
  expect_not_qualified "$out" "without '..' segments" "R15(b4)"

  # R15(b4b): clean symlinked data parent directory (<origin>/data -> <origin>/storage) reconciles originating Strict scope.
  case_dir=$(make_case r15-cross-home-symlink-data-parent)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/origin-home/storage/task-orig" "$case_dir/origin-home/state"
  ln -s "$case_dir/origin-home/storage" "$case_dir/origin-home/data"
  printf 'guard_design_scope=strict\n' > "$case_dir/origin-home/state/task-orig.meta"
  printf 'readiness_dir=%s\n' "$case_dir/origin-home/data/task-orig" >> "$case_dir/home/state/task-x1.meta"
  printf 'guard_design_scope=standard\n' >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
  expect_code 1 "$rc" "R15(b4b): symlinked data parent must still reconcile originating strict scope: $out"
  expect_not_qualified "$out" "conflicting guard_design_scope" "R15(b4b)"

  # R15(b4c): duplicate pr= in an earlier symlinked candidate CANNOT be masked by a valid physical candidate (Review 9 P1).
  case_dir=$(make_case r15-cross-home-dup-pr-dual-candidate)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/wt/docs/guards"
  printf '{"schema_version":1,"guards":[{"id":"g-dual","tier":"A","harm":"irreversible"}]}\n' > "$case_dir/wt/docs/guards/registry.json"
  git -C "$case_dir/wt" add docs/guards/registry.json
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'add strict guard'
  base_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/physical/data/task-dual" "$case_dir/physical/state" "$case_dir/origin/state"
  ln -s "$case_dir/physical/data" "$case_dir/origin/data"
  printf 'guard_design_scope=exempt-p12\npr=%s\npr=https://github.com/o/r/pull/999\n' "$URL" > "$case_dir/origin/state/task-dual.meta"
  printf 'guard_design_scope=exempt-p12\npr=%s\n' "$URL" > "$case_dir/physical/state/task-dual.meta"
  printf 'readiness_dir=%s\n' "$case_dir/origin/data/task-dual" >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 1 "$rc" "R15(b4c): duplicate pr= in first candidate must refuse even when physical candidate matches: $out"
  expect_not_qualified "$out" "duplicate pr entries" "R15(b4c)"

  # R15(b4d): existing unscoped origin candidate with mismatched or missing pr= (in EITHER candidate order)
  # permanently disqualifies non-Strict inheritance, while matching PR provenance passes cleanly (Review 10 P1).
  for subcase in mismatch-first missing-first mismatch-second matching-control; do
    case_dir=$(make_case "r15-dual-prov-$subcase")
    cfg="$case_dir/guard-cfg.md"
    printf '# cfg\n' > "$cfg"
    mkdir -p "$case_dir/wt/docs/guards"
    printf '{"schema_version":1,"guards":[{"id":"g-dual-prov","tier":"A","harm":"irreversible"}]}\n' > "$case_dir/wt/docs/guards/registry.json"
    git -C "$case_dir/wt" add docs/guards/registry.json
    git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'add strict guard'
    base_head=$(git -C "$case_dir/wt" rev-parse HEAD)
    sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
    mkdir -p "$case_dir/physical/data/task-dual" "$case_dir/physical/state" "$case_dir/origin/state"
    ln -s "$case_dir/physical/data" "$case_dir/origin/data"
    case $subcase in
      mismatch-first)
        printf 'pr=https://github.com/o/r/pull/999\n' > "$case_dir/origin/state/task-dual.meta"
        printf 'guard_design_scope=exempt-p12\npr=%s\n' "$URL" > "$case_dir/physical/state/task-dual.meta" ;;
      missing-first)
        printf 'kind=ship\n' > "$case_dir/origin/state/task-dual.meta"
        printf 'guard_design_scope=exempt-p12\npr=%s\n' "$URL" > "$case_dir/physical/state/task-dual.meta" ;;
      mismatch-second)
        printf 'guard_design_scope=exempt-p12\npr=%s\n' "$URL" > "$case_dir/origin/state/task-dual.meta"
        printf 'pr=https://github.com/o/r/pull/999\n' > "$case_dir/physical/state/task-dual.meta" ;;
      matching-control)
        printf 'pr=%s\n' "$URL" > "$case_dir/origin/state/task-dual.meta"
        printf 'guard_design_scope=exempt-p12\npr=%s\n' "$URL" > "$case_dir/physical/state/task-dual.meta" ;;
    esac
    printf 'readiness_dir=%s\n' "$case_dir/origin/data/task-dual" >> "$case_dir/home/state/task-x1.meta"
    record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
    rc=0
    out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
    if [ "$subcase" = matching-control ]; then
      expect_code 0 "$rc" "R15(b4d) $subcase: matching PR provenance across both candidates must pass: $out"
    else
      expect_code 1 "$rc" "R15(b4d) $subcase: mismatched/missing unscoped candidate must disqualify exemption: $out"
      expect_not_qualified "$out" "cross-home landing requires originating readiness_dir" "R15(b4d)-$subcase"
    fi
  done

  # R15(b5b): blank conflicting guard_design_scope= entry in origin MUST refuse instead of conferring exemption (Review 8 P1).
  case_dir=$(make_case r15-cross-home-blank-scope-conflict)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/wt/docs/guards"
  printf '{"schema_version":1,"guards":[{"id":"g-blank-conflict","tier":"A","harm":"irreversible"}]}\n' > "$case_dir/wt/docs/guards/registry.json"
  git -C "$case_dir/wt" add docs/guards/registry.json
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'add strict guard'
  base_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/origin-home/data/task-blank" "$case_dir/origin-home/state"
  printf 'guard_design_scope=exempt-p12\nguard_design_scope=\npr=%s\n' "$URL" > "$case_dir/origin-home/state/task-blank.meta"
  printf 'readiness_dir=%s\n' "$case_dir/origin-home/data/task-blank" >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 1 "$rc" "R15(b5b): blank conflicting guard_design_scope= must refuse: $out"
  expect_not_qualified "$out" "conflicting guard_design_scope" "R15(b5b)"

  # R15(b5): duplicate contradictory pr= fields in origin declaring exempt-p12 MUST refuse (Review 6/7/9 P1).
  case_dir=$(make_case r15-cross-home-unrelated-p12)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/wt/docs/guards"
  printf '{"schema_version":1,"guards":[{"id":"g-p12-test","tier":"A","harm":"irreversible"}]}\n' > "$case_dir/wt/docs/guards/registry.json"
  git -C "$case_dir/wt" add docs/guards/registry.json
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'add strict guard'
  base_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  mkdir -p "$case_dir/origin-home/data/unrelated-p12" "$case_dir/origin-home/state"
  printf 'guard_design_scope=exempt-p12\npr=https://github.com/o/r/pull/999\npr=%s\n' "$URL" > "$case_dir/origin-home/state/unrelated-p12.meta"
  printf 'readiness_dir=%s\n' "$case_dir/origin-home/data/unrelated-p12" >> "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 1 "$rc" "R15(b5): duplicate conflicting pr= in origin exempt-p12 must refuse: $out"
  expect_not_qualified "$out" "duplicate pr entries" "R15(b5)"

  # R15(c) & (d): kind=scout on Strict registry diff refuses without readiness_dir, passes with valid readiness_dir
  case_dir=$(make_case r15-cross-home-strict)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/wt/docs/guards" "$case_dir/wt/bin"
  printf '{"schema_version":1,"guards":[{"id":"g1","tier":"B","harm":"irreversible"}]}\n' > "$case_dir/wt/docs/guards/registry.json"
  printf 'def guard_fn():\n    return True\n' > "$case_dir/wt/bin/g.py"
  git -C "$case_dir/wt" add docs/guards/registry.json bin/g.py
  git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'add strict guard'
  base_head=$(git -C "$case_dir/wt" rev-parse HEAD)
  sed -i.bak 's/^kind=ship$/kind=scout/' "$case_dir/home/state/task-x1.meta"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 1 "$rc" "R15(c): kind=scout on Strict registry diff without readiness_dir must refuse: $out"
  expect_not_qualified "$out" "guard readiness gate failed" "R15(c)"
  write_strict_readiness_dir "$case_dir/external-rec" "$cfg" "$BASE" "$base_head" "gpt-5.1" "claude-sonnet-5-5" "bin/g.py" "guard_fn"
  printf 'readiness_dir=%s\n' "$case_dir/external-rec" >> "$case_dir/home/state/task-x1.meta"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 0 "$rc" "R15(d): kind=scout with valid readiness_dir must pass: $out"

  # R15(g): clean base-update carry-over refuses readiness.json bound to R and passes once it is refreshed to live head H
  case_dir=$(make_carry_case r15-carry)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  cgit "$case_dir" checkout -q pr
  mkdir -p "$case_dir/wt/bin"
  printf 'def carried_fn():\n    return True\n' > "$case_dir/wt/bin/carried.py"
  cgit "$case_dir" add bin/carried.py
  cgit "$case_dir" commit -q -m 'add carried guard'
  REVIEWED=$(cgit "$case_dir" rev-parse HEAD)
  TRUNK=$(cgit "$case_dir" rev-parse trunk)
  BASE=$(cgit "$case_dir" merge-base "$TRUNK" "$REVIEWED")
  write_strict_readiness_dir "$case_dir/home/data/task-x1" "$cfg" "$BASE" "$REVIEWED" "gpt-5.1" "claude-sonnet-5-5" "bin/carried.py" "carried_fn"
  record_review "$case_dir" "$REVIEWED" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS at R"
  live=$(merge_trunk_into_pr "$case_dir")
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" verify_on "$case_dir" "$live" "$TRUNK" --json) || rc=$?
  expect_code 1 "$rc" "R15(g): carry-over with readiness still bound to R must refuse at H: $out"
  expect_not_qualified "$out" "does not match target head $live" "R15(g)-stale"
  write_strict_readiness_dir "$case_dir/home/data/task-x1" "$cfg" "$TRUNK" "$live" "gpt-5.1" "claude-sonnet-5-5" "bin/carried.py" "carried_fn"
  rc=0
  out=$(FM_GUARD_READINESS_CONFIG="$cfg" verify_on "$case_dir" "$live" "$TRUNK" --json) || rc=$?
  expect_code 0 "$rc" "R15(g): carry-over with readiness refreshed to H must pass: $out"
  # shellcheck disable=SC2016
  "$JQ_BIN" -e --arg r "$REVIEWED" '.ok == true and .carried_from == $r' <<<"$out" >/dev/null \
    || fail "R15(g): expected carried_from == R, got: $out"
  # R15(h): duplicate or conflicting guard_design_scope lines in the task's own meta refuse instead of last-wins.
  for dup in 'strict:exempt-p12' 'exempt-p12:' 'exempt-p12:exempt-p12'; do
    case_dir=$(make_case "r15-local-dup-scope-${dup//:/-}")
    cfg="$case_dir/guard-cfg.md"
    printf '# cfg\n' > "$cfg"
    printf 'guard_design_scope=%s\nguard_design_scope=%s\n' "${dup%%:*}" "${dup#*:}" >> "$case_dir/home/state/task-x1.meta"
    record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record PASS"
    rc=0
    out=$(FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$HEAD1" --json) || rc=$?
    expect_code 1 "$rc" "R15(h) $dup: duplicate local guard_design_scope must refuse: $out"
    expect_not_qualified "$out" "duplicate or conflicting guard_design_scope" "R15(h)-$dup"
  done
  # R15(i): no-mistakes pipeline runs (one in the pre-code reviewer's family, one with no recorded model) never count against pre-code independence.
  case_dir=$(make_case r15-pipeline-families)
  cfg="$case_dir/guard-cfg.md"
  printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/wt/bin" "$case_dir/home/data"
  printf 'def guard_fn():\n    return True\n' > "$case_dir/wt/bin/g.py"
  cgit "$case_dir" add bin/g.py
  cgit "$case_dir" commit -q -m 'add strict guard'
  base_head=$(cgit "$case_dir" rev-parse HEAD)
  printf 'guard_design_scope=strict\n' >> "$case_dir/home/state/task-x1.meta"
  write_strict_readiness_dir "$case_dir/home/data/task-x1" "$cfg" "$BASE" "$base_head" "gpt-5.1" "claude-sonnet-5-5" "bin/g.py" "guard_fn"
  fm_test_empty_pipeline_db "$case_dir/nm"
  python3 -c 'import sqlite3, sys; db = sqlite3.connect(sys.argv[1]); db.execute("INSERT INTO runs VALUES (?, ?, ?, ?)", ("r1", "", "", sys.argv[2])); db.executemany("INSERT INTO agent_invocations VALUES (?, ?, ?, ?)", [("r1", "claude", "claude-sonnet-5-5", ""), ("r1", "codex", "", "")]); db.commit()' \
    "$case_dir/nm/state.sqlite" "$URL"
  record_review "$case_dir" "$base_head" PASS sonnet '{"ship":["gpt-5.1"]}' >/dev/null || fail "record ship PASS"
  rc=0
  out=$(NM_FIXTURE="$case_dir/nm" FM_GUARD_READINESS_CONFIG="$cfg" run_verify "$case_dir" "$base_head" --json) || rc=$?
  expect_code 0 "$rc" "R15(i): state.sqlite pipeline runs must be ignored and never reject a valid pre-code check: $out"
  pass "R15 verify enforces Strict readiness, rejects cross-home fallback, preserves captain-word/FAIL/carry-over, and R13(e) proves enforcement"
}

fm_test_run_cases \
  test_verify_enforces_guard_readiness_and_cross_home_rules -- "$@"
