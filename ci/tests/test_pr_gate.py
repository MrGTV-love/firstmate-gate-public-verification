#!/usr/bin/env python3
"""Unit tests for ci/pr-gate.py (stdlib unittest)."""

from __future__ import annotations

import contextlib
import io
import hashlib
import importlib.util
import json
import math
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path

REPO_ROOT = Path(__file__).resolve().parents[2]
PR_GATE_PATH = REPO_ROOT / "ci/pr-gate.py"


def load_pr_gate_module():
    spec = importlib.util.spec_from_file_location("pr_gate", str(PR_GATE_PATH))
    mod = importlib.util.module_from_spec(spec)
    assert spec and spec.loader
    spec.loader.exec_module(mod)
    return mod


pr_gate = load_pr_gate_module()


class TestPrGateCore(unittest.TestCase):
    def test_verdict_precedence(self):
        self.assertEqual(pr_gate.worst_class(["PASS", "PASS"]), "PASS")
        self.assertEqual(pr_gate.worst_class(["PASS", "CI_OUTAGE"]), "CI_OUTAGE")
        self.assertEqual(pr_gate.worst_class(["CI_OUTAGE", "POLICY_REFUSAL"]), "POLICY_REFUSAL")
        self.assertEqual(
            pr_gate.worst_class(["CI_OUTAGE", "POLICY_REFUSAL", "PRODUCT_DEFECT"]),
            "PRODUCT_DEFECT",
        )
        self.assertEqual(pr_gate.CLASS_TO_EXIT["PASS"], 0)
        self.assertEqual(pr_gate.CLASS_TO_EXIT["PRODUCT_DEFECT"], 10)
        self.assertEqual(pr_gate.CLASS_TO_EXIT["POLICY_REFUSAL"], 20)
        self.assertEqual(pr_gate.CLASS_TO_EXIT["CI_OUTAGE"], 30)

    def test_lpt_shard_packing_caps(self):
        units = [
            {
                "id": f"changed:tests/t{i}.test.sh",
                "script": f"tests/t{i}.test.sh",
                "cases": [],
                "est_s": 400.0,
                "portable_macos": True,
            }
            for i in range(25)
        ]
        linux = pr_gate.lpt_pack_shards(units, pr_gate.MAX_LINUX_SHARDS, pr_gate.LINUX_TARGET_WORKER_S)
        macos = pr_gate.lpt_pack_shards(units, pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S)
        self.assertLessEqual(len(linux), 8)
        self.assertLessEqual(len(macos), 8)
        # Total PR jobs: plan + contracts-linux + contracts-macos + linux + macos + pr-gate <= 20
        self.assertLessEqual(4 + len(linux) + len(macos), 20)
        # Every unit assigned exactly once
        linux_ids = [u for s in linux for u in s["units"]]
        self.assertEqual(sorted(linux_ids), sorted(u["id"] for u in units))
        # Concurrent pull_request runs cap macOS shards at PR_MAX_MACOS_SHARDS=2
        # so total PR jobs stay <= 16 (4 fixed + 8 Linux + 2 macOS = 14) without
        # starving GitHub's ~4-slot macOS pool.
        pr_macos = pr_gate.lpt_pack_shards(units, pr_gate.PR_MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S)
        self.assertEqual(pr_gate.PR_MAX_MACOS_SHARDS, 2)
        self.assertLessEqual(len(pr_macos), 2)
        self.assertLessEqual(4 + len(linux) + len(pr_macos), 16)
        pr_macos_ids = [u for s in pr_macos for u in s["units"]]
        self.assertEqual(sorted(pr_macos_ids), sorted(u["id"] for u in units))

    def test_build_plan_caps_macos_shards_on_pull_request_only(self):
        from unittest import mock
        fake_git = {
            "base_ref": "HEAD",
            "merge_base": "a" * 40,
            "pr_head_sha": "b" * 40,
            "tested_tree": "c" * 40,
            "head_is_dirty": False,
        }
        # Exercise real load_weight_hints, select_changed_tests, build_changed_units,
        # lpt_pack_shards, and check_merge_group_budget on a real heavy suite.
        with mock.patch.object(pr_gate, "resolve_git_identity", return_value=fake_git), \
             mock.patch.object(
                 pr_gate,
                 "list_changed_files",
                 return_value=["tests/fm-slack-watch-edge.test.sh"],
             ):
            with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "pull_request"}, clear=False):
                pr_plan = pr_gate.build_plan(REPO_ROOT, None, False)
            with mock.patch.dict(os.environ, {"GITHUB_EVENT_NAME": "merge_group"}, clear=False):
                mg_plan = pr_gate.build_plan(REPO_ROOT, None, False)
        self.assertEqual(len(pr_plan["macos_shards"]), 2)
        self.assertGreater(len(mg_plan["macos_shards"]), 2)
        self.assertLessEqual(len(mg_plan["macos_shards"]), 8)
        self.assertLessEqual(4 + len(pr_plan["linux_shards"]) + len(pr_plan["macos_shards"]), 16)
        pr_ids = sorted(u for s in pr_plan["macos_shards"] for u in s["units"])
        mg_ids = sorted(u for s in mg_plan["macos_shards"] for u in s["units"])
        self.assertEqual(pr_ids, mg_ids)

    def test_macos_calibration_splits_medium_and_heavy_linux_workloads(self):
        self.assertEqual(pr_gate.MACOS_TARGET_WORKER_S, 180.0)
        # 450s Linux workload (~1035s on macOS) splits into 3 macOS shards
        med_units = [
            {
                "id": f"changed:tests/m{i}.test.sh",
                "script": f"tests/m{i}.test.sh",
                "cases": [],
                "est_s": 150.0,
                "portable_macos": True,
            }
            for i in range(3)
        ]
        self.assertEqual(
            len(pr_gate.lpt_pack_shards(med_units, pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S)),
            3,
        )
        # 750s Linux workload (~1725s on macOS) splits into 5 macOS shards
        heavy_units = [
            {
                "id": f"changed:tests/h{i}.test.sh",
                "script": f"tests/h{i}.test.sh",
                "cases": [],
                "est_s": 150.0,
                "portable_macos": True,
            }
            for i in range(5)
        ]
        self.assertEqual(
            len(pr_gate.lpt_pack_shards(heavy_units, pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S)),
            5,
        )

    def test_critical_companion_and_splits_selection(self):
        weights = pr_gate.load_weight_hints(REPO_ROOT)
        # All four CRITICAL_COMPANION_TESTS mappings
        for path in ("bin/fm-guard-readiness.py", "bin/fm-pr-merge.sh"):
            sel = pr_gate.select_changed_tests(REPO_ROOT, [path], weights)
            self.assertIn("tests/fm-pr-merge-checks.test.sh", sel)
            self.assertIn("tests/fm-pr-merge-forges.test.sh", sel)
            self.assertIn("tests/fm-pr-close-items.test.sh", sel)
        sel_rev = pr_gate.select_changed_tests(REPO_ROOT, ["bin/fm-pr-auto-review.py"], weights)
        self.assertIn("tests/fm-pr-merge-checks.test.sh", sel_rev)
        self.assertIn("tests/fm-pr-merge-forges.test.sh", sel_rev)
        sel_sp = pr_gate.select_changed_tests(REPO_ROOT, ["bin/fm-spawn.sh"], weights)
        self.assertIn("tests/fm-spawn-claude-api-key-guard.test.sh", sel_sp)
        # Any touched test script or manifest pulls in tests/fm-test-run-splits.test.sh
        sel_t = pr_gate.select_changed_tests(REPO_ROOT, ["tests/fm-enforcement-plane-owned-paths.test.sh"], weights)
        self.assertIn("tests/fm-test-run-splits.test.sh", sel_t)
        sel_m = pr_gate.select_changed_tests(REPO_ROOT, ["tests/manifests/families/pr-forge.tests"], weights)
        self.assertIn("tests/fm-test-run-splits.test.sh", sel_m)
        sel_h = pr_gate.select_changed_tests(REPO_ROOT, ["tests/fm-pr-merge-helpers.sh"], weights)
        self.assertIn("tests/fm-test-run-splits.test.sh", sel_h)
        # Negative scoping: docs-only or unrelated bin/ edits do not widen to splits or companions
        sel_doc = pr_gate.select_changed_tests(REPO_ROOT, ["README.md"], weights)
        self.assertEqual(sel_doc, [])
        sel_other = pr_gate.select_changed_tests(REPO_ROOT, ["bin/fm-lint.sh"], weights)
        self.assertNotIn("tests/fm-spawn-claude-api-key-guard.test.sh", sel_other)
        self.assertNotIn("tests/fm-pr-merge-checks.test.sh", sel_other)
        self.assertNotIn("tests/fm-pr-merge-forges.test.sh", sel_other)
        self.assertNotIn("tests/fm-pr-close-items.test.sh", sel_other)
        self.assertNotIn("tests/fm-test-run-splits.test.sh", sel_other)

    def test_fail_on_skip_converts_exit_0_to_ci_outage(self):
        with tempfile.TemporaryDirectory() as tmp:
            chk = pr_gate.run_subprocess_check(
                "test:skip",
                "CC1",
                [sys.executable, "-c", 'print("  skip: missing tmux")'],
                Path(tmp),
                "PRODUCT_DEFECT",
                timeout_s=10,
                fail_on_skip=True,
            )
            self.assertEqual(chk["class"], "CI_OUTAGE")
            self.assertEqual(chk["exit_code"], 30)

    def test_scoped_shellcheck_targets_and_caller_cap(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "bin").mkdir()
            (root / "tests").mkdir()
            (root / "docs").mkdir()
            (root / "bin/helper-lib.sh").write_text("#!/usr/bin/env bash\n", encoding="utf-8")
            # Create 10 callers of different sizes using quoted and ./-prefixed source directives
            for i in range(10):
                pad = "#" * (i * 20)
                src = '"./bin/helper-lib.sh"' if i % 2 == 0 else "bin/helper-lib.sh"
                (root / f"bin/caller-{i:02d}.sh").write_text(
                    f"#!/usr/bin/env bash\n# shellcheck source={src}\n{pad}\n",
                    encoding="utf-8",
                )
            # Docs-only diff yields empty targets
            self.assertEqual(pr_gate.compute_shellcheck_targets(root, ["docs/guide.md"]), [])
            # Changed helper yields itself + 8 smallest callers
            targets = pr_gate.compute_shellcheck_targets(root, ["bin/helper-lib.sh"])
            self.assertEqual(len(targets), 9)
            self.assertIn("bin/helper-lib.sh", targets)
            self.assertIn("bin/caller-00.sh", targets)
            self.assertNotIn("bin/caller-09.sh", targets)

    def test_case_chunking_for_heavy_monolith(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "tests").mkdir()
            funcs = "\n".join(f"test_case_{i}() {{\n  echo ok\n}}" for i in range(8))
            (root / "tests/fm-heavy.test.sh").write_text(
                f"#!/usr/bin/env bash\n{funcs}\nfm_test_run_cases \"$@\"\n",
                encoding="utf-8",
            )
            units = pr_gate.build_changed_units(
                root, ["tests/fm-heavy.test.sh"], {"tests/fm-heavy.test.sh": 180.0}
            )
            self.assertEqual(len(units), 4)
            all_cases = [c for u in units for c in u["cases"]]
            self.assertEqual(sorted(all_cases), sorted(f"test_case_{i}" for i in range(8)))

    def test_live_only_exclusion(self):
        self.assertTrue(pr_gate.is_live_only_test("tests/fm-foo-live.test.sh"))
        self.assertTrue(pr_gate.is_live_only_test("tests/fm-foo-live-e2e.test.sh"))
        self.assertTrue(pr_gate.is_live_only_test("tests/fm-x-herdr-y.test.sh"))
        self.assertTrue(pr_gate.is_live_only_test("tests/fm-no-mistakes-required.test.sh"))
        self.assertFalse(pr_gate.is_live_only_test("tests/fm-project-mode.test.sh"))

    def test_plan_schema_and_flags_on_real_repo(self):
        verifying_pr = pr_gate.is_pull_request_event() and bool(os.environ.get("FM_CI_EXPECTED_HEAD"))
        if verifying_pr:
            base_ref = os.environ["PR_BASE_SHA"]
        else:
            base_ref = next(
                (
                    cand
                    for cand in ("origin/main", "main", "HEAD^1")
                    if pr_gate.run_git(REPO_ROOT, ["rev-parse", "--verify", f"{cand}^{{commit}}"])[0] == 0
                    and pr_gate.run_git(REPO_ROOT, ["merge-base", "--is-ancestor", cand, "HEAD"])[0] == 0
                ),
                None,
            )
        plan = pr_gate.build_plan(REPO_ROOT, base_ref, include_worktree=False)
        if verifying_pr:
            self.assertEqual(plan["git"]["base_sha"], base_ref)
        self.assertEqual(plan["schema"], "fm-ci-plan.v1")
        for key in ("git", "changed_files", "shellcheck_targets", "flags", "changed_units", "linux_shards", "macos_shards", "required_lanes"):
            self.assertIn(key, plan)
        self.assertIn("plan-policy", plan["required_lanes"])
        self.assertIn("contracts-linux", plan["required_lanes"])
        self.assertIn("contracts-macos", plan["required_lanes"])

    def test_darwin_scoped_shellcheck_serializes_workers_without_skipping_checks(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            (root / "bin").mkdir()
            for name in ("a.sh", "b.sh", "c.sh"):
                (root / "bin" / name).write_text("#!/usr/bin/env bash\necho ok\n", encoding="utf-8")
            plan = {"shellcheck_targets": ["bin/a.sh", "bin/b.sh", "bin/c.sh"]}
            threading_mod = __import__("threading")
            types_mod = __import__("types")
            orig_sys = pr_gate.platform.system
            orig_res = pr_gate.resolve_pinned_tool
            orig_run = pr_gate.subprocess.run
            orig_pool_cls = pr_gate.concurrent.futures.ThreadPoolExecutor

            # 1. Darwin caps ThreadPoolExecutor max_workers=1 deterministically (schedule-independent),
            #    executes every target sequentially, and propagates PRODUCT_DEFECT.
            darwin_max_workers = []
            darwin_seen = []
            in_flight = 0
            overlap_detected = False
            lock = threading_mod.Lock()

            class RecordingPool(orig_pool_cls):
                def __init__(self, *args, **kwargs):
                    mw = kwargs.get("max_workers", args[0] if args else None)
                    darwin_max_workers.append(mw)
                    super().__init__(*args, **kwargs)

            try:
                pr_gate.platform.system = lambda: "Darwin"
                pr_gate.resolve_pinned_tool = lambda r, tool, ver: ("/fake/shellcheck", ver, None)
                pr_gate.concurrent.futures.ThreadPoolExecutor = RecordingPool

                def fake_darwin_run(cmd, **kwargs):
                    nonlocal in_flight, overlap_detected
                    with lock:
                        in_flight += 1
                        if in_flight > 1:
                            overlap_detected = True
                        darwin_seen.append(cmd[-1])
                        in_flight -= 1
                    return types_mod.SimpleNamespace(
                        returncode=1 if cmd[-1] == "bin/b.sh" else 0,
                        stdout="SC2086 defect\n" if cmd[-1] == "bin/b.sh" else "",
                    )

                pr_gate.subprocess.run = fake_darwin_run
                chk_darwin = pr_gate.check_scoped_shellcheck(root, plan, jobs=3)
            finally:
                pr_gate.platform.system = orig_sys
                pr_gate.resolve_pinned_tool = orig_res
                pr_gate.subprocess.run = orig_run
                pr_gate.concurrent.futures.ThreadPoolExecutor = orig_pool_cls

            self.assertEqual(darwin_max_workers, [1])
            self.assertFalse(overlap_detected)
            self.assertEqual(darwin_seen, ["bin/a.sh", "bin/b.sh", "bin/c.sh"])
            self.assertEqual(chk_darwin["class"], "PRODUCT_DEFECT")

            # 2. Linux preserves parallel execution (max_workers=3, verified via deterministic 3-party Barrier).
            linux_max_workers = []
            barrier = threading_mod.Barrier(3, timeout=5.0)

            class LinuxRecordingPool(orig_pool_cls):
                def __init__(self, *args, **kwargs):
                    mw = kwargs.get("max_workers", args[0] if args else None)
                    linux_max_workers.append(mw)
                    super().__init__(*args, **kwargs)

            try:
                pr_gate.platform.system = lambda: "Linux"
                pr_gate.resolve_pinned_tool = lambda r, tool, ver: ("/fake/shellcheck", ver, None)
                pr_gate.concurrent.futures.ThreadPoolExecutor = LinuxRecordingPool

                def fake_linux_run(cmd, **kwargs):
                    barrier.wait()
                    return types_mod.SimpleNamespace(returncode=0, stdout="")

                pr_gate.subprocess.run = fake_linux_run
                chk_linux = pr_gate.check_scoped_shellcheck(root, plan, jobs=3)
            finally:
                pr_gate.platform.system = orig_sys
                pr_gate.resolve_pinned_tool = orig_res
                pr_gate.subprocess.run = orig_run
                pr_gate.concurrent.futures.ThreadPoolExecutor = orig_pool_cls

            self.assertEqual(linux_max_workers, [3])
            self.assertEqual(chk_linux["class"], "PASS")


    def test_pull_request_requires_explicit_synthetic_merge_identity(self):
        from unittest import mock

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)

            def git(*args):
                return subprocess.check_output(
                    ["git", "-C", str(root), *args], text=True
                ).strip()

            subprocess.run(["git", "-C", str(root), "init", "-q", "-b", "main"], check=True)
            subprocess.run(
                ["git", "-C", str(root), "config", "user.email", "t@example.invalid"],
                check=True,
            )
            subprocess.run(
                ["git", "-C", str(root), "config", "user.name", "t"], check=True
            )
            (root / "base.txt").write_text("base\n", encoding="utf-8")
            git("add", "base.txt")
            git("commit", "-q", "-m", "base")
            b0 = git("rev-parse", "HEAD")
            (root / "child.txt").write_text("child\n", encoding="utf-8")
            git("add", "child.txt")
            git("commit", "-q", "-m", "child")
            pr_head = git("rev-parse", "HEAD")
            tree = git("rev-parse", f"{pr_head}^{{tree}}")
            merge_sha = git(
                "commit-tree", tree, "-p", b0, "-p", pr_head, "-m", "synthetic merge"
            )
            git("checkout", "-q", "--detach", merge_sha)
            pr_env = {"GITHUB_EVENT_NAME": "pull_request", "FM_CI_EXPECTED_HEAD": pr_head}

            with mock.patch.dict(os.environ, pr_env, clear=False):
                plan = pr_gate.build_plan(root, b0, include_worktree=False)
            self.assertEqual(plan["git"]["head_commit"], merge_sha)
            self.assertEqual(plan["git"]["pr_head_sha"], pr_head)
            self.assertEqual(plan["git"]["base_sha"], b0)
            self.assertEqual(plan["git"]["merge_base"], b0)
            self.assertEqual(plan["git"]["is_merge_commit"], "true")
            self.assertEqual(plan["changed_files"], ["child.txt"])

            # Advance the base with a base-only change; the synthetic merge must
            # still diff from the supplied base and exclude base-only paths.
            git("checkout", "-q", "--detach", b0)
            (root / "parent-only.txt").write_text("parent\n", encoding="utf-8")
            git("add", "parent-only.txt")
            git("commit", "-q", "-m", "parent advance")
            b1 = git("rev-parse", "HEAD")
            git("checkout", "-q", "--detach", b1)
            (root / "child.txt").write_text("child\n", encoding="utf-8")
            git("add", "child.txt")
            tree2 = git("write-tree")
            merge2 = git("commit-tree", tree2, "-p", b1, "-p", pr_head, "-m", "retarget merge")
            git("checkout", "-q", "--detach", merge2)

            with mock.patch.dict(os.environ, pr_env, clear=False):
                plan2 = pr_gate.build_plan(root, b1, include_worktree=False)
            # Control: the stale pre-advance base still counts the base-only path,
            # proving the explicit event base is what removes it.
            with mock.patch.dict(
                os.environ,
                {"GITHUB_EVENT_NAME": "workflow_dispatch", "FM_CI_EXPECTED_HEAD": ""},
                clear=False,
            ):
                stale = pr_gate.build_plan(root, b0, include_worktree=False)
            self.assertEqual(plan2["changed_files"], ["child.txt"])
            self.assertEqual(sorted(stale["changed_files"]), ["child.txt", "parent-only.txt"])

            plan_out = root / "plan.json"

            def plan_rc(base):
                argv = ["plan", "--repo", str(root), "--out", str(plan_out)]
                if base is not None:
                    argv.extend(["--base", base])
                return pr_gate.main(argv)

            # Reversed parents, the raw PR head, a relative base, and a missing
            # base all refuse instead of guessing a base.
            reversed_sha = git(
                "commit-tree", tree2, "-p", pr_head, "-p", b1, "-m", "reversed merge"
            )
            git("checkout", "-q", "--detach", reversed_sha)
            with mock.patch.dict(os.environ, pr_env, clear=False):
                self.assertEqual(plan_rc(b1), 20)
            git("checkout", "-q", "--detach", pr_head)
            with mock.patch.dict(os.environ, pr_env, clear=False):
                self.assertEqual(plan_rc(b0), 20)
            git("checkout", "-q", "--detach", merge2)
            with mock.patch.dict(os.environ, pr_env, clear=False):
                self.assertEqual(plan_rc("HEAD^1"), 20)
                self.assertEqual(plan_rc(None), 2)


class TestPrGateAggregate(unittest.TestCase):
    HEAD = "a" * 40
    STALE = "b" * 40
    TREE = "c" * 40
    DRIFT_TREE = "d" * 40
    BASE = "e" * 40

    def _plan(self, required_lanes=None):
        return {
            "schema": "fm-ci-plan.v1",
            "generated_at": "2026-12-08T00:00:00Z",
            "git": {
                "head_commit": self.HEAD,
                "pr_head_sha": self.HEAD,
                "tested_tree": self.TREE,
                "base_sha": self.BASE,
                "merge_base": self.BASE,
                "is_merge_commit": "true",
            },
            "changed_files": [],
            "shellcheck_targets": [],
            "flags": {
                "touches_bin_or_guards": False,
                "touches_tests": False,
                "touches_docs": False,
                "touches_workflows": False,
                "has_shell_or_py": False,
            },
            "changed_units": [],
            "linux_shards": [],
            "macos_shards": [],
            "required_lanes": (
                ["plan-policy", "contracts-linux", "contracts-macos"]
                if required_lanes is None
                else required_lanes
            ),
        }

    EXPECTED_PRODUCER = {
        "workflow_path": ".github/workflows/pr-gate.yml",
        "run_id": 4242,
        "integration_id": 15368,
    }

    def _write_manifest(self, tmp: Path, name: str = "auth.json", overrides=None) -> Path:
        vdir = tmp / "verdicts"
        lanes_map = {}
        for p in sorted(vdir.glob("verdict-*.json")):
            lane = p.name[len("verdict-") : -len(".json")]
            entry = {
                **self.EXPECTED_PRODUCER,
                "filename": p.name,
                "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
            }
            if overrides and lane in overrides:
                entry.update(overrides[lane])
            lanes_map[lane] = entry
        mpath = tmp / name
        mpath.write_text(json.dumps({"lanes": lanes_map}), encoding="utf-8")
        return mpath

    def _prov_args(self, manifest_path: Path):
        return [
            "--producer-manifest",
            str(manifest_path),
            "--expected-producer-json",
            json.dumps(self.EXPECTED_PRODUCER),
        ]

    def _verdict(self, lane, cls="PASS", head=None, tree=None, merge_eligible=True, pr_head=None):
        return {
            "schema": "fm-ci-verdict.v1",
            "generated_at": "2026-12-08T00:00:00Z",
            "os": "Linux",
            "lane": lane,
            "merge_eligible": merge_eligible,
            "class": cls,
            "exit_code": pr_gate.CLASS_TO_EXIT[cls],
            "duration_ms": 10,
            "git": {
                "head_commit": head or self.HEAD,
                "pr_head_sha": pr_head or head or self.HEAD,
                "tested_tree": tree or self.TREE,
                "base_sha": self.BASE,
                "merge_base": self.BASE,
                "is_merge_commit": "true",
            },
            "counts": {"PASS": 1 if cls == "PASS" else 0, "PRODUCT_DEFECT": 1 if cls == "PRODUCT_DEFECT" else 0, "POLICY_REFUSAL": 0, "CI_OUTAGE": 0},
            "checks": [
                {
                    "id": f"chk:{lane}",
                    "contract": "CC1",
                    "class": cls,
                    "exit_code": pr_gate.CLASS_TO_EXIT[cls],
                    "duration_ms": 10,
                    "command": "cmd",
                    "message": "ok" if cls == "PASS" else "failed",
                    "remediation": "",
                    "output_tail": "",
                }
            ],
        }

    def _run_agg(self, tmp: Path, extra_args=None, expected_head=None):
        for key in (
            "FM_EVENT_NAME",
            "FM_PR_NUMBER",
            "FM_REPOSITORY_ID",
            "FM_BASE_REF",
            "FM_RUN_ID",
            "FM_RUN_ATTEMPT",
            "FM_EXPECTED_HEAD_COMMIT",
        ):
            os.environ.pop(key, None)
        out_path = tmp / "agg-out.json"
        argv = [
            "aggregate",
            "--plan",
            str(tmp / "plan.json"),
            "--verdicts-dir",
            str(tmp / "verdicts"),
            "--expected-head",
            expected_head or self.HEAD,
            "--expected-tree",
            self.TREE,
            "--expected-base",
            self.BASE,
            "--out",
            str(out_path),
        ]
        if extra_args:
            argv.extend(extra_args)
        rc = pr_gate.main(argv)
        return rc, json.loads(out_path.read_text(encoding="utf-8"))

    def test_aggregate_matrix_and_f4_constant_receipt_provenance(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            (tmp / "plan.json").write_text(json.dumps(self._plan()), encoding="utf-8")
            for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(self._verdict(lane)), encoding="utf-8"
                )

            auth_path = self._write_manifest(tmp, "auth.json")
            unauth_path = self._write_manifest(
                tmp,
                "unauth.json",
                overrides={"contracts-linux": {"integration_id": 99999}},
            )

            before_hashes = {
                p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                for p in sorted(vdir.glob("verdict-*.json"))
            }

            rc_ok, v_ok = self._run_agg(tmp, self._prov_args(auth_path))
            self.assertEqual(rc_ok, 0)
            self.assertEqual(v_ok["class"], "PASS")
            self.assertTrue(v_ok["merge_eligible"])

            # (d) identical receipt JSON bytes with unauthorized producer manifest -> refused (20)
            rc_bad, v_bad = self._run_agg(tmp, self._prov_args(unauth_path))
            after_hashes = {
                p.name: hashlib.sha256(p.read_bytes()).hexdigest()
                for p in sorted(vdir.glob("verdict-*.json"))
            }
            self.assertEqual(before_hashes, after_hashes)
            self.assertEqual(rc_bad, 20)
            self.assertEqual(v_bad["class"], "POLICY_REFUSAL")
            self.assertFalse(v_bad["merge_eligible"])

            # Tampered SHA-256 binding in manifest -> refused (20)
            bad_sha_path = self._write_manifest(
                tmp,
                "bad-sha.json",
                overrides={"contracts-linux": {"sha256": "0" * 64}},
            )
            rc_sha, v_sha = self._run_agg(tmp, self._prov_args(bad_sha_path))
            self.assertEqual(rc_sha, 20)
            self.assertEqual(v_sha["class"], "POLICY_REFUSAL")
            self.assertFalse(v_sha["merge_eligible"])

            # Missing artifact binding (no sha256 or filename/artifact_path) -> refused (20)
            no_bind_path = tmp / "no-bind.json"
            no_bind_path.write_text(
                json.dumps(
                    {
                        "lanes": {
                            lane: dict(self.EXPECTED_PRODUCER)
                            for lane in ("plan-policy", "contracts-linux", "contracts-macos")
                        }
                    }
                ),
                encoding="utf-8",
            )
            rc_nb, v_nb = self._run_agg(tmp, self._prov_args(no_bind_path))
            self.assertEqual(rc_nb, 20)
            self.assertEqual(v_nb["class"], "POLICY_REFUSAL")
            self.assertFalse(v_nb["merge_eligible"])

    def test_aggregate_requires_both_provenance_flags(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            (tmp / "plan.json").write_text(json.dumps(self._plan()), encoding="utf-8")
            for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(self._verdict(lane)), encoding="utf-8"
                )
            auth_path = self._write_manifest(tmp, "auth.json")

            # (a) neither provenance flag supplied -> refused (20)
            rc_none, v_none = self._run_agg(tmp)
            self.assertEqual(rc_none, 20)
            self.assertEqual(v_none["class"], "POLICY_REFUSAL")
            self.assertFalse(v_none["merge_eligible"])
            self.assertIn(
                "gate:producer-provenance-missing",
                [c["id"] for c in v_none["checks"]],
            )

            # (b) only --producer-manifest supplied -> refused (20)
            rc_m, v_m = self._run_agg(tmp, ["--producer-manifest", str(auth_path)])
            self.assertEqual(rc_m, 20)
            self.assertEqual(v_m["class"], "POLICY_REFUSAL")
            self.assertFalse(v_m["merge_eligible"])
            self.assertIn(
                "gate:producer-provenance-missing",
                [c["id"] for c in v_m["checks"]],
            )

            # (c) only --expected-producer-json supplied -> refused (20)
            rc_e, v_e = self._run_agg(
                tmp, ["--expected-producer-json", json.dumps(self.EXPECTED_PRODUCER)]
            )
            self.assertEqual(rc_e, 20)
            self.assertEqual(v_e["class"], "POLICY_REFUSAL")
            self.assertFalse(v_e["merge_eligible"])
            self.assertIn(
                "gate:producer-provenance-missing",
                [c["id"] for c in v_e["checks"]],
            )

    def test_aggregate_rejects_empty_required_lanes_and_enforces_mandatory_lanes(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            # Schema-valid plan.json with required_lanes: [] and empty verdicts dir
            (tmp / "plan.json").write_text(
                json.dumps(self._plan(required_lanes=[])), encoding="utf-8"
            )
            empty_manifest = self._write_manifest(tmp, "empty-auth.json")
            rc, v = self._run_agg(tmp, self._prov_args(empty_manifest))
            self.assertEqual(rc, 20)
            self.assertEqual(v["class"], "POLICY_REFUSAL")
            self.assertFalse(v["merge_eligible"])
            ids = [c["id"] for c in v["checks"]]
            for mlane in ("plan-policy", "contracts-linux", "contracts-macos"):
                self.assertIn(f"gate:plan-missing-mandatory-{mlane}", ids)
                self.assertIn(f"gate:missing-{mlane}", ids)

            # Even with all 3 mandatory verdicts green + authorized, omitting one in plan fails closed
            for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(self._verdict(lane)), encoding="utf-8"
                )
            (tmp / "plan.json").write_text(
                json.dumps(self._plan(required_lanes=["plan-policy", "contracts-linux"])),
                encoding="utf-8",
            )
            full_manifest = self._write_manifest(tmp, "full-auth.json")
            rc2, v2 = self._run_agg(tmp, self._prov_args(full_manifest))
            self.assertEqual(rc2, 20)
            self.assertEqual(v2["class"], "POLICY_REFUSAL")
            self.assertFalse(v2["merge_eligible"])
            self.assertIn(
                "gate:plan-missing-mandatory-contracts-macos",
                [c["id"] for c in v2["checks"]],
            )

    def test_aggregate_ineligible_and_mixed_defect_plus_outage(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            (tmp / "plan.json").write_text(json.dumps(self._plan()), encoding="utf-8")
            (vdir / "verdict-plan-policy.json").write_text(
                json.dumps(self._verdict("plan-policy")), encoding="utf-8"
            )
            (vdir / "verdict-contracts-linux.json").write_text(
                json.dumps(self._verdict("contracts-linux", merge_eligible=False)), encoding="utf-8"
            )
            (vdir / "verdict-contracts-macos.json").write_text(
                json.dumps(self._verdict("contracts-macos")), encoding="utf-8"
            )
            m1 = self._write_manifest(tmp, "m1.json")
            rc, v = self._run_agg(tmp, self._prov_args(m1))
            self.assertEqual(rc, 20)
            self.assertEqual(v["class"], "POLICY_REFUSAL")

            # Now test mixed PRODUCT_DEFECT + missing contracts-macos -> 10
            (vdir / "verdict-contracts-linux.json").write_text(
                json.dumps(self._verdict("contracts-linux", cls="PRODUCT_DEFECT")), encoding="utf-8"
            )
            (vdir / "verdict-contracts-macos.json").unlink()
            m2 = self._write_manifest(tmp, "m2.json")
            rc_mix, v_mix = self._run_agg(tmp, self._prov_args(m2))
            self.assertEqual(rc_mix, 10)
            self.assertEqual(v_mix["class"], "PRODUCT_DEFECT")
            ids = [c["id"] for c in v_mix["checks"]]
            self.assertIn("gate:missing-contracts-macos", ids)
            self.assertIn("contracts-linux/chk:contracts-linux", ids)

    def test_aggregate_needs_json_dedup_and_mandatory_skip(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            (tmp / "plan.json").write_text(json.dumps(self._plan()), encoding="utf-8")
            for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(self._verdict(lane)), encoding="utf-8"
                )
            m1 = self._write_manifest(tmp, "m1.json")
            # Mandatory job skipped -> CI_OUTAGE (30)
            needs = json.dumps({"contracts-macos": {"result": "skipped"}})
            rc, v = self._run_agg(tmp, [*self._prov_args(m1), "--needs-json", needs])
            self.assertEqual(rc, 30)
            self.assertTrue(any(c["id"] == "gate:job-contracts-macos" for c in v["checks"]))

            # Explicit PRODUCT_DEFECT verdict deduplicates failed job CI_OUTAGE
            (vdir / "verdict-contracts-linux.json").write_text(
                json.dumps(self._verdict("contracts-linux", cls="PRODUCT_DEFECT")), encoding="utf-8"
            )
            m2 = self._write_manifest(tmp, "m2.json")
            needs_fail = json.dumps({"contracts-linux": {"result": "failure"}})
            rc2, v2 = self._run_agg(tmp, [*self._prov_args(m2), "--needs-json", needs_fail])
            self.assertEqual(rc2, 10)
            self.assertFalse(any(c["id"] == "gate:job-contracts-linux" for c in v2["checks"]))

    def test_aggregate_pull_request_metadata_and_synthetic_head(self):
        pr_head = "f" * 40
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            vdir = tmp / "verdicts"
            vdir.mkdir()
            plan = self._plan()
            plan["git"]["pr_head_sha"] = pr_head
            (tmp / "plan.json").write_text(json.dumps(plan), encoding="utf-8")
            for lane in ("plan-policy", "contracts-linux", "contracts-macos"):
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(self._verdict(lane, pr_head=pr_head)), encoding="utf-8"
                )
            manifest = self._write_manifest(tmp, "auth.json")

            def meta(**overrides):
                values = {
                    "event-name": "pull_request",
                    "pr-number": "735",
                    "repository-id": "1380859068",
                    "base-ref": "integration/parent/child",
                    "run-id": "4242",
                    "run-attempt": "3",
                    "expected-head-commit": self.HEAD,
                }
                values.update(overrides)
                args = []
                for key, value in values.items():
                    args.extend([f"--{key}", str(value)])
                return args

            from unittest import mock
            with mock.patch.dict(os.environ, {"FM_PREVIOUS_BASE_REF": "repair/parent"}):
                rc, verdict = self._run_agg(
                    tmp, [*self._prov_args(manifest), *meta()], expected_head=pr_head
                )
            self.assertEqual(rc, 0)
            self.assertEqual(verdict["class"], "PASS")
            self.assertEqual(verdict["event_name"], "pull_request")
            self.assertEqual(verdict["previous_base_ref"], "repair/parent")
            self.assertEqual(verdict["pr_number"], 735)
            self.assertEqual(verdict["repository_id"], 1380859068)
            self.assertEqual(verdict["base_ref"], "integration/parent/child")
            self.assertEqual(verdict["run_id"], 4242)
            self.assertEqual(verdict["run_attempt"], 3)
            for key in ("pr_number", "repository_id", "run_id", "run_attempt"):
                self.assertIsInstance(verdict[key], int)
            self.assertNotIsInstance(verdict["pr_number"], bool)
            self.assertEqual(verdict["git"]["head_commit"], self.HEAD)
            self.assertEqual(verdict["git"]["pr_head_sha"], pr_head)
            self.assertEqual(verdict["git"]["tested_tree"], self.TREE)
            self.assertEqual(verdict["git"]["base_sha"], self.BASE)

            negative = (
                ("missing pr_number", {"pr-number": ""}, "gate:event-pr_number"),
                ("non-integer pr_number", {"pr-number": "abc"}, "gate:event-pr_number"),
                ("zero repository_id", {"repository-id": "0"}, "gate:event-repository_id"),
                ("refs base_ref", {"base-ref": "refs/heads/main"}, "gate:event-base-ref"),
                ("missing run_id", {"run-id": ""}, "gate:event-run_id"),
                ("zero run_attempt", {"run-attempt": "0"}, "gate:event-run_attempt"),
                ("unknown event", {"event-name": "issues"}, "gate:event-name-invalid"),
                ("malformed head commit", {"expected-head-commit": "not-a-sha"}, "gate:expected-head-commit-invalid"),
                ("wrong head commit", {"expected-head-commit": self.STALE}, "gate:plan-head-commit-binding"),
            )
            for tag, overrides, want_check in negative:
                rc_n, verdict_n = self._run_agg(
                    tmp, [*self._prov_args(manifest), *meta(**overrides)], expected_head=pr_head
                )
                self.assertEqual(rc_n, 20, tag)
                self.assertFalse(verdict_n["merge_eligible"], tag)
                self.assertIn(want_check, [c["id"] for c in verdict_n["checks"]], tag)

            # Group and manual dispatch stay distinct and dispatch carries no PR identity.
            rc_d, verdict_d = self._run_agg(
                tmp,
                [
                    *self._prov_args(manifest),
                    "--event-name",
                    "workflow_dispatch",
                    "--run-id",
                    "4242",
                    "--run-attempt",
                    "1",
                ],
                expected_head=pr_head,
            )
            self.assertEqual(rc_d, 0)
            self.assertEqual(verdict_d["event_name"], "workflow_dispatch")
            self.assertNotIn("pr_number", verdict_d)

    def test_aggregate_planned_lane_skip_missing_and_invalid(self):
        mandatory = ["plan-policy", "contracts-linux", "contracts-macos"]
        planned_lanes = [*mandatory, "changed-linux-1of1"]

        with tempfile.TemporaryDirectory() as td:
            root = Path(td)

            def run_case(name, plan_obj, lanes, needs=None, omit=None):
                case = root / name
                (case / "verdicts").mkdir(parents=True)
                (case / "plan.json").write_text(json.dumps(plan_obj), encoding="utf-8")
                for lane in lanes:
                    if lane == omit:
                        continue
                    (case / "verdicts" / f"verdict-{lane}.json").write_text(
                        json.dumps(self._verdict(lane)), encoding="utf-8"
                    )
                manifest = self._write_manifest(case, "auth.json")
                extra = [*self._prov_args(manifest)]
                if needs is not None:
                    extra.extend(["--needs-json", json.dumps(needs)])
                return self._run_agg(case, extra)

            planned_plan = self._plan(required_lanes=planned_lanes)
            planned_plan["linux_shards"] = [
                {
                    "shard": 1,
                    "total": 1,
                    "lane_id": "1of1",
                    "units": ["changed:tests/fm-dod-lib.test.sh"],
                }
            ]

            rc, verdict = run_case(
                "planned-skip",
                planned_plan,
                planned_lanes,
                needs={"changed-linux": {"result": "skipped"}},
            )
            self.assertEqual(rc, 30)
            self.assertIn("gate:job-changed-linux", [c["id"] for c in verdict["checks"]])

            rc, verdict = run_case(
                "planned-cancel",
                planned_plan,
                planned_lanes,
                needs={"changed-linux": {"result": "cancelled"}},
            )
            self.assertEqual(rc, 30)
            self.assertIn("gate:job-changed-linux", [c["id"] for c in verdict["checks"]])

            rc, verdict = run_case(
                "planned-missing", planned_plan, planned_lanes, omit="changed-linux-1of1"
            )
            self.assertEqual(rc, 30)
            self.assertIn("gate:missing-changed-linux-1of1", [c["id"] for c in verdict["checks"]])

            rc, verdict = run_case(
                "no-work",
                self._plan(),
                mandatory,
                needs={"changed-linux": {"result": "skipped"}},
            )
            self.assertEqual(rc, 0)
            self.assertEqual(verdict["class"], "PASS")

            bad_shard = self._plan()
            bad_shard["linux_shards"] = [
                {"shard": 1, "total": 1, "lane_id": "", "units": []}
            ]
            rc, verdict = run_case("bad-shard", bad_shard, mandatory)
            self.assertEqual(rc, 20)
            self.assertIn("gate:plan-shards-invalid", [c["id"] for c in verdict["checks"]])

            unexpected = self._plan(required_lanes=planned_lanes)
            rc, verdict = run_case("unexpected", unexpected, planned_lanes)
            self.assertEqual(rc, 20)
            self.assertIn(
                "gate:plan-unexpected-changed-linux-1of1",
                [c["id"] for c in verdict["checks"]],
            )

            rc, verdict = run_case(
                "unknown-job", self._plan(), mandatory, needs={"mystery": {"result": "success"}}
            )
            self.assertEqual(rc, 20)
            self.assertIn("gate:needs-json-unknown", [c["id"] for c in verdict["checks"]])

            rc, verdict = run_case(
                "bad-result",
                self._plan(),
                mandatory,
                needs={"contracts-linux": {"result": 7}},
            )
            self.assertEqual(rc, 30)
            self.assertIn(
                "gate:needs-json-result-contracts-linux",
                [c["id"] for c in verdict["checks"]],
            )

            rc, verdict = run_case(
                "neutral",
                self._plan(),
                mandatory,
                needs={"contracts-linux": {"result": "neutral"}},
            )
            self.assertEqual(rc, 30)
            self.assertIn("gate:job-contracts-linux", [c["id"] for c in verdict["checks"]])

    def test_build_provenance_manifest_attempt_and_run_id_end_to_end(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            (tmp / "plan.json").write_text(json.dumps(self._plan()), encoding="utf-8")

            run_id = 4242
            run_json = tmp / "run.json"
            run_json.write_text(
                json.dumps(
                    {
                        "id": run_id,
                        "run_attempt": 2,
                        "path": ".github/workflows/pr-gate.yml",
                        "repository": {"full_name": "MrGTV-love/firstmate"},
                    }
                ),
                encoding="utf-8",
            )
            expected_producer = {
                "repository": "MrGTV-love/firstmate",
                "workflow_path": ".github/workflows/pr-gate.yml",
                "run_id": run_id,
                "run_attempt": 2,
            }

            def _setup_vdir(layout: dict) -> Path:
                vdir = tmp / "verdicts"
                if vdir.exists():
                    shutil.rmtree(vdir)
                vdir.mkdir()
                for rel_file, lane in layout.items():
                    target = vdir / rel_file
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_text(json.dumps(self._verdict(lane)), encoding="utf-8")
                return vdir

            def _build_and_agg(tag: str, layout: dict, artifacts: list):
                vdir = _setup_vdir(layout)
                art_json = tmp / f"artifacts-{tag}.json"
                art_json.write_text(
                    json.dumps([{"total_count": len(artifacts), "artifacts": artifacts}]),
                    encoding="utf-8",
                )
                manifest_path = tmp / f"manifest-{tag}.json"
                rc_m = pr_gate.main(
                    [
                        "build-provenance-manifest",
                        "--artifacts-dir",
                        str(vdir),
                        "--run-json",
                        str(run_json),
                        "--artifacts-json",
                        str(art_json),
                        "--expected-run-id",
                        str(run_id),
                        "--out",
                        str(manifest_path),
                    ]
                )
                self.assertEqual(rc_m, 0)
                rc_a, v_a = self._run_agg(
                    tmp,
                    [
                        "--producer-manifest",
                        str(manifest_path),
                        "--expected-producer-json",
                        json.dumps(expected_producer),
                    ],
                )
                return rc_a, v_a, json.loads(manifest_path.read_text(encoding="utf-8"))

            layout_a2 = {
                "fm-gate-plan-policy-a2/verdict-plan-policy.json": "plan-policy",
                "fm-gate-verdict-contracts-linux-a2/verdict-contracts-linux.json": "contracts-linux",
                "fm-gate-verdict-contracts-macos-a2/verdict-contracts-macos.json": "contracts-macos",
            }

            # (a) Authorized current-attempt isolated directories (-a2 for attempt 2) -> PASS (0)
            rc_ok, v_ok, m_ok = _build_and_agg(
                "ok",
                layout_a2,
                [
                    {"name": "fm-gate-plan-policy-a1", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-plan-policy-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-linux-a1", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-linux-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
                ],
            )
            self.assertEqual(rc_ok, 0)
            self.assertEqual(v_ok["class"], "PASS")
            self.assertTrue(v_ok["merge_eligible"])
            self.assertEqual(m_ok["lanes"]["contracts-linux"]["run_attempt"], 2)
            self.assertEqual(
                m_ok["lanes"]["contracts-linux"]["artifact_path"],
                "fm-gate-verdict-contracts-linux-a2/verdict-contracts-linux.json",
            )

            # (b) Earlier-attempt artifact directory (-a1 when current attempt is 2) -> refused (20, POLICY_REFUSAL)
            layout_old = {
                "fm-gate-plan-policy-a2/verdict-plan-policy.json": "plan-policy",
                "fm-gate-verdict-contracts-linux-a1/verdict-contracts-linux.json": "contracts-linux",
                "fm-gate-verdict-contracts-macos-a2/verdict-contracts-macos.json": "contracts-macos",
            }
            rc_old, v_old, m_old = _build_and_agg(
                "earlier-attempt",
                layout_old,
                [
                    {"name": "fm-gate-plan-policy-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-linux-a1", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
                ],
            )
            self.assertEqual(m_old["lanes"]["contracts-linux"]["run_attempt"], 1)
            self.assertEqual(rc_old, 20)
            self.assertEqual(v_old["class"], "POLICY_REFUSAL")
            self.assertFalse(v_old["merge_eligible"])
            self.assertIn(
                "gate:producer-unauthorized-contracts-linux",
                [c["id"] for c in v_old["checks"]],
            )

            # (c) Mismatched workflow_run.id on artifact -> refused (20, POLICY_REFUSAL)
            rc_run, v_run, m_run = _build_and_agg(
                "wrong-run-id",
                layout_a2,
                [
                    {"name": "fm-gate-plan-policy-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-linux-a2", "expired": False, "workflow_run": {"id": 999999}},
                    {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
                ],
            )
            self.assertNotIn("contracts-linux", m_run["lanes"])
            self.assertEqual(rc_run, 20)
            self.assertEqual(v_run["class"], "POLICY_REFUSAL")
            self.assertFalse(v_run["merge_eligible"])
            self.assertIn(
                "gate:producer-missing-contracts-linux",
                [c["id"] for c in v_run["checks"]],
            )

            # (d) Mismatched artifact directory (verdict-contracts-linux.json placed inside
            # another lane's artifact directory) -> omitted from manifest and refused (20)
            layout_mismatch = {
                "fm-gate-plan-policy-a2/verdict-plan-policy.json": "plan-policy",
                "fm-gate-verdict-contracts-macos-a2/verdict-contracts-macos.json": "contracts-macos",
                "fm-gate-verdict-contracts-macos-a2/verdict-contracts-linux.json": "contracts-linux",
            }
            rc_mis, v_mis, m_mis = _build_and_agg(
                "mismatched-dir",
                layout_mismatch,
                [
                    {"name": "fm-gate-plan-policy-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-linux-a2", "expired": False, "workflow_run": {"id": run_id}},
                    {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
                ],
            )
            self.assertNotIn("contracts-linux", m_mis["lanes"])
            self.assertEqual(rc_mis, 20)
            self.assertEqual(v_mis["class"], "POLICY_REFUSAL")
            self.assertFalse(v_mis["merge_eligible"])
            self.assertIn(
                "gate:producer-missing-contracts-linux",
                [c["id"] for c in v_mis["checks"]],
            )

    def test_platform_and_live_routing(self):
        # 1. Native Pi adapter test stays in the plan even on GITHUB_ACTIONS=true,
        # and availability is evaluated on the executing worker host (matching bash
        # `${PI_CODEX_NATIVE_PACKAGE:-$HOME/.pi/agent/packages/pi-codex-native}` for
        # unset, empty, nonempty absent, and nonempty present overrides).
        old_gha = os.environ.get("GITHUB_ACTIONS")
        old_pkg = os.environ.get("PI_CODEX_NATIVE_PACKAGE")
        old_home = os.environ.get("HOME")
        try:
            os.environ["GITHUB_ACTIONS"] = "true"
            os.environ["PI_CODEX_NATIVE_PACKAGE"] = "/nonexistent/pi-codex-native"
            self.assertFalse(pr_gate.is_live_only_test("tests/fm-pi-codex-native.test.sh"))
            selected_native = pr_gate.select_changed_tests(
                REPO_ROOT, ["tests/fm-pi-codex-native.test.sh"], {}
            )
            self.assertIn("tests/fm-pi-codex-native.test.sh", selected_native)

            with tempfile.TemporaryDirectory() as td:
                fake_repo = Path(td)
                (fake_repo / "tests").mkdir()
                fake_test = fake_repo / "tests/fm-pi-codex-native.test.sh"
                fake_test.write_text("#!/usr/bin/env bash\necho 'defect' >&2\nexit 1\n", encoding="utf-8")
                fake_test.chmod(0o755)
                unit = {"id": "changed:tests/fm-pi-codex-native.test.sh", "script": "tests/fm-pi-codex-native.test.sh", "cases": [], "est_s": 5.0}

                # (a) Nonempty absent override -> clean PASS
                res_absent = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_absent[0]["class"], "PASS")

                # (b) Nonempty present override -> actually runs and catches defect
                pkg_dir = fake_repo / "adapter"
                pkg_dir.mkdir()
                (pkg_dir / "index.ts").write_text("export {};\n", encoding="utf-8")
                os.environ["PI_CODEX_NATIVE_PACKAGE"] = str(pkg_dir)
                res_present = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_present[0]["class"], "PRODUCT_DEFECT")

                # (c) Empty string "" and unset fall back to $HOME/.pi/agent/packages/pi-codex-native
                fake_home = fake_repo / "home"
                default_pkg = fake_home / ".pi/agent/packages/pi-codex-native"
                default_pkg.mkdir(parents=True)
                (default_pkg / "index.ts").write_text("export {};\n", encoding="utf-8")
                os.environ["HOME"] = str(fake_home)

                os.environ["PI_CODEX_NATIVE_PACKAGE"] = ""
                res_empty_present = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_empty_present[0]["class"], "PRODUCT_DEFECT")

                os.environ.pop("PI_CODEX_NATIVE_PACKAGE", None)
                res_unset_present = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_unset_present[0]["class"], "PRODUCT_DEFECT")

                # Remove default index.ts -> unset and empty both skip cleanly on GHA
                (default_pkg / "index.ts").unlink()
                os.environ["PI_CODEX_NATIVE_PACKAGE"] = ""
                res_empty_absent = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_empty_absent[0]["class"], "PASS")
                os.environ.pop("PI_CODEX_NATIVE_PACKAGE", None)
                res_unset_absent = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_unset_absent[0]["class"], "PASS")

                # (d) Relative PI_CODEX_NATIVE_PACKAGE resolves against repo (cwd of test)
                # and is exported as an absolute path so child fixture cwds still find index.ts
                rel_adapter = fake_repo / "vendor/pi-codex-native"
                rel_adapter.mkdir(parents=True)
                (rel_adapter / "index.ts").write_text("export {};\n", encoding="utf-8")
                marker = fake_repo / "resolved-pkg.txt"
                fake_test.write_text(
                    "#!/usr/bin/env bash\n"
                    "set -eu\n"
                    "cd /tmp\n"
                    '[ -f "$PI_CODEX_NATIVE_PACKAGE/index.ts" ] || exit 1\n'
                    f'printf "%s" "$PI_CODEX_NATIVE_PACKAGE" > "{marker}"\n',
                    encoding="utf-8",
                )
                os.environ["PI_CODEX_NATIVE_PACKAGE"] = "vendor/pi-codex-native"
                res_rel_present = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_rel_present[0]["class"], "PASS")
                self.assertEqual(marker.read_text(encoding="utf-8"), str(rel_adapter.resolve()))

                (rel_adapter / "index.ts").unlink()
                res_rel_absent = pr_gate.run_changed_units(fake_repo, [unit], 1)
                self.assertEqual(res_rel_absent[0]["class"], "PASS")
                self.assertIn("skipped on GitHub Actions runner", res_rel_absent[0]["message"])
        finally:
            if old_gha is None:
                os.environ.pop("GITHUB_ACTIONS", None)
            else:
                os.environ["GITHUB_ACTIONS"] = old_gha
            if old_pkg is None:
                os.environ.pop("PI_CODEX_NATIVE_PACKAGE", None)
            else:
                os.environ["PI_CODEX_NATIVE_PACKAGE"] = old_pkg
            if old_home is None:
                os.environ.pop("HOME", None)
            else:
                os.environ["HOME"] = old_home

        # 2. Separate canary assertions for workflow and orchestrator edits
        self.assertIn(
            "tests/fm-ci-rerun.test.sh",
            pr_gate.select_changed_tests(REPO_ROOT, [".github/workflows/pr-gate.yml"], {}),
        )
        self.assertIn(
            "tests/fm-ci-rerun.test.sh",
            pr_gate.select_changed_tests(REPO_ROOT, ["ci/pr-gate.py"], {}),
        )

        # 3. Host-target filtering across Linux, macOS, and Windows
        units = pr_gate.build_changed_units(
            REPO_ROOT,
            [
                "tests/fm-write-confinement.test.sh",
                "tests/fm-pi-windows-shell-invocation.test.sh",
                "tests/fm-project-mode.test.sh",
            ],
            {},
        )
        linux_scripts = [u["script"] for u in pr_gate.filter_units_for_host(units, "Linux")]
        macos_scripts = [u["script"] for u in pr_gate.filter_units_for_host(units, "Darwin")]
        win_scripts = [u["script"] for u in pr_gate.filter_units_for_host(units, "Windows")]
        self.assertEqual(linux_scripts, ["tests/fm-project-mode.test.sh"])
        self.assertEqual(
            macos_scripts,
            ["tests/fm-write-confinement.test.sh", "tests/fm-project-mode.test.sh"],
        )
        self.assertEqual(
            win_scripts,
            ["tests/fm-pi-windows-shell-invocation.test.sh", "tests/fm-project-mode.test.sh"],
        )

    def test_partial_rerun_per_job_attempt_provenance(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            raw = tmp / "raw"
            staged = tmp / "staged"
            raw.mkdir()

            run_id = 7777
            run_json = tmp / "run.json"
            run_json.write_text(
                json.dumps(
                    {
                        "id": run_id,
                        "run_attempt": 2,
                        "run_started_at": "2026-12-10T01:57:11Z",
                        "path": ".github/workflows/pr-gate.yml",
                        "repository": {"full_name": "MrGTV-love/firstmate"},
                    }
                ),
                encoding="utf-8",
            )

            # Attempt 1 succeeded for plan-policy & contracts-linux; contracts-macos
            # failed on attempt 1 (verdict-final-a1 also present) and re-ran on attempt 2.
            (raw / "fm-gate-plan-policy-a1").mkdir()
            (raw / "fm-gate-plan-policy-a1/plan.json").write_text(
                json.dumps(self._plan()), encoding="utf-8"
            )
            (raw / "fm-gate-plan-policy-a1/verdict-plan-policy.json").write_text(
                json.dumps(self._verdict("plan-policy")), encoding="utf-8"
            )
            (raw / "fm-gate-verdict-contracts-linux-a1").mkdir()
            (raw / "fm-gate-verdict-contracts-linux-a1/verdict-contracts-linux.json").write_text(
                json.dumps(self._verdict("contracts-linux")), encoding="utf-8"
            )
            (raw / "fm-gate-verdict-contracts-macos-a1").mkdir()
            (raw / "fm-gate-verdict-contracts-macos-a1/verdict-contracts-macos.json").write_text(
                json.dumps(self._verdict("contracts-macos", cls="CI_OUTAGE")), encoding="utf-8"
            )
            (raw / "fm-gate-verdict-contracts-macos-a2").mkdir()
            (raw / "fm-gate-verdict-contracts-macos-a2/verdict-contracts-macos.json").write_text(
                json.dumps(self._verdict("contracts-macos")), encoding="utf-8"
            )
            (raw / "fm-gate-verdict-final-a1").mkdir()
            (raw / "fm-gate-verdict-final-a1/verdict-final.json").write_text(
                json.dumps(self._verdict("pr-gate", cls="CI_OUTAGE")), encoding="utf-8"
            )

            art_json = tmp / "artifacts.json"
            art_json.write_text(
                json.dumps(
                    [
                        {
                            "artifacts": [
                                {"name": "fm-gate-plan-policy-a1", "expired": False, "workflow_run": {"id": run_id}},
                                {"name": "fm-gate-verdict-contracts-linux-a1", "expired": False, "workflow_run": {"id": run_id}},
                                {"name": "fm-gate-verdict-contracts-macos-a1", "expired": False, "workflow_run": {"id": run_id}},
                                {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
                                {"name": "fm-gate-verdict-final-a1", "expired": False, "workflow_run": {"id": run_id}},
                            ]
                        }
                    ]
                ),
                encoding="utf-8",
            )
            jobs_json = tmp / "jobs.json"
            # Realistic GitHub Actions /jobs?filter=all payload on attempt 2:
            # plan-policy & contracts-linux share their attempt-1 started_at across
            # attempts 1 and 2 (exact execution attempt = 1); contracts-macos has a
            # newer started_at on attempt 2 (exact execution attempt = 2).
            jobs_json.write_text(
                json.dumps(
                    [
                        {
                            "jobs": [
                                {"name": "Plan and policy", "run_id": run_id, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:52:03Z"},
                                {"name": "Contracts (Linux)", "run_id": run_id, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:51:49Z"},
                                {"name": "Contracts (macOS Bash 3.2)", "run_id": run_id, "run_attempt": 1, "conclusion": "failure", "started_at": "2026-12-10T01:52:05Z"},
                                {"name": "Plan and policy", "run_id": run_id, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:52:03Z"},
                                {"name": "Contracts (Linux)", "run_id": run_id, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:51:49Z"},
                                {"name": "Contracts (macOS Bash 3.2)", "run_id": run_id, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:57:45Z"},
                            ]
                        }
                    ]
                ),
                encoding="utf-8",
            )

            manifest_path = tmp / "manifest.json"
            expected_path = tmp / "expected.json"
            rc_m = pr_gate.main(
                [
                    "build-provenance-manifest",
                    "--artifacts-dir",
                    str(raw),
                    "--run-json",
                    str(run_json),
                    "--artifacts-json",
                    str(art_json),
                    "--jobs-json",
                    str(jobs_json),
                    "--expected-run-id",
                    str(run_id),
                    "--stage-dir",
                    str(staged),
                    "--expected-producer-out",
                    str(expected_path),
                    "--out",
                    str(manifest_path),
                ]
            )
            self.assertEqual(rc_m, 0)
            out_verdict = tmp / "verdict-final.json"
            rc_a = pr_gate.main(
                [
                    "aggregate",
                    "--plan",
                    str(staged / "plan.json"),
                    "--verdicts-dir",
                    str(staged),
                    "--expected-head",
                    "a" * 40,
                    "--expected-tree",
                    "c" * 40,
                    "--expected-base",
                    "e" * 40,
                    "--producer-manifest",
                    str(manifest_path),
                    "--expected-producer-json",
                    expected_path.read_text(encoding="utf-8"),
                    "--out",
                    str(out_verdict),
                ]
            )
            v_ok = json.loads(out_verdict.read_text(encoding="utf-8"))
            self.assertEqual(rc_a, 0)
            self.assertEqual(v_ok["class"], "PASS")
            self.assertTrue(v_ok["merge_eligible"])

            # Now remove -a2 for contracts-macos while its job ran on attempt 2 -> MUST FAIL CLOSED (20)
            shutil.rmtree(raw / "fm-gate-verdict-contracts-macos-a2")
            rc_m2 = pr_gate.main(
                [
                    "build-provenance-manifest",
                    "--artifacts-dir",
                    str(raw),
                    "--run-json",
                    str(run_json),
                    "--artifacts-json",
                    str(art_json),
                    "--jobs-json",
                    str(jobs_json),
                    "--expected-run-id",
                    str(run_id),
                    "--stage-dir",
                    str(staged),
                    "--expected-producer-out",
                    str(expected_path),
                    "--out",
                    str(manifest_path),
                ]
            )
            self.assertEqual(rc_m2, 0)
            rc_stale = pr_gate.main(
                [
                    "aggregate",
                    "--plan",
                    str(staged / "plan.json"),
                    "--verdicts-dir",
                    str(staged),
                    "--expected-head",
                    "a" * 40,
                    "--expected-tree",
                    "c" * 40,
                    "--expected-base",
                    "e" * 40,
                    "--producer-manifest",
                    str(manifest_path),
                    "--expected-producer-json",
                    expected_path.read_text(encoding="utf-8"),
                    "--out",
                    str(out_verdict),
                ]
            )
            v_stale = json.loads(out_verdict.read_text(encoding="utf-8"))
            self.assertEqual(rc_stale, 20)
            self.assertEqual(v_stale["class"], "POLICY_REFUSAL")
            self.assertFalse(v_stale["merge_eligible"])
            self.assertIn(
                "gate:producer-unauthorized-contracts-macos",
                [c["id"] for c in v_stale["checks"]],
            )

            # Strict non-bool int validation on run_id in derive_lane_run_attempts
            self.assertEqual(
                pr_gate.derive_lane_run_attempts(
                    {"jobs": [{"name": "Plan and policy", "run_id": 7777.0, "run_attempt": 1}]},
                    expected_run_id=7777,
                    max_attempt=2,
                ),
                {},
            )
            self.assertEqual(
                pr_gate.derive_lane_run_attempts(
                    {"jobs": [{"name": "Plan and policy", "run_id": True, "run_attempt": 1}]},
                    expected_run_id=1,
                    max_attempt=2,
                ),
                {},
            )
            self.assertEqual(
                pr_gate.derive_lane_run_attempts(
                    {"jobs": [{"name": "Plan and policy", "run_id": 7777, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:52:03Z"}]},
                    expected_run_id=7777,
                    max_attempt=2,
                ),
                {"plan-policy": 1},
            )

            # Three-attempt falsifier (F1): contracts-linux passed on attempt 1,
            # re-ran on attempt 2, and was carried over into attempt 3.
            # Exact derived attempt MUST be 2 (single int, NOT [1, 2]), so an
            # attempt-1 artifact is refused when attempt-2 artifact is absent.
            three_attempt_jobs = {
                "jobs": [
                    {"name": "Plan and policy", "run_id": 7777, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:00:00Z"},
                    {"name": "Contracts (Linux)", "run_id": 7777, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-10T01:00:01Z"},
                    {"name": "Contracts (macOS Bash 3.2)", "run_id": 7777, "run_attempt": 1, "conclusion": "failure", "started_at": "2026-12-10T01:00:02Z"},
                    {"name": "Plan and policy", "run_id": 7777, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:00:00Z"},
                    {"name": "Contracts (Linux)", "run_id": 7777, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-10T01:05:00Z"},
                    {"name": "Contracts (macOS Bash 3.2)", "run_id": 7777, "run_attempt": 2, "conclusion": "failure", "started_at": "2026-12-10T01:05:01Z"},
                    {"name": "Plan and policy", "run_id": 7777, "run_attempt": 3, "conclusion": "success", "started_at": "2026-12-10T01:00:00Z"},
                    {"name": "Contracts (Linux)", "run_id": 7777, "run_attempt": 3, "conclusion": "success", "started_at": "2026-12-10T01:05:00Z"},
                    {"name": "Contracts (macOS Bash 3.2)", "run_id": 7777, "run_attempt": 3, "conclusion": "success", "started_at": "2026-12-10T01:10:00Z"},
                ]
            }
            derived_3 = pr_gate.derive_lane_run_attempts(three_attempt_jobs, expected_run_id=7777, max_attempt=3)
            self.assertEqual(
                derived_3,
                {"plan-policy": 1, "contracts-linux": 2, "contracts-macos": 3},
            )

    def test_aggregate_preserves_lane_ci_outage_exit_30(self) -> None:
        with tempfile.TemporaryDirectory(prefix="fm-pg-outage-") as td:
            tmp = Path(td)
            plan_path = tmp / "plan.json"
            vdir = tmp / "verdicts"
            vdir.mkdir()
            head = "a" * 40
            tree = "c" * 40
            lanes = ["plan-policy", "contracts-linux", "contracts-macos"]
            plan_path.write_text(
                json.dumps(
                    {
                        "schema": "fm-ci-plan.v1",
                        "git": {"head_commit": head, "pr_head_sha": head, "tested_tree": tree, "base_sha": "0" * 40, "merge_base": "0" * 40},
                        "linux_shards": [],
                        "macos_shards": [],
                        "required_lanes": lanes,
                    }
                ),
                encoding="utf-8",
            )
            for lane in lanes:
                is_outage = lane == "contracts-linux"
                cls = "CI_OUTAGE" if is_outage else "PASS"
                (vdir / f"verdict-{lane}.json").write_text(
                    json.dumps(
                        {
                            "schema": "fm-ci-verdict.v1",
                            "lane": lane,
                            "git": {"head_commit": head, "pr_head_sha": head, "tested_tree": tree, "base_sha": "0" * 40, "merge_base": "0" * 40},
                            "class": cls,
                            "exit_code": 30 if is_outage else 0,
                            "merge_eligible": not is_outage,
                            "duration_ms": 10,
                            "checks": [
                                {
                                    "id": f"chk:{lane}",
                                    "contract": "CC1",
                                    "class": cls,
                                    "duration_ms": 10,
                                    "message": "outage" if is_outage else "ok",
                                }
                            ],
                        }
                    ),
                    encoding="utf-8",
                )
            expected_producer = {
                "repository": "MrGTV-love/firstmate",
                "workflow_path": ".github/workflows/pr-gate.yml",
                "run_id": 999001,
                "run_attempt": 1,
                "head_sha": head,
                "integration_id": 15368,
            }
            lanes_map = {}
            for lane in lanes:
                p = vdir / f"verdict-{lane}.json"
                lanes_map[lane] = {
                    **expected_producer,
                    "filename": p.name,
                    "sha256": hashlib.sha256(p.read_bytes()).hexdigest(),
                }
            manifest_path = tmp / "manifest.json"
            manifest_path.write_text(json.dumps({"lanes": lanes_map}), encoding="utf-8")
            out_v = tmp / "verdict-final.json"
            rc = pr_gate.main(
                [
                    "aggregate",
                    "--plan",
                    str(plan_path),
                    "--verdicts-dir",
                    str(vdir),
                    "--expected-head",
                    head,
                    "--expected-tree",
                    tree,
                    "--producer-manifest",
                    str(manifest_path),
                    "--expected-producer-json",
                    json.dumps(expected_producer),
                    "--out",
                    str(out_v),
                    "--summary-out",
                    str(tmp / "summary.md"),
                ]
            )
            data = json.loads(out_v.read_text(encoding="utf-8"))
            self.assertEqual(rc, 30)
            self.assertEqual(data["class"], "CI_OUTAGE")
            self.assertFalse(data["merge_eligible"])

    def test_plan_policy_wiring_and_fail_closed(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            subprocess.run(["git", "-C", str(root), "init", "-q", "-b", "main"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.name", "t"], check=True)
            subprocess.run(["git", "-C", str(root), "config", "user.email", "t@example.invalid"], check=True)
            (root / "CLAUDE.md").write_text("@AGENTS.md\n", encoding="utf-8")
            (root / ".agents/skills").mkdir(parents=True)
            (root / ".claude").mkdir()
            (root / ".claude/skills").symlink_to("../.agents/skills")
            (root / "bin").mkdir()
            (root / "tests").mkdir()
            for rel in (
                "bin/fm-lint-workflows.sh",
                "bin/fm-fast-guards.sh",
                *pr_gate.REQUIRED_FAST_GUARD_DEPS,
            ):
                p = root / rel
                p.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                p.chmod(0o755)
            (root / "ci/tests").mkdir(parents=True)
            (root / "ci/tests/test_pr_gate.py").write_text(
                "import unittest\nclass T(unittest.TestCase):\n    def test_ok(self):\n        self.assertTrue(True)\n",
                encoding="utf-8",
            )
            subprocess.run(["git", "-C", str(root), "add", "."], check=True)
            subprocess.run(["git", "-C", str(root), "commit", "-q", "-m", "init"], check=True)

            plan = {
                "git": {"merge_base": "HEAD"},
                "changed_files": [],
                "flags": {"touches_tests": False, "touches_bin_or_guards": False},
            }
            orig_resolve = pr_gate.resolve_pinned_tool
            pr_gate.resolve_pinned_tool = lambda r, t, v: ("/bin/true", v, None)
            try:
                # 1. Both fast-guards and test_pr_gate.py pass unconditionally without redundant subset IDs.
                checks = pr_gate.run_plan_policy_checks(root, plan)
                by_id = {c["id"]: c for c in checks}
                self.assertEqual(by_id["policy:fast-guards"]["class"], "PASS")
                self.assertEqual(by_id["policy:pr-gate-self-tests"]["class"], "PASS")
                for removed in ("policy:doc-audience", "policy:test-size-guard", "policy:guard-refcheck", "policy:guard-lint-touched"):
                    self.assertNotIn(removed, by_id)

                # 1b. Missing or non-executable required guard dependency fails closed with POLICY_REFUSAL.
                for dep in ("bin/fm-pr-guards.sh", "bin/fm-doc-audience-check.sh", "bin/fm-fast-guards.sh"):
                    dp = root / dep
                    dp.chmod(0o644)
                    nonexec = {c["id"]: c for c in pr_gate.run_plan_policy_checks(root, plan)}
                    self.assertEqual(nonexec["policy:fast-guards"]["class"], "POLICY_REFUSAL", dep)
                    dp.chmod(0o755)
                    if dep != "bin/fm-fast-guards.sh":
                        dp.unlink()
                        missing_dep = {c["id"]: c for c in pr_gate.run_plan_policy_checks(root, plan)}
                        self.assertEqual(missing_dep["policy:fast-guards"]["class"], "POLICY_REFUSAL", dep)
                        dp.write_text("#!/usr/bin/env bash\nexit 0\n", encoding="utf-8")
                        dp.chmod(0o755)

                # 2. Seeded fast-guards exit 1 -> POLICY_REFUSAL; unittest failure -> PRODUCT_DEFECT.
                (root / "bin/fm-fast-guards.sh").write_text("#!/usr/bin/env bash\nexit 1\n", encoding="utf-8")
                (root / "ci/tests/test_pr_gate.py").write_text(
                    "import unittest\nclass T(unittest.TestCase):\n    def test_bad(self):\n        self.fail('boom')\n",
                    encoding="utf-8",
                )
                bad = {c["id"]: c for c in pr_gate.run_plan_policy_checks(root, plan)}
                self.assertEqual(bad["policy:fast-guards"]["class"], "POLICY_REFUSAL")
                self.assertEqual(bad["policy:pr-gate-self-tests"]["class"], "PRODUCT_DEFECT")

                # 3. Deleted fast-guards or test_pr_gate.py -> CI_OUTAGE (never skipped).
                (root / "bin/fm-fast-guards.sh").unlink()
                (root / "ci/tests/test_pr_gate.py").unlink()
                absent = {c["id"]: c for c in pr_gate.run_plan_policy_checks(root, plan)}
                self.assertEqual(absent["policy:fast-guards"]["class"], "CI_OUTAGE")
                self.assertEqual(absent["policy:pr-gate-self-tests"]["class"], "CI_OUTAGE")
            finally:
                pr_gate.resolve_pinned_tool = orig_resolve


class TestMergeGroupCumulativeAndSharding(unittest.TestCase):
    @staticmethod
    def _git(repo: Path, *args: str) -> str:
        proc = subprocess.run(
            ["git", "-C", str(repo), *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            check=True,
        )
        return proc.stdout.strip()

    @staticmethod
    def _write_exec(path: Path, body: str) -> None:
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_text(body, encoding="utf-8")
        path.chmod(0o755)

    def _seed_batch_repo(self, root: Path):
        (root / ".agents/skills").mkdir(parents=True)
        (root / ".claude").mkdir(parents=True)
        (root / ".claude/skills").symlink_to("../.agents/skills")
        (root / ".github/workflows").mkdir(parents=True)
        (root / ".github/workflows/pr-gate.yml").write_text('name: PR Gate\n"on": merge_group\n', encoding="utf-8")
        (root / "CLAUDE.md").write_text(pr_gate.CLAUDE_MD_EXPECTED, encoding="utf-8")
        (root / "AGENTS.md").write_text("# Agents\n", encoding="utf-8")
        (root / "docs").mkdir(parents=True, exist_ok=True)
        (root / "docs/architecture.md").write_text("v0\n", encoding="utf-8")
        self._write_exec(root / "bin/fm-dod-lib.sh", "#!/usr/bin/env bash\necho v0\n")
        self._write_exec(root / "bin/fm-lint-workflows.sh", "#!/usr/bin/env bash\nexit 0\n")
        self._write_exec(root / "bin/fm-duration.py", "#!/usr/bin/env python3\nimport sys\nsys.exit(0)\n")
        for t in (
            "tests/fm-dod-lib.test.sh",
            "tests/fm-dod-contract.test.sh",
            "tests/fm-ci-workflow.test.sh",
            "tests/fm-ci-rerun.test.sh",
        ):
            self._write_exec(root / t, "#!/usr/bin/env bash\necho ok\n")
        for dep in ("bin/fm-fast-guards.sh", *pr_gate.REQUIRED_FAST_GUARD_DEPS):
            self._write_exec(root / dep, "#!/usr/bin/env bash\nexit 0\n")
        self._write_exec(
            root / "bin/stub-actionlint.sh",
            '#!/usr/bin/env bash\nif [ "${1:-}" = "-version" ]; then echo "1.7.12"; fi\nexit 0\n',
        )
        self._write_exec(
            root / "bin/fm-tool.sh",
            '#!/usr/bin/env bash\nif [ "${1:-}" = "version" ]; then echo "1.7.12"; exit 0; fi\n'
            'SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"\nprintf "%s\\n" "$SELF_DIR/stub-actionlint.sh"\n',
        )
        (root / "ci/tests").mkdir(parents=True, exist_ok=True)
        (root / "ci/pr-gate.py").write_text("# v0\n", encoding="utf-8")
        (root / "ci/tests/test_pr_gate.py").write_text(
            "import unittest\nclass T(unittest.TestCase):\n    def test_ok(self):\n        self.assertTrue(True)\n",
            encoding="utf-8",
        )
        (root / "tests/manifests").mkdir(parents=True, exist_ok=True)
        (root / "tests/manifests/weight-hints.tsv").write_text(
            "portable-serial\ttests/fm-dod-lib.test.sh\t7700\n", encoding="utf-8"
        )
        self._git(root, "init", "-q", "-b", "main")
        self._git(root, "config", "user.name", "t")
        self._git(root, "config", "user.email", "t@example.invalid")
        self._git(root, "add", ".")
        self._git(root, "commit", "-q", "-m", "B_k")
        b_k = self._git(root, "rev-parse", "HEAD")
        return b_k

    @staticmethod
    def _with_env(updates: dict):
        class _Ctx:
            def __enter__(self_ctx):
                self_ctx.prev = {k: os.environ.get(k) for k in updates}
                for k, v in updates.items():
                    if v is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = v

            def __exit__(self_ctx, *_exc):
                for k, old in self_ctx.prev.items():
                    if old is None:
                        os.environ.pop(k, None)
                    else:
                        os.environ[k] = old

        return _Ctx()

    def _merge_tree_commit(self, repo: Path, parents: list, tree_ref: str, msg: str) -> str:
        args = ["commit-tree", tree_ref, "-m", msg]
        for p in parents:
            args.extend(["-p", p])
        sha = self._git(repo, *args)
        self._git(repo, "checkout", "-q", "--detach", sha)
        return sha

    def test_1p_and_2p_batches_and_plan_under_60s(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            b_k = self._seed_batch_repo(root)

            # Build 2-PR cumulative queue commits (1p linear & 2p [M_1, H_2]) atop B_k
            (root / "bin/fm-dod-lib.sh").write_text("#!/usr/bin/env bash\necho pr1\n", encoding="utf-8")
            self._git(root, "commit", "-q", "-am", "PR1 dod-lib")
            m1 = self._git(root, "rev-parse", "HEAD")

            # Tip H_2 edits docs/architecture.md while 2p M_2 carries [M_1, H_2] cumulative tree
            self._git(root, "checkout", "-q", "--detach", b_k)
            (root / "docs/architecture.md").write_text("v1 docs\n", encoding="utf-8")
            self._git(root, "commit", "-q", "-am", "PR2 docs")
            h2 = self._git(root, "rev-parse", "HEAD")

            self._git(root, "checkout", "-q", "--detach", m1)
            (root / "docs/architecture.md").write_text("v1 docs\n", encoding="utf-8")
            self._git(root, "add", "docs/architecture.md")
            tree2 = self._git(root, "write-tree")
            self._git(root, "commit", "-q", "-m", "1p linear 2-PR")
            lin2 = self._git(root, "rev-parse", "HEAD")
            m2 = self._merge_tree_commit(root, [m1, h2], tree2, "merge_group 2-PR [M_1, H_2]")

            for label, head in (("1p-2PR", lin2), ("2p-2PR", m2)):
                self._git(root, "checkout", "-q", "--detach", head)
                with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": head}):
                    t0 = time.monotonic()
                    out = root / f"plan-{label}.json"
                    rc = pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(out)])
                    self.assertLess(time.monotonic() - t0, 60.0)
                self.assertEqual(rc, 0, label)
                plan = json.loads(out.read_text(encoding="utf-8"))
                self.assertEqual(plan["changed_files"], ["bin/fm-dod-lib.sh", "docs/architecture.md"])
                self.assertEqual([u["script"] for u in plan["changed_units"]], ["tests/fm-dod-lib.test.sh"])
                # Control: HEAD^1 truncation on merged/linear loses PR1 dod-lib
                self._git(root, "checkout", "-q", "--detach", head)
                with self._with_env({"GITHUB_EVENT_NAME": "pull_request", "FM_CI_EXPECTED_HEAD": None}):
                    trunc = pr_gate.build_plan(root, "HEAD^1", include_worktree=False)
                self.assertEqual(trunc["changed_files"], ["docs/architecture.md"])
                self.assertEqual(trunc["changed_units"], [])

            # Build 5-PR batch via 2p merge-queue chain [M_{j-1}, H_j]
            self._git(root, "checkout", "-q", "--detach", m2)
            pr_steps = [
                ("tests/fm-dod-contract.test.sh", "#!/usr/bin/env bash\necho v1\n"),
                ("ci/pr-gate.py", "# v1\n"),
                ("tests/fm-ci-workflow.test.sh", "#!/usr/bin/env bash\necho v1\n"),
                ("docs/architecture.md", "v5 final docs\n"),
            ]
            cur_m = m2
            for idx, (rel, content) in enumerate(pr_steps, start=2):
                self._git(root, "checkout", "-q", "--detach", b_k)
                (root / rel).write_text(content, encoding="utf-8")
                self._git(root, "commit", "-q", "-am", f"PR{idx + 1} {rel}")
                h_j = self._git(root, "rev-parse", "HEAD")
                self._git(root, "checkout", "-q", "--detach", cur_m)
                (root / rel).write_text(content, encoding="utf-8")
                self._git(root, "add", rel)
                t_j = self._git(root, "write-tree")
                cur_m = self._merge_tree_commit(root, [cur_m, h_j], t_j, f"M_{idx + 1}")

            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": cur_m}):
                t0 = time.monotonic()
                out5 = root / "plan-5pr.json"
                rc5 = pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(out5)])
                self.assertLess(time.monotonic() - t0, 60.0)
            self.assertEqual(rc5, 0)
            plan5 = json.loads(out5.read_text(encoding="utf-8"))
            self.assertEqual(
                sorted(plan5["changed_files"]),
                sorted(["bin/fm-dod-lib.sh", "tests/fm-dod-contract.test.sh", "ci/pr-gate.py", "tests/fm-ci-workflow.test.sh", "docs/architecture.md"]),
            )
            selected_scripts = {u["script"] for u in plan5["changed_units"]}
            self.assertTrue(
                {"tests/fm-dod-lib.test.sh", "tests/fm-dod-contract.test.sh", "tests/fm-ci-workflow.test.sh", "tests/fm-ci-rerun.test.sh"}.issubset(
                    selected_scripts
                )
            )
            self.assertIn("tests/fm-test-run-splits.test.sh", selected_scripts)

    def test_merge_group_per_entrypoint_refusals_and_git_shim(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            b_k = self._seed_batch_repo(root)
            (root / "bin/fm-dod-lib.sh").write_text("#!/usr/bin/env bash\necho v1\n", encoding="utf-8")
            self._git(root, "commit", "-q", "-am", "PR code")
            m_j = self._git(root, "rev-parse", "HEAD")

            # Divergent branch commit & unrelated orphan commit
            self._git(root, "checkout", "-q", "--detach", b_k)
            (root / "docs/architecture.md").write_text("side\n", encoding="utf-8")
            self._git(root, "commit", "-q", "-am", "divergent")
            div_sha = self._git(root, "rev-parse", "HEAD")
            self._git(root, "checkout", "-q", "--orphan", "orphan_root")
            (root / "docs/architecture.md").write_text("orphan\n", encoding="utf-8")
            self._git(root, "add", "docs/architecture.md")
            self._git(root, "commit", "-q", "-m", "unrelated")
            unrel_sha = self._git(root, "rev-parse", "HEAD")
            self._git(root, "checkout", "-q", "--detach", m_j)

            plan_ok = root / "plan-ok.json"
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                self.assertEqual(pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(plan_ok)]), 0)
            plan_obj = json.loads(plan_ok.read_text(encoding="utf-8"))

            # Verify valid run --lane plan-policy and --lane changed pass cleanly
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                self.assertEqual(
                    pr_gate.main(["run", "--repo", str(root), "--lane", "plan-policy", "--base", b_k, "--plan", str(plan_ok), "--out", str(root / "vpp.json")]),
                    0,
                )
                self.assertEqual(
                    pr_gate.main(["run", "--repo", str(root), "--lane", "changed", "--base", b_k, "--plan", str(plan_ok), "--shard", "1of1", "--out", str(root / "vc.json")]),
                    0,
                )

            # Bad base/head cases across ALL 3 direct entrypoints (aggregate checked in dedicated test)
            bad_cases = [
                ("missing-base", None, m_j, 2),
                ("empty-base", "", m_j, 2),
                ("ws-base", "   ", m_j, 2),
                ("unres-base", "0" * 40, m_j, 2),
                ("unrel-base", unrel_sha, m_j, 20),
                ("div-base", div_sha, m_j, 20),
                ("missing-head", b_k, None, 20),
                ("empty-head", b_k, "", 20),
                ("ws-head", b_k, "  \t ", 20),
                ("wrong-head", b_k, div_sha, 20),
            ]
            for tag, base_arg, exp_head, want_rc in bad_cases:
                with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": exp_head}):
                    argv_p = ["plan", "--repo", str(root), "--out", str(root / f"p-{tag}.json")]
                    if base_arg is not None:
                        argv_p.extend(["--base", base_arg])
                    self.assertEqual(pr_gate.main(argv_p), want_rc, f"plan:{tag}")

                    for lane, extra in (("plan-policy", []), ("changed", ["--shard", "1of1"])):
                        argv_r = ["run", "--repo", str(root), "--lane", lane, "--plan", str(plan_ok), *extra, "--out", str(root / f"r-{lane}-{tag}.json")]
                        if base_arg is not None:
                            argv_r.extend(["--base", base_arg])
                        self.assertEqual(pr_gate.main(argv_r), want_rc, f"run:{lane}:{tag}")

            # Drifted plan.git passed to cmd_run fails closed with POLICY_REFUSAL (20)
            for field in ("head_commit", "pr_head_sha", "base_sha", "merge_base", "tested_tree"):
                drifted = json.loads(json.dumps(plan_obj))
                drifted["git"][field] = "f" * 40
                dp = root / f"plan-drift-{field}.json"
                dp.write_text(json.dumps(drifted), encoding="utf-8")
                with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                    self.assertEqual(
                        pr_gate.main(["run", "--repo", str(root), "--lane", "plan-policy", "--base", b_k, "--plan", str(dp), "--out", str(root / f"vd-{field}.json")]),
                        20,
                        field,
                    )
                    self.assertEqual(
                        pr_gate.main(["run", "--repo", str(root), "--lane", "changed", "--base", b_k, "--plan", str(dp), "--shard", "1of1", "--out", str(root / f"vdc-{field}.json")]),
                        20,
                        field,
                    )

            # Unsupported schema version (v99) and malformed/failing weight-hints + git merge-base shim
            bad_schema = root / "plan-v99.json"
            bad_schema.write_text(json.dumps({**plan_obj, "schema": "fm-ci-plan.v99"}), encoding="utf-8")
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                self.assertEqual(
                    pr_gate.main(["run", "--repo", str(root), "--lane", "plan-policy", "--base", b_k, "--plan", str(bad_schema), "--out", str(root / "v99.json")]),
                    30,
                )

            fakebin = root / "fakebin"
            self._write_exec(
                fakebin / "git",
                '#!/usr/bin/env bash\nfor a in "$@"; do if [ "$a" = "merge-base" ]; then exit 127; fi; done\n'
                f'exec "{shutil.which("git")}" "$@"\n',
            )
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j, "PATH": f"{fakebin}:{os.environ.get('PATH', '')}"}):
                self.assertEqual(
                    pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(root / "p-shim.json")]),
                    30,
                )

            # Malformed weight-hints.tsv strictly raises PolicyRefusalError; chmod 000 raises RuntimeError
            bad_wh = root / "tests/manifests/weight-hints.tsv"
            bad_wh.write_text("bad-line\n", encoding="utf-8")
            with self.assertRaises(pr_gate.PolicyRefusalError):
                pr_gate.load_weight_hints(root, strict=True)
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                self.assertEqual(
                    pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(root / "p-badwh.json")]),
                    20,
                )
            if os.geteuid() != 0:
                bad_wh.chmod(0o000)
                with self.assertRaises(RuntimeError):
                    pr_gate.load_weight_hints(root, strict=True)
                with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                    self.assertEqual(
                        pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(root / "p-permwh.json")]),
                        30,
                    )
                bad_wh.chmod(0o644)
                plan_ok.chmod(0o000)
                with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                    self.assertNotEqual(
                        pr_gate.main(["run", "--repo", str(root), "--lane", "plan-policy", "--base", b_k, "--plan", str(plan_ok), "--out", str(root / "vperm.json")]),
                        0,
                    )
                plan_ok.chmod(0o644)

            # Missing, empty, comment-only, and selectively depleted weight-hints.tsv fail closed
            bad_wh.unlink()
            with self.assertRaises(pr_gate.PolicyRefusalError):
                pr_gate.load_weight_hints(root, strict=True)
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                self.assertEqual(
                    pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(root / "p-missingwh.json")]),
                    20,
                )
            for label, content in (("empty", ""), ("comment", "# comment only\n   \n")):
                bad_wh.write_text(content, encoding="utf-8")
                with self.assertRaises(pr_gate.PolicyRefusalError, msg=label):
                    pr_gate.load_weight_hints(root, strict=True)
                with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                    self.assertEqual(
                        pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(root / f"p-{label}.json")]),
                        20,
                    )

            # Selective removal (or <=45s understatement) of fm-slack-watch-edge.test.sh fails closed even when other rows exist
            bad_wh.write_text("portable-serial\ttests/fm-dod-lib.test.sh\t7700\n", encoding="utf-8")
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                self.assertEqual(
                    pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(root / "p-restoredwh.json")]),
                    0,
                )
            slack_p = root / pr_gate.SLACK_EDGE_SCRIPT
            real_slack = (REPO_ROOT / pr_gate.SLACK_EDGE_SCRIPT).read_text(encoding="utf-8")
            self._write_exec(slack_p, real_slack)
            bad_wh.write_text("portable-serial\ttests/fm-dod-lib.test.sh\t7700\n", encoding="utf-8")
            self._git(root, "add", "tests/manifests/weight-hints.tsv", pr_gate.SLACK_EDGE_SCRIPT)
            self._git(root, "commit", "-q", "-m", "select slack edge without slack weight hint")
            m_j_slack = self._git(root, "rev-parse", "HEAD")
            partial_w = pr_gate.load_weight_hints(root, strict=True)
            with self.assertRaises(pr_gate.PolicyRefusalError):
                pr_gate.build_changed_units(root, [pr_gate.SLACK_EDGE_SCRIPT], partial_w, strict=True)
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j_slack}):
                self.assertEqual(
                    pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(root / "p-noslackwh.json")]),
                    20,
                )
            # Even if build_changed_units runs non-strictly with depleted weights, budget guard still refuses unchunked monolith (>1320s)
            fallback_u = pr_gate.build_changed_units(root, [pr_gate.SLACK_EDGE_SCRIPT], partial_w, strict=False)
            fallback_p = {
                "flags": {"has_shell_or_py": True},
                "changed_units": fallback_u,
                "linux_shards": [{"lane_id": "1of1", "units": [u["id"] for u in fallback_u]}],
                "macos_shards": [{"lane_id": "1of1", "units": [u["id"] for u in fallback_u]}],
                "required_lanes": [],
            }
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group"}):
                with self.assertRaises(pr_gate.PolicyRefusalError):
                    pr_gate.check_merge_group_budget(root, fallback_p)

            # Understated <=45s Slack hint fails closed; full valid manifest succeeds with 8 calibrated chunks
            bad_wh.write_text(
                "portable-serial\ttests/fm-dod-lib.test.sh\t7700\n"
                f"portable-serial\t{pr_gate.SLACK_EDGE_SCRIPT}\t15000\n",
                encoding="utf-8",
            )
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j_slack}):
                self.assertEqual(
                    pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(root / "p-lowslack.json")]),
                    20,
                )
            bad_wh.write_text(
                "portable-serial\ttests/fm-dod-lib.test.sh\t7700\n"
                f"portable-serial\t{pr_gate.SLACK_EDGE_SCRIPT}\t1113334\n",
                encoding="utf-8",
            )
            p_valid = root / "p-validslack.json"
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j_slack}):
                self.assertEqual(
                    pr_gate.main(["plan", "--repo", str(root), "--base", b_k, "--out", str(p_valid)]),
                    0,
                )
            p_valid_doc = json.loads(p_valid.read_text(encoding="utf-8"))
            self.assertEqual(
                len([u for u in p_valid_doc["changed_units"] if u["script"] == pr_gate.SLACK_EDGE_SCRIPT]),
                8,
            )

    def test_aggregate_expected_base_atomic_lane_drift_and_rerun_reuse(self):
        with tempfile.TemporaryDirectory() as td:
            tmp = Path(td)
            b_k = "e" * 40
            m_j = "a" * 40
            tree = "c" * 40
            raw = tmp / "raw"
            staged = tmp / "staged"
            raw.mkdir()
            run_id = 8888
            lanes = ["plan-policy", "contracts-linux", "contracts-macos"]
            plan = {
                "schema": "fm-ci-plan.v1",
                "generated_at": "2026-12-11T00:00:00Z",
                "git": {
                    "head_commit": m_j,
                    "pr_head_sha": m_j,
                    "tested_tree": tree,
                    "base_sha": b_k,
                    "merge_base": b_k,
                    "is_merge_commit": "true",
                },
                "changed_files": [],
                "shellcheck_targets": [],
                "flags": {"touches_bin_or_guards": False, "touches_tests": False, "touches_docs": False, "touches_workflows": False, "has_shell_or_py": False},
                "changed_units": [],
                "linux_shards": [],
                "macos_shards": [],
                "required_lanes": lanes,
            }

            def mk_verdict(lane: str, cls: str = "PASS", git_override=None):
                g = dict(plan["git"])
                if git_override:
                    g.update(git_override)
                return {
                    "schema": "fm-ci-verdict.v1",
                    "generated_at": "2026-12-11T00:00:00Z",
                    "os": "Linux",
                    "lane": lane,
                    "merge_eligible": cls == "PASS",
                    "class": cls,
                    "exit_code": pr_gate.CLASS_TO_EXIT[cls],
                    "duration_ms": 5,
                    "git": g,
                    "counts": {"PASS": 1 if cls == "PASS" else 0, "PRODUCT_DEFECT": 0, "POLICY_REFUSAL": 0, "CI_OUTAGE": 1 if cls == "CI_OUTAGE" else 0},
                    "checks": [{"id": f"chk:{lane}", "contract": "CC1", "class": cls, "exit_code": pr_gate.CLASS_TO_EXIT[cls], "duration_ms": 5, "command": "ok", "message": "ok", "remediation": "", "output_tail": ""}],
                }

            run_json = tmp / "run.json"
            run_json.write_text(json.dumps({"id": run_id, "run_attempt": 2, "run_started_at": "2026-12-11T01:10:00Z", "path": ".github/workflows/pr-gate.yml", "repository": {"full_name": "MrGTV-love/firstmate"}}), encoding="utf-8")
            art_json = tmp / "art.json"
            art_json.write_text(json.dumps([{"artifacts": [
                {"name": "fm-gate-plan-policy-a1", "expired": False, "workflow_run": {"id": run_id}},
                {"name": "fm-gate-verdict-contracts-linux-a1", "expired": False, "workflow_run": {"id": run_id}},
                {"name": "fm-gate-verdict-contracts-macos-a1", "expired": False, "workflow_run": {"id": run_id}},
                {"name": "fm-gate-verdict-contracts-macos-a2", "expired": False, "workflow_run": {"id": run_id}},
            ]}]), encoding="utf-8")
            jobs_json = tmp / "jobs.json"
            jobs_json.write_text(json.dumps([{"jobs": [
                {"name": "Plan and policy", "run_id": run_id, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-11T01:00:01Z"},
                {"name": "Contracts (Linux)", "run_id": run_id, "run_attempt": 1, "conclusion": "success", "started_at": "2026-12-11T01:00:01Z"},
                {"name": "Contracts (macOS Bash 3.2)", "run_id": run_id, "run_attempt": 1, "conclusion": "failure", "started_at": "2026-12-11T01:00:01Z"},
                {"name": "Plan and policy", "run_id": run_id, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-11T01:00:01Z"},
                {"name": "Contracts (Linux)", "run_id": run_id, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-11T01:00:01Z"},
                {"name": "Contracts (macOS Bash 3.2)", "run_id": run_id, "run_attempt": 2, "conclusion": "success", "started_at": "2026-12-11T01:10:05Z"},
            ]}]), encoding="utf-8")

            (raw / "fm-gate-plan-policy-a1").mkdir()
            (raw / "fm-gate-plan-policy-a1/plan.json").write_text(json.dumps(plan), encoding="utf-8")
            (raw / "fm-gate-plan-policy-a1/verdict-plan-policy.json").write_text(json.dumps(mk_verdict("plan-policy")), encoding="utf-8")
            (raw / "fm-gate-verdict-contracts-linux-a1").mkdir()
            (raw / "fm-gate-verdict-contracts-linux-a1/verdict-contracts-linux.json").write_text(json.dumps(mk_verdict("contracts-linux")), encoding="utf-8")
            (raw / "fm-gate-verdict-contracts-macos-a1").mkdir()
            (raw / "fm-gate-verdict-contracts-macos-a1/verdict-contracts-macos.json").write_text(json.dumps(mk_verdict("contracts-macos", cls="CI_OUTAGE")), encoding="utf-8")
            (raw / "fm-gate-verdict-contracts-macos-a2").mkdir()
            (raw / "fm-gate-verdict-contracts-macos-a2/verdict-contracts-macos.json").write_text(json.dumps(mk_verdict("contracts-macos")), encoding="utf-8")

            manifest = tmp / "manifest.json"
            exp_prod = tmp / "expected.json"
            self.assertEqual(pr_gate.main(["build-provenance-manifest", "--artifacts-dir", str(raw), "--run-json", str(run_json), "--artifacts-json", str(art_json), "--jobs-json", str(jobs_json), "--expected-run-id", str(run_id), "--stage-dir", str(staged), "--expected-producer-out", str(exp_prod), "--out", str(manifest)]), 0)
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_j}):
                out_ok = tmp / "agg-ok.json"
                rc_ok = pr_gate.main(["aggregate", "--plan", str(staged / "plan.json"), "--verdicts-dir", str(staged), "--expected-head", m_j, "--expected-tree", tree, "--expected-base", b_k, "--producer-manifest", str(manifest), "--expected-producer-json", exp_prod.read_text(encoding="utf-8"), "--out", str(out_ok)])
                self.assertEqual(rc_ok, 0)
                self.assertEqual(json.loads(out_ok.read_text(encoding="utf-8"))["class"], "PASS")

                # Missing or narrowed plan base_sha on merge_group fails closed (20)
                self.assertEqual(pr_gate.main(["aggregate", "--plan", str(staged / "plan.json"), "--verdicts-dir", str(staged), "--expected-head", m_j, "--expected-tree", tree, "--producer-manifest", str(manifest), "--expected-producer-json", exp_prod.read_text(encoding="utf-8"), "--out", str(tmp / "agg-nobase.json")]), 20)
                narrow_plan = json.loads((staged / "plan.json").read_text(encoding="utf-8"))
                narrow_plan["git"]["base_sha"] = "9" * 40
                narrow_plan_p = tmp / "plan-narrow.json"
                narrow_plan_p.write_text(json.dumps(narrow_plan), encoding="utf-8")
                out_narrow = tmp / "agg-narrow.json"
                self.assertEqual(pr_gate.main(["aggregate", "--plan", str(narrow_plan_p), "--verdicts-dir", str(staged), "--expected-head", m_j, "--expected-tree", tree, "--expected-base", b_k, "--producer-manifest", str(manifest), "--expected-producer-json", exp_prod.read_text(encoding="utf-8"), "--out", str(out_narrow)]), 20)
                self.assertIn("gate:plan-base-drift", [c["id"] for c in json.loads(out_narrow.read_text(encoding="utf-8"))["checks"]])

                # Atomic single-field lane drift controls (each breaks ONLY one of the 5 git fields)
                m_obj = json.loads(manifest.read_text(encoding="utf-8"))
                rel_v = m_obj["lanes"]["contracts-linux"].get("artifact_path") or m_obj["lanes"]["contracts-linux"]["filename"]
                for field, want_rc, want_chk in (
                    ("base_sha", 20, "gate:base-drift-contracts-linux"),
                    ("merge_base", 20, "gate:merge-base-drift-contracts-linux"),
                    ("pr_head_sha", 20, "gate:stale-head-contracts-linux"),
                    ("head_commit", 20, "gate:head-commit-drift-contracts-linux"),
                    ("tested_tree", 30, "gate:tree-drift-contracts-linux"),
                ):
                    s_copy = tmp / f"staged-{field}"
                    shutil.copytree(staged, s_copy)
                    v_file = s_copy / rel_v
                    v_file.write_text(json.dumps(mk_verdict("contracts-linux", git_override={field: "7" * 40})), encoding="utf-8")
                    m_field = json.loads(json.dumps(m_obj))
                    m_field["lanes"]["contracts-linux"]["sha256"] = hashlib.sha256(v_file.read_bytes()).hexdigest()
                    mf_path = tmp / f"manifest-{field}.json"
                    mf_path.write_text(json.dumps(m_field), encoding="utf-8")
                    out_f = tmp / f"agg-{field}.json"
                    rc_f = pr_gate.main(["aggregate", "--plan", str(s_copy / "plan.json"), "--verdicts-dir", str(s_copy), "--expected-head", m_j, "--expected-tree", tree, "--expected-base", b_k, "--producer-manifest", str(mf_path), "--expected-producer-json", exp_prod.read_text(encoding="utf-8"), "--out", str(out_f)])
                    res_f = json.loads(out_f.read_text(encoding="utf-8"))
                    chk_ids = [c["id"] for c in res_f["checks"]]
                    self.assertEqual(rc_f, want_rc, f"{field}: {chk_ids}")
                    self.assertFalse(res_f["merge_eligible"], field)
                    self.assertIn(want_chk, chk_ids)
                    self.assertFalse(any(cid.startswith("gate:duplicate-") or cid.startswith("gate:producer-") for cid in chk_ids), f"{field}: {chk_ids}")

                # Stale -a1 only (missing -a2 for attempt-2 contracts-macos) fails closed (20)
                shutil.rmtree(raw / "fm-gate-verdict-contracts-macos-a2")
                staged2 = tmp / "staged2"
                manifest2 = tmp / "manifest2.json"
                self.assertEqual(pr_gate.main(["build-provenance-manifest", "--artifacts-dir", str(raw), "--run-json", str(run_json), "--artifacts-json", str(art_json), "--jobs-json", str(jobs_json), "--expected-run-id", str(run_id), "--stage-dir", str(staged2), "--expected-producer-out", str(exp_prod), "--out", str(manifest2)]), 0)
                self.assertEqual(pr_gate.main(["aggregate", "--plan", str(staged2 / "plan.json"), "--verdicts-dir", str(staged2), "--expected-head", m_j, "--expected-tree", tree, "--expected-base", b_k, "--producer-manifest", str(manifest2), "--expected-producer-json", exp_prod.read_text(encoding="utf-8"), "--out", str(tmp / "agg-stale.json")]), 20)

    def test_multi_lane_weight_hint_716_timeout_vs_planning(self):
        with tempfile.TemporaryDirectory() as td:
            root = Path(td)
            (root / "tests/manifests").mkdir(parents=True)
            (root / "tests/manifests/weight-hints.tsv").write_text(
                "portable-serial\ttests/fm-spawn-pool-base-freshen.test.sh\t57254\n"
                "portable-family-parallel\ttests/fm-spawn-pool-base-freshen.test.sh\t558912\n",
                encoding="utf-8",
            )
            self._write_exec(root / "tests/fm-spawn-pool-base-freshen.test.sh", "#!/usr/bin/env bash\nexit 0\n")
            plan_w = pr_gate.load_weight_hints(root, prefer_max=False)
            run_w = pr_gate.load_weight_hints(root, prefer_max=True)
            self.assertAlmostEqual(plan_w["tests/fm-spawn-pool-base-freshen.test.sh"], 57.254, places=2)
            self.assertAlmostEqual(run_w["tests/fm-spawn-pool-base-freshen.test.sh"], 558.912, places=2)
            unit = {"id": "changed:tests/fm-spawn-pool-base-freshen.test.sh", "script": "tests/fm-spawn-pool-base-freshen.test.sh", "cases": [], "est_s": 57.25}
            seen_timeouts = []
            orig_run_sub = pr_gate.run_subprocess_check
            try:
                def fake_run_sub(cid, contract, cmd, cwd, dcls, timeout_s, **kwargs):
                    seen_timeouts.append(timeout_s)
                    return pr_gate.make_check(cid, contract, "PASS", 1, "ok", "ok")

                pr_gate.run_subprocess_check = fake_run_sub
                pr_gate.run_changed_units(root, [unit], 1)
            finally:
                pr_gate.run_subprocess_check = orig_run_sub
            self.assertEqual(seen_timeouts, [1397])

    def test_sharding_completeness_budget_and_red_witnesses(self):
        # Always-on synthetic budget, uneven-chunk, and completeness checks (runs cleanly in isolated T02 sandbox)
        with tempfile.TemporaryDirectory() as td:
            syn_root = Path(td)
            (syn_root / "tests").mkdir()
            slack_script = syn_root / "tests/fm-slack-watch-edge.test.sh"
            syn_units = []
            case_weights = {}
            for i in range(1, 9):
                cid = f"changed:tests/fm-slack-watch-edge.test.sh#part{i}of8"
                cname = f"test_part_{i}"
                case_weights[cname] = 1090.0 if i == 1 else 2.0
                syn_units.append({"id": cid, "script": "tests/fm-slack-watch-edge.test.sh", "cases": [cname], "est_s": 139.17, "portable_linux": True, "portable_macos": True, "portable_windows": True})
            slack_script.write_text("#!/usr/bin/env bash\n" + "\n".join(f"test_part_{i}() {{ :; }}" for i in range(1, 9)) + '\nfm_test_run_cases "${c[@]}" -- "$@"\n', encoding="utf-8")
            syn_plan = {
                "flags": {"has_shell_or_py": True},
                "changed_units": syn_units,
                "linux_shards": [{"lane_id": f"{i}of8", "units": [syn_units[i - 1]["id"]]} for i in range(1, 9)],
                "macos_shards": [{"lane_id": f"{i}of8", "units": [syn_units[i - 1]["id"]]} for i in range(1, 9)],
                "required_lanes": ["plan-policy", "contracts-linux", "contracts-macos"] + [f"changed-linux-{i}of8" for i in range(1, 9)] + [f"changed-macos-{i}of8" for i in range(1, 9)],
            }
            uneven = pr_gate.model_plan_critical_path(syn_plan, case_weights=case_weights, overhead_s=265.0)
            self.assertGreater(uneven["modeled_crit_s"], 1320.0)
            ok_c, _ = pr_gate.verify_plan_completeness(syn_plan, ["tests/fm-slack-watch-edge.test.sh"], repo=syn_root)
            self.assertTrue(ok_c)
            bad_plan = json.loads(json.dumps(syn_plan))
            bad_plan["changed_units"][0]["cases"] = []
            ok_miss, reason_miss = pr_gate.verify_plan_completeness(bad_plan, ["tests/fm-slack-watch-edge.test.sh"], repo=syn_root)
            self.assertFalse(ok_miss)
            self.assertIn("MISSING_CHUNK_CASES", reason_miss)
            over_plan = {"flags": {"has_shell_or_py": True}, "changed_units": [{"id": "changed:tests/heavy.test.sh", "script": "tests/heavy.test.sh", "cases": [], "est_s": 960.0, "portable_linux": True, "portable_macos": True}], "linux_shards": [{"lane_id": "1of1", "units": ["changed:tests/heavy.test.sh"]}], "macos_shards": [{"lane_id": "1of1", "units": ["changed:tests/heavy.test.sh"]}], "required_lanes": []}
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group"}):
                with self.assertRaises(pr_gate.PolicyRefusalError):
                    pr_gate.check_merge_group_budget(syn_root, over_plan, overhead_s=400.0)
            # Production cmd_plan refuses over-budget merge_group via EXIT_POLICY_REFUSAL (20)
            cmd_repo = syn_root / "cmd_over"
            b_k = self._seed_batch_repo(cmd_repo)
            self._write_exec(cmd_repo / "tests/fm-heavy-batch.test.sh", "#!/usr/bin/env bash\nexit 0\n")
            (cmd_repo / "tests/manifests/weight-hints.tsv").write_text(
                "portable-serial\ttests/fm-heavy-batch.test.sh\t1200000\n", encoding="utf-8"
            )
            self._git(cmd_repo, "add", ".")
            self._git(cmd_repo, "commit", "-q", "-am", "add heavy")
            m_over = self._git(cmd_repo, "rev-parse", "HEAD")
            with self._with_env({"GITHUB_EVENT_NAME": "merge_group", "FM_CI_EXPECTED_HEAD": m_over}):
                self.assertEqual(
                    pr_gate.main(["plan", "--repo", str(cmd_repo), "--base", b_k, "--out", str(syn_root / "over-plan.json")]),
                    20,
                )

        # Full real-repo workload, 1,520-path census, and calibrated Slack chunk checks
        if not ((REPO_ROOT / "tests/manifests/weight-hints.tsv").is_file() and (REPO_ROOT / "tests/fm-slack-watch-edge.test.sh").is_file()):
            return

        weights = pr_gate.load_weight_hints(REPO_ROOT)
        all_suites = pr_gate.discover_all_non_live_tests(REPO_ROOT)
        all_units = pr_gate.build_changed_units(REPO_ROOT, all_suites, weights)
        self.assertLessEqual(max(u["est_s"] for u in all_units), 969.82)

        slack_txt = (REPO_ROOT / pr_gate.SLACK_EDGE_SCRIPT).read_text(encoding="utf-8", errors="replace")
        self.assertRegex(slack_txt, r"fm_slack_edge_cases=\(")
        self.assertRegex(slack_txt, r'fm_test_run_cases "\$\{fm_slack_edge_cases\[@\]\}" -- "\$@"')
        slack_funcs = pr_gate.TEST_FUNC_RE.findall(slack_txt)
        self.assertGreaterEqual(len(slack_funcs), 8)
        cal = pr_gate._calibrated_func_weights(slack_txt, slack_funcs, weights[pr_gate.SLACK_EDGE_SCRIPT])
        self.assertIsNotNone(cal)
        self.assertEqual(set(cal.keys()), set(slack_funcs))
        slack_tags = sorted(set(re.findall(r"^\s*#\s*(X\d+)\s*:", slack_txt, re.M)))
        self.assertEqual(len(slack_tags), 49)
        for tag in slack_tags:
            self.assertIn(tag, pr_gate.SLACK_EDGE_CASE_MS)

        def make_plan_for(files: list, overhead_s: float = 265.0):
            selected = pr_gate.select_changed_tests(REPO_ROOT, files, weights)
            flags = pr_gate.compute_flags(files)
            units = pr_gate.build_changed_units(REPO_ROOT, selected, weights)
            lin = pr_gate.lpt_pack_shards(pr_gate.filter_units_for_host(units, "Linux"), pr_gate.MAX_LINUX_SHARDS, pr_gate.LINUX_TARGET_WORKER_S)
            mac = pr_gate.lpt_pack_shards(pr_gate.filter_units_for_host(units, "Darwin"), pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S) if flags["has_shell_or_py"] else []
            req = ["plan-policy", "contracts-linux", "contracts-macos"] + [f"changed-linux-{s['lane_id']}" for s in lin] + [f"changed-macos-{s['lane_id']}" for s in mac]
            p = {"flags": flags, "changed_units": units, "linux_shards": lin, "macos_shards": mac, "required_lanes": req}
            ok, reason = pr_gate.verify_plan_completeness(p, selected, repo=REPO_ROOT)
            self.assertTrue(ok, reason)
            return p, pr_gate.model_plan_critical_path(p, repo=REPO_ROOT, overhead_s=overhead_s)

        # Single-file census over all tracked paths (precomputing bin/ reverse index keeps full census < 1s)
        tracked = [f for f in self._git(REPO_ROOT, "ls-files").splitlines() if f]
        self.assertGreaterEqual(len(tracked), 1500)
        non_meta = [s for s in all_suites if s not in pr_gate.META_SUITES]
        suite_texts = {s: (REPO_ROOT / s).read_text(encoding="utf-8", errors="replace") for s in non_meta}
        over_paths = []
        for path in tracked:
            if path.startswith("bin/"):
                base = os.path.basename(path)
                stem = base.rsplit(".", 1)[0] if "." in base else base
                companions = [c for c in pr_gate.CRITICAL_COMPANION_TESTS.get(path, ()) if (REPO_ROOT / c).is_file() and not pr_gate.is_live_only_test(c)]
                direct = [c for c in (f"tests/{stem}.test.sh", f"tests/{stem[:-4]}.test.sh" if stem.endswith("-lib") else "") if c and (REPO_ROOT / c).is_file() and not pr_gate.is_live_only_test(c)]
                base_sel = direct if direct else [t for _, t in sorted((weights.get(t, 15.0), t) for t in non_meta if base in suite_texts[t])[:3]]
                sel = sorted(set(companions) | set(base_sel))
            else:
                sel = pr_gate.select_changed_tests(REPO_ROOT, [path], weights)
            flags = pr_gate.compute_flags([path])
            units = pr_gate.build_changed_units(REPO_ROOT, sel, weights)
            lin = pr_gate.lpt_pack_shards(pr_gate.filter_units_for_host(units, "Linux"), pr_gate.MAX_LINUX_SHARDS, pr_gate.LINUX_TARGET_WORKER_S)
            mac = pr_gate.lpt_pack_shards(pr_gate.filter_units_for_host(units, "Darwin"), pr_gate.MAX_MACOS_SHARDS, pr_gate.MACOS_TARGET_WORKER_S) if flags["has_shell_or_py"] else []
            p = {"flags": flags, "changed_units": units, "linux_shards": lin, "macos_shards": mac, "required_lanes": ["plan-policy", "contracts-linux", "contracts-macos"] + [f"changed-linux-{s['lane_id']}" for s in lin] + [f"changed-macos-{s['lane_id']}" for s in mac]}
            ok_p, msg_p = pr_gate.verify_plan_completeness(p, sel, repo=REPO_ROOT)
            self.assertTrue(ok_p, f"{path}: {msg_p}")
            m = pr_gate.model_plan_critical_path(p, repo=REPO_ROOT, overhead_s=265.0)
            if m["modeled_crit_s"] > 1320.0 or m["max_unit_s"] > 969.82:
                over_paths.append((path, m))
        self.assertEqual(over_paths, [])

        # Named batches: 2-PR, 5-PR, 15-PR, greedy worst-5, 16-heaviest, top-24 -> <= 1320s
        by_weight = sorted(all_suites, key=lambda s: (-weights.get(s, 15.0), s))
        _, m2p = make_plan_for(["bin/fm-dod-lib.sh", "docs/architecture.md"])
        _, m5p = make_plan_for(["bin/fm-dod-lib.sh", "tests/fm-dod-contract.test.sh", "ci/pr-gate.py", "tests/fm-ci-workflow.test.sh", "docs/architecture.md"])
        _, m15p = make_plan_for([
            "bin/fm-dod-lib.sh", "bin/fm-dod-registry.py", "bin/fm-review-record.py", "bin/fm-review-runner.py",
            "bin/fm-pr-merge.sh", "bin/fm-spawn.sh", "bin/fm-promote.sh", "bin/fm-control.sh", "bin/fm-brief.sh",
            "ci/pr-gate.py", ".github/workflows/pr-gate.yml", "docs/fm-test-portable-shards.md",
            "tests/fm-dod-contract.test.sh", "tests/fm-ci-workflow.test.sh", "tests/fm-ci-rerun.test.sh",
        ])
        _, m_w5 = make_plan_for([
            "bin/fm_slack.py",
            "bin/fm-remote-home-seed.sh",
            "bin/fm-merge-authority-lib.sh",
            "tests/fm-remote-secondmate-trace-context.test.sh",
            "bin/fm-merge-prune-lib.sh",
        ])
        _, m_16 = make_plan_for(by_weight[:16])
        _, m_24 = make_plan_for(by_weight[:24])
        for label, met in (("2-PR", m2p), ("5-PR", m5p), ("15-PR", m15p), ("worst-5", m_w5), ("16-heaviest", m_16), ("top-24", m_24)):
            self.assertLessEqual(met["modeled_crit_s"], 1320.0, f"{label}: {met}")

        # Production merge_group budget refusal across distinct over-budget inputs + red witnesses
        p60, m60 = make_plan_for(by_weight[:60])
        self.assertGreater(m60["modeled_crit_s"], 1320.0)
        p_disjoint5, m_d5 = make_plan_for(by_weight[20:180])
        self.assertGreater(m_d5["modeled_crit_s"], 1320.0)
        p16, _ = make_plan_for(by_weight[:16])
        with self._with_env({"GITHUB_EVENT_NAME": "merge_group"}):
            with self.assertRaises(pr_gate.PolicyRefusalError):
                pr_gate.check_merge_group_budget(REPO_ROOT, p60)
            with self.assertRaises(pr_gate.PolicyRefusalError):
                pr_gate.check_merge_group_budget(REPO_ROOT, p_disjoint5)
            with self.assertRaises(pr_gate.PolicyRefusalError):
                pr_gate.check_merge_group_budget(REPO_ROOT, p16, overhead_s=400.0)

        # Red witness 1: unchunked Slack edge monolith exceeds 1320s
        unchunked_u = [{"id": "changed:tests/fm-slack-watch-edge.test.sh", "script": "tests/fm-slack-watch-edge.test.sh", "cases": [], "est_s": weights[pr_gate.SLACK_EDGE_SCRIPT], "portable_linux": True, "portable_macos": True}]
        unchunked_p = {"flags": {"has_shell_or_py": True}, "changed_units": unchunked_u, "linux_shards": [{"lane_id": "1of1", "units": [unchunked_u[0]["id"]]}], "macos_shards": [{"lane_id": "1of1", "units": [unchunked_u[0]["id"]]}], "required_lanes": []}
        self.assertGreater(pr_gate.model_plan_critical_path(unchunked_p, overhead_s=265.0)["modeled_crit_s"], 1320.0)

        # Red witness 4: dropped heavy suite at <= 1320s caught by completeness check
        dropped_p = json.loads(json.dumps(p16))
        dropped_id = dropped_p["changed_units"][0]["id"]
        dropped_script = dropped_p["changed_units"][0]["script"]
        dropped_p["changed_units"] = [u for u in dropped_p["changed_units"] if u["script"] != dropped_script]
        for s in dropped_p["linux_shards"] + dropped_p["macos_shards"]:
            s["units"] = [uid for uid in s["units"] if uid != dropped_id]
        ok_drop, msg_drop = pr_gate.verify_plan_completeness(dropped_p, by_weight[:16], repo=REPO_ROOT)
        self.assertFalse(ok_drop)
        self.assertIn("MISSING_REQUIRED_TEST_SUITE", msg_drop)

    def test_m6_after_merge_oracle_and_custody(self):
        main_hist = [
            {"sha": "B_0", "pre_cutover": True},
            {"sha": "M_1", "merged_at": "2026-12-11T10:00:03Z", "pre_cutover": False},
        ]

        def exp_tests(files):
            return ["tests/fm-dod-lib.test.sh"] if any(f == "bin/fm-dod-lib.sh" for f in files) else []

        def base_pr(num: int, head_sha: str, enq: str, term: str, patch: str = "", merged: str = None, is_code: bool = True):
            return {
                "pr": num,
                "is_code_pr": is_code,
                "episodes": [
                    {
                        "enqueued_at": enq,
                        "terminal_at": term,
                        "ep_head_sha": head_sha,
                        "patch_id": patch or f"p-{num}",
                        "checks_requested": True,
                        "merged_at": merged,
                        "merged_commit_sha": head_sha if merged else None,
                    }
                ],
            }

        def base_run(rid: int, branch: str, created: str, t_form_c: str, t_req: str, t_end: str, plan_base: str, commits: list, changed_files=None, lanes=None, plan_units=None, prs=None, **kw):
            row = {
                "id": rid,
                "head_branch": branch,
                "pull_requests": prs or [],
                "created_at": created,
                "commit_committer_at": t_form_c,
                "suite_created_at": created,
                "t_req_at": t_req,
                "plan_base_sha": plan_base,
                "commits": commits,
                "delta_commits": [c["sha"] for c in commits],
                "changed_files": changed_files if changed_files is not None else ["docs/a.md"],
                "lanes": lanes if lanes is not None else {"changed-linux": "skipped", "changed-macos": "skipped"},
                "plan_changed_units": plan_units if plan_units is not None else [],
                "jobs": [{"completed_at": t_end}],
                "conclusion": "success",
            }
            row.update(kw)
            return row

        # Valid 10-PR green cohort including (a1) overlapping #801+#802, (a2) post-formation M_1,
        # (d) docs #804 + >300-file executed #805d, and (f) pre-request dequeue #803b (excluded, not counted in 10)
        cohort_ok = [
            {"pr": 8032, "is_code_pr": True, "episodes": [{"enqueued_at": "2026-12-11T09:58:00Z", "removed_at": "2026-12-11T09:58:10Z", "checks_requested": False, "removal_proven_pre_request": True}]},
            base_pr(801, "C_801", "2026-12-11T10:00:00Z", "2026-12-11T10:00:12Z", merged="2026-12-11T10:00:03Z"),
            base_pr(802, "C_802", "2026-12-11T10:00:01Z", "2026-12-11T10:00:20Z"),
            base_pr(804, "C_804", "2026-12-11T10:01:00Z", "2026-12-11T10:02:00Z", is_code=False),
            base_pr(8054, "C_805D", "2026-12-11T10:02:00Z", "2026-12-11T10:03:00Z"),
        ] + [
            base_pr(900 + i, f"C_90{i}", f"2026-12-11T10:0{3 + i}:00Z", f"2026-12-11T10:0{3 + i}:50Z", is_code=False)
            for i in range(6)
        ]
        files_305 = [f"docs/d{i:03d}.md" for i in range(1, 305)] + ["bin/fm-dod-lib.sh"]
        runs_ok = [
            base_run(10, "gh-readonly-queue/main/pr-802-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:18:00Z", "B_0", [{"sha": "C_801", "subject": "feat (#801)"}, {"sha": "C_802", "subject": "feat (#802)"}], prs=[801, 802]),
            base_run(11, "gh-readonly-queue/main/pr-804-1", "2026-12-11T10:01:05Z", "2026-12-11T10:01:05Z", "2026-12-11T10:01:05Z", "2026-12-11T10:05:00Z", "M_1", [{"sha": "C_804", "subject": "docs (#804)"}], prs=[804]),
            base_run(12, "gh-readonly-queue/main/pr-8054-1", "2026-12-11T10:02:05Z", "2026-12-11T10:02:05Z", "2026-12-11T10:02:05Z", "2026-12-11T10:19:00Z", "M_1", [{"sha": "C_805D", "subject": "big (#8054)"}], changed_files=files_305, lanes={"changed-linux": "success", "changed-macos": "success"}, plan_units=[{"script": "tests/fm-dod-lib.test.sh"}], plan_linux_shards=[{"lane_id": "1of1"}], plan_macos_shards=[{"lane_id": "1of1"}], prs=[8054]),
        ] + [
            base_run(20 + i, f"gh-readonly-queue/main/pr-{900 + i}-1", f"2026-12-11T10:0{3 + i}:05Z", f"2026-12-11T10:0{3 + i}:05Z", f"2026-12-11T10:0{3 + i}:05Z", f"2026-12-11T10:0{3 + i}:55Z", "M_1", [{"sha": f"C_90{i}", "subject": f"d (#{900 + i})"}], prs=[900 + i])
            for i in range(6)
        ]
        res_ok = pr_gate.evaluate_merge_group_cohort(cohort_ok, runs_ok, main_hist, expected_tests_fn=exp_tests)
        self.assertEqual(res_ok["verdict"], "Passed")
        self.assertEqual(len(res_ok["qualifying_prs"]), 10)
        self.assertEqual(len(res_ok["excluded_episodes"]), 1)

        # (a2) Doctored post-formation plan_base_sha = M_1 fails
        runs_bad_base = json.loads(json.dumps(runs_ok))
        runs_bad_base[0]["plan_base_sha"] = "M_1"
        self.assertEqual(pr_gate.evaluate_merge_group_cohort(cohort_ok, runs_bad_base, main_hist, expected_tests_fn=exp_tests)["verdict"], "Failed")

        # (a2) 1s tie rule: base in {B_strict, b_tie} -> Unverified; bogus base -> Failed
        tie_hist = [
            {"sha": "B_0", "pre_cutover": True},
            {"sha": "B_TIE", "merged_at": "2026-12-11T10:00:01Z", "pre_cutover": False},
            {"sha": "M_1", "merged_at": "2026-12-11T10:00:30Z", "pre_cutover": False},
        ]
        runs_tie_ok = json.loads(json.dumps(runs_ok))
        runs_tie_ok[0]["plan_base_sha"] = "B_0"
        self.assertEqual(pr_gate.evaluate_merge_group_cohort(cohort_ok, runs_tie_ok, tie_hist, expected_tests_fn=exp_tests)["verdict"], "Unverified")
        runs_tie_bad = json.loads(json.dumps(runs_ok))
        runs_tie_bad[0]["plan_base_sha"] = "BOGUS"
        self.assertEqual(pr_gate.evaluate_merge_group_cohort(cohort_ok, runs_tie_bad, tie_hist, expected_tests_fn=exp_tests)["verdict"], "Failed")

        # (b) same-head PR #810/#811, (c) #808/#809/#807/#806/#803, (c2) split-commit, (d) >300-file skipped #805c, (e) missing t_req vs >1320
        neg_cases = [
            ("same-head-811", [base_pr(810, "H_810", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z"), base_pr(811, "H_810", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z")], [base_run(31, "gh-readonly-queue/main/pr-810-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "H_810", "subject": "feat (#810)"}], prs=[810])], "Failed"),
            ("identical-patch-809", [base_pr(808, "H_808", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z", patch="SAME"), base_pr(809, "H_809", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z", patch="SAME")], [base_run(32, "gh-readonly-queue/main/pr-808-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "H_808", "patch_id": "SAME", "subject": "fix (#808)"}], prs=[808])], "Failed"),
            ("split-commit-c2", [base_pr(809, "H_809", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z", patch="SAME")], [base_run(33, "gh-readonly-queue/main/pr-812-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "H_808", "patch_id": "SAME", "subject": "fix (#808)"}, {"sha": "C_DOC", "patch_id": "DOC", "subject": "note (#809)"}], prs=[808, 809])], "Failed"),
            ("wrong-episode-807", [base_pr(807, "H_807", "2026-12-11T10:05:00Z", "2026-12-11T10:06:00Z")], [base_run(34, "gh-readonly-queue/main/pr-807-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:01:00Z", "B_0", [{"sha": "H_807", "subject": "old (#807)"}], prs=[807])], "Failed"),
            ("unrelated-806", [base_pr(806, "H_806", "2026-12-11T10:00:00Z", "2026-12-11T10:01:00Z")], [base_run(341, "gh-readonly-queue/main/pr-999-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:01:00Z", "B_0", [{"sha": "H_999", "subject": "other (#999)"}], prs=[999])], "Failed"),
            ("zero-run-803", [base_pr(803, "H_803", "2026-12-11T10:00:00Z", "2026-12-11T10:01:00Z", merged="2026-12-11T10:00:50Z")], [], "Failed"),
            ("code-skip-805", [base_pr(805, "H_805", "2026-12-11T10:00:00Z", "2026-12-11T10:01:00Z")], [base_run(342, "gh-readonly-queue/main/pr-805-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "H_805", "subject": "c (#805)"}], changed_files=["bin/fm-dod-lib.sh"], lanes={"changed-linux": "skipped", "changed-macos": "skipped"}, plan_units=[{"script": "tests/fm-dod-lib.test.sh"}], prs=[805])], "Failed"),
            ("doctored-empty-805b", [base_pr(8052, "H_805B", "2026-12-11T10:00:00Z", "2026-12-11T10:01:00Z")], [base_run(343, "gh-readonly-queue/main/pr-8052-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "H_805B", "subject": "c (#8052)"}], changed_files=["bin/fm-dod-lib.sh"], lanes={"changed-linux": "skipped", "changed-macos": "skipped"}, plan_units=[], prs=[8052])], "Failed"),
            ("skip-305-805c", [base_pr(8053, "C_805C", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z")], [base_run(35, "gh-readonly-queue/main/pr-8053-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "C_805C", "subject": "big (#8053)"}], changed_files=files_305, lanes={"changed-linux": "skipped", "changed-macos": "skipped"}, plan_units=[], prs=[8053])], "Failed"),
            ("missing-delta-provenance", [base_pr(819, "C_819", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z")], [base_run(351, "gh-readonly-queue/main/pr-819-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "C_819", "subject": "feat (#819)"}], delta_commits=None, prs=[819])], "Failed"),
            ("out-of-delta-commit", [base_pr(820, "C_820", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z")], [base_run(352, "gh-readonly-queue/main/pr-820-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "C_820", "subject": "feat (#820)"}], delta_commits=["C_OTHER"], prs=[820])], "Failed"),
            ("skipped-with-linux-shard", [base_pr(821, "C_821", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z")], [base_run(353, "gh-readonly-queue/main/pr-821-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "C_821", "subject": "docs (#821)"}], changed_files=["docs/a.md"], lanes={"changed-linux": "skipped", "changed-macos": "skipped"}, plan_units=[], plan_linux_shards=[{"lane_id": "1of1"}], prs=[821])], "Failed"),
            ("skipped-with-macos-shard", [base_pr(822, "C_822", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z")], [base_run(354, "gh-readonly-queue/main/pr-822-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "C_822", "subject": "docs (#822)"}], changed_files=["docs/a.md"], lanes={"changed-linux": "skipped", "changed-macos": "skipped"}, plan_units=[], plan_macos_shards=[{"lane_id": "1of1"}], prs=[822])], "Failed"),
            ("fewer-than-10", cohort_ok[:3], runs_ok[:2], "Unverified"),
            ("obs-over-1320", [base_pr(815, "C_815", "2026-12-11T10:00:00Z", "2026-12-11T10:05:00Z")], [base_run(36, "gh-readonly-queue/main/pr-815-1", "2026-12-11T10:03:00Z", "2026-12-11T10:03:00Z", None, "2026-12-11T10:25:05Z", "B_0", [{"sha": "C_815", "subject": "slow (#815)"}], prs=[815])], "Failed"),
            ("missing-treq-lag-unverified", [base_pr(816, "C_816", "2026-12-11T10:00:00Z", "2026-12-11T10:05:00Z")], [base_run(37, "gh-readonly-queue/main/pr-816-1", "2026-12-11T10:03:00Z", "2026-12-11T10:00:00Z", None, "2026-12-11T10:23:00Z", "B_0", [{"sha": "C_816", "subject": "lag (#816)"}], prs=[816])], "Unverified"),
            ("indeterminate-removal", [{"pr": 817, "is_code_pr": True, "episodes": [{"enqueued_at": "2026-12-11T10:00:00Z", "removed_at": "2026-12-11T10:01:00Z", "checks_requested": False, "removal_proven_pre_request": False}]}], [], "Unverified"),
            ("truncated-diff", [base_pr(818, "C_818", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z")], [base_run(38, "gh-readonly-queue/main/pr-818-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": "C_818", "subject": "trunc (#818)"}], diff_truncated=True, prs=[818])], "Unverified"),
            ("zero-code-prs", [base_pr(950 + i, f"C_D{i}", "2026-12-11T10:00:00Z", "2026-12-11T10:00:20Z", is_code=False) for i in range(10)], [base_run(40 + i, f"gh-readonly-queue/main/pr-{950 + i}-1", "2026-12-11T10:00:05Z", "2026-12-11T10:00:01Z", "2026-12-11T10:00:01Z", "2026-12-11T10:05:00Z", "B_0", [{"sha": f"C_D{i}", "subject": f"d (#{950 + i})"}], prs=[950 + i]) for i in range(10)], "Unverified"),
        ]
        for label, prs, runs, want in neg_cases:
            got = pr_gate.evaluate_merge_group_cohort(prs, runs, main_hist, expected_tests_fn=exp_tests)
            self.assertEqual(got["verdict"], want, f"{label}: {got}")

    def test_sensor_k_cc4_meta_test(self):
        cc4_path = REPO_ROOT / "ci/contracts/cc4_merge_evidence.py"
        if not (cc4_path.is_file() and (REPO_ROOT / ".github/workflows/pr-gate.yml").is_file()):
            return
        spec = importlib.util.spec_from_file_location("cc4_merge_evidence", cc4_path)
        cc4_mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(cc4_mod)
        cc4_mod.check_workflow_yaml_if_present(REPO_ROOT)
        with tempfile.TemporaryDirectory() as td:
            broken_repo = Path(td)
            (broken_repo / ".github/workflows").mkdir(parents=True)
            wf_txt = (REPO_ROOT / ".github/workflows/pr-gate.yml").read_text(encoding="utf-8")
            for before, after, reason in (
                ("  pull_request:\n", "  pull_request:\n    branches: [main]\n", "all bases"),
                (", edited]", "]", "edited"),
                ("    if: always()\n    steps:", "    if: always() && false\n    steps:", "unconditional"),
            ):
                with self.subTest(reason=reason):
                    (broken_repo / ".github/workflows/pr-gate.yml").write_text(
                        wf_txt.replace(before, after), encoding="utf-8"
                    )
                    output = io.StringIO()
                    with contextlib.redirect_stderr(output), contextlib.redirect_stdout(output), self.assertRaises(SystemExit):
                        cc4_mod.check_workflow_yaml_if_present(broken_repo)
                    self.assertIn(reason, output.getvalue())
            broken_txt, count = re.subn(r"\n  merge_group:\n    types: \[checks_requested\]", "", wf_txt, count=1)
            self.assertEqual(count, 1)
            (broken_repo / ".github/workflows/pr-gate.yml").write_text(broken_txt, encoding="utf-8")
            with self.assertRaises(SystemExit) as ctx:
                cc4_mod.check_workflow_yaml_if_present(broken_repo)
            self.assertNotEqual(ctx.exception.code, 0)

    def test_sensor_l_workflow_sh_meta_test(self):
        wf_sh = REPO_ROOT / "tests/fm-ci-workflow.test.sh"
        wf_yml = REPO_ROOT / ".github/workflows/pr-gate.yml"
        if not (wf_sh.is_file() and wf_yml.is_file()):
            return
        ok_proc = subprocess.run(
            ["bash", str(wf_sh), "test_pr_gate_workflow_contracts"],
            cwd=str(REPO_ROOT),
            capture_output=True,
            text=True,
            check=False,
        )
        self.assertEqual(ok_proc.returncode, 0, ok_proc.stdout + ok_proc.stderr)
        with tempfile.TemporaryDirectory() as td:
            broken_wf = Path(td) / "pr-gate-broken.yml"
            for before, after, reason in (
                ("  pull_request:\n", "  pull_request:\n    branches: [main]\n", "all bases"),
                (", edited]", "]", "edited"),
            ):
                broken_wf.write_text(wf_yml.read_text(encoding="utf-8").replace(before, after), encoding="utf-8")
                bad = subprocess.run(
                    ["bash", str(wf_sh), "test_pr_gate_workflow_contracts"], cwd=str(REPO_ROOT),
                    env={**os.environ, "FM_PR_GATE_WORKFLOW": str(broken_wf)}, capture_output=True, text=True,
                )
                self.assertNotEqual(bad.returncode, 0)
                self.assertIn(reason, bad.stdout + bad.stderr)
            broken_txt, count = re.subn(
                r"\n  merge_group:\n    types: \[checks_requested\]",
                "",
                wf_yml.read_text(encoding="utf-8"),
                count=1,
            )
            self.assertEqual(count, 1)
            broken_wf.write_text(broken_txt, encoding="utf-8")
            bad_proc = subprocess.run(
                ["bash", str(wf_sh), "test_pr_gate_workflow_contracts"],
                cwd=str(REPO_ROOT),
                env={**os.environ, "FM_PR_GATE_WORKFLOW": str(broken_wf)},
                capture_output=True,
                text=True,
                check=False,
            )
            self.assertNotEqual(bad_proc.returncode, 0, bad_proc.stdout + bad_proc.stderr)


if __name__ == "__main__":
    unittest.main()
