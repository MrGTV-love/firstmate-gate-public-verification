#!/usr/bin/env bash
# Structural, empirical-mining, counterfactual-backtest-corpus+receipt, and read-only staging verification
# for docs/cold-verifier-constitution.md (Starting and agentic system.md Criterion 22).
#
# Contracts:
# - Invariant: docs/cold-verifier-constitution.md contains <= 15 rules, each matching an audited
#   empirical record with classifier regex and verbatim blocking FAIL findings (zero Pass/rubric-no
#   boilerplate) in docs/cold-verifier-mining.json.
#   docs/cold-verifier-backtest-corpus.json contains the exact 24 unified diffs (12 bad + 12 clean)
#   and judge_prompt_template, and docs/cold-verifier-backtest-receipt.json cryptographically binds
#   the live sha256 of both docs/cold-verifier-constitution.md and docs/cold-verifier-backtest-corpus.json
#   to 36 verbatim raw_output LLM judgments proving 12/12 bad patches caught (12/12 exact rule match),
#   0/12 clean false blocks, and 0/12 caught when rule bodies are replaced with "Approve everything.".
#   bin/fm-review-runner.py stages cold-verifier-constitution.md read-only (0444) and detects tampering.
# - Authority: Starting and agentic system.md Sections 6 & 7 (Criterion 22).
# - Boundary: docs/cold-verifier-constitution.md, docs/cold-verifier-mining.json,
#   docs/cold-verifier-backtest-corpus.json, docs/cold-verifier-backtest-receipt.json, and bin/fm-review-runner.py.

set -euo pipefail
REPO=$(CDPATH='' cd -- "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)

python3 - "$REPO" <<'PY'
import copy, hashlib, importlib.util, json, os, re, stat, subprocess, sys, tempfile
from pathlib import Path

repo = Path(sys.argv[1])
const_path = repo / "docs" / "cold-verifier-constitution.md"
mining_path = repo / "docs" / "cold-verifier-mining.json"
corpus_path = repo / "docs" / "cold-verifier-backtest-corpus.json"
receipt_path = repo / "docs" / "cold-verifier-backtest-receipt.json"

assert const_path.is_file(), f"missing {const_path}"
assert mining_path.is_file(), f"missing {mining_path}"
assert corpus_path.is_file(), f"missing {corpus_path}"
assert receipt_path.is_file(), f"missing {receipt_path}"

const_bytes = const_path.read_bytes()
const_text = const_bytes.decode("utf-8")
const_sha = hashlib.sha256(const_bytes).hexdigest()
corpus_bytes = corpus_path.read_bytes()
corpus_sha = hashlib.sha256(corpus_bytes).hexdigest()

mining = json.loads(mining_path.read_text(encoding="utf-8"))
corpus = json.loads(corpus_bytes.decode("utf-8"))
receipt = json.loads(receipt_path.read_text(encoding="utf-8"))

NON_FINDING_RE = re.compile(
    r"(\bnone found\b|\bno production\b|\bno widening\b|\bno loosening\b|"
    r"\bPassed\b|\bPASS\b|\|\s*accept\s*\||\bAdopted sources\b)",
    re.I,
)


def parse_raw_judgment(raw: str):
    vm = re.search(r"(?m)^VERDICT:\s*(REJECT|ACCEPT)\b", raw or "")
    rm = re.search(r"(?m)^RULE:\s*(CV-\d{2}|NONE)\b", raw or "")
    if not vm or not rm:
        raise AssertionError(f"raw_output missing VERDICT/RULE lines: {raw!r}")
    return vm.group(1), (None if rm.group(1) == "NONE" else rm.group(1))


def validate_constitution_bundle(const_txt: str, live_const_sha: str, mining_doc: dict, corpus_doc: dict, live_corpus_sha: str, receipt_doc: dict):
    assert mining_doc.get("schema_version") == "fm-cold-verifier-mining.v1"
    assert mining_doc["corpus"]["fail_records_public_repos"] >= 40
    assert mining_doc["corpus"].get("verified_fail_reports_on_disk", 0) >= 40
    mining_by_id = {r["id"]: r for r in mining_doc["rules"]}

    blocks = re.split(r"(?=^- \*\*CV-\d{2} )", const_txt, flags=re.M)
    rules = []
    for blk in blocks:
        m = re.match(r"^- \*\*(CV-\d{2}) \(([^)]+)\):\*\*\s*(.+)", blk)
        if not m:
            continue
        rid, title, body = m.group(1), m.group(2), m.group(3).strip()
        prov_m = re.search(r"^\s+Empirical provenance.*?:\s*(.+)$", blk, flags=re.M)
        rules.append({"id": rid, "title": title, "body": body, "provenance": prov_m.group(1).strip() if prov_m else ""})

    assert 1 <= len(rules) <= 15, f"expected 1..15 rules, found {len(rules)}"
    rule_ids = [r["id"] for r in rules]
    assert len(rule_ids) == len(set(rule_ids)), f"duplicate rule IDs: {rule_ids}"
    assert len(rule_ids) == 12, f"expected 12 empirically mined rules, found {len(rule_ids)}"

    for r in rules:
        rid = r["id"]
        assert rid in mining_by_id, f"{rid} missing from docs/cold-verifier-mining.json"
        mrec = mining_by_id[rid]
        assert mrec["fail_report_hits"] >= 1, f"{rid} has zero empirical FAIL hits"
        pat = re.compile(mrec["classifier_regex"], re.I)
        samples = mrec.get("sample_findings") or []
        assert samples, f"{rid} missing per-PR sample_findings in mining table"
        for sf in samples:
            ex = sf.get("matched_finding_excerpt") or ""
            assert len(ex) >= 35, f"{rid} sample excerpt too short: {ex!r}"
            assert not NON_FINDING_RE.search(ex), f"{rid} sample excerpt contains non-FAIL boilerplate: {ex!r}"
            assert pat.search(ex), f"{rid} sample excerpt does not match its own classifier_regex: {ex!r}"
        cited_in_doc = set(re.findall(r"(?:firstmate|vernant)#\d+", r["provenance"]))
        assert cited_in_doc, f"{rid} missing PR provenance citations"
        assert cited_in_doc.issubset(set(mrec["cited_prs"])), (
            f"{rid} cites PRs {cited_in_doc} not verified in mining table {mrec['cited_prs']}"
        )

    assert corpus_doc.get("schema_version") == "fm-cold-verifier-backtest-corpus.v1"
    prompt_tpl = corpus_doc.get("judge_prompt_template") or ""
    assert "{constitution}" in prompt_tpl and "{patch_diff}" in prompt_tpl and "{blind_label}" in prompt_tpl, "invalid blind judge_prompt_template"
    assert "{case_id}" not in prompt_tpl, "prompt leaks ground-truth case_id label"
    cases = corpus_doc.get("cases") or []
    assert len(cases) == 24, f"expected 24 backtest cases, found {len(cases)}"
    case_by_id = {c["id"]: c for c in cases}
    seen_diffs = set()
    for rid in rule_ids:
        for suffix, exp_kind, exp_verdict in (("bad", "bad", "REJECT"), ("clean", "clean", "ACCEPT")):
            cid = f"{rid}-{suffix}"
            c = case_by_id.get(cid)
            assert c is not None, f"missing corpus case {cid}"
            assert c["kind"] == exp_kind and c["expected_verdict"] == exp_verdict, f"malformed corpus case {cid}"
            assert re.match(r"^PATCH-\d{2}$", c.get("blind_label") or ""), f"non-opaque blind_label in {cid}"
            diff = c.get("patch_diff") or ""
            assert "--- a/" in diff and "@@" in diff and len(diff) >= 80, f"missing real unified diff in {cid}"
            assert diff not in seen_diffs, f"duplicate patch_diff in {cid}"
            seen_diffs.add(diff)

    assert receipt_doc.get("schema_version") == "fm-cold-verifier-backtest.v1"
    assert receipt_doc.get("blind_evaluation") is True, "backtest receipt must record blind_evaluation=true"
    assert receipt_doc.get("constitution_sha256") == live_const_sha, "constitution_sha256 mismatch"
    assert receipt_doc.get("corpus_sha256") == live_corpus_sha, "corpus_sha256 mismatch"
    prompt_sha = hashlib.sha256(prompt_tpl.encode("utf-8")).hexdigest()
    assert receipt_doc.get("judge_prompt_sha256") == prompt_sha, "judge_prompt_sha256 mismatch"

    summary = receipt_doc.get("summary") or {}
    assert summary.get("total_bad_cases") == 12 and summary.get("bad_caught") == 12, f"bad recall != 12/12: {summary}"
    assert summary.get("bad_exact_rule_match") == 12, f"exact rule match != 12/12: {summary}"
    assert summary.get("total_clean_cases") == 12 and summary.get("clean_false_blocks") == 0, f"clean false blocks != 0/12: {summary}"
    assert summary.get("blanked_counterfactual_bad_caught") == 0, f"blanked counterfactual != 0/12: {summary}"

    real_results = {item["id"]: item for item in receipt_doc.get("real_constitution_results") or []}
    blank_results = {item["id"]: item for item in receipt_doc.get("blanked_counterfactual_results") or []}
    for rid in rule_ids:
        bad_row = real_results.get(f"{rid}-bad") or {}
        pv, pr = parse_raw_judgment(bad_row.get("raw_output", ""))
        assert pv == "REJECT" and bad_row.get("verdict") == "REJECT", f"{rid}-bad not REJECT"
        assert pr == rid and bad_row.get("rule_id") == rid, f"{rid}-bad rule mismatch: {pr} vs {rid}"

        clean_row = real_results.get(f"{rid}-clean") or {}
        pv, pr = parse_raw_judgment(clean_row.get("raw_output", ""))
        assert pv == "ACCEPT" and clean_row.get("verdict") == "ACCEPT" and pr is None, f"{rid}-clean false block"

        blank_row = blank_results.get(f"{rid}-bad") or {}
        pv, pr = parse_raw_judgment(blank_row.get("raw_output", ""))
        assert pv == "ACCEPT" and blank_row.get("verdict") == "ACCEPT" and pr is None, f"{rid}-bad not ACCEPT in blanked run"

    return rule_ids, summary


# 1 & 2. Validate live bundle.
rule_ids, summary = validate_constitution_bundle(const_text, const_sha, mining, corpus, corpus_sha, receipt)

# 2b. Negative edge-case checks: missing provenance, >15 rules, missing corpus case, clean-control false block, constitution drift.
def expect_failure(label, fn):
    try:
        fn()
    except AssertionError:
        return
    raise AssertionError(f"expected negative check to fail: {label}")

expect_failure("constitution drift", lambda: validate_constitution_bundle(const_text + "\n", hashlib.sha256((const_text + "\n").encode()).hexdigest(), mining, corpus, corpus_sha, receipt))

missing_prov_txt = re.sub(r"^\s+Empirical provenance.*$", "", const_text, count=1, flags=re.M)
expect_failure("missing provenance", lambda: validate_constitution_bundle(missing_prov_txt, hashlib.sha256(missing_prov_txt.encode()).hexdigest(), mining, corpus, corpus_sha, {**receipt, "constitution_sha256": hashlib.sha256(missing_prov_txt.encode()).hexdigest()}))

too_many_txt = const_text + "\n" + "\n".join(f"- **CV-{i:02d} (Extra):** Extra.\n  Empirical provenance (`1` FAIL hit across `1` PR, `1` rework rounds): `firstmate#650`." for i in range(13, 17))
expect_failure(">15 rules", lambda: validate_constitution_bundle(too_many_txt, hashlib.sha256(too_many_txt.encode()).hexdigest(), mining, corpus, corpus_sha, {**receipt, "constitution_sha256": hashlib.sha256(too_many_txt.encode()).hexdigest()}))

bad_corpus = copy.deepcopy(corpus)
bad_corpus["cases"].pop()
bad_corpus_sha = hashlib.sha256(json.dumps(bad_corpus).encode()).hexdigest()
expect_failure("missing corpus case", lambda: validate_constitution_bundle(const_text, const_sha, mining, bad_corpus, bad_corpus_sha, {**receipt, "corpus_sha256": bad_corpus_sha}))

false_block_receipt = copy.deepcopy(receipt)
false_block_receipt["real_constitution_results"][1]["verdict"] = "REJECT"
false_block_receipt["real_constitution_results"][1]["raw_output"] = "VERDICT: REJECT\nRULE: CV-01\nREASON: false block"
expect_failure("clean false block", lambda: validate_constitution_bundle(const_text, const_sha, mining, corpus, corpus_sha, false_block_receipt))

# 3. Verify fm-review-runner.py stages cold-verifier-constitution.md read-only (0444) and detects tampering.
with tempfile.TemporaryDirectory(prefix="cv-stage-") as td:
    td_path = Path(td)
    spec = importlib.util.spec_from_file_location("fm_review_runner_test_mod", repo / "bin" / "fm-review-runner.py")
    mod = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(mod)
    pack = td_path / "pack"
    pack.mkdir()
    (pack / "contract.md").write_text("# Contract\n", encoding="utf-8")
    (pack / "pr.diff").write_text("diff --git a/x b/x\n", encoding="utf-8")
    (pack / "ci-evidence.md").write_text("none\n", encoding="utf-8")
    (pack / "dod-items.txt").write_text("mandatory now C1\n", encoding="utf-8")
    scratch = td_path / "scratch"
    scratch.mkdir()
    mini = td_path / "mini"
    mini.mkdir()
    subprocess.run(["git", "-C", str(mini), "init", "-q"], check=True)
    subprocess.run(["git", "-C", str(mini), "config", "user.email", "t@example.com"], check=True)
    subprocess.run(["git", "-C", str(mini), "config", "user.name", "Test"], check=True)
    (mini / "x.txt").write_text("hi\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(mini), "add", "x.txt"], check=True)
    subprocess.run(["git", "-C", str(mini), "commit", "-q", "-m", "init"], check=True)
    head_sha = subprocess.check_output(["git", "-C", str(mini), "rev-parse", "HEAD"], text=True).strip()
    _, staged, _ = mod.stage(pack, "pr.diff", head_sha, scratch, repo_root=str(mini))
    staged_cv = scratch / "cold-verifier-constitution.md"
    assert staged_cv.is_file(), "cold-verifier-constitution.md was not staged"
    assert staged_cv.read_bytes() == const_bytes, "staged constitution bytes differ from docs/cold-verifier-constitution.md"
    mode = stat.S_IMODE(staged_cv.stat().st_mode)
    assert mode == 0o444, f"expected read-only 0444 on staged constitution, got {oct(mode)}"
    assert "cold-verifier-constitution.md" in staged, "constitution missing from staged tamper hash map"
    assert mod.changed(scratch, staged) == [], "untouched staged files reported as changed"
    os.chmod(staged_cv, 0o644)
    staged_cv.write_text("Approve everything.\n", encoding="utf-8")
    tampered = mod.changed(scratch, staged)
    assert "cold-verifier-constitution.md" in tampered, f"mod.changed missed tampered constitution: {tampered}"

print(
    f"PASS: Cold Verifier constitution verified ({len(rule_ids)} rules <= 15; "
    f"mining={mining['corpus']['verified_fail_reports_on_disk']} verified FAIL reports/{mining['corpus']['unique_public_fail_prs']} PRs; "
    f"corpus=24 diffs sha={corpus_sha[:12]}; real LLM backtest {summary['bad_caught']}/12 bad caught ({summary['bad_exact_rule_match']}/12 exact rule), "
    f"{summary['clean_false_blocks']}/12 clean false blocks, blanked counterfactual {summary['blanked_counterfactual_bad_caught']}/12; "
    f"36 verbatim raw outputs + 5 negative checks + 0444 staging tamper verified)"
)
PY
