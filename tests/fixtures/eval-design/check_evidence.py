#!/usr/bin/env python3
"""Check calibration, anti-contamination, threshold, and completeness of a strict eval receipt."""

import argparse
import hashlib
import json
import math
from pathlib import Path
import sys

VALID_CASE_KINDS = {"real_failure", "counterpart", "negative_control"}


def unique_object(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise ValueError("duplicate key in input JSON")
        result[key] = value
    return result


def load_object(raw, label):
    value = json.loads(raw.decode("utf-8"), object_pairs_hook=unique_object)
    if not isinstance(value, dict):
        raise ValueError(f"{label} must be a JSON object")
    return value


def nonempty(value):
    return isinstance(value, str) and bool(value.strip())


def strict_nonneg_int(value):
    return isinstance(value, int) and not isinstance(value, bool) and value >= 0


def strict_rate(value):
    if isinstance(value, bool) or not isinstance(value, (int, float)):
        return False
    return math.isfinite(value) and 0.0 < float(value) <= 1.0


def unique_string_list(value, label, allow_empty=False):
    if not isinstance(value, list) or (not allow_empty and not value):
        raise ValueError(f"{label} must be a {'list' if allow_empty else 'non-empty list'}")
    if not all(map(nonempty, value)):
        raise ValueError(f"{label} entries must be non-empty strings")
    items = set(value)
    if len(items) != len(value):
        raise ValueError(f"duplicate entry in {label}")
    return items


def validate_plan(plan):
    for key in ("eval_id", "decision", "oracle_source", "held_out_digest"):
        if not nonempty(plan.get(key)):
            raise ValueError(f"plan must define non-empty {key}")
    min_rate = plan.get("min_itt_pass_rate")
    if not strict_rate(min_rate):
        raise ValueError("plan min_itt_pass_rate must be a finite number in (0.0, 1.0]")

    dev_ids = unique_string_list(plan.get("dev_case_ids"), "dev_case_ids", allow_empty=True)
    held_out_ids = unique_string_list(plan.get("held_out_case_ids"), "held_out_case_ids")
    scorers = unique_string_list(plan.get("scorers"), "scorers")
    cases = plan.get("required_cases")
    if not isinstance(cases, dict) or not cases:
        raise ValueError("plan must define at least one required case")

    overlap = sorted(dev_ids & held_out_ids)
    if overlap:
        raise ValueError(f"dev and held-out cases overlap: {', '.join(overlap)}")

    outside_held_out = sorted(set(cases.keys()) - held_out_ids)
    if outside_held_out:
        raise ValueError(f"required_cases must belong to held_out_case_ids: {', '.join(outside_held_out)}")

    kinds_seen = set()
    covered_scorers = set()
    for case_id, case in cases.items():
        if not nonempty(case_id) or not isinstance(case, dict):
            raise ValueError("each required case must map a non-empty ID to an object")
        kind = case.get("kind")
        if kind not in VALID_CASE_KINDS:
            raise ValueError(f"case {case_id!r} kind must be one of {sorted(VALID_CASE_KINDS)}")
        if not nonempty(case.get("expect")):
            raise ValueError(f"case {case_id!r} must define non-empty expect")
        case_scorers = unique_string_list(case.get("scorers"), f"case {case_id!r} scorers")
        unknown = sorted(case_scorers - scorers)
        if unknown:
            raise ValueError(f"case {case_id!r} references undeclared scorer: {', '.join(unknown)}")
        kinds_seen.add(kind)
        covered_scorers.update(case_scorers)

    if "real_failure" not in kinds_seen or "counterpart" not in kinds_seen:
        raise ValueError("required_cases must pair at least one real_failure and one counterpart case")
    unused = sorted(scorers - covered_scorers)
    if unused:
        raise ValueError(f"declared scorers unused by required_cases: {', '.join(unused)}")
    return float(min_rate), scorers, cases


def check(args):
    expected = {
        "plan_sha256": args.expect_plan,
        "revision": args.expect_revision,
        "config": args.expect_config,
        "held_out_digest": args.expect_held_out,
        "run_id": args.expect_run,
    }
    if not all(map(nonempty, expected.values())):
        raise ValueError("expected plan, revision, config, held-out digest, and run must be non-empty")

    plan_bytes = args.plan.read_bytes()
    if hashlib.sha256(plan_bytes).hexdigest() != args.expect_plan:
        raise ValueError("plan bytes do not match --expect-plan digest")
    plan = load_object(plan_bytes, "plan")
    min_rate, scorers, cases = validate_plan(plan)
    if plan["held_out_digest"] != args.expect_held_out:
        raise ValueError("plan held_out_digest does not match --expect-held-out")

    receipt = load_object(args.receipt.read_bytes(), "receipt")
    for key, value in expected.items():
        if receipt.get(key) != value:
            raise ValueError(f"receipt {key} does not match expected target")

    blockers = []
    if receipt.get("contaminated") is not False:
        blockers.append("contamination: receipt must record contaminated=false")

    assigned = receipt.get("assigned_runs")
    completed = receipt.get("completed_runs")
    passing = receipt.get("passing_runs")
    errors = receipt.get("error_runs")
    if (
        not strict_nonneg_int(assigned)
        or assigned == 0
        or not strict_nonneg_int(completed)
        or not strict_nonneg_int(passing)
        or not strict_nonneg_int(errors)
        or completed + errors != assigned
        or passing > completed
    ):
        blockers.append(
            "denominator: assigned_runs must be > 0, equal completed_runs + error_runs, and have passing_runs <= completed_runs"
        )
    else:
        itt_rate = passing / assigned
        if itt_rate < min_rate:
            blockers.append(
                f"threshold: intention-to-treat pass rate {itt_rate:.4f} ({passing}/{assigned}) < min_itt_pass_rate {min_rate:.4f}"
            )

    if receipt.get("decision_verdict") != "promote":
        blockers.append("decision: receipt decision_verdict must equal 'promote'")

    calibration = receipt.get("calibration")
    if not isinstance(calibration, dict):
        blockers.append("calibration: receipt calibration must be an object")
        calibration = {}
    for scorer_id in sorted(scorers):
        cal = calibration.get(scorer_id)
        label = json.dumps(scorer_id)
        if not isinstance(cal, dict):
            blockers.append(f"calibration {label}: uncalibrated (missing scorer record)")
            continue
        green_ok = (
            cal.get("green_status") == "pass"
            and nonempty(cal.get("green_ref"))
            and nonempty(cal.get("green_alt_ref"))
        )
        red_ok = (
            cal.get("red_status") == "reject"
            and nonempty(cal.get("red_ref"))
            and nonempty(cal.get("red_superficial_ref"))
        )
        distinct_refs = (
            green_ok
            and red_ok
            and len(
                {
                    cal["green_ref"].strip(),
                    cal["green_alt_ref"].strip(),
                    cal["red_ref"].strip(),
                    cal["red_superficial_ref"].strip(),
                }
            )
            == 4
        )
        if not distinct_refs:
            blockers.append(
                f"calibration {label}: uncalibrated (requires four distinct green_ref, green_alt_ref, red_ref, and red_superficial_ref witnesses)"
            )

    results = receipt.get("results")
    if not isinstance(results, dict):
        raise ValueError("receipt results must be an object")
    for case_id in sorted(cases):
        label = json.dumps(case_id)
        row = results.get(case_id)
        if not isinstance(row, dict):
            blockers.append(f"case {label}: unverified (missing or invalid result)")
        elif row.get("status") == "fail":
            blockers.append(f"case {label}: fail")
        elif row.get("status") != "pass" or not all(
            nonempty(row.get(field)) for field in ("observation", "run_ref")
        ):
            blockers.append(f"case {label}: unverified (no passing runner evidence)")
    return blockers


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("plan", type=Path)
    parser.add_argument("receipt", type=Path)
    for field in ("plan", "revision", "config", "held-out", "run"):
        parser.add_argument(f"--expect-{field}", required=True)
    args = parser.parse_args()
    try:
        blockers = check(args)
    except (OSError, ValueError) as exc:
        print(f"BLOCKED: {exc}", file=sys.stderr)
        return 1
    if blockers:
        for message in blockers:
            print(f"BLOCKED: {message}", file=sys.stderr)
        return 1
    print("PASS: scorers calibrated, split uncontaminated, threshold met, and required cases verified")
    return 0


if __name__ == "__main__":
    sys.exit(main())
