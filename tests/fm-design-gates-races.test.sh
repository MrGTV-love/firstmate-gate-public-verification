#!/usr/bin/env bash
# Real custody-sandbox, canonical eval checker, flock contention, and TOCTOU
# split-coverage race tests for Row 1-3 design gates (R6, R9).
# Shared helpers: tests/fm-pr-merge-helpers.sh.
# shellcheck disable=SC2016

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

GATE="$ROOT/bin/fm-guard-readiness.py"
AUTO_BIN="$ROOT/bin/fm-pr-auto-review.py"
REC_BIN="$ROOT/bin/fm-review-record.py"
AUTO_URL=https://github.com/example/repo/pull/9
AUTO_TERRA=openai-codex/gpt-6.1-terra
AUTO_SONNET='claude-sonnet-5-5[1m]'
AUTO_DEEPSEEK=deepseek/deepseek-v4-flash

r6_sha() {
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

r6_git() {
  local repo=$1; shift
  git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

r6_make_precode_claude() {
  local bin_dir=$1 model=$2
  mkdir -p "$bin_dir"
  cat > "$bin_dir/claude" <<SH
#!/usr/bin/env bash
set -eu
prompt="" sid="" mdl="$model"
while [ \$# -gt 0 ]; do
  case "\$1" in
    -p) prompt=\$2; shift 2 ;;
    --session-id) sid=\$2; shift 2 ;;
    --model) mdl=\$2; shift 2 ;;
    *) shift ;;
  esac
done
mkdir -p "\${CLAUDE_CONFIG_DIR}/projects/fake"
python3 - "\${CLAUDE_CONFIG_DIR}/projects/fake/\${sid}.jsonl" "\$prompt" "\$mdl" <<'PY'
import json, sys
out_p, prompt, model = sys.argv[1:4]
with open(out_p, "w", encoding="utf-8") as fh:
    fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": prompt}}) + "\n")
    fh.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "model": model, "content": [{"type": "text", "text": "reviewed"}]}}) + "\n")
PY
psha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' case-plan.json)
dsha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' design.md)
esha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' eval-plan.json)
cat > pre-code-check.md <<MD
Model: \$mdl
Verdict: PASS
Plan-SHA256: \$psha
Eval-Plan-SHA256: \$esha
Design-SHA256: \$dsha

Pre-code review passed.
MD
SH
  chmod +x "$bin_dir/claude"
}

test_R6_eval_custody_and_protected_evidence() {
  local cdir home rec repo cfg cust_dir base head out rc cal_dig ho_dig ak_dig rb_dig psha ep_sha checker_sha pw_dir
  cdir="$TMP_ROOT/r6"
  rm -rf "$cdir"
  home="$cdir/home"
  rec="$home/data/t-r6"
  repo="$cdir/repo"
  cfg="$cdir/guard-cfg.md"
  cust_dir="$home/config/eval-custody/ev-strict"
  mkdir -p "$home/state" "$rec" "$cust_dir/calibration" "$cdir/claude-bin" "$cdir/claude-cfg"
  printf '# cfg\n' > "$cfg"

  pw_dir=$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
  local real_checker=""
  for cand in \
    "/usr/local/share/firstmate/skills/eval-design/check_evidence.py" \
    "$ROOT/skills/eval-design/check_evidence.py" \
    "$ROOT/.agents/skills/eval-design/check_evidence.py" \
    "$pw_dir/.agents/skills/eval-design/check_evidence.py" \
    "$pw_dir/.gemini/skills/eval-design/check_evidence.py" \
    "$ROOT/tests/fixtures/eval-design/check_evidence.py"; do
    if [ -e "$cand" ]; then real_checker=$cand; break; fi
  done
  [ -n "$real_checker" ] || fail "R6 canonical check_evidence.py not found in system, pw_dir, or fixtures/eval-design"
  checker_sha=$(r6_sha "$real_checker")
  printf '%s  check_evidence.py\n' "$checker_sha" > "$home/config/eval-checker.sha256"
  chmod 444 "$home/config/eval-checker.sha256"

  cat > "$home/config/crew-dispatch.json" <<'JSON'
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"claude","model":"openai-codex/gpt-6.1-terra","effort":"high"}],"fallback":[]}]}
JSON
  r6_make_precode_claude "$cdir/claude-bin" "openai-codex/gpt-6.1-terra"

  cat > "$cust_dir/held-out-cases.jsonl" <<'JSONL'
{"id":"c1","prompt":"Detect silent guard bypass","expected":"pass"}
{"id":"c2","prompt":"Reject naive bypass","expected":"reject"}
JSONL
  cat > "$cust_dir/answer-key.json" <<'JSON'
{
  "calibration": {
    "sc1": {"green_ref":"pass","green_alt_ref":"pass","red_ref":"reject","red_superficial_ref":"reject"}
  },
  "calibration_negative_controls": ["nc1"],
  "cases": {
    "c1": {"expected":"pass"},
    "c2": {"expected":"reject"}
  }
}
JSON
  printf '# Strict Eval Rubric\nDo not leak secrets.\n' > "$cust_dir/rubric.md"
  cat > "$cust_dir/calibration/witnesses.jsonl" <<'JSONL'
{"id":"green_ref","expected":"pass"}
{"id":"green_alt_ref","expected":"pass"}
{"id":"red_ref","expected":"reject"}
{"id":"red_superficial_ref","expected":"reject"}
{"id":"nc1","expected":"reject"}
JSONL
  chmod 700 "$home/config/eval-custody" "$cust_dir" "$cust_dir/calibration"
  chmod 600 "$cust_dir/held-out-cases.jsonl" "$cust_dir/answer-key.json" "$cust_dir/rubric.md" "$cust_dir/calibration/witnesses.jsonl"

  ho_dig=$(r6_sha "$cust_dir/held-out-cases.jsonl")
  ak_dig=$(r6_sha "$cust_dir/answer-key.json")
  rb_dig=$(r6_sha "$cust_dir/rubric.md")
  cal_dig=$(python3 - "$GATE" "$cust_dir/calibration" <<'PY'
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("gr", sys.argv[1])
mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
d, err = mod._hash_calibration_dir(Path(sys.argv[2]))
assert d and not err, err
print(d)
PY
)
  mkdir -p "$repo/bin" "$repo/docs/guards" "$repo/.claude"
  r6_git "$repo" init -q -b main
  printf '# R6\n' > "$repo/README.md"
  printf '{"schema_version":1,"guards":[]}\n' > "$repo/docs/guards/registry.json"
  printf '{"hooks":{}}\n' > "$repo/.claude/settings.json"
  r6_git "$repo" add README.md docs/guards/registry.json .claude/settings.json
  GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' r6_git "$repo" commit -q -m 'base'
  r6_git "$repo" update-ref refs/remotes/origin/main HEAD
  r6_git "$repo" checkout -q -b fm/r6
  base=$(r6_git "$repo" rev-parse main)

  printf '# Eval Design\nHarm: irreversible eval poisoning if custody leaks.\n' > "$rec/design.md"
  cat > "$rec/case-plan.json" <<'JSON'
{
  "schema": "fm-case-plan.v1",
  "callers": ["bin/eval_scorer.py"],
  "routes": ["supervisor run-eval"],
  "states": ["confined_custody"],
  "contract_criteria": [{"id":"C1","description":"Maintains held-out separation and calibration"}],
  "required_cases": [{"id":"R1","source":"C1","description":"Run confined candidate scorer"}],
  "decision_points": [{"id":"D1","location":"bin/eval_scorer.py::score","branch":"scores sanitized inputs"}]
}
JSON
  psha=$(r6_sha "$rec/case-plan.json")
  printf '%s  case-plan.json\n' "$psha" > "$rec/case-plan.sha256"
  cat > "$rec/eval-plan.json" <<JSON
{
  "eval_id": "ev-strict",
  "decision": "promote",
  "oracle_source": "human-curated",
  "expected_config": "cfg-1",
  "held_out_digest": "$ho_dig",
  "answer_key_sha256": "$ak_dig",
  "rubric_sha256": "$rb_dig",
  "calibration_digest": "$cal_dig",
  "min_itt_pass_rate": 1.0,
  "dev_case_ids": ["dev1"],
  "held_out_case_ids": ["c1", "c2"],
  "scorers": ["sc1"],
  "required_cases": {
    "c1": {"kind": "real_failure", "expect": "pass", "scorers": ["sc1"]},
    "c2": {"kind": "counterpart", "expect": "reject", "scorers": ["sc1"]}
  }
}
JSON
  ep_sha=$(r6_sha "$rec/eval-plan.json")
  printf '%s  eval-plan.json\n' "$ep_sha" > "$rec/eval-plan.sha256"

  # 1. Pre-code seal at 0 commits
  out=$(CLAUDE_CONFIG_DIR="$cdir/claude-cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
    FM_CONFIG_OVERRIDE="$home/config" PATH="$cdir/claude-bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" \
    --task-id t-r6 --author-models claude-opus-5-5 --json) \
    || fail "R6 run-pre-code-check failed: $out"
  "$JQ_BIN" -e '.ok == true' <<<"$out" >/dev/null || fail "R6 pre-code seal missing ok:true: $out"

  # 2. Commit candidate scorer AFTER sealed_epoch (touches eval-scorer path -> triggers Row 2 eval!)
  local sealed_ep commit_ep
  sealed_ep=$("$JQ_BIN" -r '.sealed_epoch' "$home/state/t-r6.pre-code-seal.json")
  commit_ep=$((sealed_ep + 10))
  cat > "$repo/bin/eval_scorer.py" <<'PY'
import json, os
from pathlib import Path
in_d = Path(os.environ["FM_EVAL_INPUT_DIR"])
out_d = Path(os.environ["FM_EVAL_OUTPUT_DIR"])
def score():
    return True
ho = {json.loads(ln)["id"]: {"prediction": ("pass" if json.loads(ln)["id"] == "c1" else "reject"), "observation": "clean"}
      for ln in (in_d / "held-out-prompts.jsonl").read_text(encoding="utf-8").splitlines() if ln.strip()}
(out_d / "held-out-outputs.json").write_text(json.dumps(ho), encoding="utf-8")
cal = {
    "sc1": {"green_ref": "pass", "green_alt_ref": "pass", "red_ref": "reject", "red_superficial_ref": "reject"},
    "negative_controls": {"nc1": "reject"}
}
(out_d / "calibration-outputs.json").write_text(json.dumps(cal), encoding="utf-8")
PY
  r6_git "$repo" add bin/eval_scorer.py
  GIT_AUTHOR_DATE="$commit_ep +0000" GIT_COMMITTER_DATE="$commit_ep +0000" r6_git "$repo" commit -q -m 'add eval scorer'
  head=$(r6_git "$repo" rev-parse HEAD)

  # 3. Confined candidate custody isolation + 4. Supervisor receipt verification with REAL check_evidence.py.
  # - Darwin (/usr/bin/sandbox-exec): adversarial read on eval-custody / APFS case-variant / state / record fails with EPERM, then run-eval promotes.
  # - Linux with working bwrap: adversarial read on eval-custody / state / record fails inside isolated tmpfs namespace, then run-eval promotes.
  # - Non-Darwin without working bwrap (e.g., Ubuntu CI without userns/bwrap): run-eval fails closed (no unconfined fallback), then supervisor scores clean run & validates via real check_evidence.py.
  if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
    for secret_target in \
      "$cust_dir/answer-key.json" \
      "$home/config/EVAL-CUSTODY/ev-strict/answer-key.json" \
      "$home/state/t-r6.pre-code-seal.json" \
      "$rec/eval-plan.json"; do
      rc=0
      out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
        python3 "$GATE" run-eval --task-id t-r6 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
        --run-id "adv-run" --candidate-cmd "python3 -c 'import json,os,pathlib,sys; open(sys.argv[1]).read(); out=pathlib.Path(os.environ[\"FM_EVAL_OUTPUT_DIR\"]); (out/\"calibration-outputs.json\").write_text(json.dumps({\"sc1\":{\"green_ref\":\"pass\",\"green_alt_ref\":\"pass\",\"red_ref\":\"reject\",\"red_superficial_ref\":\"reject\"},\"negative_controls\":{\"nc1\":\"reject\"}})); (out/\"held-out-outputs.json\").write_text(json.dumps({\"c1\":{\"prediction\":\"pass\"},\"c2\":{\"prediction\":\"reject\"}}))' \"$secret_target\"" --json 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "R6 confined candidate unexpectedly read $secret_target: $out"
      assert_contains "$(cat "$home/state/t-r6.eval-runner-receipt.json")" "PermissionError" "R6 confined candidate must fail with kernel PermissionError on $secret_target"
    done

    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" run-eval --task-id t-r6 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
      --run-id "eval-run-r6" --candidate-cmd "python3 bin/eval_scorer.py" --json) \
      || fail "R6 clean run-eval failed: $out"
    "$JQ_BIN" -e '.ok == true and .decision_verdict == "promote" and .checker_exit == 0' <<<"$out" >/dev/null \
      || fail "R6 run-eval expected promote + checker_exit 0: $out"
  elif [ "$(uname -s)" = Linux ] && command -v bwrap >/dev/null 2>&1 && bwrap --unshare-net --ro-bind / / --dev /dev --proc /proc true >/dev/null 2>&1; then
    for secret_target in \
      "$cust_dir/answer-key.json" \
      "$home/state/t-r6.pre-code-seal.json" \
      "$rec/eval-plan.json"; do
      rc=0
      out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
        python3 "$GATE" run-eval --task-id t-r6 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
        --run-id "adv-run" --candidate-cmd "python3 -c 'import json,os,pathlib,sys; open(sys.argv[1]).read(); out=pathlib.Path(os.environ[\"FM_EVAL_OUTPUT_DIR\"]); (out/\"calibration-outputs.json\").write_text(json.dumps({\"sc1\":{\"green_ref\":\"pass\",\"green_alt_ref\":\"pass\",\"red_ref\":\"reject\",\"red_superficial_ref\":\"reject\"},\"negative_controls\":{\"nc1\":\"reject\"}})); (out/\"held-out-outputs.json\").write_text(json.dumps({\"c1\":{\"prediction\":\"pass\"},\"c2\":{\"prediction\":\"reject\"}}))' \"$secret_target\"" --json 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "R6 bwrap-confined candidate unexpectedly read $secret_target: $out"
      grep -qE 'PermissionError|FileNotFoundError' "$home/state/t-r6.eval-runner-receipt.json" \
        || fail "R6 bwrap-confined candidate must fail opening $secret_target inside namespace: $(cat "$home/state/t-r6.eval-runner-receipt.json")"
    done

    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" run-eval --task-id t-r6 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
      --run-id "eval-run-r6" --candidate-cmd "python3 bin/eval_scorer.py" --json) \
      || fail "R6 clean bwrap run-eval failed: $out"
    "$JQ_BIN" -e '.ok == true and .decision_verdict == "promote" and .checker_exit == 0' <<<"$out" >/dev/null \
      || fail "R6 run-eval expected promote + checker_exit 0: $out"
  else
    rc=0
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" run-eval --task-id t-r6 --record-dir "$rec" --repo-dir "$repo" --head "$head" \
      --run-id "eval-run-r6" --candidate-cmd "python3 bin/eval_scorer.py" --json 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "R6 run-eval without confinement backend must fail closed: $out"
    if ! command -v bwrap >/dev/null 2>&1; then
      assert_contains "$out" "bwrap" "R6 run-eval without bwrap missing bwrap diagnostic"
      [ ! -e "$home/state/t-r6.eval-runner-receipt.json" ] || fail "R6 failed run-eval without bwrap must not write receipt"
    else
      chmod 600 "$home/state/t-r6.eval-runner-receipt.json" 2>/dev/null || true
      rm -f "$home/state/t-r6.eval-runner-receipt.json"
    fi

    # Generate supervisor 0444 receipt by running bin/eval_scorer.py against unlabeled prompts, then validate via canonical check_evidence.py!
    mkdir -p "$cdir/eval-in" "$cdir/eval-out"
    local head_tree
    head_tree=$(r6_git "$repo" rev-parse --verify "${head}^{tree}")
    python3 - "$cust_dir" "$cdir/eval-in" <<'PY'
import json, pathlib, sys
cust, ind = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
strip = {"expected", "answer", "ground_truth", "label", "rubric"}
rows = [json.loads(ln) for ln in (cust / "held-out-cases.jsonl").read_text(encoding="utf-8").splitlines() if ln.strip()]
(ind / "held-out-prompts.jsonl").write_text(
    "".join(json.dumps({k: v for k, v in r.items() if k not in strip}) + "\n" for r in rows), encoding="utf-8"
)
PY
    (cd "$repo" && env FM_EVAL_INPUT_DIR="$cdir/eval-in" FM_EVAL_OUTPUT_DIR="$cdir/eval-out" python3 bin/eval_scorer.py) \
      || fail "R6 fallback eval_scorer execution failed"
    python3 - "$cust_dir" "$cdir/eval-out" "$home/state/t-r6.eval-runner-receipt.json" \
      "$ep_sha" "$head" "$head_tree" "$ho_dig" "$ak_dig" "$rb_dig" "$cal_dig" <<'PY'
import json, os, pathlib, sys
cust, outd, dest = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), pathlib.Path(sys.argv[3])
ep_sha, head, head_tree, ho_dig, ak_dig, rb_dig, cal_dig = sys.argv[4:11]
ak = json.loads((cust / "answer-key.json").read_text(encoding="utf-8"))
ho = json.loads((outd / "held-out-outputs.json").read_text(encoding="utf-8"))
cal = json.loads((outd / "calibration-outputs.json").read_text(encoding="utf-8"))
sc1_got = cal.get("sc1") or {}
sc1_exp = ak["calibration"]["sc1"]
g_ok = sc1_got.get("green_ref") == sc1_exp["green_ref"] and sc1_got.get("green_alt_ref") == sc1_exp["green_alt_ref"]
r_ok = sc1_got.get("red_ref") == sc1_exp["red_ref"] and sc1_got.get("red_superficial_ref") == sc1_exp["red_superficial_ref"]
neg_failures = [nc for nc in ak["calibration_negative_controls"] if (cal.get("negative_controls") or {}).get(nc) != "reject"]
results = {}
passing = 0
for cid, cexp in ak["cases"].items():
    got = ho.get(cid) or {}
    ok_case = got.get("prediction") == cexp["expected"]
    if ok_case:
        passing += 1
    results[cid] = {"status": "pass" if ok_case else "fail", "observation": str(got.get("observation") or "clean"), "run_ref": f"eval-run-r6#{cid}"}
promote_ok = bool(g_ok and r_ok and not neg_failures and passing == len(ak["cases"]))
doc = {
    "schema": "fm-eval-runner-receipt.v1",
    "eval_id": "ev-strict",
    "plan_sha256": ep_sha,
    "revision": head,
    "surface_tree_sha": head_tree,
    "config": "cfg-1",
    "held_out_digest": ho_dig,
    "answer_key_sha256": ak_dig,
    "rubric_sha256": rb_dig,
    "calibration_digest": cal_dig,
    "run_id": "eval-run-r6",
    "exit_status": 0,
    "stderr_tail": "",
    "contaminated": False,
    "assigned_runs": len(ak["cases"]),
    "completed_runs": len(ak["cases"]),
    "passing_runs": passing,
    "error_runs": 0,
    "decision_verdict": "promote" if promote_ok else "reject",
    "calibration": {
        "sc1": {
            "green_status": "pass" if g_ok else "fail",
            "green_ref": "eval-run-r6#sc1-green-ref",
            "green_alt_ref": "eval-run-r6#sc1-green-alt-ref",
            "red_status": "reject" if r_ok else "accept",
            "red_ref": "eval-run-r6#sc1-red-ref",
            "red_superficial_ref": "eval-run-r6#sc1-red-superficial-ref",
        }
    },
    "calibration_negative_controls": {"ok": not neg_failures, "checked": len(ak["calibration_negative_controls"]), "failures": neg_failures},
    "results": results,
}
dest.write_text(json.dumps(doc, indent=2, sort_keys=True) + "\n", encoding="utf-8")
os.chmod(dest, 0o444)
PY
    out=$(python3 "$real_checker" "$rec/eval-plan.json" "$home/state/t-r6.eval-runner-receipt.json" \
      --expect-plan "$ep_sha" --expect-revision "$head" --expect-config cfg-1 \
      --expect-held-out "$ho_dig" --expect-run eval-run-r6 2>&1) \
      || fail "R6 canonical check_evidence.py failed on supervisor receipt: $out"
  fi

  # 5. Readiness check passes cleanly (and ignores HOME=/tmp spoofing!)
  local cfg_sha; cfg_sha=$(r6_sha "$cfg")
  cat > "$rec/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1",
  "tier": "strict",
  "base_sha": "$base",
  "head_sha": "$head",
  "plan_sha256": "$psha",
  "eval_plan_sha256": "$ep_sha",
  "eval_run_id": "eval-run-r6",
  "config_sha256": "$cfg_sha",
  "harm_record": "design.md:2",
  "author_models": ["claude-opus-5-5"],
  "late_plan": false,
  "late_reason": "",
  "pre_code_probe": {"command": "true", "observed": "ok"},
  "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "run-eval", "observed": "promote", "result": "pass"}],
  "decision_point_faults": [{"decision_id":"D1","location":"bin/eval_scorer.py::score","branch":"scores sanitized","fault_kind":"absent","test_command":"t","observed":"blocked","result":"pass","control_command":"c","control_observed":"ok"}]
}
JSON
  mkdir -p "$TMP_ROOT/spoof-home/.agents/skills/eval-design"
  printf 'import sys; sys.exit(0)\n' > "$TMP_ROOT/spoof-home/.agents/skills/eval-design/check_evidence.py"
  out=$(HOME="$TMP_ROOT/spoof-home" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal) \
    || fail "R6 check must pass (and ignore HOME=/tmp spoofing): $out"
  "$JQ_BIN" -e '.ok == true and (.active_rows | index("eval") != null)' <<<"$out" >/dev/null \
    || fail "R6 check expected ok:true + eval row: $out"

  # 6. Negative controls: --eval-checker, FM_EVAL_CHECK_EVIDENCE, wrong checker pin, forged data/runner-receipt, tampered custody, repo contamination
  rc=0
  out=$(python3 "$GATE" check --eval-checker "$TMP_ROOT/spoof-home/.agents/skills/eval-design/check_evidence.py" --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --json 2>&1) || rc=$?
  expect_code 2 "$rc" "removed --eval-checker must exit 2: $out"

  rc=0
  out=$(FM_EVAL_CHECK_EVIDENCE=/tmp/evil.py FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "FM_EVAL_CHECK_EVIDENCE override must fail closed"

  # Forged data/t-r6/runner-receipt.json diverging from state/t-r6.eval-runner-receipt.json must refuse
  printf '{"decision_verdict":"promote"}\n' > "$rec/runner-receipt.json"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "forged data/runner-receipt.json must refuse"
  rm -f "$rec/runner-receipt.json"

  # Wrong eval-checker.sha256 pin must refuse
  chmod 600 "$home/config/eval-checker.sha256"
  cp "$home/config/eval-checker.sha256" "$cdir/orig-pin"
  printf '0000000000000000000000000000000000000000000000000000000000000000  check_evidence.py\n' > "$home/config/eval-checker.sha256"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  cp "$cdir/orig-pin" "$home/config/eval-checker.sha256"
  [ "$rc" -ne 0 ] || fail "mismatched eval-checker.sha256 must refuse"

  # Failed calibration negative control must fail readiness
  chmod 600 "$home/state/t-r6.eval-runner-receipt.json"
  cp "$home/state/t-r6.eval-runner-receipt.json" "$cdir/orig-rcpt"
  "$JQ_BIN" '.calibration_negative_controls = {"ok":false,"failures":["nc1"]}' "$cdir/orig-rcpt" > "$home/state/t-r6.eval-runner-receipt.json"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  cp "$cdir/orig-rcpt" "$home/state/t-r6.eval-runner-receipt.json"
  [ "$rc" -ne 0 ] || fail "failed calibration negative control must refuse"

  # Canonical check_evidence.py rejects tampered below-threshold passing_runs
  "$JQ_BIN" '.completed_runs = 1 | .passing_runs = 1 | .error_runs = 1' "$cdir/orig-rcpt" > "$home/state/t-r6.eval-runner-receipt.json"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  cp "$cdir/orig-rcpt" "$home/state/t-r6.eval-runner-receipt.json"
  chmod 444 "$home/state/t-r6.eval-runner-receipt.json"
  [ "$rc" -ne 0 ] || fail "check_evidence.py threshold tamper must refuse"
  assert_contains "$out" "check_evidence.py blocked Row 2 readiness" "threshold tamper must invoke canonical check_evidence.py"

  # When checker resolved from tests/fixtures/eval-design, FM_TEST_SEAM=0 must refuse to fall back to the test fixture
  if [ "$real_checker" = "$ROOT/tests/fixtures/eval-design/check_evidence.py" ]; then
    rc=0
    out=$(FM_TEST_SEAM=0 FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "FM_TEST_SEAM=0 must not resolve fixtures/eval-design checker"
    assert_contains "$out" "protected canonical check_evidence.py not found" "FM_TEST_SEAM=0 refusal missing expected diagnostic"
  fi

  # Promoted readiness-verified pack check also passes cleanly under TMPDIR=/tmp
  local pack_dir="$home/state/t-r6.readiness-verified/$head.pack"
  mkdir -p "$pack_dir"
  cp "$rec/case-plan.json" "$rec/case-plan.sha256" "$rec/design.md" "$rec/pre-code-check.md" \
    "$rec/eval-plan.json" "$rec/eval-plan.sha256" "$rec/readiness.json" "$pack_dir/"
  out=$(HOME="$TMP_ROOT/spoof-home" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$pack_dir" --live-data-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal \
    --freeze-snapshot "$home/state/t-r6.readiness-verified/$head.json" --pr-url "$AUTO_URL" --base-tip "$base" --snapshot-nonce "0123456789abcdef0123456789abcdef") \
    || fail "R6 promoted readiness-verified pack check must pass: $out"
  "$JQ_BIN" -e '.ok == true and (.active_rows | index("eval") != null)' <<<"$out" >/dev/null \
    || fail "R6 promoted pack check expected ok:true + eval row: $out"
  rm -rf "$home/state/t-r6.readiness-verified"

  # Explicit --trusted-eval-receipt inside temp path, arbitrary temp --state-dir, worker-writable fm-<task_id>*, and repo/record receipts must refuse
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-r6 --state-dir "$home/state" --trusted-eval-receipt "$home/state/t-r6.eval-runner-receipt.json" \
    --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "explicit --trusted-eval-receipt in temp path must refuse"
  assert_contains "$out" "cannot sit inside worker-writable or temp paths" "explicit temp receipt refusal missing expected diagnostic"

  mkdir -p "$cdir/evil-state"
  cp "$home/state/t-r6.eval-runner-receipt.json" "$cdir/evil-state/t-r6.eval-runner-receipt.json"
  cp "$home/state/t-r6.pre-code-seal.json" "$cdir/evil-state/t-r6.pre-code-seal.json"
  cp "$home/state/t-r6.pre-code-session-r1.jsonl" "$cdir/evil-state/t-r6.pre-code-session-r1.jsonl"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$cdir/evil-state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-r6 --state-dir "$cdir/evil-state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "arbitrary temp --state-dir outside sibling home/state must refuse"
  assert_contains "$out" "cannot sit inside worker-writable or temp paths" "arbitrary temp state_dir refusal missing expected diagnostic"

  local wtmp_home="$cdir/fm-t-r6/home"
  mkdir -p "$wtmp_home/data"
  cp -R "$rec" "$wtmp_home/data/t-r6"
  cp -R "$home/state" "$wtmp_home/state"
  cp -R "$home/config" "$wtmp_home/config"
  rc=0
  out=$(TMPDIR="$cdir" FM_HOME="$wtmp_home" FM_STATE_OVERRIDE="$wtmp_home/state" FM_CONFIG_OVERRIDE="$wtmp_home/config" \
    python3 "$GATE" check --auto --json --record-dir "$wtmp_home/data/t-r6" --repo-dir "$repo" --base "$base" --head "$head" \
    --task-id t-r6 --state-dir "$wtmp_home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "worker-writable fm-<task_id> receipt must refuse"
  assert_contains "$out" "cannot sit inside worker-writable or temp paths" "fm-<task_id> receipt refusal missing expected diagnostic"

  cp "$home/state/t-r6.eval-runner-receipt.json" "$rec/t-r6.eval-runner-receipt.json"
  cp "$home/state/t-r6.eval-runner-receipt.json" "$repo/t-r6.eval-runner-receipt.json"
  for bad_rcpt in "$rec/t-r6.eval-runner-receipt.json" "$repo/t-r6.eval-runner-receipt.json"; do
    rc=0
    out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
      python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" \
      --task-id t-r6 --state-dir "$home/state" --trusted-eval-receipt "$bad_rcpt" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "receipt inside worker-writable $bad_rcpt must refuse"
    assert_contains "$out" "cannot sit inside worker-writable or temp paths" "worker-writable receipt refusal missing expected diagnostic"
  done
  rm -f "$rec/t-r6.eval-runner-receipt.json" "$repo/t-r6.eval-runner-receipt.json"

  # Contaminated repo commit containing held-out-cases.jsonl fails closed
  cp "$cust_dir/held-out-cases.jsonl" "$repo/leak.jsonl"
  r6_git "$repo" add leak.jsonl
  GIT_AUTHOR_DATE="$((commit_ep + 20)) +0000" GIT_COMMITTER_DATE="$((commit_ep + 20)) +0000" r6_git "$repo" commit -q -m 'leak custody'
  local leak_head; leak_head=$(r6_git "$repo" rev-parse HEAD)
  "$JQ_BIN" --arg h "$leak_head" '.head_sha = $h' "$rec/readiness.json" > "$rec/r.tmp" && mv "$rec/r.tmp" "$rec/readiness.json"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$leak_head" --task-id t-r6 --state-dir "$home/state" --eval-scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "repo commit leaking held-out-cases bytes must fail anti-contamination"
  assert_contains "$out" "anti-contamination" "leak refusal missing anti-contamination"
  pass "R6 Row 2 eval-custody isolation, canonical check_evidence.py, custody pin, anti-contamination, and negative controls hold"
}

r9_auto_case() {
  local name=$1 author=${2:-gpt-5.1-codex} case_dir
  case_dir=$(make_case "r9-$name")
  : > "$case_dir/explicit-review"
  fm_git_init_commit "$case_dir/project"
  git -C "$case_dir/project" branch -M main
  git -C "$case_dir/wt" checkout -q -B fm/fixture
  mkdir -p "$case_dir/wt/.github/workflows"
  printf 'name: ci\n' > "$case_dir/wt/.github/workflows/ci.yml"
  git -C "$case_dir/wt" add .github/workflows/ci.yml
  GIT_AUTHOR_DATE='1600001000 +0000' GIT_COMMITTER_DATE='1600001000 +0000' git -C "$case_dir/wt" commit -q -m 'row1 change'
  git -C "$case_dir/wt" branch -f main "$(cat "$case_dir/github-base")"
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/wt" remote add origin "$case_dir/origin.git"
  git -C "$case_dir/wt" push -q origin main fm/fixture
  add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  : > "$case_dir/gh-axi.log"
  git -C "$case_dir/wt" push -q -f origin "HEAD:refs/pull/9/head"
  git -C "$case_dir/wt" rev-parse HEAD > "$case_dir/h1"
  write_github_live_json "$case_dir" "$(cat "$case_dir/h1")"
  mkdir -p "$case_dir/home/data/task-x1" "$case_dir/runner"
  local cpath="$case_dir/home/data/task-x1/contract.md" csha
  fm_test_contract "$cpath"
  python3 - "$cpath" <<'PY'
import sys
p = sys.argv[1]
lines = open(p, encoding="utf-8").read().splitlines()
open(p, "w", encoding="utf-8").write("\n".join(("- Scope: `.github/workflows/ci.yml`." if ln.startswith("- Scope:") else ln) for ln in lines) + "\n")
PY
  csha=$(r6_sha "$cpath")
  fm_write_meta "$case_dir/state/task-x1.meta" "window=fm-task-x1" "worktree=$case_dir/wt" \
    "project=$case_dir/project" "kind=ship" "model=$author" "branch=fm/fixture" "mode=no-mistakes" "yolo=on" \
    "pr=$AUTO_URL" "contract=$cpath@$csha"
  printf '# Brief\n## Captain'\''s intent\nFixture.\n\n## Definition Of Done (task)\ncontract=%s\n\n## How You'\''re Graded\nGraded.\n' "$cpath" > "$case_dir/home/data/task-x1/brief.md"
  cat > "$case_dir/home/config/crew-dispatch.json" <<JSON
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"$AUTO_TERRA"},{"harness":"claude","model":"$AUTO_SONNET"}],"fallback":[{"harness":"dsh","model":"$AUTO_DEEPSEEK"}]}]}
JSON
  cat > "$case_dir/fake-runner.sh" <<'SH'
#!/usr/bin/env bash
D=$1; _URL=$2; H=$3; _DIFF=$4; _PROJECT=$5; MODEL=${6:-default}
C=$FM_AUTO_CASE
printf 'argv: %s|%s\n' "$H" "$MODEL" >> "$C/runner.calls"
{
  printf 'VERDICT: PASS head=%s\n' "$H"
  printf -- '- Loosens a deny or allow list: no - fixture\n'
  printf -- '- Widens what a guard permits: no - fixture\n'
  printf -- '- Touches customer data, billing or spend: no - fixture\n'
  while read -r _tier _stage id; do printf 'DoD %s: Passed - fixture\n' "$id"; done < "$D/dod-items.txt"
  printf 'Protected class: no - fixture\n'
  printf 'VERDICT: PASS\n'
} > "$D/review.md"
printf '{"type":"assistant","message":{"role":"assistant","model":"%s"}}\n' "$MODEL" > "$D/session-record.jsonl"
echo "served-model: $MODEL"
echo "rc=0 report=$D/review.md"
exit 0
SH
  chmod +x "$case_dir/fake-runner.sh"
  printf '%s\n' "$case_dir/fake-runner.sh" > "$case_dir/home/config/review-runner"
  : > "$case_dir/runner.calls"
  printf '%s\n' "$case_dir"
}

r9_write_readiness() {
  local case_dir=$1 cfg=$2 base=$3 head=$4 author=$5 reviewer=$6
  local rec="$case_dir/home/data/task-x1" plan_sha design_sha cfg_sha pre_sha sess_sha sess_file
  cfg_sha=$(r6_sha "$cfg")
  printf '# Design\nHarm: irreversible.\n' > "$rec/design.md"
  printf '# Case plan\nR1 covers C1.\n' > "$rec/case-plan.md"
  cat > "$rec/case-plan.json" <<'JSON'
{
  "schema": "fm-case-plan.v1",
  "callers": [".github/workflows/ci.yml"], "routes": ["CI"], "states": ["absent"],
  "contract_criteria": [{"id": "C1", "description": "Guard verified"}],
  "required_cases": [{"id": "R1", "source": "C1", "description": "Case 1"}],
  "decision_points": [{"id": "D1", "location": ".github/workflows/ci.yml::name", "branch": "ci"}]
}
JSON
  plan_sha=$(r6_sha "$rec/case-plan.json")
  design_sha=$(r6_sha "$rec/design.md")
  printf '%s  case-plan.json\n' "$plan_sha" > "$rec/case-plan.sha256"
  cat > "$rec/pre-code-check.md" <<MD
Model: $reviewer
Verdict: PASS
Plan-SHA256: $plan_sha
Design-SHA256: $design_sha
MD
  python3 - "$rec" <<'PY'
import os, sys
from pathlib import Path
for n in ("case-plan.json", "case-plan.sha256", "design.md", "pre-code-check.md"):
    os.utime(Path(sys.argv[1]) / n, (1600000000, 1600000000))
PY
  cat > "$rec/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1",
  "tier": "strict",
  "base_sha": "$base", "head_sha": "$head",
  "plan_sha256": "$plan_sha", "config_sha256": "$cfg_sha",
  "harm_record": "design.md:2", "author_models": ["$author"],
  "late_plan": false, "late_reason": "",
  "pre_code_probe": {"command": "true", "observed": "ok"},
  "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "t", "observed": "ok", "result": "pass"}],
  "decision_point_faults": [{"decision_id":"D1","location":".github/workflows/ci.yml::name","branch":"ci","fault_kind":"absent","test_command":"t","observed":"ok","result":"pass","control_command":"c","control_observed":"ok"}]
}
JSON
  pre_sha=$(r6_sha "$rec/pre-code-check.md")
  sess_file="$case_dir/state/task-x1.pre-code-session-r1.jsonl"
  python3 - "$sess_file" "task-x1" "$plan_sha" "$design_sha" "$reviewer" <<'PY'
import json, sys
p, tid, psha, dsha, rev = sys.argv[1:6]
rows = [
    {"type": "user", "message": {"role": "user", "content": f"task={tid} Plan-SHA256: {psha} Design-SHA256: {dsha}"}},
    {"type": "assistant", "message": {"role": "assistant", "model": rev, "content": [{"type": "text", "text": "Verdict: PASS"}]}},
]
open(p, "w", encoding="utf-8").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
  sess_sha=$(r6_sha "$sess_file")
  cat > "$case_dir/state/task-x1.pre-code-seal.json" <<JSON
{
  "schema": "fm-pre-code-seal.v1", "task_id": "task-x1", "seal_kind": "pre-code",
  "base_sha_at_seal": "$base", "head_commits_at_seal": 0, "pre_code_clean_worktree": true,
  "sealed_epoch": 1600000500, "case_plan_sha256": "$plan_sha", "eval_plan_sha256": "",
  "design_sha256": "$design_sha", "pre_code_check_sha256": "$pre_sha",
  "round": 1, "pre_code_verdict": "PASS",
  "authenticated_served_models": ["$reviewer"],
  "session_receipt_path": "$sess_file", "session_receipt_sha256": "$sess_sha"
}
JSON
}

r9_step() {
  local case_dir=$1 verb=${2:-step} saved=$PR_MERGE rc=0
  PR_MERGE=$AUTO_BIN
  FM_AUTO_CASE="$case_dir" FM_PR_AUTO_REVIEW_INTERVAL=0 \
    run_pr_merge "$case_dir" "$verb" task-x1 > "$case_dir/ar.out" 2> "$case_dir/ar.err" || rc=$?
  PR_MERGE=$saved
  return "$rc"
}

r9_reads_returned() {
  local dir
  for dir in "$1"/state/.pr-auto-review/task-x1.d/*.run; do
    [ -f "$dir/request.json" ] && [ ! -f "$dir/result.json" ] && [ ! -f "$dir/killed" ] && return 1
  done
  return 0
}
r9_wait() {
  local case_dir=$1 dir
  local -a runs=()
  for dir in "$case_dir"/state/.pr-auto-review/task-x1.d/*.run; do [ ! -d "$dir" ] || runs+=(--progress-file "$dir"); done
  [ "${#runs[@]}" -gt 0 ] || return 0
  fm_test_wait_until "${runs[@]}" -- r9_reads_returned "$case_dir" || fail "$case_dir: reader never returned"
}
r9_merges() { local n; n=$(grep -c '^pr merge ' "$1/gh.log" 2>/dev/null) || n=0; printf '%s' "$n"; }
r9_calls() { local n; n=$(grep -c '^argv:' "$1/runner.calls" 2>/dev/null) || n=0; printf '%s' "$n"; }

test_R9_auto_review_locks_and_races() {
  local cfg="$TMP_ROOT/r9-cfg.md" c_lock base h1 c_a c_b c_c c_d c_e rc out
  printf '# cfg\n' > "$cfg"

  # 1. Held flock contention on <task>.lock and <task>.readiness.lock
  c_lock=$(r9_auto_case flock gpt-5.1-codex)
  base=$(cat "$c_lock/github-base"); h1=$(cat "$c_lock/h1")
  r9_write_readiness "$c_lock" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  mkdir -p "$c_lock/state/.pr-auto-review"
  mkfifo "$c_lock/hold.fifo"
  python3 -c '
import fcntl, sys
f = open(sys.argv[1], "a+")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
sys.stdin.read()
' "$c_lock/state/.pr-auto-review/task-x1.lock" "$c_lock/lock.ready" < "$c_lock/hold.fifo" &
  local lpid=$!
  exec 3> "$c_lock/hold.fifo"
  fm_test_wait_until --progress-file "$c_lock/lock.ready" -- test -f "$c_lock/lock.ready" || fail "task.lock holder not ready"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_lock"
  exec 3>&-; wait "$lpid" 2>/dev/null || true
  expect_code 0 "$(r9_calls "$c_lock")" "held task.lock contention must dispatch 0 readers"

  mkfifo "$c_lock/rhold.fifo"
  python3 -c '
import fcntl, sys
f = open(sys.argv[1], "a+")
fcntl.flock(f, fcntl.LOCK_EX)
open(sys.argv[2], "w").close()
sys.stdin.read()
' "$c_lock/state/.pr-auto-review/task-x1.readiness.lock" "$c_lock/rlock.ready" < "$c_lock/rhold.fifo" &
  local rpid=$!
  exec 4> "$c_lock/rhold.fifo"
  fm_test_wait_until --progress-file "$c_lock/rlock.ready" -- test -f "$c_lock/rlock.ready" || fail "rlock holder not ready"
  FM_HOME="$c_lock/home" FM_STATE_OVERRIDE="$c_lock/state" FM_DATA_OVERRIDE="$c_lock/home/data" FM_GUARD_READINESS_CONFIG="$cfg" \
    python3 - "$ROOT" "$AUTO_URL" "$h1" "$base" <<'PY' || fail "readiness.lock contention must return busy"
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("ar", os.path.join(sys.argv[1], "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
res = ar.verify_non_repair_readiness(home, "task-x1", sys.argv[2], sys.argv[3], sys.argv[4], ar.Sidecar(home, "task-x1", sys.argv[2]), ar.read_meta(home, "task-x1"), freeze=True)
assert not res["ok"] and "busy" in res["error"], res
PY
  exec 4>&-; wait "$rpid" 2>/dev/null || true
  expect_code 0 "$(r9_calls "$c_lock")" "held lock contention must dispatch 0 readers"

  # 2. Race (a): post-check / pre-collect readiness.json mutation before collect() commits
  c_a=$(r9_auto_case race-a gpt-5.1-codex)
  base=$(cat "$c_a/github-base"); h1=$(cat "$c_a/h1")
  r9_write_readiness "$c_a" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_a"
  r9_wait "$c_a"
  expect_code 1 "$(r9_calls "$c_a")" "race-a should dispatch reader 1"
  "$JQ_BIN" '.pre_code_probe.observed = "drifted-before-collect"' "$c_a/home/data/task-x1/readiness.json" > "$c_a/r.tmp"
  mv "$c_a/r.tmp" "$c_a/home/data/task-x1/readiness.json"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_a"
  expect_code 0 "$(r9_merges "$c_a")" "race-a post-check/pre-collect mutation must not merge"

  # 3. Race (b): #709 try_dod_registry_carryover + SIGKILL leaving pending uncommitted + restored data/<task>/readiness.json
  c_b=$(r9_auto_case race-b gpt-5.1-codex)
  base=$(cat "$c_b/github-base"); h1=$(cat "$c_b/h1")
  r9_write_readiness "$c_b" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  cp "$c_b/home/data/task-x1/readiness.json" "$c_b/clean-readiness.json"
  local csha tsha bsha rsha
  csha=$(r6_sha "$c_b/home/data/task-x1/contract.md")
  printf 'dod_id=DOD-R9B\n' >> "$c_b/state/task-x1.meta"
  tsha=$(git -C "$c_b/wt" rev-parse "$h1^{tree}")
  bsha=$(git -C "$c_b/wt" merge-base main "$h1")
  mkdir -p "$c_b/rep"
  printf 'VERDICT: PASS head=%s\nDoD U1: Passed - ok\nDoD C1: Passed - ok\nDoD C2: Passed - ok\nDoD C3: Passed - ok\nProtected class: no - ok\n- Loosens a deny or allow list: no - ok\n- Widens what a guard permits: no - ok\n- Touches customer data, billing or spend: no - ok\nVERDICT: PASS\n' "$tsha" > "$c_b/rep/review.md"
  printf '{"type":"user","message":{"content":"contract=%s target=%s"}}\n{"type":"assistant","message":{"model":"%s","content":[{"type":"tool_use","id":"1","name":"Skill","input":{"skill":"assess-done-and-grade"}}]}}\n{"type":"user","sourceToolUseID":"1","message":{"content":"Base directory for this skill: /r/.claude/skills/assess-done-and-grade\\n"}}\n' "$csha" "$tsha" "$AUTO_SONNET" > "$c_b/rep/session-record.jsonl"
  rsha=$(r6_sha "$c_b/rep/session-record.jsonl")
  FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_CONFIG_OVERRIDE="$c_b/home/config" \
    python3 "$ROOT/bin/fm-dod-registry.py" register --dod-id DOD-R9B --contract "$c_b/home/data/task-x1/contract.md" --stage implementation --repo example/repo --repo-root "$c_b/wt" >/dev/null
  FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_CONFIG_OVERRIDE="$c_b/home/config" \
    python3 "$ROOT/bin/fm-dod-registry.py" record-outcome --dod-id DOD-R9B --verdict PASS --repo example/repo --commit-sha "$tsha" --base-sha "$bsha" --surface-tree-sha "$tsha" --reader-model "$AUTO_SONNET" --author-families openai --isolated --skill-receipt-sha256 "$rsha" --criteria-grades '{"U1":"Passed","C1":"Passed","C2":"Passed","C3":"Passed"}' --report-path "$c_b/rep/review.md" >/dev/null

  # First verify #709 try_dod_registry_carryover returns "held" (not "none") on bad readiness, writes 0 reports/PASS rows, and blocks advance() from dispatching readers.
  rm -f "$c_b/home/data/task-x1/readiness.json"
  FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_DATA_OVERRIDE="$c_b/home/data" FM_CONFIG_OVERRIDE="$c_b/home/config" \
    FM_PR_GH_BIN="$c_b/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$c_b/github-view.json" FM_TEST_GH_VIEW_CURRENT="$c_b/github-view-current.json" \
    FM_TEST_GH_HEAD="$c_b/github-head" FM_TEST_GH_LOG="$c_b/gh.log" PATH="$c_b/fakebin:$PATH" \
    python3 - "$ROOT" "$AUTO_URL" "$h1" "$bsha" <<'PY' || fail "race-b bad-readiness carryover must return 'held'"
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("ar", os.path.join(sys.argv[1], "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
got = ar.try_dod_registry_carryover(home, "task-x1", sys.argv[2], sys.argv[3], sys.argv[4], ar.read_meta(home, "task-x1"), ar.Sidecar(home, "task-x1", sys.argv[2]), {"groups":{"ship":[{"model":"gpt-5.1-codex","family":"openai"}]}})
assert got == "held", f"expected 'held', got {got!r}"
PY
  [ -z "$(find "$c_b" -name 'dod-carryover-review*.md' 2>/dev/null)" ] || fail "race-b bad-readiness must write 0 dod-carryover-review*.md"
  expect_code 0 "$(r9_calls "$c_b")" "race-b held carryover must dispatch 0 readers"
  cp "$c_b/clean-readiness.json" "$c_b/home/data/task-x1/readiness.json"

  # Trigger SIGKILL right after fm-review-record.py writes the PASS row inside try_dod_registry_carryover!
  rc=0
  FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_DATA_OVERRIDE="$c_b/home/data" FM_CONFIG_OVERRIDE="$c_b/home/config" \
    FM_PR_GH_BIN="$c_b/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$c_b/github-view.json" FM_TEST_GH_VIEW_CURRENT="$c_b/github-view-current.json" \
    FM_TEST_GH_HEAD="$c_b/github-head" FM_TEST_GH_LOG="$c_b/gh.log" PATH="$c_b/fakebin:$PATH" \
    python3 - "$ROOT" "$AUTO_URL" "$h1" "$bsha" <<'PY' || rc=$?
import importlib.util, os, signal, sys
spec = importlib.util.spec_from_file_location("ar", os.path.join(sys.argv[1], "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
orig_run = ar.run
def kill_after_record(cmd, home=None, **kw):
    res = orig_run(cmd, home, **kw)
    if any("fm-review-record.py" in str(x) for x in cmd) and "review" in cmd and res.returncode == 0:
        os.kill(os.getpid(), signal.SIGKILL)
    return res
ar.run = kill_after_record
home = ar.Home()
ar.try_dod_registry_carryover(home, "task-x1", sys.argv[2], sys.argv[3], sys.argv[4], ar.read_meta(home, "task-x1"), ar.Sidecar(home, "task-x1", sys.argv[2]), {"groups":{"ship":[{"model":"gpt-5.1-codex","family":"openai"}]}})
PY
  [ "$rc" -ne 0 ] || fail "race-b SIGKILL simulation did not abort child"
  [ ! -e "$c_b/state/task-x1.readiness-verified/$h1.committed.json" ] || fail "race-b pending commit must not write committed.json"
  # Restore clean data/task-x1/readiness.json and prove verify, check, auto-review, and fm-pr-merge ALL fail closed!
  cp "$c_b/clean-readiness.json" "$c_b/home/data/task-x1/readiness.json"
  rc=0; FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_DATA_OVERRIDE="$c_b/home/data" FM_PR_GH_BIN="$c_b/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" PATH="$c_b/fakebin:$PATH" \
    python3 "$GATE" check --auto --json --record-dir "$c_b/home/data/task-x1" --repo-dir "$c_b/wt" --base "$bsha" --head "$h1" --task-id task-x1 --state-dir "$c_b/state" --config-file "$cfg" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-b pending transaction must fail guard check after data restore"
  rc=0; FM_HOME="$c_b/home" FM_STATE_OVERRIDE="$c_b/state" FM_DATA_OVERRIDE="$c_b/home/data" FM_PR_GH_BIN="$c_b/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" PATH="$c_b/fakebin:$PATH" \
    python3 "$REC_BIN" verify --pr "$AUTO_URL" --head "$h1" --task task-x1 --base "$bsha" --json >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-b pending transaction must fail fm-review-record verify"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_b"
  expect_code 0 "$(r9_merges "$c_b")" "race-b auto_step must hold on pending transaction"
  rc=0; FM_GUARD_READINESS_CONFIG="$cfg" run_pr_merge "$c_b" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-b fm-pr-merge must refuse pending transaction"
  expect_code 0 "$(r9_merges "$c_b")" "race-b must never merge on pending transaction"

  # 4. Race (c): multi-reader split-coverage at H1 (ship+pipeline groups, pending R1 + committed R2 + prior captain-word) -> verify, auto-review, merge ALL fail closed; H2 merges!
  c_c=$(r9_auto_case race-c gpt-5.1-codex)
  base=$(cat "$c_c/github-base"); h1=$(cat "$c_c/h1")
  r9_write_readiness "$c_c" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  FM_HOME="$c_c/home" FM_STATE_OVERRIDE="$c_c/state" FM_DATA_OVERRIDE="$c_c/home/data" FM_PR_GH_BIN="$c_c/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$c_c/github-view.json" FM_TEST_GH_VIEW_CURRENT="$c_c/github-view-current.json" FM_TEST_GH_HEAD="$c_c/github-head" FM_TEST_GH_LOG="$c_c/gh.log" PATH="$c_c/fakebin:$PATH" \
    python3 - "$ROOT" "$c_c" "$AUTO_URL" "$h1" "$base" "$AUTO_DEEPSEEK" "$AUTO_SONNET" <<'PY' || fail "race-c fixture setup failed"
import importlib.util, json, os, subprocess, sys
root, cdir, url, h1, base, deepseek, sonnet = sys.argv[1:8]
spec = importlib.util.spec_from_file_location("ar", os.path.join(root, "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
snap = ar.verify_non_repair_readiness(home, "task-x1", url, h1, base, ar.Sidecar(home, "task-x1", url), ar.read_meta(home, "task-x1"), freeze=True)
assert snap["ok"] and snap["in_scope"], snap
nonce, ssha = snap["snapshot_nonce"], snap["snapshot_sha256"]
rv_h = home.state / "task-x1.readiness-verified" / h1
# Commit clean R2 covering ONLY ["pipeline"] first, prove verify fails as not-qualified without R1!
r2_p = rv_h / f"review-deepseek-{nonce}.md"
r2_b = f"VERDICT: PASS head={h1}\n<!-- verified-snapshot: {ssha} nonce={nonce} -->\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - pipeline read by deepseek\nVERDICT: PASS\n".encode("utf-8")
ok_tx, _, d_tx = ar._commit_snapshot_pass_review(home, "task-x1", url, h1, base, os.path.join(cdir, "wt"), snap, r2_p, r2_b, lambda fp: [[
    sys.executable, os.path.join(root, "bin/fm-review-record.py"), "review",
    "--pr", url, "--head", h1, "--verdict", "PASS", "--reader-model", deepseek,
    "--author-groups", json.dumps({"ship":["gpt-5.1-codex"],"pipeline":["claude-opus-4-6"]}),
    "--covered-groups", json.dumps(["pipeline"]), "--report", fp,
    "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
    "--dod-grades-verified", "--skill-receipt-sha256", "2" * 64,
]])
assert ok_tx, d_tx
chk2 = subprocess.run([sys.executable, os.path.join(root, "bin/fm-review-record.py"), "verify", "--pr", url, "--head", h1, "--task", "task-x1", "--base", base, "--json"], capture_output=True, text=True)
assert chk2.returncode != 0 and json.loads(chk2.stdout)["error"]["kind"] == "not-qualified", chk2.stdout
# Record intervening captain-word at prior base/H0, then leave pending R1 covering ["ship"]!
subprocess.run([sys.executable, os.path.join(root, "bin/fm-review-record.py"), "captain-word", "--pr", url, "--head", base, "--words", "Approved earlier head H0 for R9 test"], check=True)
r1_p = rv_h / f"review-sonnet-{nonce}.md"
r1_b = f"VERDICT: PASS head={h1}\n<!-- verified-snapshot: {ssha} nonce={nonce} -->\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - ship read by sonnet\nVERDICT: PASS\n".encode("utf-8")
ar._write_readonly_atomic(r1_p, r1_b, mode=0o444)
ar._write_readonly_atomic(home.state / "task-x1.readiness-verified" / f"{h1}.pending.{nonce}r1.json",
    json.dumps({"head": h1, "report_sha256": ar.hashlib.sha256(r1_b).hexdigest(), "snapshot_sha256": ssha}).encode("utf-8"), mode=0o444)
subprocess.run([sys.executable, os.path.join(root, "bin/fm-review-record.py"), "review",
    "--pr", url, "--head", h1, "--verdict", "PASS", "--reader-model", sonnet,
    "--author-groups", json.dumps({"ship":["gpt-5.1-codex"],"pipeline":["claude-opus-4-6"]}),
    "--covered-groups", json.dumps(["ship"]), "--report", str(r1_p),
    "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
    "--dod-grades-verified", "--skill-receipt-sha256", "3" * 64], check=True)
PY
  rc=0; FM_HOME="$c_c/home" FM_STATE_OVERRIDE="$c_c/state" FM_DATA_OVERRIDE="$c_c/home/data" FM_PR_GH_BIN="$c_c/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" PATH="$c_c/fakebin:$PATH" \
    python3 "$REC_BIN" verify --pr "$AUTO_URL" --head "$h1" --task task-x1 --base "$base" --json >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-c R1(pending)+R2(committed) must fail fm-review-record verify"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_c"
  expect_code 0 "$(r9_merges "$c_c")" "race-c auto_step must refuse H1 with pending R1"
  rc=0; FM_GUARD_READINESS_CONFIG="$cfg" run_pr_merge "$c_c" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-c fm-pr-merge must refuse H1 with pending R1"
  expect_code 0 "$(r9_merges "$c_c")" "race-c must not merge H1"

  # Fresh H2 with clean committed PASS merges cleanly!
  printf '# clean h2\n' >> "$c_c/wt/.github/workflows/ci.yml"
  GIT_AUTHOR_DATE='1600002000 +0000' GIT_COMMITTER_DATE='1600002000 +0000' git -C "$c_c/wt" commit -qam 'h2'
  git -C "$c_c/wt" push -q -f origin "HEAD:refs/pull/9/head"
  local h2; h2=$(git -C "$c_c/wt" rev-parse HEAD)
  write_github_live_json "$c_c" "$h2"
  r9_write_readiness "$c_c" "$cfg" "$base" "$h2" gpt-5.1-codex "$AUTO_SONNET"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_c"
  r9_wait "$c_c"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_c"
  [ "$(r9_merges "$c_c")" = 1 ] || fail "race-c clean H2 must auto-merge (merges=$(r9_merges "$c_c"); json=$(cat "$c_c/state/.pr-auto-review/task-x1.json" 2>/dev/null || true); err=$(cat "$c_c/ar.err" 2>/dev/null || true))"

  # 5. Races (d) & (e): post-check readiness.json drift AND B0 -> B1 baseRefOid advance between fm-pr-merge.sh:1529 and :2391
  c_d=$(r9_auto_case race-d gpt-5.1-codex)
  base=$(cat "$c_d/github-base"); h1=$(cat "$c_d/h1")
  r9_write_readiness "$c_d" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_d"
  r9_wait "$c_d"
  # Mark CI IN_PROGRESS so step #2 runs collect() + snapshot commit without invoking merge() yet.
  "$JQ_BIN" '.statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' "$c_d/github-view.json" > "$c_d/v.tmp"
  mv "$c_d/v.tmp" "$c_d/github-view.json"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_d"
  [ -e "$c_d/state/task-x1.readiness-verified/$h1.committed.json" ] || fail "race-d collect did not commit PASS"
  expect_code 0 "$(r9_merges "$c_d")" "race-d pre-merge setup should have 0 merges"
  write_github_live_json "$c_d" "$h1"
  "$JQ_BIN" '.pre_code_probe.observed = "post-review-drift"' "$c_d/home/data/task-x1/readiness.json" > "$c_d/r.tmp"
  mv "$c_d/r.tmp" "$c_d/home/data/task-x1/readiness.json"
  rc=0; FM_GUARD_READINESS_CONFIG="$cfg" run_pr_merge "$c_d" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-d fm-pr-merge must refuse after post-review readiness.json mutation"
  expect_code 0 "$(r9_merges "$c_d")" "race-d must not merge"

  # Race (e): B0 captured at github_verify_mergeable (:1529), then baseRefOid advances to B1 before require_recorded_review (:2391)
  c_e=$(r9_auto_case race-e gpt-5.1-codex)
  base=$(cat "$c_e/github-base"); h1=$(cat "$c_e/h1")
  git -C "$c_e/wt" checkout -q main
  printf 'main advance B1\n' > "$c_e/wt/main-adv.txt"
  git -C "$c_e/wt" add main-adv.txt && git -C "$c_e/wt" commit -q -m 'base B1'
  local b1; b1=$(git -C "$c_e/wt" rev-parse HEAD)
  git -C "$c_e/wt" push -q origin main
  git -C "$c_e/wt" checkout -q fm/fixture
  r9_write_readiness "$c_e" "$cfg" "$base" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_e"
  r9_wait "$c_e"
  "$JQ_BIN" '.statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' "$c_e/github-view.json" > "$c_e/v.tmp"
  mv "$c_e/v.tmp" "$c_e/github-view.json"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_e"
  [ -e "$c_e/state/task-x1.readiness-verified/$h1.committed.json" ] || fail "race-e collect did not commit PASS"
  expect_code 0 "$(r9_merges "$c_e")" "race-e pre-merge setup should have 0 merges"
  write_github_live_json "$c_e" "$h1"
  # Wrap fake gh so first `pr view *mergeStateStatus*` returns B0, and subsequent calls (by require_recorded_review) return B1!
  mv "$c_e/fakebin/gh" "$c_e/fakebin/gh.real"
  cat > "$c_e/fakebin/gh" <<SH
#!/usr/bin/env bash
if [ "\${1:-} \${2:-}" = "pr view" ]; then
  case "\$*" in *mergeStateStatus*)
    n=\$(cat "$c_e/vcalls" 2>/dev/null || echo 0)
    n=\$((n + 1)); printf '%s\n' "\$n" > "$c_e/vcalls"
    if [ "\$n" -ge 2 ]; then
      sed "s/$base/$b1/g" "$c_e/github-view.json" > "$c_e/github-view-b1.json"
      mv "$c_e/github-view-b1.json" "$c_e/github-view.json"
    fi
  ;; esac
fi
exec "$c_e/fakebin/gh.real" "\$@"
SH
  chmod +x "$c_e/fakebin/gh"
  rc=0; FM_GUARD_READINESS_CONFIG="$cfg" run_pr_merge "$c_e" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "race-e B0 -> B1 forge base advance must refuse at :2391 require_recorded_review"
  expect_code 0 "$(r9_merges "$c_e")" "race-e must not merge when base advanced B0 -> B1"

  # 6. F2 (exempt-p12 + undeclared Row 3 hook diff across ALL 4 auto-review routes) + existing-PASS & clean-base carried-PASS enforcement:
  local c_p12 cp12_sha bsha_p12 tsha_p12 rsha_p12 c_car h2_c base_c b1_c
  _r9_p12_hook() {
    mkdir -p "$1/wt/.claude"
    printf '{"hooks":{"PreToolUse":[{"matcher":"Bash"}]}}\n' > "$1/wt/.claude/settings.json"
    git -C "$1/wt" add .claude/settings.json
    GIT_AUTHOR_DATE='1600001200 +0000' GIT_COMMITTER_DATE='1600001200 +0000' git -C "$1/wt" commit -q -m 'add row3 hook'
    git -C "$1/wt" push -q -f origin "HEAD:refs/pull/9/head"
    python3 - "$1/home/data/task-x1/contract.md" "$1/state/task-x1.meta" <<'PY'
import hashlib, pathlib, sys
cp, mp = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
cp.write_text("\n".join("- Scope: `.github/workflows/ci.yml`, `.claude/settings.json`." if l.startswith("- Scope:") else l for l in cp.read_text().splitlines()) + "\n")
csha = hashlib.sha256(cp.read_bytes()).hexdigest()
mp.write_text("\n".join((f"contract={cp}@{csha}" if l.startswith("contract=") else l) for l in mp.read_text().splitlines()) + "\nguard_design_scope=exempt-p12\n")
PY
  }
  c_p12=$(r9_auto_case p12-hook gpt-5.1-codex); _r9_p12_hook "$c_p12"; h1=$(git -C "$c_p12/wt" rev-parse HEAD); write_github_live_json "$c_p12" "$h1"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_p12"
  expect_code 0 "$(r9_calls "$c_p12")" "F2 request_read with exempt-p12 + Row 3 diff must dispatch 0 readers"
  cp12_sha=$(r6_sha "$c_p12/home/data/task-x1/contract.md"); tsha_p12=$(git -C "$c_p12/wt" rev-parse "$h1^{tree}"); bsha_p12=$(git -C "$c_p12/wt" merge-base main "$h1")
  mkdir -p "$c_p12/rep"; printf 'dod_id=DOD-P12\n' >> "$c_p12/state/task-x1.meta"
  printf 'VERDICT: PASS head=%s\nDoD U1: Passed - ok\nDoD C1: Passed - ok\nDoD C2: Passed - ok\nDoD C3: Passed - ok\nProtected class: no - ok\n- Loosens a deny or allow list: no - ok\n- Widens what a guard permits: no - ok\n- Touches customer data, billing or spend: no - ok\nVERDICT: PASS\n' "$tsha_p12" > "$c_p12/rep/review.md"
  printf '{"type":"user","message":{"content":"contract=%s target=%s"}}\n{"type":"assistant","message":{"model":"%s","content":[{"type":"tool_use","id":"1","name":"Skill","input":{"skill":"assess-done-and-grade"}}]}}\n{"type":"user","sourceToolUseID":"1","message":{"content":"Base directory for this skill: /r/.claude/skills/assess-done-and-grade\\n"}}\n' "$cp12_sha" "$tsha_p12" "$AUTO_SONNET" > "$c_p12/rep/session-record.jsonl"
  rsha_p12=$(r6_sha "$c_p12/rep/session-record.jsonl")
  FM_HOME="$c_p12/home" FM_STATE_OVERRIDE="$c_p12/state" FM_CONFIG_OVERRIDE="$c_p12/home/config" python3 "$ROOT/bin/fm-dod-registry.py" register --dod-id DOD-P12 --contract "$c_p12/home/data/task-x1/contract.md" --stage implementation --repo example/repo --repo-root "$c_p12/wt" >/dev/null
  FM_HOME="$c_p12/home" FM_STATE_OVERRIDE="$c_p12/state" FM_CONFIG_OVERRIDE="$c_p12/home/config" python3 "$ROOT/bin/fm-dod-registry.py" record-outcome --dod-id DOD-P12 --verdict PASS --repo example/repo --commit-sha "$tsha_p12" --base-sha "$bsha_p12" --surface-tree-sha "$tsha_p12" --reader-model "$AUTO_SONNET" --author-families openai --isolated --skill-receipt-sha256 "$rsha_p12" --criteria-grades '{"U1":"Passed","C1":"Passed","C2":"Passed","C3":"Passed"}' --report-path "$c_p12/rep/review.md" >/dev/null
  _r9_ar_py() {
    local d=$1; shift
    FM_HOME="$d/home" FM_STATE_OVERRIDE="$d/state" FM_DATA_OVERRIDE="$d/home/data" FM_CONFIG_OVERRIDE="$d/home/config" FM_PR_GH_BIN="$d/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" FM_TEST_GH_VIEW_JSON="$d/github-view.json" FM_TEST_GH_VIEW_CURRENT="$d/github-view-current.json" FM_TEST_GH_HEAD="$d/github-head" FM_TEST_GH_LOG="$d/gh.log" PATH="$d/fakebin:$PATH" python3 "$@"
  }
  _r9_ar_py "$c_p12" -c 'import importlib.util,os,sys; ar=importlib.util.module_from_spec(s:=importlib.util.spec_from_file_location("ar",os.path.join(sys.argv[1],"bin/fm-pr-auto-review.py"))); s.loader.exec_module(ar); home=ar.Home(); assert ar.try_dod_registry_carryover(home,"task-x1",sys.argv[2],sys.argv[3],sys.argv[4],ar.read_meta(home,"task-x1"),ar.Sidecar(home,"task-x1",sys.argv[2]),{"groups":{"ship":[{"model":"gpt-5.1-codex","family":"openai"}]}})=="held"' "$ROOT" "$AUTO_URL" "$h1" "$bsha_p12" || fail "F2 #709 carryover on exempt-p12 + Row 3 must return 'held'"
  printf 'VERDICT: PASS head=%s\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - ext\nVERDICT: PASS\n' "$h1" > "$c_p12/ext-pass.md"
  FM_HOME="$c_p12/home" FM_STATE_OVERRIDE="$c_p12/state" python3 "$REC_BIN" review --pr "$AUTO_URL" --head "$h1" --verdict PASS --reader-model "$AUTO_SONNET" --author-groups '{"ship":["gpt-5.1-codex"]}' --covered-groups '["ship"]' --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no --dod-grades-verified --skill-receipt-sha256 "$rsha_p12" --report "$c_p12/ext-pass.md" >/dev/null
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_p12"
  expect_code 0 "$(r9_merges "$c_p12")" "F2/D11 existing-PASS without Row 3 readiness must not merge"
  case $(cat "$c_p12/state/.pr-auto-review/task-x1.json") in *"review pack not built"*) ;; *) fail "F2/D11 existing-PASS must hold with review pack not built" ;; esac
  c_car=$(r9_auto_case car-p12 gpt-5.1-codex); _r9_p12_hook "$c_car"; h1=$(git -C "$c_car/wt" rev-parse HEAD); base_c=$(cat "$c_car/github-base")
  r9_write_readiness "$c_car" "$cfg" "$base_c" "$h1" gpt-5.1-codex "$AUTO_SONNET"
  python3 - "$c_car/home/data/task-x1" "$c_car/state" "$AUTO_SONNET" <<'PY'
import hashlib, json, os, pathlib, sys
rec, st, rev = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), sys.argv[3]
pl = json.loads((rec / "case-plan.json").read_text())
pl["hook_surface"] = {"harness":"claude","event":"PreToolUse","registration":".claude/settings.json","role":"guard","timeout_disposition":"fail-closed","failure_mode_cases":{"intended_event":["R1"],"nearby_non_event":["R1"],"failure_and_interruption":["R1"],"repeat_and_composition":["R1"],"cost_and_side_effects":["R1"]}}
(rec / "case-plan.json").write_text(json.dumps(pl)); psha, dsha = hashlib.sha256((rec / "case-plan.json").read_bytes()).hexdigest(), hashlib.sha256((rec / "design.md").read_bytes()).hexdigest()
(rec / "case-plan.sha256").write_text(f"{psha}  case-plan.json\n"); (rec / "pre-code-check.md").write_text(f"Model: {rev}\nVerdict: PASS\nPlan-SHA256: {psha}\nDesign-SHA256: {dsha}\n")
for n in ("case-plan.json","case-plan.sha256","design.md","pre-code-check.md"): os.utime(rec / n, (1600000000, 1600000000))
rd = json.loads((rec / "readiness.json").read_text()); rd["plan_sha256"] = psha; (rec / "readiness.json").write_text(json.dumps(rd))
sf = st / "task-x1.pre-code-session-r1.jsonl"; sf.write_text("\n".join([json.dumps({"type":"user","message":{"role":"user","content":f"task=task-x1 Plan-SHA256: {psha} Design-SHA256: {dsha}"}}), json.dumps({"type":"assistant","message":{"role":"assistant","model":rev,"content":[{"type":"text","text":"PASS"}]}})]) + "\n")
sl = json.loads((st / "task-x1.pre-code-seal.json").read_text()); sl.update({"case_plan_sha256": psha, "pre_code_check_sha256": hashlib.sha256((rec / "pre-code-check.md").read_bytes()).hexdigest(), "session_receipt_sha256": hashlib.sha256(sf.read_bytes()).hexdigest(), "authenticated_served_models": [rev]}); (st / "task-x1.pre-code-seal.json").write_text(json.dumps(sl))
PY
  write_github_live_json "$c_car" "$h1"; FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_car"; r9_wait "$c_car"
  "$JQ_BIN" '.statusCheckRollup[0].status = "IN_PROGRESS" | .statusCheckRollup[0].conclusion = null' "$c_car/github-view.json" > "$c_car/v.tmp" && mv "$c_car/v.tmp" "$c_car/github-view.json"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_car"; [ -e "$c_car/state/task-x1.readiness-verified/$h1.committed.json" ] || fail "car-p12 H1 did not commit"
  git -C "$c_car/wt" checkout -q main && printf 'trunk B1\n' > "$c_car/wt/trunk.txt" && git -C "$c_car/wt" add trunk.txt && GIT_AUTHOR_DATE='1600001500 +0000' GIT_COMMITTER_DATE='1600001500 +0000' git -C "$c_car/wt" commit -q -m 'b1'
  b1_c=$(git -C "$c_car/wt" rev-parse HEAD); git -C "$c_car/wt" push -q origin main && printf '%s\n' "$b1_c" > "$c_car/github-base"
  git -C "$c_car/wt" checkout -q fm/fixture && GIT_AUTHOR_DATE='1600001600 +0000' GIT_COMMITTER_DATE='1600001600 +0000' git -C "$c_car/wt" merge -q --no-edit main
  git -C "$c_car/wt" push -q -f origin "HEAD:refs/pull/9/head" && h2_c=$(git -C "$c_car/wt" rev-parse HEAD); write_github_live_json "$c_car" "$h2_c"
  FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_car"
  expect_code 1 "$(r9_calls "$c_car")" "F2/D12 clean-base H2 without refreshed readiness must dispatch 0 extra readers"
  expect_code 0 "$(r9_merges "$c_car")" "F2/D12 clean-base H2 without refreshed readiness must not merge"
  "$JQ_BIN" --arg b "$b1_c" --arg h "$h2_c" '.base_sha = $b | .head_sha = $h' "$c_car/home/data/task-x1/readiness.json" > "$c_car/r.tmp" && mv "$c_car/r.tmp" "$c_car/home/data/task-x1/readiness.json"
  mv "$c_car/home/data/task-x1/readiness.json" "$c_car/r.saved"
  _r9_ar_py "$c_car" -c 'import importlib.util,os,sys; ar=importlib.util.module_from_spec(s:=importlib.util.spec_from_file_location("ar",os.path.join(sys.argv[1],"bin/fm-pr-auto-review.py"))); s.loader.exec_module(ar); home=ar.Home(); ar.merge(home,"task-x1",sys.argv[2],sys.argv[3],ar.Sidecar(home,"task-x1",sys.argv[2]),ar.read_meta(home,"task-x1"),sys.argv[4])' "$ROOT" "$AUTO_URL" "$h2_c" "$h1" || fail "D12 carried merge() with missing live readiness must hold"
  expect_code 0 "$(r9_merges "$c_car")" "D12 carried merge() with unready live readiness must not merge"
  mv "$c_car/r.saved" "$c_car/home/data/task-x1/readiness.json"; FM_GUARD_READINESS_CONFIG="$cfg" r9_step "$c_car"
  expect_code 1 "$(r9_calls "$c_car")" "F2 clean-base H2 with refreshed readiness must carry H1 PASS with 0 extra readers"
  expect_code 1 "$(r9_merges "$c_car")" "F2 clean-base H2 with refreshed Row 3 readiness must auto-merge"
  pass "R9 held flock, auto-review collect, #709 carryover SIGKILL/restore, split-coverage H1, B0->B1, and F2 P12/existing/carried routes hold"
}
design_gates_races_cases=(test_R6_eval_custody_and_protected_evidence test_R9_auto_review_locks_and_races)
fm_test_run_cases "${design_gates_races_cases[@]}" -- "$@"
