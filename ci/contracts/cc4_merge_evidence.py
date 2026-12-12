#!/usr/bin/env python3
"""CC4 — Merge Evidence & Fail-Closed Gate coverage contract (stdlib-only Python 3.9+).

Verifies:
  1. Live bin/fm-pr-merge.sh refuses merge with zero `pr merge` invocation when
     required `PR Gate` (integration_id=15368) is red or missing.
  2. Conditional `.github/workflows/pr-gate.yml` YAML invariant check (enforced
     strictly when pr-gate.yml exists; cleanly noted before S2-4 adds it).
  3. Full `ci/pr-gate.py aggregate` fault matrix:
     (A) all green + authorized producer -> 0
     (B) missing contracts-macos -> 30
     (C) stale lane pr_head_sha -> 20
     (D) drifted lane tested_tree -> 30
     (E) merge_eligible: false -> 20
     (F) mixed PRODUCT_DEFECT + missing contracts-macos -> 10 naming both
     (G) F4 constant-receipt producer provenance swap: identical verdict JSON
         bytes accepted (0) with authorized producer and refused (20) with
         unauthorized producer.
"""

from __future__ import annotations

import argparse
import hashlib
import json
import os
import shutil
import stat
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Dict, List

EXIT_PASS = 0
EXIT_PRODUCT_DEFECT = 10
EXIT_CI_OUTAGE = 30

HEAD_SHA = "1" * 40
STALE_SHA = "2" * 40
TREE_SHA = "3" * 40
DRIFT_TREE_SHA = "4" * 40
BASE_SHA = "5" * 40


def fail(msg: str) -> None:
    print(f"CC4 FAIL: {msg}", file=sys.stderr)
    sys.exit(EXIT_PRODUCT_DEFECT)


def outage(msg: str) -> None:
    print(f"CI_OUTAGE: {msg}", file=sys.stderr)
    sys.exit(EXIT_CI_OUTAGE)


def _write_executable(path: Path, content: str) -> None:
    path.write_text(content, encoding="utf-8")
    path.chmod(path.stat().st_mode | stat.S_IXUSR | stat.S_IXGRP | stat.S_IXOTH)


def _make_mock_gh(fakebin: Path, log_path: Path, mode: str, head_sha: str, base_sha: str) -> None:
    """Serve protected-main and unprotected stacked-branch scenarios."""
    script = f"""#!/usr/bin/env python3
import json
import sys

log_path = {str(log_path)!r}
mode = {mode!r}
working = mode not in ("red", "missing")
head_sha = {head_sha!r}
base_sha = {base_sha!r}

args = sys.argv[1:]
with open(log_path, "a", encoding="utf-8") as fh:
    fh.write(" ".join(args) + "\\n")

if args[:2] == ["pr", "merge"]:
    sys.stderr.write("ERROR: unexpected pr merge invocation\\n")
    sys.exit(99)

if args[:2] == ["pr", "view"]:
    payload = {{
        "state": "OPEN",
        "isDraft": False,
        "reviewDecision": "APPROVED",
        "mergeable": "MERGEABLE",
        "mergeStateStatus": "CLEAN" if working else "BLOCKED",
        "headRefOid": head_sha,
        "baseRefName": mode if working else "main",
        "baseRefOid": base_sha,
    }}
    print(json.dumps(payload))
    sys.exit(0)

if args[:2] == ["api", "graphql"]:
    if mode == "red":
        nodes = [{{
            "__typename": "CheckRun",
            "id": "CR_1",
            "name": "PR Gate",
            "status": "COMPLETED",
            "conclusion": "FAILURE",
            "startedAt": "2026-12-08T00:00:00Z",
        }}]
    elif working:
        nodes = [{{"__typename": "CheckRun", "id": "CR_1",
                  "name": "Socket" if mode == "repair/parent" else "PR Gate",
                  "status": "COMPLETED", "conclusion": "SUCCESS",
                  "startedAt": "2026-12-08T00:00:00Z"}}]
    else:
        nodes = []
    resp = {{
        "data": {{
            "repository": {{
                "object": {{
                    "oid": head_sha,
                    "statusCheckRollup": {{
                        "contexts": {{
                            "totalCount": len(nodes),
                            "pageInfo": {{"hasNextPage": False, "endCursor": None}},
                            "nodes": nodes,
                        }}
                    }}
                }}
            }}
        }}
    }}
    print(json.dumps(resp))
    sys.exit(0)

joined = " ".join(args)
if working and "/rules/branches/" in joined:
    print("[]")
    sys.exit(0)
if working and "/branches/" in joined:
    print(json.dumps({{"protected": False}}))
    sys.exit(0)
if "/rules/branches/main" in joined:
    print(json.dumps([{{
        "type": "required_status_checks",
        "parameters": {{
            "required_status_checks": [
                {{"context": "PR Gate", "integration_id": 15368}}
            ]
        }}
    }}]))
    sys.exit(0)

if "/branches/main" in joined:
    print(json.dumps({{"protected": False}}))
    sys.exit(0)

if "/check-runs" in joined:
    if mode == "red":
        runs = [{{
            "name": "PR Gate",
            "status": "completed",
            "conclusion": "failure",
            "app": {{"id": 15368}},
        }}]
    else:
        runs = []
    print(json.dumps({{"total_count": len(runs), "check_runs": runs}}))
    sys.exit(0)

if "/status" in joined:
    print(json.dumps({{"state": "failure", "statuses": []}}))
    sys.exit(0)

if "/compare/" in joined:
    print(json.dumps({{"status": "ahead", "ahead_by": 1, "behind_by": 0}}))
    sys.exit(0)

print(json.dumps({{}}))
sys.exit(0)
"""
    _write_executable(fakebin / "gh", script)


def check_live_pr_merge(repo: Path, work_dir: Path) -> None:
    merge_script = repo / "bin/fm-pr-merge.sh"
    if not merge_script.is_file():
        outage(f"missing {merge_script}")

    # Provide a non-shallow synthetic code root via FM_ROOT_OVERRIDE so
    # fm_role_self_repo can prove the synthetic task copy has unrelated lineage
    # even when --repo itself is a shallow checkout (e.g. fetch-depth: 2 on CI).
    code_root = work_dir / "code-root"
    code_root.mkdir(parents=True, exist_ok=True)
    subprocess.run(["git", "-C", str(code_root), "init", "-q", "-b", "main"], check=True)
    subprocess.run(["git", "-C", str(code_root), "config", "user.email", "cc4@example.com"], check=True)
    subprocess.run(["git", "-C", str(code_root), "config", "user.name", "CC4"], check=True)
    (code_root / "README.md").write_text("firstmate-code-root\n", encoding="utf-8")
    subprocess.run(["git", "-C", str(code_root), "add", "README.md"], check=True)
    subprocess.run(["git", "-C", str(code_root), "commit", "-q", "-m", "root"], check=True)

    for scenario in ("red", "missing", "repair/parent", "fm/parent", "feature"):
        working = scenario not in ("red", "missing")
        project = "MrGTV-love/firstmate" if working else "example/other-repo"
        url = f"https://github.com/{project}/pull/42"
        sdir = work_dir / f"merge-{scenario}"
        home = sdir / "home"
        origin = sdir / "origin.git"
        wt = sdir / "wt"
        fakebin = sdir / "fakebin"
        log_path = sdir / "gh.log"
        for d in (home / "state", home / "data", home / "config", home / "projects", origin, wt, fakebin):
            d.mkdir(parents=True, exist_ok=True)

        subprocess.run(["git", "-C", str(origin), "init", "-q", "--bare"], check=True)
        subprocess.run(["git", "-C", str(wt), "init", "-q", "-b", "main"], check=True)
        subprocess.run(["git", "-C", str(wt), "config", "user.email", "cc4@example.com"], check=True)
        subprocess.run(["git", "-C", str(wt), "config", "user.name", "CC4"], check=True)
        subprocess.run(["git", "-C", str(wt), "remote", "add", "origin", str(origin)], check=True)
        (wt / "README.md").write_text("base\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(wt), "add", "README.md"], check=True)
        subprocess.run(["git", "-C", str(wt), "commit", "-q", "-m", "base"], check=True)
        subprocess.run(["git", "-C", str(wt), "push", "-q", "-u", "origin", "main"], check=True)
        base_sha = subprocess.check_output(["git", "-C", str(wt), "rev-parse", "HEAD"], text=True).strip()

        subprocess.run(["git", "-C", str(wt), "checkout", "-q", "-b", "fm/task-cc4"], check=True)
        (wt / "feature.txt").write_text("change\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(wt), "add", "feature.txt"], check=True)
        subprocess.run(["git", "-C", str(wt), "commit", "-q", "-m", "feat"], check=True)
        subprocess.run(["git", "-C", str(wt), "push", "-q", "-u", "origin", "fm/task-cc4"], check=True)
        head_sha = subprocess.check_output(["git", "-C", str(wt), "rev-parse", "HEAD"], text=True).strip()

        meta_text = "\n".join(
            [
                "id=task-cc4",
                "kind=ship",
                "mode=direct-PR",
                f"project={wt}",
                f"worktree={wt}",
                "branch=fm/task-cc4",
                f"pr={url}",
                f"pr_head={head_sha}",
            ]
        ) + "\n"
        (home / "state/task-cc4.meta").write_text(meta_text, encoding="utf-8")

        _make_mock_gh(fakebin, log_path, scenario, head_sha, base_sha)

        env = os.environ.copy()
        env["PATH"] = f"{fakebin}:{env.get('PATH', '')}"
        env["FM_ROOT_OVERRIDE"] = str(code_root)
        env["FM_HOME"] = str(home)
        env["FM_STATE_OVERRIDE"] = str(home / "state")
        env["FM_CONFIG_OVERRIDE"] = str(home / "config")
        env["FM_GATE_REFUSE_BYPASS"] = "1"
        env["FM_MERGE_PRUNE"] = "0"
        env["FM_DURATION_FILE"] = "off"
        env["FM_PR_GITHUB_MERGEABLE_RETRY_DELAY"] = "0"

        bash_bin = "/bin/bash" if os.path.isfile("/bin/bash") else (shutil.which("bash") or "bash")
        proc = subprocess.run(
            [bash_bin, str(merge_script), "task-cc4", url],
            cwd=str(repo),
            env=env,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=60,
        )
        out = proc.stdout or ""
        if proc.returncode == 0:
            fail(f"bin/fm-pr-merge.sh unexpectedly exited 0 when PR Gate was {scenario}:\n{out}")

        gh_log = log_path.read_text(encoding="utf-8") if log_path.is_file() else ""
        for line in gh_log.splitlines():
            if line.startswith("pr merge"):
                fail(f"bin/fm-pr-merge.sh invoked `gh pr merge` when PR Gate was {scenario}")

        expected = "WORKING_DESTINATION" if working else "PR Gate"
        if expected not in out:
            fail(f"bin/fm-pr-merge.sh refusal for {scenario} did not name {expected}:\n{out}")


def _eval_gh_exprs(wf: Path, checks: List[Dict[str, Any]]) -> List[str]:
    ruby = shutil.which("ruby")
    if not ruby:
        outage("ruby is required to parse .github/workflows/pr-gate.yml")
    rb_script = r'''require "yaml"; require "json"
reqs = JSON.parse(STDIN.read)
eval_expr = lambda do |raw, ctx|
  raw.to_s.gsub(/\$\{\{(.+?)\}\}/) do
    src, tokens, i = Regexp.last_match(1), [], 0
    while i < src.length
      case src[i]
      when /\s/ then i += 1
      when "(", ")" then tokens << src[i]; i += 1
      when "'" then j = src.index("'", i + 1) or raise("unterminated"); tokens << [:str, src[(i + 1)...j]]; i = j + 1
      else
        if %w[&& || == !=].include?(src[i, 2]) then tokens << src[i, 2]; i += 2
        elsif (m = src[i..].match(/\A[A-Za-z_][A-Za-z0-9_.]*/)) then tokens << [:id, m[0]]; i += m[0].length
        else raise "bad token: #{src[i..]}"
        end
      end
    end
    pos = 0; truthy = ->(v) { !(v.nil? || v == false || v == "" || v == 0) }; parse_or = nil
    parse_prim = lambda do
      t = tokens[pos]; pos += 1
      if t == "(" then v = parse_or.call; raise "expected )" unless tokens[pos] == ")"; pos += 1; v
      elsif t.is_a?(Array) && t[0] == :str then t[1]
      elsif t.is_a?(Array) && t[0] == :id then ctx.fetch(t[1], "")
      else raise "unexpected #{t.inspect}"
      end
    end
    parse_eq = lambda { l = parse_prim.call; while %w[== !=].include?(tokens[pos]); op = tokens[pos]; pos += 1; r = parse_prim.call; l = (op == "==" ? l.to_s == r.to_s : l.to_s != r.to_s); end; l }
    parse_and = lambda { l = parse_eq.call; while tokens[pos] == "&&"; pos += 1; r = parse_eq.call; l = truthy.call(l) ? r : false; end; l }
    parse_or = lambda { l = parse_and.call; while tokens[pos] == "||"; pos += 1; r = parse_and.call; l = truthy.call(l) ? l : r; end; l }
    v = parse_or.call; v == false ? "" : v.to_s
  end
end
puts JSON.generate(reqs.map { |r| eval_expr.call(r.fetch("expr"), r.fetch("ctx")) })
'''
    proc = subprocess.run([ruby, "-e", rb_script], input=json.dumps(checks), stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, timeout=15)
    if proc.returncode != 0:
        fail(f"failed evaluating workflow expressions in {wf}: {proc.stderr.strip()}")
    return list(json.loads(proc.stdout))


def _check_job_merge_group_guards(wf: Path, jobs: Dict[str, Any]) -> None:
    expected_jobs = ("plan", "contracts-linux", "contracts-macos", "changed-linux", "changed-macos", "pr-gate")
    with tempfile.TemporaryDirectory(prefix="fm-cc4-wf-") as td:
        git_repo = Path(td) / "repo"
        git_repo.mkdir()
        for cmd in (["init", "-q", "-b", "main"], ["config", "user.name", "cc4"], ["config", "user.email", "cc4@example.invalid"]):
            subprocess.run(["git", "-C", str(git_repo), *cmd], check=True)
        (git_repo / "f.txt").write_text("1\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(git_repo), "add", "."], check=True)
        subprocess.run(["git", "-C", str(git_repo), "commit", "-q", "-m", "c1"], check=True)
        (git_repo / "f.txt").write_text("2\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(git_repo), "commit", "-q", "-am", "c2"], check=True)
        head_sha = subprocess.check_output(["git", "-C", str(git_repo), "rev-parse", "HEAD"], text=True).strip()
        base_sha = subprocess.check_output(["git", "-C", str(git_repo), "rev-parse", "HEAD^1"], text=True).strip()
        (git_repo / "ci").mkdir()
        (git_repo / "ci/pr-gate.py").write_text("import sys; sys.exit(99)\n", encoding="utf-8")
        gh_out = Path(td) / "gh_out.txt"
        for jid in expected_jobs:
            job = jobs.get(jid)
            if not isinstance(job, dict):
                fail(f"pr-gate.yml missing job {jid}")
            steps = job.get("steps") or []
            head_expr = (job.get("env") or {}).get("FM_CI_EXPECTED_HEAD") or next(
                (st["env"]["FM_CI_EXPECTED_HEAD"] for st in steps if isinstance(st, dict) and isinstance(st.get("env"), dict) and "FM_CI_EXPECTED_HEAD" in st["env"]),
                None,
            )
            if not head_expr:
                fail(f"pr-gate.yml job {jid} missing FM_CI_EXPECTED_HEAD binding")
            pr_base_expr = (job.get("env") or {}).get("PR_BASE_SHA")
            if not pr_base_expr:
                fail(f"pr-gate.yml job {jid} missing PR_BASE_SHA binding")
            got_pr_bases = _eval_gh_exprs(wf, [
                {"expr": pr_base_expr, "ctx": {"github.event_name": "pull_request", "github.event.pull_request.base.sha": "prb"}},
                {"expr": pr_base_expr, "ctx": {"github.event_name": "merge_group", "github.event.pull_request.base.sha": ""}},
                {"expr": pr_base_expr, "ctx": {"github.event_name": "workflow_dispatch", "github.event.pull_request.base.sha": ""}},
            ])
            if got_pr_bases != ["prb", "", ""]:
                fail(f"pr-gate.yml job {jid} PR_BASE_SHA evaluated {got_pr_bases!r}")
            got_heads = _eval_gh_exprs(wf, [
                {"expr": head_expr, "ctx": {"github.event_name": "merge_group", "github.event.merge_group.head_sha": "mg1", "github.sha": "g1"}},
                {"expr": head_expr, "ctx": {"github.event_name": "merge_group", "github.event.merge_group.head_sha": "", "github.sha": "g1"}},
                {"expr": head_expr, "ctx": {"github.event_name": "pull_request", "github.event.pull_request.head.sha": "pr1", "github.sha": "g1"}},
                {"expr": head_expr, "ctx": {"github.event_name": "workflow_dispatch", "github.event.pull_request.head.sha": "", "github.sha": "wd1"}},
            ])
            if got_heads != ["mg1", "", "pr1", "wd1"]:
                fail(f"pr-gate.yml job {jid} FM_CI_EXPECTED_HEAD evaluated {got_heads!r}")
            sid_h, sid_b = f"mg_head_{jid.replace('-', '_')}", f"mg_base_{jid.replace('-', '_')}"
            sh = next((s for s in steps if isinstance(s, dict) and s.get("id") == sid_h), None)
            sb = next((s for s in steps if isinstance(s, dict) and s.get("id") == sid_b), None)
            if not sh or not sb:
                fail(f"pr-gate.yml job {jid} missing split guard step {sid_h}/{sid_b}")

            def _run_step(step_obj: Dict[str, Any], extra: Dict[str, str]) -> tuple[int, str]:
                gh_out.write_text("", encoding="utf-8")
                env = {**os.environ, "GITHUB_OUTPUT": str(gh_out), "RUNNER_TEMP": str(td), **extra}
                p = subprocess.run(["bash", "-c", str(step_obj.get("run", ""))], cwd=str(git_repo), env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=10)
                return p.returncode, gh_out.read_text(encoding="utf-8")

            for bad_h in ("", "   ", "0" * 40):
                if _run_step(sh, {"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": bad_h})[0] == 0:
                    fail(f"pr-gate.yml {sid_h} passed invalid FM_CI_EXPECTED_HEAD={bad_h!r}")
            if _run_step(sh, {"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": head_sha})[0] != 0:
                fail(f"pr-gate.yml {sid_h} rejected valid merge_group head")
            for bad_b in ("", "   "):
                rc_b, out_b = _run_step(sb, {"GITHUB_EVENT_NAME": "merge_group", "MERGE_GROUP_BASE_SHA": bad_b, "EXPECTED_BASE": bad_b})
                if rc_b == 0 or "base_sha=" in out_b:
                    fail(f"pr-gate.yml {sid_b} failed empty base_sha guard before fallback")
            rc_okb, out_okb = _run_step(sb, {"GITHUB_EVENT_NAME": "merge_group", "MERGE_GROUP_BASE_SHA": base_sha, "EXPECTED_BASE": base_sha})
            rc_prb, out_prb = _run_step(sb, {"GITHUB_EVENT_NAME": "pull_request", "MERGE_GROUP_BASE_SHA": "", "PR_BASE_SHA": base_sha, "EXPECTED_BASE": base_sha})
            rc_pr_missing, _ = _run_step(sb, {"GITHUB_EVENT_NAME": "pull_request", "MERGE_GROUP_BASE_SHA": "", "PR_BASE_SHA": "", "EXPECTED_BASE": base_sha})
            if (
                rc_okb != 0
                or f"base_sha={base_sha}" not in out_okb
                or rc_prb != 0
                or f"base_sha={base_sha}" not in out_prb
                or rc_pr_missing == 0
            ):
                fail(
                    f"pr-gate.yml {sid_b} failed PR/merge_group base run: "
                    f"ok={rc_okb} pr={rc_prb} pr_missing={rc_pr_missing}"
                )
            if jid != "pr-gate" and f"steps.{sid_b}.outputs.base_sha" not in "\n".join(str(s.get("run", "")) for s in steps if isinstance(s, dict)):
                fail(f"pr-gate.yml job {jid} must pass --base from steps.{sid_b}.outputs.base_sha")


def check_workflow_yaml_if_present(repo: Path) -> None:
    wf = repo / ".github/workflows/pr-gate.yml"
    if not wf.is_file():
        print("CC4 INFO: .github/workflows/pr-gate.yml not yet present (pre-S2-4); workflow YAML check deferred")
        return

    ruby = shutil.which("ruby")
    if not ruby:
        outage("ruby is required to parse .github/workflows/pr-gate.yml")

    proc = subprocess.run(
        [ruby, "-ryaml", "-rjson", "-e", "puts JSON.generate(YAML.safe_load(File.read(ARGV[0]), aliases: true))", str(wf)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
        timeout=15,
    )
    if proc.returncode != 0:
        fail(f"failed parsing {wf}: {proc.stderr.strip()}")
    data = json.loads(proc.stdout)
    raw_text = wf.read_text(encoding="utf-8")

    if data.get("name") != "PR Gate":
        fail(f"pr-gate.yml name must be 'PR Gate', got {data.get('name')!r}")

    on_block = data.get("on", data.get(True, {}))
    if not isinstance(on_block, dict) or "pull_request" not in on_block or "workflow_dispatch" not in on_block:
        fail("pr-gate.yml must trigger on pull_request and workflow_dispatch")
    pr_trig = on_block.get("pull_request")
    if not isinstance(pr_trig, dict):
        fail("pr-gate.yml pull_request trigger must be a mapping")
    if set(pr_trig).intersection(("branches", "branches-ignore", "paths", "paths-ignore")):
        fail("pr-gate.yml pull_request trigger must run for PRs to all bases and paths")
    required_pr_types = {"opened", "reopened", "synchronize", "ready_for_review", "edited"}
    pr_types = set(pr_trig.get("types") or [])
    missing_types = sorted(required_pr_types - pr_types)
    if missing_types:
        fail(f"pr-gate.yml pull_request trigger omits required event types: {missing_types}")
    if "labeled" in pr_types:
        fail("pr-gate.yml pull_request trigger must not include 'labeled'")
    mg_trig = on_block.get("merge_group")
    if not isinstance(mg_trig, dict) or "checks_requested" not in (mg_trig.get("types") or []):
        fail("pr-gate.yml must subscribe to merge_group: types: [checks_requested]")

    conc = data.get("concurrency") or {}
    cancel_expr = conc.get("cancel-in-progress")
    if not isinstance(cancel_expr, str) or "github.event.action" not in cancel_expr:
        fail("pr-gate.yml must gate cancel-in-progress so a cosmetic edit cannot cancel a substantive run")
    cosmetic = {"github.event_name": "pull_request", "github.event.action": "edited",
                "github.event.pull_request.number": "17"}
    retarget = {**cosmetic, "github.event.changes.base.ref.from": "repair/parent"}
    cancel_vals = _eval_gh_exprs(wf, [
        {"expr": cancel_expr, "ctx": cosmetic},
        {"expr": cancel_expr, "ctx": retarget},
        {"expr": cancel_expr, "ctx": {"github.event_name": "pull_request", "github.event.action": "synchronize"}},
        {"expr": cancel_expr, "ctx": {"github.event_name": "merge_group", "github.event.action": "checks_requested"}},
        {"expr": cancel_expr, "ctx": {"github.event_name": "workflow_dispatch", "github.event.action": ""}},
    ])
    if cancel_vals != ["", "true", "true", "true", "true"]:
        fail(f"only cosmetic edits should leave runs intact, got {cancel_vals!r}")
    concur_vals = _eval_gh_exprs(wf, [
        {"expr": conc.get("group", ""), "ctx": cosmetic},
        {"expr": conc.get("group", ""), "ctx": retarget},
        {"expr": conc.get("group", ""), "ctx": {"github.event_name": "merge_group", "github.event.merge_group.head_sha": "h1", "github.run_id": "901", "github.ref": "refs/heads/main"}},
        {"expr": conc.get("group", ""), "ctx": {"github.event_name": "merge_group", "github.event.merge_group.head_sha": "", "github.run_id": "901", "github.ref": "refs/heads/main"}},
        {"expr": conc.get("group", ""), "ctx": {"github.event_name": "pull_request", "github.event.pull_request.number": "17", "github.ref": "refs/pull/17/merge"}},
    ])
    if concur_vals != ["pr-gate-pull_request-17-metadata", "pr-gate-pull_request-17",
                       "pr-gate-merge_group-h1", "pr-gate-merge_group-901", "pr-gate-pull_request-17"]:
        fail(f"pr-gate.yml concurrency.group evaluated {concur_vals!r}")

    jobs = data.get("jobs") or {}
    for os_job in ("contracts-linux", "contracts-macos"):
        if os_job not in jobs:
            fail(f"pr-gate.yml missing mandatory job {os_job}")
        needs = jobs[os_job].get("needs")
        if needs:
            fail(f"pr-gate.yml job {os_job} must launch at t=0 with zero needs, got {needs!r}")

    gate_job = jobs.get("pr-gate")
    if not isinstance(gate_job, dict):
        fail("pr-gate.yml missing final pr-gate job")
    if gate_job.get("name") != "PR Gate":
        fail(f"pr-gate job name must be 'PR Gate', got {gate_job.get('name')!r}")
    if str(gate_job.get("if", "")).strip() not in ("always()", "${{ always() }}"):
        fail("pr-gate job must have unconditional if: always()")
    if any(job.get("name", name) == "PR Gate" for name, job in jobs.items() if name != "pr-gate"):
        fail("PR Gate must identify exactly one terminal job")
    if gate_job.get("continue-on-error", False) is not False:
        fail("pr-gate job must not set continue-on-error: true")
    exp_base_expr = (gate_job.get("env") or {}).get("EXPECTED_BASE", "")
    base_vals = _eval_gh_exprs(wf, [
        {"expr": exp_base_expr, "ctx": {"github.event_name": "merge_group", "github.event.merge_group.base_sha": "mgb", "needs.plan.outputs.base_sha": "planb"}},
        {"expr": exp_base_expr, "ctx": {"github.event_name": "merge_group", "github.event.merge_group.base_sha": "", "needs.plan.outputs.base_sha": "planb"}},
        {"expr": exp_base_expr, "ctx": {"github.event_name": "pull_request", "github.event.pull_request.base.sha": "prb", "github.event.merge_group.base_sha": "", "needs.plan.outputs.base_sha": "planb"}},
        {"expr": exp_base_expr, "ctx": {"github.event_name": "workflow_dispatch", "github.event.pull_request.base.sha": "", "github.event.merge_group.base_sha": "", "needs.plan.outputs.base_sha": "planb"}},
    ])
    if base_vals != ["mgb", "", "prb", "planb"]:
        fail(f"pr-gate.yml pr-gate EXPECTED_BASE evaluated {base_vals!r}, expected ['mgb', '', 'prb', 'planb']")
    agg_step = next((s for s in gate_job.get("steps", []) if isinstance(s, dict) and "aggregate" in str(s.get("run", ""))), None)
    if not agg_step or 'GITHUB_EVENT_NAME' not in str(agg_step.get("run", "")):
        fail("pr-gate.yml pr-gate aggregate step must guard empty EXPECTED_BASE on merge_group before HEAD^1")
    if not isinstance(gate_job.get("needs"), list) or set(gate_job["needs"]) != set(jobs) - {"pr-gate"}:
        fail("pr-gate.yml terminal job must declare needs on every contributing job")
    metadata_env = {**(gate_job.get("env") or {}), **(agg_step.get("env") or {})}
    for field, token in (
        ("FM_EVENT_NAME", "github.event_name"),
        ("FM_PR_NUMBER", "github.event.pull_request.number"),
        ("FM_REPOSITORY_ID", "github.event.repository.id"),
        ("FM_BASE_REF", "github.event.pull_request.base.ref"),
        ("FM_RUN_ID", "github.run_id"),
        ("FM_RUN_ATTEMPT", "github.run_attempt"),
        ("FM_EXPECTED_HEAD_COMMIT", "github.sha"),
    ):
        if token not in str(metadata_env.get(field, "")):
            fail(f"pr-gate.yml terminal aggregate must bind {field} from {token}")
    agg_run = str(agg_step.get("run", ""))
    for flag in ("--event-name", "--pr-number", "--repository-id", "--base-ref", "--run-id", "--run-attempt", "--expected-head-commit"):
        if flag not in agg_run:
            fail(f"pr-gate.yml terminal aggregate must pass {flag}")
    with tempfile.TemporaryDirectory(prefix="fm-cc4-agg-") as agg_td:
        agg_root = Path(agg_td)
        (agg_root / "ci").mkdir()
        (agg_root / "ci/pr-gate.py").write_text("import sys; sys.exit(0)\n", encoding="utf-8")
        subprocess.run(["git", "-C", str(agg_root), "init", "-q", "-b", "main"], check=True)
        subprocess.run(["git", "-C", str(agg_root), "config", "user.name", "cc4"], check=True)
        subprocess.run(["git", "-C", str(agg_root), "config", "user.email", "cc4@example.invalid"], check=True)
        subprocess.run(["git", "-C", str(agg_root), "add", "."], check=True)
        subprocess.run(["git", "-C", str(agg_root), "commit", "-q", "-m", "c1"], check=True)
        agg_p = subprocess.run(
            ["bash", "-c", str(agg_step.get("run", ""))],
            cwd=str(agg_root),
            env={**os.environ, "GITHUB_EVENT_NAME": "merge_group", "EXPECTED_BASE": "", "EXPECTED_TREE": "a", "FM_CI_EXPECTED_HEAD": "a", "RUNNER_TEMP": agg_td, "GITHUB_STEP_SUMMARY": str(agg_root / "summary.md"), "GITHUB_REPOSITORY": "x/y", "GITHUB_RUN_ID": "1", "GITHUB_RUN_ATTEMPT": "1", "NEEDS_JSON": "{}"},
            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=10,
        )
        if agg_p.returncode == 0:
            fail("pr-gate.yml pr-gate aggregate step failed empty EXPECTED_BASE guard on merge_group")

    _check_job_merge_group_guards(wf, jobs)

    if "--contracts-only" in raw_text:
        fail("pr-gate.yml must never invoke --contracts-only")


def _write_json(path: Path, obj: Dict[str, Any]) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(obj, indent=2, sort_keys=True) + "\n", encoding="utf-8")


def _make_verdict(
    lane: str,
    verdict_class: str = "PASS",
    head_sha: str = HEAD_SHA,
    tree_sha: str = TREE_SHA,
    merge_eligible: bool = True,
    checks: List[Dict[str, Any]] | None = None,
    pr_head_sha: str | None = None,
) -> Dict[str, Any]:
    if checks is None:
        checks = [
            {
                "id": f"check:{lane}",
                "contract": "CC1",
                "class": verdict_class,
                "exit_code": 0 if verdict_class == "PASS" else 10,
                "duration_ms": 12,
                "command": "echo ok",
                "message": "ok" if verdict_class == "PASS" else "planted defect",
                "remediation": "",
                "output_tail": "",
            }
        ]
    return {
        "schema": "fm-ci-verdict.v1", "generated_at": "2026-12-08T00:00:00Z",
        "os": "Linux", "lane": lane, "merge_eligible": merge_eligible,
        "class": verdict_class, "exit_code": 0 if verdict_class == "PASS" else 10, "duration_ms": 15,
        "git": {"head_commit": head_sha, "pr_head_sha": pr_head_sha or head_sha, "tested_tree": tree_sha, "base_sha": BASE_SHA, "merge_base": BASE_SHA, "is_merge_commit": "true"},
        "counts": {k: sum(1 for c in checks if c["class"] == k) for k in ("PASS", "PRODUCT_DEFECT", "POLICY_REFUSAL", "CI_OUTAGE")},
        "checks": checks,
    }


def _make_plan() -> Dict[str, Any]:
    return {
        "schema": "fm-ci-plan.v1", "generated_at": "2026-12-08T00:00:00Z",
        "git": {"head_commit": HEAD_SHA, "pr_head_sha": HEAD_SHA, "tested_tree": TREE_SHA, "base_sha": BASE_SHA, "merge_base": BASE_SHA, "is_merge_commit": "true"},
        "changed_files": [], "shellcheck_targets": [],
        "flags": {"touches_bin_or_guards": False, "touches_tests": False, "touches_docs": False, "touches_workflows": False, "has_shell_or_py": False},
        "changed_units": [], "linux_shards": [], "macos_shards": [],
        "required_lanes": ["plan-policy", "contracts-linux", "contracts-macos"],
    }


def _run_aggregate(
    pr_gate: Path,
    plan_path: Path,
    vdir: Path,
    out_path: Path,
    extra_args: List[str] | None = None,
    expected_head: str = HEAD_SHA,
    expected_tree: str = TREE_SHA,
    expected_base: str = BASE_SHA,
) -> tuple[int, Dict[str, Any], str]:
    cmd = [sys.executable, str(pr_gate), "aggregate", "--plan", str(plan_path), "--verdicts-dir", str(vdir), "--expected-head", expected_head, "--expected-tree", expected_tree, "--expected-base", expected_base, "--out", str(out_path)]
    if extra_args:
        cmd.extend(extra_args)
    env = dict(os.environ)
    for key in (
        "FM_EVENT_NAME",
        "FM_PR_NUMBER",
        "FM_REPOSITORY_ID",
        "FM_BASE_REF",
        "FM_RUN_ID",
        "FM_RUN_ATTEMPT",
        "FM_EXPECTED_HEAD_COMMIT",
    ):
        env.pop(key, None)
    proc = subprocess.run(
        cmd, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True, timeout=30, env=env
    )
    return proc.returncode, json.loads(out_path.read_text(encoding="utf-8")), proc.stdout or ""


def check_aggregate_fault_matrix(repo: Path, work_dir: Path) -> None:
    pr_gate = repo / "ci/pr-gate.py"
    if not pr_gate.is_file():
        outage(f"missing {pr_gate}")

    expected_producer = {
        "repository": "MrGTV-love/firstmate",
        "workflow_path": ".github/workflows/pr-gate.yml",
        "run_id": 990011,
        "run_attempt": 1,
        "head_sha": HEAD_SHA,
        "integration_id": 15368,
    }
    def _write_manifest(
        vdir: Path,
        out_path: Path,
        overrides: Dict[str, Dict[str, Any]] | None = None,
    ) -> Path:
        lanes_map: Dict[str, Dict[str, Any]] = {}
        for p in sorted(vdir.glob("verdict-*.json")):
            lane_name = p.name[len("verdict-") : -len(".json")]
            entry: Dict[str, Any] = {
                **expected_producer,
                "filename": p.name,
                "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
            }
            if overrides and lane_name in overrides:
                entry.update(overrides[lane_name])
            lanes_map[lane_name] = entry
        _write_json(out_path, {"lanes": lanes_map})
        return out_path

    def _prov_args(manifest_path: Path) -> List[str]:
        return [
            "--producer-manifest",
            str(manifest_path),
            "--expected-producer-json",
            json.dumps(expected_producer),
        ]

    # Case A + G (F4 constant-receipt producer provenance swap)
    case_a = work_dir / "agg-a"
    plan_a = case_a / "plan.json"
    vdir_a = case_a / "verdicts"
    _write_json(plan_a, _make_plan())
    for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
        _write_json(vdir_a / f"verdict-{lane}.json", _make_verdict(lane))

    auth_manifest_path = _write_manifest(vdir_a, case_a / "producer-auth.json")
    unauth_manifest_path = _write_manifest(
        vdir_a,
        case_a / "producer-unauth.json",
        overrides={"contracts-linux": {"workflow_path": ".github/workflows/untrusted-fork.yml"}},
    )

    def _receipt_digests(d: Path) -> Dict[str, str]:
        return {
            p.name: hashlib.sha256(p.read_bytes()).hexdigest()
            for p in sorted(d.glob("verdict-*.json"))
        }

    digests_before = _receipt_digests(vdir_a)
    rc, data, out = _run_aggregate(
        pr_gate,
        plan_a,
        vdir_a,
        case_a / "out-auth.json",
        _prov_args(auth_manifest_path),
    )
    if rc != 0 or data.get("class") != "PASS" or data.get("merge_eligible") is not True:
        fail(f"aggregate Case A (all green + authorized producer) failed: rc={rc} data={data}\n{out}")

    # Missing provenance flags must fail closed (20 / POLICY_REFUSAL, merge_eligible=false)
    for label, p_args in (
        ("neither provenance flag", []),
        ("only --producer-manifest", ["--producer-manifest", str(auth_manifest_path)]),
        ("only --expected-producer-json", ["--expected-producer-json", json.dumps(expected_producer)]),
    ):
        rc_m, data_m, out_m = _run_aggregate(
            pr_gate,
            plan_a,
            vdir_a,
            case_a / f"out-missing-{label.replace(' ', '_')}.json",
            p_args,
        )
        if rc_m != 20 or data_m.get("class") != "POLICY_REFUSAL" or data_m.get("merge_eligible") is not False:
            fail(
                f"aggregate missing provenance ({label}) expected 20/POLICY_REFUSAL/merge_eligible=false, "
                f"got rc={rc_m} class={data_m.get('class')} merge_eligible={data_m.get('merge_eligible')}\n{out_m}"
            )
        if not any(c["id"] == "gate:producer-provenance-missing" for c in data_m.get("checks", [])):
            fail(f"aggregate missing provenance ({label}) missing gate:producer-provenance-missing: {data_m}")

    rc_u, data_u, out_u = _run_aggregate(
        pr_gate,
        plan_a,
        vdir_a,
        case_a / "out-unauth.json",
        _prov_args(unauth_manifest_path),
    )
    digests_after = _receipt_digests(vdir_a)
    if digests_before != digests_after:
        fail("F4 invariant violated: receipt bytes changed between provenance runs")
    if rc_u == 0 or data_u.get("class") != "POLICY_REFUSAL" or data_u.get("merge_eligible") is not False:
        fail(f"aggregate Case G (F4 unauthorized producer) did not refuse: rc={rc_u} data={data_u}\n{out_u}")
    if not any("producer-unauthorized-contracts-linux" in c["id"] for c in data_u.get("checks", [])):
        fail(f"aggregate Case G missing producer-unauthorized check id: {data_u}")

    # Case B: missing contracts-macos -> 30 (CI_OUTAGE)
    case_b = work_dir / "agg-b"
    _write_json(case_b / "plan.json", _make_plan())
    for lane in ("plan-policy", "contracts-linux"):
        _write_json(case_b / "verdicts" / f"verdict-{lane}.json", _make_verdict(lane))
    m_b = _write_manifest(case_b / "verdicts", case_b / "producer.json")
    rc, data, _ = _run_aggregate(
        pr_gate, case_b / "plan.json", case_b / "verdicts", case_b / "out.json", _prov_args(m_b)
    )
    if rc != 30 or data.get("class") != "CI_OUTAGE":
        fail(f"aggregate Case B (missing lane) expected 30/CI_OUTAGE, got {rc}/{data.get('class')}")

    # Case C: stale lane pr_head_sha -> 20 (POLICY_REFUSAL)
    case_c = work_dir / "agg-c"
    _write_json(case_c / "plan.json", _make_plan())
    _write_json(case_c / "verdicts/verdict-plan-policy.json", _make_verdict("plan-policy"))
    _write_json(case_c / "verdicts/verdict-contracts-linux.json", _make_verdict("contracts-linux", head_sha=STALE_SHA))
    _write_json(case_c / "verdicts/verdict-contracts-macos.json", _make_verdict("contracts-macos"))
    m_c = _write_manifest(case_c / "verdicts", case_c / "producer.json")
    rc, data, _ = _run_aggregate(
        pr_gate, case_c / "plan.json", case_c / "verdicts", case_c / "out.json", _prov_args(m_c)
    )
    if rc != 20 or data.get("class") != "POLICY_REFUSAL":
        fail(f"aggregate Case C (stale head) expected 20/POLICY_REFUSAL, got {rc}/{data.get('class')}")

    # Case D: drifted lane tested_tree -> 30 (CI_OUTAGE)
    case_d = work_dir / "agg-d"
    _write_json(case_d / "plan.json", _make_plan())
    _write_json(case_d / "verdicts/verdict-plan-policy.json", _make_verdict("plan-policy"))
    _write_json(case_d / "verdicts/verdict-contracts-linux.json", _make_verdict("contracts-linux", tree_sha=DRIFT_TREE_SHA))
    _write_json(case_d / "verdicts/verdict-contracts-macos.json", _make_verdict("contracts-macos"))
    m_d = _write_manifest(case_d / "verdicts", case_d / "producer.json")
    rc, data, _ = _run_aggregate(
        pr_gate, case_d / "plan.json", case_d / "verdicts", case_d / "out.json", _prov_args(m_d)
    )
    if rc != 30 or data.get("class") != "CI_OUTAGE":
        fail(f"aggregate Case D (drifted tree) expected 30/CI_OUTAGE, got {rc}/{data.get('class')}")

    # Case E: merge_eligible: false -> 20 (POLICY_REFUSAL)
    case_e = work_dir / "agg-e"
    _write_json(case_e / "plan.json", _make_plan())
    _write_json(case_e / "verdicts/verdict-plan-policy.json", _make_verdict("plan-policy"))
    _write_json(case_e / "verdicts/verdict-contracts-linux.json", _make_verdict("contracts-linux", merge_eligible=False))
    _write_json(case_e / "verdicts/verdict-contracts-macos.json", _make_verdict("contracts-macos"))
    m_e = _write_manifest(case_e / "verdicts", case_e / "producer.json")
    rc, data, _ = _run_aggregate(
        pr_gate, case_e / "plan.json", case_e / "verdicts", case_e / "out.json", _prov_args(m_e)
    )
    if rc != 20 or data.get("class") != "POLICY_REFUSAL":
        fail(f"aggregate Case E (merge_eligible=false) expected 20/POLICY_REFUSAL, got {rc}/{data.get('class')}")

    # Case F: mixed PRODUCT_DEFECT + missing contracts-macos -> 10 naming both
    case_f = work_dir / "agg-f"
    _write_json(case_f / "plan.json", _make_plan())
    _write_json(case_f / "verdicts/verdict-plan-policy.json", _make_verdict("plan-policy"))
    _write_json(case_f / "verdicts/verdict-contracts-linux.json", _make_verdict("contracts-linux", verdict_class="PRODUCT_DEFECT"))
    m_f = _write_manifest(case_f / "verdicts", case_f / "producer.json")
    rc, data, out = _run_aggregate(pr_gate, case_f / "plan.json", case_f / "verdicts", case_f / "out.json", _prov_args(m_f))
    if rc != 10 or data.get("class") != "PRODUCT_DEFECT":
        fail(f"aggregate Case F (mixed 10+30) expected 10/PRODUCT_DEFECT, got {rc}/{data.get('class')}")
    check_ids = [c["id"] for c in data.get("checks", [])]
    if "gate:missing-contracts-macos" not in check_ids:
        fail(f"aggregate Case F did not preserve missing-contracts-macos outage: {check_ids}")
    if "PRODUCT_DEFECT" not in out or "missing-contracts-macos" not in out:
        fail(f"aggregate Case F summary must name both PRODUCT_DEFECT and missing-contracts-macos:\n{out}")

    # Case H: narrowed plan base_sha vs --expected-base -> non-zero refusal
    case_h = work_dir / "agg-h"
    narrow_plan = _make_plan()
    narrow_plan["git"]["base_sha"] = STALE_SHA
    _write_json(case_h / "plan.json", narrow_plan)
    for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
        _write_json(case_h / f"verdicts/verdict-{lane}.json", _make_verdict(lane))
    m_h = _write_manifest(case_h / "verdicts", case_h / "producer.json")
    rc, data, _ = _run_aggregate(pr_gate, case_h / "plan.json", case_h / "verdicts", case_h / "out.json", _prov_args(m_h))
    if rc == 0 or data.get("merge_eligible") is not False:
        fail(f"aggregate Case H (narrowed plan base) must refuse, got rc={rc} data={data}")

    # Case I: 5 atomic single-field lane identity drift checks (4 other fields exact)
    for field_name, bad_val, want_rc in (
        ("base_sha", STALE_SHA, 20), ("merge_base", STALE_SHA, 20),
        ("pr_head_sha", STALE_SHA, 20), ("head_commit", STALE_SHA, 20), ("tested_tree", DRIFT_TREE_SHA, 30),
    ):
        case_i = work_dir / f"agg-i-{field_name}"
        _write_json(case_i / "plan.json", _make_plan())
        _write_json(case_i / "verdicts/verdict-plan-policy.json", _make_verdict("plan-policy"))
        drifted = _make_verdict("contracts-linux")
        drifted["git"][field_name] = bad_val
        _write_json(case_i / "verdicts/verdict-contracts-linux.json", drifted)
        _write_json(case_i / "verdicts/verdict-contracts-macos.json", _make_verdict("contracts-macos"))
        m_i = _write_manifest(case_i / "verdicts", case_i / "producer.json")
        rc, data, _ = _run_aggregate(pr_gate, case_i / "plan.json", case_i / "verdicts", case_i / "out.json", _prov_args(m_i))
        if rc != want_rc or data.get("merge_eligible") is not False:
            fail(f"aggregate Case I ({field_name} drift) expected rc={want_rc}, got rc={rc} data={data}")

    # Case J: partial rerun (-a1 reused alongside -a2) passes, stale -a1 refused (20)
    case_j = work_dir / "agg-j"
    raw_j = case_j / "raw"
    staged_j = case_j / "staged"
    run_id_j = 8801
    _write_json(raw_j / "fm-gate-plan-policy-a1/plan.json", _make_plan())
    _write_json(raw_j / "fm-gate-plan-policy-a1/verdict-plan-policy.json", _make_verdict("plan-policy"))
    _write_json(raw_j / "fm-gate-verdict-contracts-linux-a1/verdict-contracts-linux.json", _make_verdict("contracts-linux"))
    _write_json(raw_j / "fm-gate-verdict-contracts-macos-a1/verdict-contracts-macos.json", _make_verdict("contracts-macos", verdict_class="CI_OUTAGE"))
    _write_json(raw_j / "fm-gate-verdict-contracts-macos-a2/verdict-contracts-macos.json", _make_verdict("contracts-macos"))
    _write_json(case_j / "run.json", {"id": run_id_j, "run_attempt": 2, "path": ".github/workflows/pr-gate.yml", "repository": {"full_name": "MrGTV-love/firstmate"}})
    _write_json(case_j / "arts.json", {"artifacts": [
        {"name": "fm-gate-plan-policy-a1", "expired": False, "workflow_run": {"id": run_id_j}},
        {"name": "fm-gate-verdict-contracts-linux-a1", "expired": False, "workflow_run": {"id": run_id_j}},
        {"name": "fm-gate-verdict-contracts-macos-a1", "expired": False, "workflow_run": {"id": run_id_j}},
        {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id_j}},
    ]})
    _write_json(case_j / "jobs.json", {"jobs": [
        {"name": "Plan and policy", "run_id": run_id_j, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:00:00Z"},
        {"name": "Contracts (Linux)", "run_id": run_id_j, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:00:01Z"},
        {"name": "Contracts (macOS Bash 3.2)", "run_id": run_id_j, "run_attempt": 1, "conclusion": "failure", "started_at": "2026-12-10T01:00:02Z"},
        {"name": "Plan and policy", "run_id": run_id_j, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:00:00Z"},
        {"name": "Contracts (Linux)", "run_id": run_id_j, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:00:01Z"},
        {"name": "Contracts (macOS Bash 3.2)", "run_id": run_id_j, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:05:00Z"},
    ]})
    for tag, remove_a2, want_rc in (("valid", False, 0), ("stale", True, 20)):
        if remove_a2:
            shutil.rmtree(raw_j / "fm-gate-verdict-contracts-macos-a2")
        subprocess.run(
            [sys.executable, str(pr_gate), "build-provenance-manifest", "--artifacts-dir", str(raw_j),
             "--run-json", str(case_j / "run.json"), "--artifacts-json", str(case_j / "arts.json"),
             "--jobs-json", str(case_j / "jobs.json"), "--expected-run-id", str(run_id_j),
             "--stage-dir", str(staged_j), "--expected-producer-out", str(case_j / "exp.json"),
             "--out", str(case_j / "man.json")],
            check=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
        )
        rc, data, _ = _run_aggregate(
            pr_gate, staged_j / "plan.json", staged_j, case_j / f"out-{tag}.json",
            ["--producer-manifest", str(case_j / "man.json"), "--expected-producer-json", (case_j / "exp.json").read_text()],
        )
        if rc != want_rc:
            fail(f"aggregate Case J ({tag} rerun) expected rc={want_rc}, got rc={rc} data={data}")

    # Case K: pull_request terminal metadata binds to the actual event context.
    pr_dir = work_dir / "agg-pr"
    pr_head = "6" * 40
    pr_plan = _make_plan()
    pr_plan["git"]["pr_head_sha"] = pr_head
    _write_json(pr_dir / "plan.json", pr_plan)
    for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
        _write_json(
            pr_dir / "verdicts" / f"verdict-{lane}.json",
            _make_verdict(lane, pr_head_sha=pr_head),
        )
    m_pr = _write_manifest(pr_dir / "verdicts", pr_dir / "producer.json")

    def _meta(**overrides: Any) -> List[str]:
        values: Dict[str, Any] = {
            "event-name": "pull_request",
            "pr-number": "735",
            "repository-id": "1380859068",
            "base-ref": "integration/parent/child",
            "run-id": "990011",
            "run-attempt": "1",
            "expected-head-commit": HEAD_SHA,
        }
        values.update(overrides)
        args_out: List[str] = []
        for key, value in values.items():
            args_out.extend([f"--{key}", str(value)])
        return args_out

    rc, data, out = _run_aggregate(
        pr_gate,
        pr_dir / "plan.json",
        pr_dir / "verdicts",
        pr_dir / "out.json",
        [*_prov_args(m_pr), *_meta()],
        expected_head=pr_head,
    )
    expected_meta = {
        "event_name": "pull_request",
        "pr_number": 735,
        "repository_id": 1380859068,
        "base_ref": "integration/parent/child",
        "run_id": 990011,
        "run_attempt": 1,
    }
    if rc != 0 or data.get("class") != "PASS":
        fail(f"aggregate Case K (pull_request metadata) failed: rc={rc} data={data}\n{out}")
    for key, want in expected_meta.items():
        if data.get(key) != want or type(data.get(key)) is not type(want):
            fail(f"aggregate Case K top-level {key} = {data.get(key)!r}, expected {want!r}")
    for key, want in (
        ("head_commit", HEAD_SHA),
        ("tested_tree", TREE_SHA),
        ("base_sha", BASE_SHA),
        ("pr_head_sha", pr_head),
    ):
        if data.get("git", {}).get(key) != want:
            fail(f"aggregate Case K git.{key} = {data.get('git', {}).get(key)!r}, expected {want!r}")

    pr_negative = (
        ("missing pr_number", {"pr-number": ""}, "gate:event-pr_number"),
        ("non-integer pr_number", {"pr-number": "abc"}, "gate:event-pr_number"),
        ("zero repository_id", {"repository-id": "0"}, "gate:event-repository_id"),
        ("refs base_ref", {"base-ref": "refs/heads/main"}, "gate:event-base-ref"),
        ("missing run_id", {"run-id": ""}, "gate:event-run_id"),
        ("zero run_attempt", {"run-attempt": "0"}, "gate:event-run_attempt"),
        ("unknown event", {"event-name": "issues"}, "gate:event-name-invalid"),
        ("malformed head commit", {"expected-head-commit": "not-a-sha"}, "gate:expected-head-commit-invalid"),
        ("wrong head commit", {"expected-head-commit": STALE_SHA}, "gate:plan-head-commit-binding"),
    )
    for tag, overrides, want_check in pr_negative:
        rc_n, data_n, out_n = _run_aggregate(
            pr_gate,
            pr_dir / "plan.json",
            pr_dir / "verdicts",
            pr_dir / f"out-pr-{tag.replace(' ', '-')}.json",
            [*_prov_args(m_pr), *_meta(**overrides)],
            expected_head=pr_head,
        )
        if rc_n == 0 or data_n.get("merge_eligible") is not False:
            fail(f"aggregate Case K negative ({tag}) must refuse, got rc={rc_n} data={data_n}\n{out_n}")
        if not any(c.get("id") == want_check for c in data_n.get("checks", [])):
            fail(f"aggregate Case K negative ({tag}) missing {want_check}: {data_n.get('checks')}")

    # Group and dispatch stay distinct; dispatch carries no PR identity.
    rc_d, data_d, out_d = _run_aggregate(
        pr_gate,
        pr_dir / "plan.json",
        pr_dir / "verdicts",
        pr_dir / "out-dispatch.json",
        [*_prov_args(m_pr), "--event-name", "workflow_dispatch", "--run-id", "990011", "--run-attempt", "1"],
        expected_head=pr_head,
    )
    if rc_d != 0 or data_d.get("event_name") != "workflow_dispatch" or "pr_number" in data_d:
        fail(f"aggregate dispatch event was not kept distinct: rc={rc_d} data={data_d}\n{out_d}")

    # Case L: planned lanes, skipped/missing/invalid needs, and proven no-work.
    planned_plan = _make_plan()
    planned_plan["linux_shards"] = [
        {"shard": 1, "total": 1, "lane_id": "1of1", "units": ["changed:tests/fm-dod-lib.test.sh"]}
    ]
    planned_plan["required_lanes"] = [
        *planned_plan["required_lanes"],
        "changed-linux-1of1",
    ]

    def _planned_case(name: str, plan_obj: Dict[str, Any], needs: Dict[str, Any] | None = None,
                      omit_lane: str | None = None) -> tuple[int, Dict[str, Any]]:
        pdir = work_dir / f"agg-planned-{name}"
        _write_json(pdir / "plan.json", plan_obj)
        lanes = ["plan-policy", "contracts-linux", "contracts-macos", "changed-linux-1of1"]
        for lane in lanes:
            if lane == omit_lane:
                continue
            _write_json(pdir / "verdicts" / f"verdict-{lane}.json", _make_verdict(lane))
        manifest = _write_manifest(pdir / "verdicts", pdir / "producer.json")
        extra = _prov_args(manifest)
        if needs is not None:
            extra = [*extra, "--needs-json", json.dumps(needs)]
        rc_p, data_p, _ = _run_aggregate(
            pr_gate, pdir / "plan.json", pdir / "verdicts", pdir / "out.json", extra
        )
        return rc_p, data_p

    rc_skip, data_skip = _planned_case(
        "skipped", planned_plan, {"changed-linux": {"result": "skipped"}}
    )
    if rc_skip != 30 or not any(
        c.get("id") == "gate:job-changed-linux" for c in data_skip.get("checks", [])
    ):
        fail(f"planned-lane skip must fail closed: rc={rc_skip} data={data_skip}")

    rc_cancel, data_cancel = _planned_case(
        "cancelled", planned_plan, {"changed-linux": {"result": "cancelled"}}
    )
    if rc_cancel != 30 or not any(
        c.get("id") == "gate:job-changed-linux" for c in data_cancel.get("checks", [])
    ):
        fail(f"planned-lane cancellation must fail closed: rc={rc_cancel} data={data_cancel}")

    rc_missing, data_missing = _planned_case("missing", planned_plan, omit_lane="changed-linux-1of1")
    if rc_missing != 30 or not any(
        c.get("id") == "gate:missing-changed-linux-1of1" for c in data_missing.get("checks", [])
    ):
        fail(f"missing planned verdict must fail closed: rc={rc_missing} data={data_missing}")

    rc_nowork, data_nowork = _planned_case(
        "no-work", _make_plan(), {"changed-linux": {"result": "skipped"}}
    )
    if rc_nowork != 0 or data_nowork.get("class") != "PASS":
        fail(f"valid no-work changed skip must pass: rc={rc_nowork} data={data_nowork}")

    bad_shard_plan = _make_plan()
    bad_shard_plan["linux_shards"] = [{"shard": 1, "total": 1, "lane_id": "", "units": []}]
    rc_bad, data_bad = _planned_case("bad-shard", bad_shard_plan)
    if rc_bad != 20 or not any(
        c.get("id") == "gate:plan-shards-invalid" for c in data_bad.get("checks", [])
    ):
        fail(f"invalid plan shard matrix must refuse: rc={rc_bad} data={data_bad}")

    unexpected_plan = _make_plan()
    unexpected_plan["required_lanes"] = [
        *unexpected_plan["required_lanes"],
        "changed-linux-1of1",
    ]
    rc_unexpected, data_unexpected = _planned_case("unexpected", unexpected_plan)
    if rc_unexpected != 20 or not any(
        c.get("id") == "gate:plan-unexpected-changed-linux-1of1"
        for c in data_unexpected.get("checks", [])
    ):
        fail(f"unexpected planned lane must refuse: rc={rc_unexpected} data={data_unexpected}")

    rc_unknown, data_unknown = _planned_case(
        "unknown-job", _make_plan(), {"mystery": {"result": "success"}}
    )
    if rc_unknown != 20 or not any(
        c.get("id") == "gate:needs-json-unknown" for c in data_unknown.get("checks", [])
    ):
        fail(f"unknown needs job must refuse: rc={rc_unknown} data={data_unknown}")

    rc_bad_result, data_bad_result = _planned_case(
        "bad-result", _make_plan(), {"contracts-linux": {"result": 7}}
    )
    if rc_bad_result != 30 or not any(
        c.get("id") == "gate:needs-json-result-contracts-linux"
        for c in data_bad_result.get("checks", [])
    ):
        fail(f"invalid needs result must fail closed: rc={rc_bad_result} data={data_bad_result}")

    rc_neutral, data_neutral = _planned_case(
        "neutral", _make_plan(), {"contracts-linux": {"result": "neutral"}}
    )
    if rc_neutral != 30 or not any(
        c.get("id") == "gate:job-contracts-linux" for c in data_neutral.get("checks", [])
    ):
        fail(f"neutral mandatory lane must fail closed: rc={rc_neutral} data={data_neutral}")


def main() -> int:
    parser = argparse.ArgumentParser(prog="ci/contracts/cc4_merge_evidence.py")
    parser.add_argument("--repo", default=".")
    args = parser.parse_args()
    repo = Path(args.repo).resolve()

    with tempfile.TemporaryDirectory(prefix="fm-cc4-") as tmp:
        work_dir = Path(tmp)
        check_live_pr_merge(repo, work_dir)
        check_workflow_yaml_if_present(repo)
        check_aggregate_fault_matrix(repo, work_dir)

    print("CC4 PASS: live fm-pr-merge refusal, workflow check, aggregate fault matrix, and F4 provenance verified")
    return EXIT_PASS


if __name__ == "__main__":
    sys.exit(main())
