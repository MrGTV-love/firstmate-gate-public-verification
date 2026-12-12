#!/usr/bin/env python3
"""Admit a complete set of application roles immediately before launch.

Usage: fm-application-roles.py < request.json
Input: {"roles": {"ROLE": {"agent": "omp", "model": "openai-codex/ID",
        "effort": "high", "effortSource": "explicit", "reasoning": "powerful"}}}
Optional horizonSeconds is required for a projected exhaustion window.
The caller owns role reachability, classification and program-specific effort.
Submit one final choice per role, not a list of worker or review candidates.
Only exit 0 returns the complete roles and their per-run evidence. Never reuse
an earlier result; no files, approval tokens or ambient defaults are consumed.
"""
import json
import math
import os
from pathlib import Path
import re
import subprocess
import sys
from datetime import datetime, timezone

BIN = Path(__file__).resolve().parent


class AdmissionError(ValueError):
    pass


def unique(pairs):
    result = {}
    for key, value in pairs:
        if key in result:
            raise AdmissionError("duplicate field in application input or evidence")
        result[key] = value
    return result


def run(*args, data=""):
    proc = subprocess.run(args, input=data, text=True, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
    if proc.returncode:
        raise AdmissionError(f"{Path(args[0]).name} failed; check discovery and quota availability")
    return proc.stdout


def read_json(*args, data=""):
    return json.loads(run(*args, data=data), object_pairs_hook=unique)


# Use the same identity parser as the worker freshness check. A newer other
# tier is not a substitute; aliases and an empty listing never prove support.
CURRENT = '''include "fm-model-family";
    ($model | parse) as $want |
    [.models[] | (.resolved_id // .id) | parse |
        select(if $agent == "omp" then .unadorned and .variant == ""
               else (.variant // "" | test("preview|experimental|exp|latest") | not) end) | .raw] as $ids |
    ($want.version | length) > 0 and
    any($ids[]; . == $model or ($agent == "claude" and . == ($model | sub("\\\\[1m\\\\]$"; "")))) and
    all($ids[] | parse; .prov != $want.prov or .family != $want.family or
        .tier != $want.tier or .version <= $want.version)
'''


def check_model(role, selection, catalogs):
    if not isinstance(selection, dict) or set(selection) != {"agent", "model", "effort", "effortSource", "reasoning"}:
        raise AdmissionError(f"{role}: expected application intake, not a dispatch profile")
    agent, model = selection["agent"], selection["model"]
    if not all(isinstance(v, str) and v and not any(c.isspace() for c in v) for v in selection.values()):
        raise AdmissionError(f"{role}: incomplete role selection")
    if selection["reasoning"] not in ("fast", "powerful") or selection["effortSource"] not in ("explicit", "application"):
        raise AdmissionError(f"{role}: missing reasoning class or effort source")
    # Backpass validates OMP effort with its own adapter's accepted set.
    if agent != "omp" and selection["effort"] not in ("low", "medium", "high", "xhigh", "max"):
        raise AdmissionError(f"{role}: supply an effective application effort")
    catalog = {"omp": "omp", "agy": "agy", "claude": "teamclaude"}.get(agent)
    prefix = {"omp": "openai-codex/", "agy": "gemini-", "claude": "claude-"}.get(agent)
    if not catalog or not model.startswith(prefix) or ":" in model or "/" in model[len(prefix):]:
        raise AdmissionError(f"{role}: unsupported application route")
    if agent == "agy":
        suffix = re.search(r"-(low|medium|high|xhigh|max)$", model)
        if (suffix and suffix[1] != selection["effort"]) or (not suffix and selection["effort"] not in ("low", "medium", "high")):
            raise AdmissionError(f"{role}: Gemini effort must match the advertised model or a supported effort flag")
    if catalog not in catalogs:
        catalogs[catalog] = run(BIN / "fm-model-index.sh", "catalog", catalog, "--active")
    # Check retired selectors even when an export includes one.
    run(BIN / "fm-model-index.sh", "check", agent, model)
    current = read_json("jq", "-L", str(BIN), "--arg", "model", model, "--arg", "agent", agent,
                        CURRENT, data=catalogs[catalog])
    if current is not True:
        raise AdmissionError(f"{role}: model absent or superseded in {catalog} catalog; repeat intake")
    return catalog


def number(value):
    return type(value) in (int, float) and math.isfinite(value)


def team_capacity(model):
    status = read_json("tc", "status", "--json")
    if os.environ.get("TC_ACCT") or status["blockedModels"]:
        raise AdmissionError("TeamClaude account pin or model block requires route-specific evidence")
    usable = 0
    for account in status["accounts"]:
        if (account["provider"] != "anthropic" or account["type"] != "oauth" or account["disabled"] is not False
                or account["status"] != "active" or account.get("unavailable")):
            continue
        quota = account["quota"]
        windows = [quota.get("unified5h"), quota.get("unified7d")]
        if model.startswith("claude-sonnet-"):
            windows.append(quota.get("unified7dSonnet"))
        if model.startswith("claude-fable-"):
            windows.append(quota.get("unified7dFable"))
        measured = [v for v in windows if v is not None]
        if quota.get("unifiedStatus") == "allowed" and measured and all(number(v) and 0 <= v < 1 for v in measured):
            usable += 1
    if not usable:
        raise AdmissionError("no usable TeamClaude subscription quota")
    return {"provider": "teamclaude", "usableAccounts": usable, "spendPriority": None, "runway": "unknown"}


def gemini_rows(snapshot, model):
    scopes = {"all_models", "all_products", "gemini", "model:" + model, "product:" + model}
    return [row for provider in snapshot["providers"]
            if provider["provider"] == "agy" and provider.get("accountKey", "default") == "default"
            for row in provider["quotaSemantics"]["effectiveAvailability"] if row["scope"] in scopes]


def snapshot(*flags):
    raw = run("quota-axi", *flags)
    return read_json(BIN / "fm-quota-choose.sh", "--normalize", data=raw)


def check_quota(selection, snapshots, horizon):
    agent, model = selection["agent"], selection["model"]
    if agent == "omp":
        pool = read_json(BIN / "fm-dispatch-capacity.sh", "--harness", agent, "--model", model, "--json")
        if pool["status"] != "usable":
            raise AdmissionError("OMP subscription pool exhausted or unmeasured")
        return {"provider": "openai-codex", "pool": pool, "spendPriority": None, "runway": "unknown"}
    if agent == "claude":
        return team_capacity(model)
    rows = gemini_rows(snapshots[0], model)
    if any(row.get("effectivePercentRemaining") == 0 or row.get("runway", {}).get("status") == "exhausted_now" for row in rows):
        raise AdmissionError("Gemini quota exhausted")
    if not rows or any(row["status"] != "known" or row["runway"]["status"] != "through_reset"
                       or not number(row.get("selection", {}).get("spendPriority")) for row in rows):
        if len(snapshots) == 1:
            snapshots.append(snapshot("--json"))
        resolved = gemini_rows(snapshots[1], model)
        if {r["scope"] for r in rows} - {r["scope"] for r in resolved}:
            raise AdmissionError("missing Gemini quota for a previously reported scope")
        rows = resolved
    if not rows:
        raise AdmissionError("missing Gemini quota for the selected account")
    evidence = []
    for row in rows:
        runway = row.get("runway", {})
        seconds = runway.get("usableRunwaySeconds")
        enough = runway.get("status") == "through_reset" or (
            runway.get("status") == "projected_exhaustion" and runway.get("projectionConfidence") == "established"
            and horizon is not None and number(seconds) and seconds >= horizon)
        if row["status"] != "known" or row["effectivePercentRemaining"] <= 0 or not enough:
            raise AdmissionError("Gemini quota exhausted or runway not established for this run")
        evidence.append({"scope": row["scope"], "remaining": row["effectivePercentRemaining"],
                         "runway": runway["status"], "seconds": seconds,
                         "spendPriority": row.get("selection", {}).get("spendPriority")})
    return {"provider": "agy", "bounds": evidence}


def resolve(request):
    if not isinstance(request, dict) or set(request) - {"roles", "horizonSeconds"}:
        raise AdmissionError("expected application roles only; no worker profile or saved proof")
    roles = request.get("roles")
    if not isinstance(roles, dict) or not roles or not all(re.fullmatch(r"[a-zA-Z][a-zA-Z0-9_-]*", r) for r in roles):
        raise AdmissionError("supply a nonempty mapping of application roles")
    horizon = request.get("horizonSeconds")
    if horizon is not None and (type(horizon) is not int or horizon <= 0):
        raise AdmissionError("horizonSeconds must be a positive integer")
    started = datetime.now(timezone.utc).isoformat()
    catalogs, evidence = {}, {}
    for role, selection in roles.items():
        catalog = check_model(role, selection, catalogs)
        evidence[role] = {"discovery": f"fm-model-index.sh catalog {catalog} --active", "current": selection["model"]}
    try:
        run("bash", "-c", '. "$1" && fm_quota_axi_compatible', "_", BIN / "fm-quota-axi-lib.sh")
    except AdmissionError as exc:
        raise AdmissionError("quota-axi version unavailable or below the required floor") from exc
    snapshots = [snapshot()]
    capacities = {}
    for role, selection in roles.items():
        key = selection["agent"], selection["model"]
        if key not in capacities:
            capacities[key] = check_quota(selection, snapshots, horizon)
        evidence[role]["capacity"] = capacities[key]
    return {"roles": roles, "evidence": {"started": started, "catalogSource": os.environ.get("FM_MODEL_CATALOG_DIR", "live"),
            "quotaSource": "quota-axi" if len(snapshots) == 1 else "quota-axi then --json", "roles": evidence}}


if __name__ == "__main__":
    if sys.argv[1:] == ["--help"]:
        print(__doc__)
        sys.exit(0)
    try:
        if len(sys.argv) != 1:
            raise AdmissionError("supply application intent on stdin; see --help")
        print(json.dumps(resolve(json.load(sys.stdin, object_pairs_hook=unique)), allow_nan=False))
    except (ValueError, OSError, KeyError, TypeError, AttributeError, OverflowError) as exc:
        reason = str(exc) if isinstance(exc, AdmissionError) else "invalid or unavailable application input, catalog or quota evidence"
        sys.exit(f"REFUSED: application-role-intake: {reason}; run dispatch-profile-intake and quota-array-dispatch again")
