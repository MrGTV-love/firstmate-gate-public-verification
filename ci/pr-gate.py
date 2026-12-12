#!/usr/bin/env python3
"""Clean-sheet PR Gate orchestrator for firstmate (stdlib-only Python 3.9+).

Subcommands:
  plan       Compute deterministic fm-ci-plan.v1 JSON from git diff and weight hints.
  run        Execute a gate lane (local, plan-policy, contracts, contracts-linux,
             contracts-macos, changed) and emit fm-ci-verdict.v1 JSON.
  aggregate  Fail-closed aggregation over plan.json, verdict-*.json artifacts,
             --needs-json, and independently verified workflow-producer provenance.
  build-provenance-manifest
             Build a per-lane producer provenance manifest from GitHub Actions
             run and artifacts API JSON, deriving run_attempt strictly from each
             API artifact name suffix `-a<N>`.
"""

from __future__ import annotations

import argparse
import concurrent.futures
import datetime
import hashlib
import json
import math
import os
import platform
import re
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

EXIT_PASS = 0
EXIT_USAGE = 2
EXIT_PRODUCT_DEFECT = 10
EXIT_POLICY_REFUSAL = 20
EXIT_CI_OUTAGE = 30

CLASS_TO_EXIT = {
    "PASS": EXIT_PASS,
    "CI_OUTAGE": EXIT_CI_OUTAGE,
    "POLICY_REFUSAL": EXIT_POLICY_REFUSAL,
    "PRODUCT_DEFECT": EXIT_PRODUCT_DEFECT,
}

CLASS_PRECEDENCE = {
    "PASS": 0,
    "CI_OUTAGE": 1,
    "POLICY_REFUSAL": 2,
    "PRODUCT_DEFECT": 3,
}

MAX_LINUX_SHARDS = 8
MAX_MACOS_SHARDS = 8
# GitHub's account macOS pool runs ~4-5 concurrent jobs across all PRs; cap
# concurrent pull_request runs at 2 macOS shards (each runs --jobs 3 internally,
# 4 fixed + 8 Linux + 2 macOS <= 14 <= 16 PR jobs) while serialized merge_group
# keeps MAX_MACOS_SHARDS=8.
PR_MAX_MACOS_SHARDS = 2
LINUX_TARGET_WORKER_S = 420.0
# weight-hints.tsv stores Linux durations; macOS Bash 3.2 runners execute ~2.3x slower.
MACOS_TARGET_WORKER_S = 180.0
MAX_SHELLCHECK_CALLERS = 8
MERGE_GROUP_BUDGET_S = 1320.0
DEFAULT_WORKFLOW_OVERHEAD_S = 265.0
SLACK_EDGE_SCRIPT = "tests/fm-slack-watch-edge.test.sh"
MIN_CHUNKED_WEIGHT_S = 45.0

# Empirically measured X1..X49 durations (ms) on tests/fm-slack-watch-edge.test.sh.
SLACK_EDGE_CASE_MS: Dict[str, int] = {
    "X1": 49525, "X2": 9710, "X3": 3863, "X4": 72899, "X5": 18101,
    "X6": 24015, "X7": 16442, "X8": 7883, "X9": 6291, "X10": 28833,
    "X11": 8944, "X12": 9074, "X13": 35553, "X14": 17721, "X15": 10600,
    "X16": 89, "X17": 27421, "X18": 25456, "X19": 41143, "X20": 30001,
    "X21": 13425, "X22": 32980, "X23": 43303, "X24": 9520, "X25": 65454,
    "X26": 45946, "X27": 8036, "X28": 26645, "X29": 17508, "X30": 13471,
    "X31": 9970, "X32": 2461, "X33": 10158, "X34": 13359, "X35": 13906,
    "X36": 20216, "X37": 25806, "X38": 18918, "X39": 18879, "X40": 19346,
    "X41": 76016, "X42": 77584, "X43": 12036, "X44": 30671, "X45": 7605,
    "X46": 26825, "X47": 29938, "X48": 37881, "X49": 30071,
}


class PolicyRefusalError(Exception):
    """Fail-closed policy refusal mapping to EXIT_POLICY_REFUSAL (20)."""


def is_merge_group_event() -> bool:
    return os.environ.get("GITHUB_EVENT_NAME", "").strip() == "merge_group"


def current_event_name() -> str:
    return os.environ.get("GITHUB_EVENT_NAME", "").strip()


def is_pull_request_event() -> bool:
    return current_event_name() == "pull_request"


def _coalesce_text(*values: Any) -> str:
    for value in values:
        if isinstance(value, str) and value.strip():
            return value.strip()
    return ""


def _strict_int(value: Any) -> Optional[int]:
    if _is_strict_int(value):
        return value
    if isinstance(value, str) and re.fullmatch(r"[0-9]+", value.strip()):
        return int(value.strip())
    return None

# Subprocess / security-boundary companion suites that must run alongside critical
# entrypoints (closes CC1/CC4 multi-hop escapes without widening to the full suite).
CRITICAL_COMPANION_TESTS: Dict[str, Tuple[str, ...]] = {
    "bin/fm-guard-readiness.py": (
        "tests/fm-pr-merge-checks.test.sh",
        "tests/fm-pr-merge-forges.test.sh",
        "tests/fm-pr-close-items.test.sh",
    ),
    "bin/fm-pr-merge.sh": (
        "tests/fm-pr-merge-checks.test.sh",
        "tests/fm-pr-merge-forges.test.sh",
        "tests/fm-pr-close-items.test.sh",
    ),
    "bin/fm-pr-auto-review.py": (
        "tests/fm-pr-merge-checks.test.sh",
        "tests/fm-pr-merge-forges.test.sh",
    ),
    "bin/fm-spawn.sh": (
        "tests/fm-spawn-claude-api-key-guard.test.sh",
    ),
}

ALWAYS_REQUIRED_LANES: Tuple[str, ...] = (
    "plan-policy",
    "contracts-linux",
    "contracts-macos",
)

TIMEOUT_STATIC_S = 300
TIMEOUT_CONTRACT_S = 240

WEIGHT_LANE_ORDER = (
    "portable-serial",
    "real-herdr",
    "portable-parallel",
    "portable-family-parallel",
)

LIVE_ONLY_EXACT = frozenset(
    {
        "tests/fm-backend-cmux-smoke.test.sh",
        "tests/fm-backend-zellij-smoke.test.sh",
        "tests/fm-afk-inject-herdr-e2e.test.sh",
        "tests/fm-afk-launch.test.sh",
        "tests/fm-afk-pi-herdr-return-e2e.test.sh",
        "tests/fm-backend-autodetect-smoke.test.sh",
        "tests/fm-control-herdr-smoke.test.sh",
        "tests/fm-control-relaunch-real-treehouse.test.sh",
        "tests/fm-spawn-acquisition-real-treehouse.test.sh",
        "tests/fm-spawn-real-treehouse.test.sh",
        "tests/fm-teardown-pool-real-treehouse.test.sh",
        "tests/fm-teardown-real-treehouse.test.sh",
        "tests/fm-no-mistakes-required.test.sh",
    }
)

# Native Pi adapter test runs on any capable host where the adapter package is
# installed; on hosted GitHub Actions runners without that package it is
# excluded rather than false-failing as a CI_OUTAGE.
CI_ADAPTER_REQUIRED_TESTS = frozenset({"tests/fm-pi-codex-native.test.sh"})

# Platform-specific tests whose own top-of-file guard unconditionally skips on
# other operating systems (routing them strictly to their target OS preserves
# fail_on_skip on every executed unit without losing coverage).
MACOS_ONLY_TESTS = frozenset({"tests/fm-write-confinement.test.sh"})
WINDOWS_ONLY_TESTS = frozenset({"tests/fm-pi-windows-shell-invocation.test.sh"})

META_SUITES = frozenset(
    {
        "tests/fm-test-run.test.sh",
        "tests/fm-lint.test.sh",
        "tests/fm-lint-report.test.sh",
        "tests/fm-ci-workflow.test.sh",
    }
)

CLAUDE_MD_EXPECTED = (
    "<!-- Points Claude at AGENTS.md via import; edit AGENTS.md, not this file. -->\n"
    "@AGENTS.md\n"
)

SHELLCHECK_SOURCE_RE = re.compile(
    r"^\s*#\s*shellcheck\b[^\n]*\bsource=([^\s#]+)", re.MULTILINE
)
TEST_FUNC_RE = re.compile(r"^(?:function\s+)?(test_[A-Za-z0-9_]+)\s*\(\)", re.MULTILINE)
HEX40_RE = re.compile(r"^[0-9a-f]{40}$")


def utc_now_iso() -> str:
    return datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def worst_class(classes: Sequence[str]) -> str:
    best = "PASS"
    best_rank = 0
    for cls in classes:
        rank = CLASS_PRECEDENCE.get(cls, 1)
        if rank > best_rank:
            best = cls
            best_rank = rank
    return best


def run_git(repo: Path, args: Sequence[str]) -> Tuple[int, str, str]:
    try:
        proc = subprocess.run(
            ["git", "-C", str(repo), *args],
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=30,
        )
        return proc.returncode, proc.stdout, proc.stderr
    except (OSError, subprocess.TimeoutExpired) as exc:
        return 127, "", str(exc)


def validate_expected_head(head_commit: str) -> str:
    raw_head = os.environ.get("FM_CI_EXPECTED_HEAD")
    if is_merge_group_event():
        if raw_head is None or not raw_head.strip() or raw_head != raw_head.strip():
            raise PolicyRefusalError("merge_group requires non-empty FM_CI_EXPECTED_HEAD")
        if raw_head != head_commit:
            raise PolicyRefusalError(
                f"merge_group FM_CI_EXPECTED_HEAD ({raw_head}) != HEAD ({head_commit})"
            )
        return raw_head
    if is_pull_request_event():
        if raw_head is None or not raw_head.strip():
            return ""
        if raw_head != raw_head.strip() or not HEX40_RE.match(raw_head):
            raise PolicyRefusalError(
                f"pull_request FM_CI_EXPECTED_HEAD must be an exact 40-hex PR head SHA, got {raw_head!r}"
            )
        return raw_head
    if raw_head is not None and raw_head.strip():
        return raw_head.strip()
    return ""


def verify_base_ancestry(repo: Path, base_sha: str, head_commit: str = "HEAD") -> str:
    mrc, mout, merr = run_git(repo, ["merge-base", base_sha, head_commit])
    if mrc == 127:
        raise RuntimeError(f"git merge-base execution failed: {merr.strip()}")
    merge_base = mout.strip()
    if mrc != 0 or not merge_base:
        raise PolicyRefusalError(
            f"base commit {base_sha} shares no common ancestor with {head_commit}: {merr.strip()}"
        )
    if merge_base != base_sha:
        raise PolicyRefusalError(
            f"divergent base commit {base_sha}: merge-base with {head_commit} is {merge_base}"
        )
    return merge_base


def resolve_git_identity(repo: Path, base_ref: Optional[str]) -> Dict[str, str]:
    merge_group = is_merge_group_event()
    pull_request = is_pull_request_event()
    rc, out, err = run_git(repo, ["rev-parse", "HEAD"])
    if rc != 0:
        raise RuntimeError(f"failed to resolve HEAD: {err.strip()}")
    head_commit = out.strip()

    rc, out, err = run_git(repo, ["rev-parse", "HEAD^{tree}"])
    if rc != 0:
        raise RuntimeError(f"failed to resolve HEAD^{{tree}}: {err.strip()}")
    tested_tree = out.strip()

    rc, out, err = run_git(repo, ["rev-list", "--parents", "-n", "1", "HEAD"])
    if rc != 0:
        raise RuntimeError(f"failed to inspect HEAD parents: {err.strip()}")
    parts = out.strip().split()
    parents = parts[1:] if len(parts) > 1 else []

    env_head = validate_expected_head(head_commit)
    if len(parents) >= 2:
        is_merge_commit = "true"
        default_base = parents[0]
        pr_head_sha = env_head or parents[1]
    else:
        is_merge_commit = "false"
        default_base = head_commit
        if not merge_group:
            for candidate in ("origin/main", "main", "HEAD^1"):
                crc, cout, _ = run_git(repo, ["rev-parse", "--verify", f"{candidate}^{{commit}}"])
                if crc == 0 and cout.strip():
                    default_base = cout.strip()
                    break
        pr_head_sha = env_head or head_commit

    if merge_group:
        if base_ref is None or not base_ref.strip() or base_ref != base_ref.strip():
            raise ValueError("merge_group requires an explicit non-empty --base commit")
        brc, bout, berr = run_git(repo, ["rev-parse", "--verify", f"{base_ref}^{{commit}}"])
        if brc == 127:
            raise RuntimeError(f"git rev-parse execution failed: {berr.strip()}")
        if brc != 0 or not bout.strip():
            raise ValueError(f"cannot resolve --base ref '{base_ref}': {berr.strip()}")
        base_sha = bout.strip()
    elif base_ref is not None and base_ref.strip():
        base_ref_stripped = base_ref.strip()
        if pull_request and env_head and base_ref_stripped in ("HEAD^1", "HEAD~1", "HEAD^", "HEAD"):
            raise PolicyRefusalError(
                "pull_request verification requires pull_request.base.sha, not a relative or guessed base"
            )
        brc, bout, berr = run_git(repo, ["rev-parse", "--verify", f"{base_ref_stripped}^{{commit}}"])
        if brc == 127:
            raise RuntimeError(f"git rev-parse execution failed: {berr.strip()}")
        if brc != 0 or not bout.strip():
            raise ValueError(f"cannot resolve --base ref '{base_ref_stripped}': {berr.strip()}")
        base_sha = bout.strip()
    elif base_ref is not None:
        raise ValueError("--base cannot be empty or whitespace")
    elif pull_request:
        raise ValueError(
            "pull_request requires an explicit non-empty --base commit from pull_request.base.sha"
        )
    else:
        base_sha = default_base

    merge_base = verify_base_ancestry(repo, base_sha, head_commit)

    if pull_request and env_head:
        if not HEX40_RE.match(base_sha):
            raise PolicyRefusalError(
                f"pull_request base must be an exact 40-hex SHA, got {base_sha!r}"
            )
        if is_merge_commit != "true" or len(parents) != 2:
            raise PolicyRefusalError(
                "pull_request verification requires the synthetic merge commit (exactly two parents)"
            )
        if parents[0] != base_sha:
            raise PolicyRefusalError(
                f"pull_request merge parent 1 ({parents[0]}) != pull_request.base.sha ({base_sha})"
            )
        if parents[1] != env_head:
            raise PolicyRefusalError(
                f"pull_request merge parent 2 ({parents[1]}) != pull_request.head.sha ({env_head})"
            )
        if base_sha == env_head:
            raise PolicyRefusalError("pull_request base and head must differ")
        pr_head_sha = env_head

    return {
        "head_commit": head_commit,
        "pr_head_sha": pr_head_sha,
        "tested_tree": tested_tree,
        "base_sha": base_sha,
        "merge_base": merge_base,
        "is_merge_commit": is_merge_commit,
    }


def list_changed_files(repo: Path, base_sha: str, include_worktree: bool) -> List[str]:
    changed = set()
    rc, out, _ = run_git(repo, ["diff", "--name-only", base_sha, "HEAD"])
    if rc == 0:
        for line in out.splitlines():
            line = line.strip()
            if line:
                changed.add(line)

    if include_worktree:
        for git_args in (
            ["diff", "--name-only", "HEAD"],
            ["diff", "--cached", "--name-only"],
            ["ls-files", "--others", "--exclude-standard"],
        ):
            rc, out, _ = run_git(repo, git_args)
            if rc == 0:
                for line in out.splitlines():
                    line = line.strip()
                    if line:
                        changed.add(line)

    return sorted(changed)


def canonical_shell_files(repo: Path) -> List[str]:
    found: List[str] = []
    for rel_dir in ("bin", "bin/backends", "tests", "ci/contracts"):
        d = repo / rel_dir
        if not d.is_dir():
            continue
        for entry in sorted(d.iterdir()):
            if entry.is_file() and entry.name.endswith(".sh"):
                found.append(entry.relative_to(repo).as_posix())
    return sorted(set(found))


def compute_shellcheck_targets(repo: Path, changed_files: Sequence[str]) -> List[str]:
    canonical = canonical_shell_files(repo)
    canonical_set = set(canonical)
    changed_shell = sorted(p for p in changed_files if p in canonical_set)
    if not changed_shell:
        return []

    changed_shell_set = set(changed_shell)
    changed_basenames = {os.path.basename(p) for p in changed_shell}

    callers: List[Tuple[int, str]] = []
    for rel in canonical:
        if rel in changed_shell_set:
            continue
        full = repo / rel
        try:
            text = full.read_text(encoding="utf-8", errors="replace")
            st_size = full.stat().st_size
        except OSError:
            continue
        matched = False
        for m in SHELLCHECK_SOURCE_RE.finditer(text):
            raw = m.group(1).strip().strip("\"'")
            while raw.startswith("./"):
                raw = raw[2:]
            if raw in changed_shell_set or os.path.basename(raw) in changed_basenames:
                matched = True
                break
        if matched:
            callers.append((st_size, rel))

    callers.sort(key=lambda item: (item[0], item[1]))
    selected_callers = [rel for _, rel in callers[:MAX_SHELLCHECK_CALLERS]]
    return sorted(set(changed_shell) | set(selected_callers))


def load_weight_hints(
    repo: Path, prefer_max: bool = False, strict: bool = False
) -> Dict[str, float]:
    hints_path = repo / "tests/manifests/weight-hints.tsv"
    by_script: Dict[str, Dict[str, float]] = {}
    if not hints_path.exists() and not hints_path.is_symlink():
        if strict:
            raise PolicyRefusalError(f"missing weight hints {hints_path}")
        return {}
    try:
        lines = hints_path.read_text(encoding="utf-8", errors="replace").splitlines()
    except OSError as exc:
        if strict:
            raise RuntimeError(f"cannot read weight hints {hints_path}: {exc}") from exc
        return {}
    for idx, line in enumerate(lines, 1):
        s = line.strip()
        if not s or s.startswith("#"):
            continue
        cols = s.split("\t")
        if len(cols) < 3 or not cols[2].strip().isdigit():
            if strict:
                raise PolicyRefusalError(
                    f"malformed weight hint row at {hints_path}:{idx}: {line!r}"
                )
            continue
        lane, script, dur_raw = cols[0].strip(), cols[1].strip(), cols[2].strip()
        by_script.setdefault(script, {})[lane] = int(dur_raw) / 1000.0

    if strict and not by_script:
        raise PolicyRefusalError(f"empty or unusable weight hints in {hints_path}")

    resolved: Dict[str, float] = {}
    for script, lane_map in by_script.items():
        if prefer_max and lane_map:
            resolved[script] = max(lane_map.values())
            continue
        val: Optional[float] = None
        for pref in WEIGHT_LANE_ORDER:
            if pref in lane_map:
                val = lane_map[pref]
                break
        if val is None and lane_map:
            val = next(iter(lane_map.values()))
        if val is not None:
            resolved[script] = val
    return resolved


def is_live_only_test(rel_path: str) -> bool:
    if rel_path in LIVE_ONLY_EXACT:
        return True
    name = os.path.basename(rel_path)
    if name.endswith("-live-e2e.test.sh") or name.endswith("-live.test.sh"):
        return True
    if "-herdr-" in name:
        return True
    return False


def discover_all_non_live_tests(repo: Path) -> List[str]:
    tests_dir = repo / "tests"
    if not tests_dir.is_dir():
        return []
    out: List[str] = []
    for entry in sorted(tests_dir.iterdir()):
        if entry.is_file() and entry.name.endswith(".test.sh"):
            rel = entry.relative_to(repo).as_posix()
            if not is_live_only_test(rel):
                out.append(rel)
    return out


def select_changed_tests(
    repo: Path, changed_files: Sequence[str], weights: Dict[str, float]
) -> List[str]:
    """Select bounded 1-hop changed-behavior tests per solution.md §3.2 B.3 & §4.4.

    For changed ``bin/`` scripts, prefers the direct same-stem test (and
    ``-lib`` stripped stem) and otherwise falls back to at most 3 smallest
    non-meta test references. Full transitive closure on shared libraries such
    as ``bin/fm-wake-lib.sh`` explodes to 448-526 tests and breaks the PR gate
    latency budget; multi-hop regressions are bounded by rolling ``main`` runs
    and U5's <= 10% escape-rate pilot.
    """
    selected = set()
    all_tests: Optional[List[str]] = None

    for rel in changed_files:
        if rel in (".github/workflows/pr-gate.yml", "ci/pr-gate.py"):
            canary = "tests/fm-ci-rerun.test.sh"
            if (repo / canary).is_file() and not is_live_only_test(canary):
                selected.add(canary)
            continue

        if rel.startswith("tests/") and rel.endswith(".test.sh"):
            if (repo / rel).is_file() and not is_live_only_test(rel):
                selected.add(rel)
            splits = "tests/fm-test-run-splits.test.sh"
            if (repo / splits).is_file() and not is_live_only_test(splits):
                selected.add(splits)
            continue

        if rel.startswith("tests/manifests/"):
            splits = "tests/fm-test-run-splits.test.sh"
            if (repo / splits).is_file() and not is_live_only_test(splits):
                selected.add(splits)
            continue

        if rel.startswith("bin/"):
            for comp in CRITICAL_COMPANION_TESTS.get(rel, ()):
                if (repo / comp).is_file() and not is_live_only_test(comp):
                    selected.add(comp)
            base = os.path.basename(rel)
            stem = base.rsplit(".", 1)[0] if "." in base else base
            direct_candidates = [f"tests/{stem}.test.sh"]
            if stem.endswith("-lib"):
                direct_candidates.append(f"tests/{stem[:-4]}.test.sh")
            matched_direct = False
            for cand in direct_candidates:
                if (repo / cand).is_file() and not is_live_only_test(cand):
                    selected.add(cand)
                    matched_direct = True
            if not matched_direct:
                if all_tests is None:
                    all_tests = discover_all_non_live_tests(repo)
                refs: List[Tuple[float, str]] = []
                for test_rel in all_tests:
                    if test_rel in META_SUITES:
                        continue
                    try:
                        txt = (repo / test_rel).read_text(encoding="utf-8", errors="replace")
                    except OSError:
                        continue
                    if base in txt:
                        refs.append((weights.get(test_rel, 15.0), test_rel))
                refs.sort(key=lambda item: (item[0], item[1]))
                for _, test_rel in refs[:3]:
                    selected.add(test_rel)
            continue

        if (
            rel.startswith(".pi/extensions/")
            or rel.startswith(".omp/extensions/")
            or rel.startswith("extensions/")
        ):
            cand = "tests/fm-pi-primary-types.test.sh"
            if (repo / cand).is_file() and not is_live_only_test(cand):
                selected.add(cand)
            continue

        if rel.startswith("tests/") and (rel.endswith(".sh") or rel.endswith(".py")):
            base = os.path.basename(rel)
            stem = base.rsplit(".", 1)[0]
            for suffix in ("-helpers", "-fixture"):
                if stem.endswith(suffix):
                    stem = stem[: -len(suffix)]
                    break
            cand = f"tests/{stem}.test.sh"
            if (repo / cand).is_file() and not is_live_only_test(cand):
                selected.add(cand)
            splits = "tests/fm-test-run-splits.test.sh"
            if (repo / splits).is_file() and not is_live_only_test(splits):
                selected.add(splits)

    return sorted(selected)


CASE_TAG_RE = re.compile(r"^\s*#\s*(X\d+)\s*:", re.MULTILINE)


def _calibrated_func_weights(text: str, cases: Sequence[str], script_est_s: float) -> Optional[Dict[str, float]]:
    if not SLACK_EDGE_CASE_MS or not cases:
        return None
    matches = list(TEST_FUNC_RE.finditer(text))
    if not matches:
        return None
    raw_by_func: Dict[str, float] = {}
    for idx, match in enumerate(matches):
        fname = match.group(1)
        if fname not in cases:
            continue
        start = match.end()
        end = matches[idx + 1].start() if idx + 1 < len(matches) else len(text)
        tags = CASE_TAG_RE.findall(text[start:end])
        if tags:
            raw_by_func[fname] = sum(SLACK_EDGE_CASE_MS.get(tag, 0) for tag in tags) / 1000.0
    total_raw = sum(raw_by_func.values())
    if total_raw <= 0.0 or len(raw_by_func) != len(cases):
        return None
    scale = script_est_s / total_raw
    return {fn: max(1.0, round(val * scale, 2)) for fn, val in raw_by_func.items()}


def build_changed_units(
    repo: Path, test_scripts: Sequence[str], weights: Dict[str, float], strict: bool = False
) -> List[Dict[str, Any]]:
    units: List[Dict[str, Any]] = []
    for script in test_scripts:
        est_s = round(weights.get(script, 15.0), 2)
        portable_linux = script not in MACOS_ONLY_TESTS and script not in WINDOWS_ONLY_TESTS
        portable_macos = script not in WINDOWS_ONLY_TESTS
        portable_windows = script not in MACOS_ONLY_TESTS
        full = repo / script
        chunked = False
        if est_s > MIN_CHUNKED_WEIGHT_S and full.is_file():
            try:
                text = full.read_text(encoding="utf-8", errors="replace")
            except OSError:
                text = ""
            if "fm_test_run_cases" in text:
                cases = TEST_FUNC_RE.findall(text)
                if len(cases) >= 4:
                    chunks = min(len(cases), max(2, min(8, math.ceil(est_s / 45.0))))
                    func_weights = (
                        _calibrated_func_weights(text, cases, est_s)
                        if script == SLACK_EDGE_SCRIPT
                        else None
                    )
                    if func_weights:
                        buckets: List[List[str]] = [[] for _ in range(chunks)]
                        bucket_loads = [0.0 for _ in range(chunks)]
                        for case_name in sorted(cases, key=lambda c: (-func_weights[c], c)):
                            bi = min(range(chunks), key=lambda i: (bucket_loads[i], i))
                            buckets[bi].append(case_name)
                            bucket_loads[bi] += func_weights[case_name]
                        bucket_ests = [round(max(15.0, load), 2) for load in bucket_loads]
                    else:
                        buckets = [[] for _ in range(chunks)]
                        for idx, case_name in enumerate(cases):
                            buckets[idx % chunks].append(case_name)
                        per_est = round(max(15.0, est_s / chunks), 2)
                        bucket_ests = [per_est] * chunks
                    for idx, bucket in enumerate(buckets, start=1):
                        units.append(
                            {
                                "id": f"changed:{script}#part{idx}of{chunks}",
                                "script": script,
                                "cases": bucket,
                                "est_s": bucket_ests[idx - 1],
                                "portable_linux": portable_linux,
                                "portable_macos": portable_macos,
                                "portable_windows": portable_windows,
                            }
                        )
                    chunked = True
        if strict and script == SLACK_EDGE_SCRIPT and not chunked:
            if script not in weights or float(weights[script]) <= MIN_CHUNKED_WEIGHT_S:
                raise PolicyRefusalError(
                    f"missing or understated calibrated weight hint for required chunked suite {script}"
                )
            raise PolicyRefusalError(f"failed to chunk required calibrated suite {script}")
        if not chunked:
            units.append(
                {
                    "id": f"changed:{script}",
                    "script": script,
                    "cases": [],
                    "est_s": est_s,
                    "portable_linux": portable_linux,
                    "portable_macos": portable_macos,
                    "portable_windows": portable_windows,
                }
            )
    return units


def filter_units_for_host(
    units: Sequence[Dict[str, Any]], sys_name: str
) -> List[Dict[str, Any]]:
    norm = sys_name.lower()
    if norm == "darwin":
        return [u for u in units if u.get("portable_macos", True)]
    if norm.startswith("win") or norm.startswith("cygwin") or norm.startswith("msys"):
        return [u for u in units if u.get("portable_windows", True)]
    return [u for u in units if u.get("portable_linux", True)]


def lpt_pack_shards(
    units: Sequence[Dict[str, Any]], max_shards: int, target_worker_s: float
) -> List[Dict[str, Any]]:
    if not units:
        return []
    total_s = sum(float(u["est_s"]) for u in units)
    k = max(1, min(max_shards, len(units), math.ceil(total_s / target_worker_s)))
    buckets: List[List[Dict[str, Any]]] = [[] for _ in range(k)]
    loads: List[float] = [0.0 for _ in range(k)]

    ordered = sorted(units, key=lambda u: (-float(u["est_s"]), u["id"]))
    for unit in ordered:
        min_idx = min(range(k), key=lambda i: (loads[i], i))
        buckets[min_idx].append(unit)
        loads[min_idx] += float(unit["est_s"])

    shards: List[Dict[str, Any]] = []
    for idx, bucket in enumerate(buckets, start=1):
        shards.append(
            {
                "shard": idx,
                "total": k,
                "lane_id": f"{idx}of{k}",
                "est_s": round(loads[idx - 1], 2),
                "units": [u["id"] for u in bucket],
            }
        )
    return shards


def compute_flags(changed_files: Sequence[str]) -> Dict[str, bool]:
    bin_prefixes = (
        "bin/",
        "docs/guards/",
        ".claude/",
        ".codex/",
        ".cursor/",
        ".grok/",
        ".pi/",
        ".opencode/",
        ".omp/",
    )
    return {
        "touches_bin_or_guards": any(p.startswith(bin_prefixes) for p in changed_files),
        "touches_tests": any(
            p.startswith("tests/") and p.endswith(".test.sh") for p in changed_files
        ),
        "touches_docs": any(
            p.endswith((".md", ".mdx", ".rst", ".txt"))
            or p.startswith(("docs/", ".agents/skills/", "skills/"))
            for p in changed_files
        ),
        "touches_workflows": any(
            p.startswith(".github/workflows/") for p in changed_files
        ),
        "has_shell_or_py": any(
            p.endswith((".sh", ".py")) or p == ".github/workflows/pr-gate.yml"
            for p in changed_files
        ),
    }


def _shard_worker_wall(units: Sequence[Dict[str, Any]], jobs: int, unit_weights: Dict[str, float]) -> float:
    if not units:
        return 0.0
    bins = [0.0] * min(max(1, jobs), len(units))
    for unit in sorted(units, key=lambda u: (-unit_weights[u["id"]], u["id"])):
        bi = min(range(len(bins)), key=lambda i: (bins[i], i))
        bins[bi] += unit_weights[unit["id"]]
    return max(bins) if bins else 0.0


def _resolve_workflow_overhead_s(overhead_s: Optional[float] = None) -> float:
    if overhead_s is not None:
        return float(overhead_s)
    raw = os.environ.get("FM_CI_WORKFLOW_OVERHEAD_S", "").strip()
    if not raw:
        return DEFAULT_WORKFLOW_OVERHEAD_S
    try:
        val = float(raw)
    except ValueError as exc:
        raise ValueError(f"invalid FM_CI_WORKFLOW_OVERHEAD_S={raw!r}") from exc
    if not math.isfinite(val) or val < 0:
        raise ValueError(f"invalid FM_CI_WORKFLOW_OVERHEAD_S={raw!r}")
    return val


def model_plan_critical_path(
    plan: Dict[str, Any],
    repo: Optional[Path] = None,
    case_weights: Optional[Dict[str, float]] = None,
    overhead_s: Optional[float] = None,
) -> Dict[str, Any]:
    oh = _resolve_workflow_overhead_s(overhead_s)
    changed_units = plan.get("changed_units", [])
    by_id: Dict[str, Dict[str, Any]] = {u["id"]: u for u in changed_units}
    func_weights: Optional[Dict[str, float]] = None
    slack_floor_s = round(sum(SLACK_EDGE_CASE_MS.values()) / 1000.0, 2) if SLACK_EDGE_CASE_MS else 1113.33
    if repo is not None and (repo / SLACK_EDGE_SCRIPT).is_file() and SLACK_EDGE_CASE_MS:
        edge_units = [u for u in changed_units if u.get("script") == SLACK_EDGE_SCRIPT and u.get("cases")]
        if edge_units:
            try:
                txt = (repo / SLACK_EDGE_SCRIPT).read_text(encoding="utf-8", errors="replace")
                all_txt_cases = TEST_FUNC_RE.findall(txt)
                script_est = sum(float(u.get("est_s", 0.0)) for u in edge_units)
                func_weights = _calibrated_func_weights(txt, all_txt_cases, max(script_est, slack_floor_s))
            except OSError:
                func_weights = None

    unit_weights: Dict[str, float] = {}
    for uid, u in by_id.items():
        est = float(u.get("est_s", 15.0))
        cases = u.get("cases", [])
        if case_weights and cases and any(c in case_weights for c in cases):
            est = sum(float(case_weights.get(c, 0.0)) for c in cases)
        elif func_weights and u.get("script") == SLACK_EDGE_SCRIPT and cases:
            if all(c in func_weights for c in cases):
                est = max(est, sum(func_weights[c] for c in cases))
        elif u.get("script") == SLACK_EDGE_SCRIPT and not cases:
            est = max(est, slack_floor_s)
        unit_weights[uid] = round(est, 2)

    linux_wall_s = 0.0
    for shard in plan.get("linux_shards", []):
        s_units = [by_id[uid] for uid in shard.get("units", []) if uid in by_id]
        linux_wall_s = max(linux_wall_s, _shard_worker_wall(s_units, 4, unit_weights))

    macos_wall_s = 0.0
    for shard in plan.get("macos_shards", []):
        s_units = [by_id[uid] for uid in shard.get("units", []) if uid in by_id]
        macos_wall_s = max(macos_wall_s, _shard_worker_wall(s_units, 3, unit_weights))

    max_unit_s = max(unit_weights.values(), default=0.0)
    modeled_crit_s = round(oh + max(linux_wall_s, macos_wall_s), 2)
    return {
        "overhead_s": round(oh, 2),
        "linux_wall_s": round(linux_wall_s, 2),
        "macos_wall_s": round(macos_wall_s, 2),
        "max_unit_s": round(max_unit_s, 2),
        "modeled_crit_s": modeled_crit_s,
    }


def check_merge_group_budget(
    repo: Path,
    plan: Dict[str, Any],
    case_weights: Optional[Dict[str, float]] = None,
    overhead_s: Optional[float] = None,
) -> Dict[str, Any]:
    metrics = model_plan_critical_path(plan, repo=repo, case_weights=case_weights, overhead_s=overhead_s)
    if is_merge_group_event() and metrics["modeled_crit_s"] > MERGE_GROUP_BUDGET_S:
        raise PolicyRefusalError(
            f"merge_group modeled critical path {metrics['modeled_crit_s']:.2f}s exceeds "
            f"{MERGE_GROUP_BUDGET_S:.0f}s turnaround budget "
            f"(linux_wall={metrics['linux_wall_s']:.2f}s, macos_wall={metrics['macos_wall_s']:.2f}s, "
            f"overhead={metrics['overhead_s']:.2f}s)"
        )
    return metrics


def build_plan(
    repo: Path, base_ref: Optional[str], include_worktree: bool
) -> Dict[str, Any]:
    merge_group = is_merge_group_event()
    git_id = resolve_git_identity(repo, base_ref)
    changed_files = list_changed_files(repo, git_id["merge_base"], include_worktree)
    flags = compute_flags(changed_files)
    shellcheck_targets = compute_shellcheck_targets(repo, changed_files)
    weights = load_weight_hints(repo, strict=merge_group)
    selected_tests = select_changed_tests(repo, changed_files, weights)
    changed_units = build_changed_units(repo, selected_tests, weights, strict=merge_group)

    linux_units = [u for u in changed_units if u.get("portable_linux", True)]
    linux_shards = lpt_pack_shards(
        linux_units, MAX_LINUX_SHARDS, LINUX_TARGET_WORKER_S
    )
    if flags["has_shell_or_py"]:
        macos_units = [u for u in changed_units if u.get("portable_macos", True)]
        macos_cap = MAX_MACOS_SHARDS if merge_group else PR_MAX_MACOS_SHARDS
        macos_shards = lpt_pack_shards(
            macos_units, macos_cap, MACOS_TARGET_WORKER_S
        )
    else:
        macos_shards = []

    required_lanes = list(ALWAYS_REQUIRED_LANES)
    required_lanes.extend(f"changed-linux-{s['lane_id']}" for s in linux_shards)
    required_lanes.extend(f"changed-macos-{s['lane_id']}" for s in macos_shards)

    plan = {
        "schema": "fm-ci-plan.v1",
        "generated_at": utc_now_iso(),
        "git": git_id,
        "changed_files": changed_files,
        "shellcheck_targets": shellcheck_targets,
        "flags": flags,
        "changed_units": changed_units,
        "linux_shards": linux_shards,
        "macos_shards": macos_shards,
        "required_lanes": required_lanes,
    }
    check_merge_group_budget(repo, plan)
    return plan


def make_check(
    check_id: str,
    contract: str,
    verdict_class: str,
    duration_ms: int,
    command: str,
    message: str,
    remediation: str = "",
    output_tail: str = "",
) -> Dict[str, Any]:
    return {
        "id": check_id,
        "contract": contract,
        "class": verdict_class,
        "exit_code": CLASS_TO_EXIT[verdict_class],
        "duration_ms": duration_ms,
        "command": command,
        "message": message,
        "remediation": remediation,
        "output_tail": output_tail[-2000:] if output_tail else "",
    }


def run_subprocess_check(
    check_id: str,
    contract: str,
    cmd: Sequence[str],
    cwd: Path,
    default_fail_class: str,
    timeout_s: int,
    fail_on_skip: bool = True,
    remediation: str = "",
    env: Optional[Dict[str, str]] = None,
) -> Dict[str, Any]:
    t0 = time.monotonic()
    cmd_str = " ".join(cmd)
    try:
        proc = subprocess.run(
            list(cmd),
            cwd=str(cwd),
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=timeout_s,
            env=env,
        )
    except subprocess.TimeoutExpired as exc:
        dur = int((time.monotonic() - t0) * 1000)
        raw = ""
        if exc.stdout:
            raw = exc.stdout if isinstance(exc.stdout, str) else exc.stdout.decode("utf-8", "replace")
        return make_check(
            check_id,
            contract,
            "CI_OUTAGE",
            dur,
            cmd_str,
            f"timed out after {timeout_s}s",
            remediation or "Retry or investigate runner stall",
            raw,
        )
    except OSError as exc:
        dur = int((time.monotonic() - t0) * 1000)
        return make_check(
            check_id,
            contract,
            "CI_OUTAGE",
            dur,
            cmd_str,
            f"failed to execute command: {exc}",
            remediation or "Ensure required executable is installed",
            str(exc),
        )

    dur = int((time.monotonic() - t0) * 1000)
    out = proc.stdout or ""
    if proc.returncode == 0:
        if fail_on_skip:
            for line in out.splitlines():
                if line.lstrip().startswith("skip:"):
                    return make_check(
                        check_id,
                        contract,
                        "CI_OUTAGE",
                        dur,
                        cmd_str,
                        f"required check skipped: {line.strip()}",
                        remediation or "Ensure runner prerequisites are available so required check executes",
                        out,
                    )
        return make_check(check_id, contract, "PASS", dur, cmd_str, "ok")

    if proc.returncode == EXIT_CI_OUTAGE:
        cls = "CI_OUTAGE"
    elif proc.returncode == EXIT_POLICY_REFUSAL:
        cls = "POLICY_REFUSAL"
    elif proc.returncode == EXIT_PRODUCT_DEFECT:
        cls = "PRODUCT_DEFECT"
    else:
        cls = default_fail_class

    return make_check(
        check_id,
        contract,
        cls,
        dur,
        cmd_str,
        f"exited with code {proc.returncode}",
        remediation,
        out,
    )


def resolve_pinned_tool(
    repo: Path, tool_id: str, fallback_version: str
) -> Tuple[Optional[str], str, Optional[str]]:
    """Resolve pinned tool version and binary via bin/fm-tool.sh or PATH.

    Returns (binary_path, expected_version, error_message).
    """
    expected_version = fallback_version
    fm_tool = repo / "bin/fm-tool.sh"
    if fm_tool.is_file():
        vproc = subprocess.run(
            ["bash", str(fm_tool), "version", tool_id],
            cwd=str(repo),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=15,
        )
        if vproc.returncode == 0 and vproc.stdout.strip():
            expected_version = vproc.stdout.strip()

        pproc = subprocess.run(
            ["bash", str(fm_tool), "path", tool_id],
            cwd=str(repo),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            timeout=60,
        )
        if pproc.returncode == 0 and pproc.stdout.strip():
            cand = pproc.stdout.strip().splitlines()[-1].strip()
            if os.path.isfile(cand) and os.access(cand, os.X_OK):
                return cand, expected_version, None

    on_path = shutil.which(tool_id)
    if not on_path:
        return None, expected_version, f"{tool_id} {expected_version} not found via bin/fm-tool.sh or PATH"

    probe_flag = "-version" if tool_id == "actionlint" else "--version"
    try:
        cproc = subprocess.run(
            [on_path, probe_flag],
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            text=True,
            timeout=15,
        )
        out = cproc.stdout or ""
    except (OSError, subprocess.TimeoutExpired) as exc:
        return None, expected_version, f"failed to probe {tool_id} at {on_path}: {exc}"

    if expected_version not in out:
        return (
            None,
            expected_version,
            f"{tool_id} version mismatch at {on_path}: expected {expected_version}, got {out.strip()}",
        )
    return on_path, expected_version, None


def check_repo_invariants(repo: Path) -> Dict[str, Any]:
    t0 = time.monotonic()
    errors: List[str] = []

    claude_md = repo / "CLAUDE.md"
    if claude_md.is_symlink() or not claude_md.is_file():
        errors.append("CLAUDE.md must be a regular file (not a symlink)")
    else:
        try:
            content = claude_md.read_text(encoding="utf-8")
            if content != CLAUDE_MD_EXPECTED:
                errors.append("CLAUDE.md content does not match required @AGENTS.md stub")
        except OSError as exc:
            errors.append(f"failed reading CLAUDE.md: {exc}")

    claude_skills = repo / ".claude/skills"
    if not claude_skills.is_symlink():
        errors.append(".claude/skills must be a symlink to ../.agents/skills")
    else:
        target = os.readlink(claude_skills)
        if target != "../.agents/skills":
            errors.append(f".claude/skills symlink target is '{target}', expected '../.agents/skills'")

    rc, out, err = run_git(
        repo, ["ls-files", "--", "data", "state", "config", "projects", ".no-mistakes"]
    )
    dur = int((time.monotonic() - t0) * 1000)
    if rc != 0:
        return make_check(
            "policy:repo-invariants",
            "CC4",
            "CI_OUTAGE",
            dur,
            "git ls-files -- data state config projects .no-mistakes",
            f"git ls-files failed: {err.strip()}",
            "Check git installation and repository state",
            err,
        )
    tracked_private = [line.strip() for line in out.splitlines() if line.strip()]
    if tracked_private:
        errors.append(
            f"private directories must not contain tracked files: {', '.join(tracked_private[:5])}"
        )

    if errors:
        return make_check(
            "policy:repo-invariants",
            "CC4",
            "POLICY_REFUSAL",
            dur,
            "repo-invariants",
            "; ".join(errors),
            "Restore CLAUDE.md, .claude/skills symlink, and untrack private paths",
            "\n".join(errors),
        )
    return make_check("policy:repo-invariants", "CC4", "PASS", dur, "repo-invariants", "ok")


def check_workflow_actionlint(repo: Path) -> Dict[str, Any]:
    t0 = time.monotonic()
    helper = repo / "bin/fm-lint-workflows.sh"
    if not helper.is_file():
        return make_check(
            "static:workflow-actionlint",
            "CC4",
            "CI_OUTAGE",
            int((time.monotonic() - t0) * 1000),
            "bash bin/fm-lint-workflows.sh",
            "missing helper bin/fm-lint-workflows.sh",
        )
    bin_path, expected_ver, err = resolve_pinned_tool(repo, "actionlint", "1.7.12")
    if not bin_path:
        return make_check(
            "static:workflow-actionlint",
            "CC4",
            "CI_OUTAGE",
            int((time.monotonic() - t0) * 1000),
            "bash bin/fm-lint-workflows.sh",
            err or f"actionlint {expected_ver} unavailable",
            "Install pinned actionlint via bin/fm-tool.sh path actionlint",
            err or "",
        )
    return run_subprocess_check(
        "static:workflow-actionlint",
        "CC4",
        ["bash", str(helper)],
        repo,
        "PRODUCT_DEFECT",
        timeout_s=60,
        fail_on_skip=True,
        remediation="Fix reported workflow YAML syntax or actionlint findings",
    )


REQUIRED_FAST_GUARD_DEPS = (
    "bin/fm-pr-guards.sh",
    "bin/fm-doc-audience-check.sh",
    "bin/fm-guard-lint.sh",
    "bin/fm-guard-refcheck.sh",
    "bin/fm-defaults-lint.py",
    "bin/fm-correct-lint.py",
    "bin/fm-sweep-config-lint.py",
    "bin/fm-test-size-guard.sh",
    "bin/fm-test-run.sh",
    "tests/fm-test-run-splits.test.sh",
)


def run_plan_policy_checks(repo: Path, plan: Dict[str, Any]) -> List[Dict[str, Any]]:
    checks: List[Dict[str, Any]] = []
    checks.append(check_repo_invariants(repo))
    checks.append(check_workflow_actionlint(repo))

    flags = plan.get("flags", {})
    changed_files = plan.get("changed_files", [])
    merge_base = plan.get("git", {}).get("merge_base", "HEAD")

    fg_helper = repo / "bin/fm-fast-guards.sh"
    if not fg_helper.is_file():
        checks.append(
            make_check(
                "policy:fast-guards",
                "CC4",
                "CI_OUTAGE",
                0,
                "bin/fm-fast-guards.sh",
                "missing helper bin/fm-fast-guards.sh",
                "Restore executable bin/fm-fast-guards.sh so fast CI guards execute",
            )
        )
    else:
        missing_or_nonexec: List[str] = []
        if (fg_helper.stat().st_mode & 0o111) == 0 or not os.access(fg_helper, os.X_OK):
            missing_or_nonexec.append("bin/fm-fast-guards.sh (non-executable)")
        for dep in REQUIRED_FAST_GUARD_DEPS:
            dep_path = repo / dep
            if not dep_path.is_file():
                missing_or_nonexec.append(f"{dep} (missing)")
            elif (dep_path.stat().st_mode & 0o111) == 0 or not os.access(dep_path, os.X_OK):
                missing_or_nonexec.append(f"{dep} (non-executable)")
        if missing_or_nonexec:
            detail = ", ".join(missing_or_nonexec)
            checks.append(
                make_check(
                    "policy:fast-guards",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "bin/fm-fast-guards.sh --ci",
                    f"missing or non-executable required guard dependencies: {detail}",
                    "Restore all executable fast-guard dependencies required by plan-policy",
                    detail,
                )
            )
        else:
            checks.append(
                run_subprocess_check(
                    "policy:fast-guards",
                    "CC4",
                    ["bash", str(fg_helper), "--root", str(repo), "--base", merge_base, "--ci"],
                    repo,
                    "POLICY_REFUSAL",
                    timeout_s=180,
                    fail_on_skip=True,
                    remediation="Fix fast-guards, partition, coverage, defaults, correct, sweep, or guard-lint failures",
                )
            )

    pg_test = repo / "ci/tests/test_pr_gate.py"
    if not pg_test.is_file():
        checks.append(
            make_check(
                "policy:pr-gate-self-tests",
                "CC4",
                "CI_OUTAGE",
                0,
                "ci/tests/test_pr_gate.py",
                "missing unit suite ci/tests/test_pr_gate.py",
                "Restore ci/tests/test_pr_gate.py so PR Gate self-tests run",
            )
        )
    else:
        checks.append(
            run_subprocess_check(
                "policy:pr-gate-self-tests",
                "CC4",
                [
                    sys.executable,
                    "-m",
                    "unittest",
                    "discover",
                    "-s",
                    "ci/tests",
                    "-p",
                    "test_pr_gate*.py",
                ],
                repo,
                "PRODUCT_DEFECT",
                timeout_s=120,
                fail_on_skip=True,
                remediation="Fix failing unit tests in ci/tests/test_pr_gate*.py",
            )
        )

    if flags.get("touches_tests"):
        existing_changed_tests = [
            p
            for p in changed_files
            if p.startswith("tests/") and p.endswith(".test.sh") and (repo / p).is_file()
        ]
        if existing_changed_tests:
            helper_path = repo / "bin/fm-test-fixed-waits.py"
            if not helper_path.is_file():
                checks.append(
                    make_check(
                        "policy:fixed-waits",
                        "CC4",
                        "CI_OUTAGE",
                        0,
                        "bin/fm-test-fixed-waits.py",
                        "missing helper bin/fm-test-fixed-waits.py",
                    )
                )
            else:
                checks.append(
                    run_subprocess_check(
                        "policy:fixed-waits",
                        "CC4",
                        [sys.executable, str(helper_path), "check", *existing_changed_tests],
                        repo,
                        "PRODUCT_DEFECT",
                        timeout_s=60,
                        fail_on_skip=True,
                    )
                )

    if flags.get("touches_bin_or_guards"):
        dur_helper = repo / "bin/fm-duration.py"
        if not dur_helper.is_file():
            checks.append(
                make_check(
                    "policy:duration-literals",
                    "CC4",
                    "CI_OUTAGE",
                    0,
                    "bin/fm-duration.py",
                    "missing helper bin/fm-duration.py",
                )
            )
        else:
            checks.append(
                run_subprocess_check(
                    "policy:duration-literals",
                    "CC4",
                    [sys.executable, str(dur_helper), "check-literals", "--base", merge_base],
                    repo,
                    "POLICY_REFUSAL",
                    timeout_s=60,
                    fail_on_skip=True,
                )
            )

    return checks


def check_bash_syntax_sweep(repo: Path) -> Dict[str, Any]:
    t0 = time.monotonic()
    bash_bin = "/bin/bash" if os.path.isfile("/bin/bash") else (shutil.which("bash") or "bash")
    is_darwin = platform.system() == "Darwin"

    if is_darwin:
        try:
            vproc = subprocess.run(
                [bash_bin, "-c", 'printf "%s" "$BASH_VERSION"'],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=10,
            )
            bver = (vproc.stdout or "").strip()
        except (OSError, subprocess.TimeoutExpired) as exc:
            return make_check(
                "static:bash-syntax-sweep",
                "CC1",
                "CI_OUTAGE",
                int((time.monotonic() - t0) * 1000),
                f"{bash_bin} -n",
                f"failed to query /bin/bash version: {exc}",
            )
        if not bver.startswith("3.2."):
            return make_check(
                "static:bash-syntax-sweep",
                "CC1",
                "CI_OUTAGE",
                int((time.monotonic() - t0) * 1000),
                f"{bash_bin} -n",
                f"expected stock macOS Bash 3.2.x at {bash_bin}, got '{bver}'",
            )

    scripts = canonical_shell_files(repo)
    failures: List[str] = []
    for rel in scripts:
        try:
            proc = subprocess.run(
                [bash_bin, "-n", str(repo / rel)],
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=15,
            )
            if proc.returncode != 0:
                failures.append(f"{rel}: {(proc.stdout or '').strip()}")
        except (OSError, subprocess.TimeoutExpired) as exc:
            return make_check(
                "static:bash-syntax-sweep",
                "CC1",
                "CI_OUTAGE",
                int((time.monotonic() - t0) * 1000),
                f"{bash_bin} -n",
                f"bash -n execution error on {rel}: {exc}",
            )

    dur = int((time.monotonic() - t0) * 1000)
    if failures:
        return make_check(
            "static:bash-syntax-sweep",
            "CC1",
            "PRODUCT_DEFECT",
            dur,
            f"{bash_bin} -n ({len(scripts)} scripts)",
            f"{len(failures)} shell syntax error(s)",
            "Fix bash syntax errors (must be compatible with stock macOS Bash 3.2)",
            "\n".join(failures),
        )
    return make_check(
        "static:bash-syntax-sweep",
        "CC1",
        "PASS",
        dur,
        f"{bash_bin} -n ({len(scripts)} scripts)",
        f"ok ({len(scripts)} scripts)",
    )


def check_scoped_shellcheck(repo: Path, plan: Dict[str, Any], jobs: int) -> Dict[str, Any]:
    t0 = time.monotonic()
    targets = [p for p in plan.get("shellcheck_targets", []) if (repo / p).is_file()]
    if not targets:
        return make_check(
            "static:scoped-shellcheck",
            "CC1",
            "PASS",
            int((time.monotonic() - t0) * 1000),
            "shellcheck (0 targets)",
            "ok (no shell targets changed)",
        )

    is_darwin = platform.system() == "Darwin"
    sc_bin, expected_ver, err = resolve_pinned_tool(repo, "shellcheck", "0.12.0")
    if not sc_bin:
        if is_darwin and err and "not found" in err:
            return make_check(
                "static:scoped-shellcheck",
                "CC1",
                "PASS",
                int((time.monotonic() - t0) * 1000),
                "shellcheck (darwin optional)",
                "ok (shellcheck not installed on Darwin)",
            )
        return make_check(
            "static:scoped-shellcheck",
            "CC1",
            "CI_OUTAGE",
            int((time.monotonic() - t0) * 1000),
            "shellcheck",
            err or f"shellcheck {expected_ver} unavailable",
            "Install pinned shellcheck via bin/fm-tool.sh path shellcheck",
            err or "",
        )

    def _run_one(rel: str) -> Tuple[str, str, str]:
        try:
            proc = subprocess.run(
                [
                    sc_bin,
                    "--norc",
                    "--external-sources",
                    "--extended-analysis=local",
                    "--",
                    rel,
                ],
                cwd=str(repo),
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                text=True,
                timeout=TIMEOUT_STATIC_S,
            )
            if proc.returncode == 0:
                return rel, "PASS", ""
            return rel, "PRODUCT_DEFECT", proc.stdout or f"shellcheck exited {proc.returncode}"
        except subprocess.TimeoutExpired:
            return rel, "CI_OUTAGE", f"{rel}: shellcheck timed out after {TIMEOUT_STATIC_S}s"
        except OSError as exc:
            return rel, "CI_OUTAGE", f"{rel}: shellcheck execution error: {exc}"

    sc_workers = 1 if is_darwin else max(1, jobs)
    defects: List[str] = []
    outages: List[str] = []
    with concurrent.futures.ThreadPoolExecutor(max_workers=sc_workers) as pool:
        for rel, status, output in pool.map(_run_one, targets):
            if status == "PRODUCT_DEFECT":
                defects.append(output.strip())
            elif status == "CI_OUTAGE":
                outages.append(output.strip())

    dur = int((time.monotonic() - t0) * 1000)
    if defects:
        combined = "\n".join(defects + outages)
        return make_check(
            "static:scoped-shellcheck",
            "CC1",
            "PRODUCT_DEFECT",
            dur,
            f"shellcheck ({len(targets)} target(s))",
            f"shellcheck failed on {len(defects)} target(s)",
            "Fix ShellCheck findings in changed scripts or sourced helpers",
            combined,
        )
    if outages:
        return make_check(
            "static:scoped-shellcheck",
            "CC1",
            "CI_OUTAGE",
            dur,
            f"shellcheck ({len(targets)} target(s))",
            f"shellcheck outage on {len(outages)} target(s)",
            "Retry or inspect runner timeout",
            "\n".join(outages),
        )
    return make_check(
        "static:scoped-shellcheck",
        "CC1",
        "PASS",
        dur,
        f"shellcheck ({len(targets)} target(s))",
        f"ok ({len(targets)} target(s))",
    )


def run_contracts_lane(repo: Path, plan: Dict[str, Any], jobs: int) -> List[Dict[str, Any]]:
    bash_bin = "/bin/bash" if os.path.isfile("/bin/bash") else (shutil.which("bash") or "bash")
    checks: List[Dict[str, Any]] = [
        check_bash_syntax_sweep(repo),
        check_scoped_shellcheck(repo, plan, jobs),
    ]

    contract_specs = (
        ("contract:cc1-startup-platform", "CC1", [bash_bin, str(repo / "ci/contracts/cc1_startup_platform.sh")]),
        ("contract:cc2-task-isolation", "CC2", [bash_bin, str(repo / "ci/contracts/cc2_task_isolation.sh")]),
        ("contract:cc3-restart-retry", "CC3", [bash_bin, str(repo / "ci/contracts/cc3_restart_retry.sh")]),
        ("contract:cc4-merge-evidence", "CC4", [sys.executable, str(repo / "ci/contracts/cc4_merge_evidence.py"), "--repo", str(repo)]),
    )

    def _run_contract(spec: Tuple[str, str, List[str]]) -> Dict[str, Any]:
        cid, cname, cmd = spec
        script_path = Path(cmd[1])
        if not script_path.is_file():
            return make_check(
                cid, cname, "CI_OUTAGE", 0, " ".join(cmd), f"missing contract script {script_path}"
            )
        return run_subprocess_check(
            cid,
            cname,
            cmd,
            repo,
            "PRODUCT_DEFECT",
            timeout_s=TIMEOUT_CONTRACT_S,
            fail_on_skip=True,
            remediation=f"Fix failing {cname} coverage contract",
        )

    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, jobs)) as pool:
        results = list(pool.map(_run_contract, contract_specs))
    checks.extend(results)
    return checks


def run_changed_units(
    repo: Path, units: Sequence[Dict[str, Any]], jobs: int
) -> List[Dict[str, Any]]:
    if not units:
        return []
    bash_bin = "/bin/bash" if os.path.isfile("/bin/bash") else (shutil.which("bash") or "bash")
    default_weights = load_weight_hints(repo, prefer_max=False)
    max_weights = load_weight_hints(repo, prefer_max=True)

    def _run_unit(unit: Dict[str, Any]) -> Dict[str, Any]:
        script = unit["script"]
        cases = unit.get("cases", [])
        est_s = float(unit.get("est_s", 15.0))
        max_script_s = float(max_weights.get(script, est_s))
        if cases:
            base_script_s = max(float(default_weights.get(script, est_s)), 1.0)
            timeout_est_s = max(est_s, max_script_s * (est_s / base_script_s))
        else:
            timeout_est_s = max(est_s, max_script_s)
        timeout_s = max(1080, min(1620, int(timeout_est_s * 2.5)))
        script_path = repo / script
        if not script_path.is_file():
            return make_check(
                unit["id"],
                "CC1",
                "CI_OUTAGE",
                0,
                script,
                f"missing test script {script}",
            )
        unit_env: Optional[Dict[str, str]] = None
        if script in CI_ADAPTER_REQUIRED_TESTS:
            # Match bash `${PI_CODEX_NATIVE_PACKAGE:-$HOME/.pi/agent/packages/pi-codex-native}`
            # so both unset and empty string fall back to the default adapter path, and
            # canonicalize relative overrides to an absolute path so child fixture cwds
            # resolve the exact same adapter directory.
            pkg_dir = Path(
                os.environ.get("PI_CODEX_NATIVE_PACKAGE")
                or str(Path.home() / ".pi/agent/packages/pi-codex-native")
            )
            if not pkg_dir.is_absolute():
                pkg_dir = repo / pkg_dir
            pkg_dir = pkg_dir.resolve()
            if os.environ.get("GITHUB_ACTIONS") == "true" and not (pkg_dir / "index.ts").is_file():
                return make_check(
                    unit["id"],
                    "CC1",
                    "PASS",
                    0,
                    script,
                    f"skipped on GitHub Actions runner without native Pi adapter ({pkg_dir})",
                )
            unit_env = dict(os.environ)
            unit_env["PI_CODEX_NATIVE_PACKAGE"] = str(pkg_dir)
        cmd = [bash_bin, str(script_path), *cases]
        return run_subprocess_check(
            unit["id"],
            "CC1",
            cmd,
            repo,
            "PRODUCT_DEFECT",
            timeout_s=timeout_s,
            fail_on_skip=True,
            remediation=f"Fix failing changed-behavior test {script}",
            env=unit_env,
        )

    with concurrent.futures.ThreadPoolExecutor(max_workers=max(1, jobs)) as pool:
        return list(pool.map(_run_unit, units))


def build_verdict(
    lane: str,
    git_id: Dict[str, str],
    checks: List[Dict[str, Any]],
    duration_ms: int,
    merge_eligible: bool,
    extra: Optional[Dict[str, Any]] = None,
) -> Dict[str, Any]:
    counts = {"PASS": 0, "PRODUCT_DEFECT": 0, "POLICY_REFUSAL": 0, "CI_OUTAGE": 0}
    for chk in checks:
        cls = chk.get("class", "CI_OUTAGE")
        counts[cls] = counts.get(cls, 0) + 1
    top_class = worst_class([c["class"] for c in checks]) if checks else "PASS"
    payload: Dict[str, Any] = {
        "schema": "fm-ci-verdict.v1",
        "generated_at": utc_now_iso(),
        "os": platform.system(),
        "lane": lane,
        "merge_eligible": merge_eligible,
        "class": top_class,
        "exit_code": CLASS_TO_EXIT[top_class],
        "duration_ms": duration_ms,
        "git": git_id,
        "counts": counts,
        "checks": checks,
    }
    if extra:
        payload.update(extra)
    return payload


def render_markdown_summary(verdict: Dict[str, Any]) -> str:
    lines = [
        f"## PR Gate — `{verdict['lane']}`: **{verdict['class']}** (exit `{verdict['exit_code']}`)",
        f"- Head: `{verdict['git'].get('pr_head_sha', '')}` | Tree: `{verdict['git'].get('tested_tree', '')}` | Merge eligible: `{verdict['merge_eligible']}` | Duration: `{verdict['duration_ms']}ms`",
        "",
        "| Check | Contract | Class | Duration (ms) | Message |",
        "|---|---|---|---:|---|",
    ]
    for chk in verdict.get("checks", []):
        msg = str(chk.get("message", "")).replace("|", "/").replace("\n", " ")
        lines.append(
            f"| `{chk['id']}` | `{chk['contract']}` | `{chk['class']}` | {chk['duration_ms']} | {msg} |"
        )
    failing = [c for c in verdict.get("checks", []) if c.get("class") != "PASS"]
    for chk in failing:
        tail = chk.get("output_tail", "")
        if tail:
            tail_lines = tail.splitlines()[-12:]
            lines.append("")
            lines.append(f"### `{chk['id']}` (`{chk['class']}`)")
            lines.append("```")
            lines.extend(tail_lines)
            lines.append("```")
    return "\n".join(lines) + "\n"


def _write_text(path: Path, text: str, append: bool = False) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    mode = "a" if append else "w"
    with path.open(mode, encoding="utf-8") as fh:
        fh.write(text)


def verify_plan_identity(plan: Dict[str, Any], live_git: Dict[str, str]) -> None:
    plan_git = plan.get("git")
    if not isinstance(plan_git, dict):
        raise PolicyRefusalError("plan artifact missing git identity object")
    for field in ("base_sha", "merge_base", "pr_head_sha", "head_commit", "tested_tree"):
        pval = plan_git.get(field)
        lval = live_git.get(field)
        if not isinstance(pval, str) or not pval or pval != lval:
            raise PolicyRefusalError(
                f"plan git.{field} ({pval!r}) does not match live git.{field} ({lval!r})"
            )


def cmd_plan(args: argparse.Namespace) -> int:
    repo = Path(args.repo).resolve()
    try:
        plan = build_plan(repo, args.base, args.include_worktree)
    except ValueError as exc:
        print(f"usage error: {exc}", file=sys.stderr)
        return EXIT_USAGE
    except PolicyRefusalError as exc:
        print(f"policy refusal: {exc}", file=sys.stderr)
        return EXIT_POLICY_REFUSAL
    except RuntimeError as exc:
        print(f"ci outage: {exc}", file=sys.stderr)
        return EXIT_CI_OUTAGE

    encoded = json.dumps(plan, indent=2, sort_keys=False) + "\n"
    if args.out:
        _write_text(Path(args.out), encoded)
    else:
        sys.stdout.write(encoded)

    if args.github_output:
        def _compact_shards(shards: List[Dict[str, Any]]) -> str:
            if not shards:
                return ""
            return json.dumps(
                {
                    "include": [
                        {
                            "shard": s["shard"],
                            "total": s["total"],
                            "lane_id": s["lane_id"],
                        }
                        for s in shards
                    ]
                },
                separators=(",", ":"),
            )

        gh_lines = [
            f"tested_tree={plan['git']['tested_tree']}",
            f"base_sha={plan['git']['base_sha']}",
            f"head_commit={plan['git']['head_commit']}",
            f"pr_head_sha={plan['git']['pr_head_sha']}",
            f"linux_shards={_compact_shards(plan['linux_shards'])}",
            f"macos_shards={_compact_shards(plan['macos_shards'])}",
        ]
        _write_text(Path(args.github_output), "\n".join(gh_lines) + "\n", append=True)
    return EXIT_PASS


def cmd_run(args: argparse.Namespace) -> int:
    t0 = time.monotonic()
    repo = Path(args.repo).resolve()
    jobs = args.jobs if args.jobs and args.jobs > 0 else min(4, max(1, os.cpu_count() or 2))

    if args.lane == "changed" and not args.shard:
        print("usage error: --shard KofN is required for --lane changed", file=sys.stderr)
        return EXIT_USAGE

    if args.plan:
        try:
            plan = json.loads(Path(args.plan).read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            print(f"ci outage: cannot read --plan {args.plan}: {exc}", file=sys.stderr)
            return EXIT_CI_OUTAGE
        if not isinstance(plan, dict) or plan.get("schema") != "fm-ci-plan.v1":
            print("ci outage: invalid plan schema (expected fm-ci-plan.v1)", file=sys.stderr)
            return EXIT_CI_OUTAGE
        base_for_live = (
            args.base
            if is_merge_group_event()
            else (args.base if args.base is not None else plan.get("git", {}).get("base_sha"))
        )
        try:
            live_git = resolve_git_identity(repo, base_for_live)
            verify_plan_identity(plan, live_git)
        except ValueError as exc:
            print(f"usage error: {exc}", file=sys.stderr)
            return EXIT_USAGE
        except PolicyRefusalError as exc:
            print(f"policy refusal: {exc}", file=sys.stderr)
            return EXIT_POLICY_REFUSAL
        except RuntimeError as exc:
            print(f"ci outage: {exc}", file=sys.stderr)
            return EXIT_CI_OUTAGE
    else:
        try:
            plan = build_plan(repo, args.base, args.include_worktree)
            live_git = plan["git"]
        except ValueError as exc:
            print(f"usage error: {exc}", file=sys.stderr)
            return EXIT_USAGE
        except PolicyRefusalError as exc:
            print(f"policy refusal: {exc}", file=sys.stderr)
            return EXIT_POLICY_REFUSAL
        except RuntimeError as exc:
            print(f"ci outage: {exc}", file=sys.stderr)
            return EXIT_CI_OUTAGE

    is_darwin = platform.system() == "Darwin"
    lane_name = args.lane
    if lane_name == "contracts":
        lane_name = "contracts-macos" if is_darwin else "contracts-linux"
    elif lane_name == "changed":
        lane_name = f"changed-{'macos' if is_darwin else 'linux'}-{args.shard}"

    checks: List[Dict[str, Any]] = []
    if args.lane == "plan-policy":
        checks.extend(run_plan_policy_checks(repo, plan))
    elif args.lane in ("contracts", "contracts-linux", "contracts-macos"):
        checks.extend(run_contracts_lane(repo, plan, jobs))
    elif args.lane == "changed":
        shard_list = plan.get("macos_shards" if is_darwin else "linux_shards", [])
        shard_obj = next((s for s in shard_list if s.get("lane_id") == args.shard), None)
        if shard_obj is None:
            checks.append(
                make_check(
                    f"changed:shard-{args.shard}",
                    "CC1",
                    "CI_OUTAGE",
                    0,
                    f"--shard {args.shard}",
                    f"unrecognized shard lane_id '{args.shard}' in plan",
                )
            )
        else:
            unit_by_id = {u["id"]: u for u in plan.get("changed_units", [])}
            selected_units = [
                unit_by_id[uid] for uid in shard_obj.get("units", []) if uid in unit_by_id
            ]
            checks.extend(run_changed_units(repo, selected_units, jobs))
    elif args.lane == "local":
        checks.extend(run_plan_policy_checks(repo, plan))
        checks.extend(run_contracts_lane(repo, plan, jobs))
        if not args.contracts_only:
            all_units = plan.get("changed_units", [])
            run_units = filter_units_for_host(all_units, platform.system())
            checks.extend(run_changed_units(repo, run_units, jobs))
    else:
        print(f"usage error: unknown --lane '{args.lane}'", file=sys.stderr)
        return EXIT_USAGE

    dur = int((time.monotonic() - t0) * 1000)
    merge_eligible = not bool(args.contracts_only)
    verdict = build_verdict(lane_name, live_git, checks, dur, merge_eligible=merge_eligible)

    if args.out:
        _write_text(Path(args.out), json.dumps(verdict, indent=2) + "\n")

    summary = render_markdown_summary(verdict)
    sys.stdout.write(summary)
    if args.summary_out:
        _write_text(Path(args.summary_out), summary, append=True)

    return int(verdict["exit_code"])


def _lookup_lane_provenance(
    manifest: Dict[str, Any], lane: str, filename: str, rel_path: str
) -> Optional[Dict[str, Any]]:
    lanes_map = manifest.get("lanes")
    if isinstance(lanes_map, dict) and isinstance(lanes_map.get(lane), dict):
        return lanes_map[lane]
    artifacts_map = manifest.get("artifacts")
    if isinstance(artifacts_map, dict):
        if isinstance(artifacts_map.get(rel_path), dict):
            return artifacts_map[rel_path]
        if isinstance(artifacts_map.get(filename), dict):
            return artifacts_map[filename]
    if isinstance(manifest.get(lane), dict):
        return manifest[lane]
    return None


def _verify_producer_provenance(
    lane: str,
    verdict_path: Path,
    verdicts_dir: Path,
    manifest: Dict[str, Any],
    expected: Dict[str, Any],
) -> Optional[Dict[str, Any]]:
    filename = verdict_path.name
    try:
        rel_path = verdict_path.relative_to(verdicts_dir).as_posix()
    except ValueError:
        rel_path = filename

    observed = _lookup_lane_provenance(manifest, lane, filename, rel_path)
    if not isinstance(observed, dict):
        return make_check(
            f"gate:producer-missing-{lane}",
            "CC4",
            "POLICY_REFUSAL",
            0,
            "aggregate",
            f"missing independently verified producer provenance for lane '{lane}'",
            "Supply complete per-lane producer provenance from GitHub Actions API",
        )
    mismatches: List[str] = []
    lane_attempts = expected.get("lane_run_attempts")
    for key, exp_val in expected.items():
        if key == "lane_run_attempts":
            continue
        if key == "run_attempt" and isinstance(lane_attempts, dict) and lane in lane_attempts:
            exp_val = lane_attempts[lane]
        obs_val = observed.get(key)
        if isinstance(exp_val, list):
            if obs_val not in exp_val:
                mismatches.append(f"{key}={obs_val!r} not in {exp_val!r}")
        else:
            if obs_val != exp_val:
                mismatches.append(f"{key}={obs_val!r} != expected {exp_val!r}")

    # Verify artifact binding via SHA-256 digest and/or path/filename.
    has_binding = False
    exp_sha = observed.get("sha256", observed.get("artifact_sha256"))
    if exp_sha is not None:
        has_binding = True
        try:
            actual_sha = hashlib.sha256(verdict_path.read_bytes()).hexdigest()
        except OSError as exc:
            mismatches.append(f"failed to hash verdict artifact: {exc}")
        else:
            if not isinstance(exp_sha, str) or exp_sha.strip().lower() != actual_sha:
                mismatches.append(f"sha256={exp_sha!r} != actual {actual_sha!r}")

    exp_path = observed.get(
        "artifact_path", observed.get("path", observed.get("filename"))
    )
    if exp_path is not None:
        has_binding = True
        if not isinstance(exp_path, str) or exp_path.strip() not in {
            rel_path,
            filename,
        }:
            mismatches.append(
                f"artifact_path={exp_path!r} != actual {rel_path!r} ({filename!r})"
            )

    if not has_binding:
        mismatches.append(
            "missing artifact binding (must specify sha256/artifact_sha256 or artifact_path/path/filename)"
        )

    if mismatches:
        return make_check(
            f"gate:producer-unauthorized-{lane}",
            "CC4",
            "POLICY_REFUSAL",
            0,
            "aggregate",
            f"unauthorized producer provenance for lane '{lane}': {'; '.join(mismatches)}",
            "Only artifacts produced by the authorized PR Gate workflow run are accepted",
        )
    return None


def check_lane_base_sha(
    req_lane: str, vgit: Dict[str, Any], expected_base: str
) -> Optional[Dict[str, Any]]:
    if expected_base and vgit.get("base_sha") != expected_base:
        return make_check(
            f"gate:base-drift-{req_lane}",
            "CC4",
            "POLICY_REFUSAL",
            0,
            "aggregate",
            f"lane '{req_lane}' base_sha {vgit.get('base_sha')} != expected {expected_base}",
        )
    return None


def check_lane_merge_base(
    req_lane: str, vgit: Dict[str, Any], expected_merge_base: str
) -> Optional[Dict[str, Any]]:
    if expected_merge_base and vgit.get("merge_base") != expected_merge_base:
        return make_check(
            f"gate:merge-base-drift-{req_lane}",
            "CC4",
            "POLICY_REFUSAL",
            0,
            "aggregate",
            f"lane '{req_lane}' merge_base {vgit.get('merge_base')} != expected {expected_merge_base}",
        )
    return None


def check_lane_pr_head(
    req_lane: str, vgit: Dict[str, Any], expected_head: str
) -> Optional[Dict[str, Any]]:
    if expected_head and vgit.get("pr_head_sha") != expected_head:
        return make_check(
            f"gate:stale-head-{req_lane}",
            "CC4",
            "POLICY_REFUSAL",
            0,
            "aggregate",
            f"lane '{req_lane}' pr_head_sha {vgit.get('pr_head_sha')} != expected {expected_head}",
        )
    return None


def check_lane_head_commit(
    req_lane: str, vgit: Dict[str, Any], expected_head_commit: str
) -> Optional[Dict[str, Any]]:
    if expected_head_commit and vgit.get("head_commit") != expected_head_commit:
        return make_check(
            f"gate:head-commit-drift-{req_lane}",
            "CC4",
            "POLICY_REFUSAL",
            0,
            "aggregate",
            f"lane '{req_lane}' head_commit {vgit.get('head_commit')} != expected {expected_head_commit}",
        )
    return None


def check_lane_tested_tree(
    req_lane: str, vgit: Dict[str, Any], expected_tree: str
) -> Optional[Dict[str, Any]]:
    if expected_tree and vgit.get("tested_tree") != expected_tree:
        return make_check(
            f"gate:tree-drift-{req_lane}",
            "CC4",
            "CI_OUTAGE",
            0,
            "aggregate",
            f"lane '{req_lane}' tested_tree {vgit.get('tested_tree')} != expected {expected_tree}",
        )
    return None


def verify_lane_identity(
    req_lane: str,
    vgit: Dict[str, Any],
    expected_base: str,
    expected_merge_base: str,
    expected_head: str,
    expected_head_commit: str,
    expected_tree: str,
) -> List[Dict[str, Any]]:
    findings: List[Dict[str, Any]] = []
    for chk in (
        check_lane_base_sha(req_lane, vgit, expected_base),
        check_lane_merge_base(req_lane, vgit, expected_merge_base),
        check_lane_pr_head(req_lane, vgit, expected_head),
        check_lane_head_commit(req_lane, vgit, expected_head_commit),
        check_lane_tested_tree(req_lane, vgit, expected_tree),
    ):
        if chk is not None:
            findings.append(chk)
    return findings


KNOWN_EVENT_NAMES = frozenset({"pull_request", "merge_group", "workflow_dispatch"})
PR_REQUIRED_GIT_FIELDS = ("head_commit", "tested_tree", "base_sha", "pr_head_sha")


def derive_planned_lanes(plan: Dict[str, Any]) -> Tuple[List[str], List[str]]:
    """Derive required changed lanes from the plan's validated shard matrices."""
    lanes: List[str] = []
    errors: List[str] = []
    for key, prefix in (("linux_shards", "changed-linux"), ("macos_shards", "changed-macos")):
        shards = plan.get(key)
        if not isinstance(shards, list):
            errors.append(f"plan.{key} must be a list")
            continue
        for idx, shard in enumerate(shards):
            if not isinstance(shard, dict):
                errors.append(f"plan.{key}[{idx}] must be an object")
                continue
            lane_id = shard.get("lane_id")
            if not isinstance(lane_id, str) or not lane_id or lane_id != lane_id.strip():
                errors.append(f"plan.{key}[{idx}].lane_id must be a non-empty stripped string")
                continue
            units = shard.get("units")
            if not isinstance(units, list) or any(
                not isinstance(unit, str) or not unit for unit in units
            ):
                errors.append(f"plan.{key}[{idx}].units must be a list of non-empty strings")
            lane = f"{prefix}-{lane_id}"
            if lane in lanes:
                errors.append(f"plan.{key} contains duplicate lane_id {lane_id!r}")
                continue
            lanes.append(lane)
    return lanes, errors


def resolve_event_metadata(
    args: argparse.Namespace, git_id: Dict[str, Any]
) -> Tuple[Dict[str, Any], List[Dict[str, Any]]]:
    """Bind the terminal verdict to the actual GitHub event context.

    Hosted runs set FM_EVENT_NAME/FM_PR_NUMBER/FM_REPOSITORY_ID/FM_BASE_REF/
    FM_RUN_ID/FM_RUN_ATTEMPT from github.* expressions. Local or non-hosted
    invocations leave those unset and keep the pre-existing verdict shape.
    """
    checks: List[Dict[str, Any]] = []

    def _make(field: str, message: str) -> None:
        checks.append(
            make_check(
                f"gate:event-{field}",
                "CC4",
                "POLICY_REFUSAL",
                0,
                "aggregate",
                message,
                "Bind the terminal verdict to the real GitHub event context",
            )
        )

    event_name = _coalesce_text(
        getattr(args, "event_name", None), os.environ.get("FM_EVENT_NAME", "")
    )
    if not event_name:
        return {}, checks
    if event_name not in KNOWN_EVENT_NAMES:
        _make("name-invalid", f"unsupported event_name {event_name!r}")
        return {}, checks
    pull_request = event_name == "pull_request"
    metadata: Dict[str, Any] = {"event_name": event_name}
    if pull_request and os.environ.get("FM_PREVIOUS_BASE_REF"):
        metadata["previous_base_ref"] = os.environ["FM_PREVIOUS_BASE_REF"]

    def _int_field(attr: str, env_name: str, required: bool, minimum: int = 1) -> Optional[int]:
        raw = getattr(args, attr, None)
        if raw is None or (isinstance(raw, str) and not raw.strip()):
            raw = os.environ.get(env_name, "")
        value = _strict_int(raw)
        if value is None or value < minimum:
            if required or (isinstance(raw, str) and raw.strip()):
                _make(attr, f"{event_name} final verdict requires integer {attr} >= {minimum}, got {raw!r}")
            return None
        return value

    run_id = _int_field("run_id", "FM_RUN_ID", required=pull_request)
    run_attempt = _int_field("run_attempt", "FM_RUN_ATTEMPT", required=pull_request)
    if run_id is not None:
        metadata["run_id"] = run_id
    if run_attempt is not None:
        metadata["run_attempt"] = run_attempt

    raw_base_ref = _coalesce_text(
        getattr(args, "base_ref", None), os.environ.get("FM_BASE_REF", "")
    )
    if raw_base_ref:
        if raw_base_ref != raw_base_ref.strip() or any(c.isspace() for c in raw_base_ref):
            _make("base-ref", f"base_ref must be a raw branch name without whitespace, got {raw_base_ref!r}")
        elif raw_base_ref.startswith("refs/"):
            _make("base-ref", f"base_ref must be the raw branch name, got {raw_base_ref!r}")
        else:
            metadata["base_ref"] = raw_base_ref
    elif pull_request:
        _make("base-ref", "pull_request final verdict requires pull_request.base.ref")

    pr_number = _int_field("pr_number", "FM_PR_NUMBER", required=pull_request) if pull_request else None
    repository_id = (
        _int_field("repository_id", "FM_REPOSITORY_ID", required=pull_request)
        if pull_request
        else None
    )
    if pr_number is not None:
        metadata["pr_number"] = pr_number
    if repository_id is not None:
        metadata["repository_id"] = repository_id

    if pull_request:
        for field in PR_REQUIRED_GIT_FIELDS:
            value = git_id.get(field)
            if not isinstance(value, str) or not HEX40_RE.match(value):
                _make(
                    f"git-{field}",
                    f"pull_request final verdict requires exact 40-hex git.{field}, got {value!r}",
                )
    return metadata, checks


def cmd_aggregate(args: argparse.Namespace) -> int:
    t0 = time.monotonic()
    checks: List[Dict[str, Any]] = []
    plan: Optional[Dict[str, Any]] = None
    required_lanes = list(ALWAYS_REQUIRED_LANES)
    merge_group = is_merge_group_event()
    git_id: Dict[str, str] = {
        "head_commit": "",
        "pr_head_sha": args.expected_head or "",
        "tested_tree": args.expected_tree or "",
        "base_sha": args.expected_base or "",
        "merge_base": "",
        "is_merge_commit": "false",
    }

    if merge_group:
        raw_base = args.expected_base
        if (
            raw_base is None
            or not raw_base.strip()
            or raw_base != raw_base.strip()
            or not HEX40_RE.match(raw_base)
        ):
            checks.append(
                make_check(
                    "gate:expected-base-invalid",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "aggregate",
                    f"merge_group aggregate requires exact 40-hex --expected-base, got {raw_base!r}",
                )
            )
        raw_head = args.expected_head
        if (
            raw_head is None
            or not raw_head.strip()
            or raw_head != raw_head.strip()
            or not HEX40_RE.match(raw_head)
        ):
            checks.append(
                make_check(
                    "gate:expected-head-invalid",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "aggregate",
                    f"merge_group aggregate requires exact 40-hex --expected-head, got {raw_head!r}",
                )
            )
        if "FM_CI_EXPECTED_HEAD" in os.environ:
            env_h = os.environ.get("FM_CI_EXPECTED_HEAD", "")
            if not env_h.strip() or env_h != env_h.strip() or (raw_head and env_h != raw_head):
                checks.append(
                    make_check(
                        "gate:expected-head-env-mismatch",
                        "CC4",
                        "POLICY_REFUSAL",
                        0,
                        "aggregate",
                        f"merge_group FM_CI_EXPECTED_HEAD ({env_h!r}) != --expected-head ({raw_head!r})",
                    )
                )

    plan_path = Path(args.plan)
    if not plan_path.is_file():
        checks.append(
            make_check(
                "gate:plan-artifact",
                "CC4",
                "CI_OUTAGE",
                0,
                str(plan_path),
                f"plan artifact missing: {plan_path}",
            )
        )
    else:
        try:
            loaded = json.loads(plan_path.read_text(encoding="utf-8"))
            if not isinstance(loaded, dict) or loaded.get("schema") != "fm-ci-plan.v1":
                raise ValueError("invalid schema (expected fm-ci-plan.v1)")
            plan = loaded
            plan_git = plan.get("git", {})
            if isinstance(plan_git, dict):
                git_id.update({k: str(v) for k, v in plan_git.items()})
        except (OSError, json.JSONDecodeError, ValueError) as exc:
            checks.append(
                make_check(
                    "gate:plan-artifact",
                    "CC4",
                    "CI_OUTAGE",
                    0,
                    str(plan_path),
                    f"invalid plan artifact: {exc}",
                )
            )

    planned_lanes: List[str] = []
    if plan is not None:
        planned_lanes, lane_errors = derive_planned_lanes(plan)
        for err in lane_errors:
            checks.append(
                make_check(
                    "gate:plan-shards-invalid",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "aggregate",
                    f"invalid plan shard matrix: {err}",
                    "Regenerate plan.json from ci/pr-gate.py plan",
                )
            )
        raw_req = plan.get("required_lanes")
        if not isinstance(raw_req, list):
            checks.append(
                make_check(
                    "gate:plan-required-lanes",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "aggregate",
                    "plan.required_lanes must be a list containing all mandatory lanes",
                    "Regenerate plan.json with a valid required_lanes list",
                )
            )
            for mlane in ALWAYS_REQUIRED_LANES:
                checks.append(
                    make_check(
                        f"gate:plan-missing-mandatory-{mlane}",
                        "CC4",
                        "POLICY_REFUSAL",
                        0,
                        "aggregate",
                        f"plan.required_lanes omits always-on mandatory lane '{mlane}'",
                        "Mandatory lanes (plan-policy, contracts-linux, contracts-macos) cannot be omitted",
                    )
                )
            required_lanes = list(ALWAYS_REQUIRED_LANES)
            for lane in planned_lanes:
                if lane not in required_lanes:
                    required_lanes.append(lane)
        else:
            bad_entries = [x for x in raw_req if not isinstance(x, str) or not x]
            if bad_entries:
                checks.append(
                    make_check(
                        "gate:plan-required-lanes",
                        "CC4",
                        "POLICY_REFUSAL",
                        0,
                        "aggregate",
                        f"plan.required_lanes contains invalid lane entry: {bad_entries[0]!r}",
                        "Every entry in plan.required_lanes must be a non-empty string",
                    )
                )
            for mlane in ALWAYS_REQUIRED_LANES:
                if mlane not in raw_req:
                    checks.append(
                        make_check(
                            f"gate:plan-missing-mandatory-{mlane}",
                            "CC4",
                            "POLICY_REFUSAL",
                            0,
                            "aggregate",
                            f"plan.required_lanes omits always-on mandatory lane '{mlane}'",
                            "Mandatory lanes (plan-policy, contracts-linux, contracts-macos) cannot be omitted",
                        )
                    )
            for lane in planned_lanes:
                if lane not in raw_req:
                    checks.append(
                        make_check(
                            f"gate:plan-missing-planned-{lane}",
                            "CC4",
                            "POLICY_REFUSAL",
                            0,
                            "aggregate",
                            f"plan.required_lanes omits planned lane '{lane}' proven by its shard matrix",
                            "Planned shards must appear in required_lanes so their verdicts are mandatory",
                        )
                    )
            for item in raw_req:
                if (
                    isinstance(item, str)
                    and item.startswith("changed-")
                    and item not in planned_lanes
                ):
                    checks.append(
                        make_check(
                            f"gate:plan-unexpected-{item}",
                            "CC4",
                            "POLICY_REFUSAL",
                            0,
                            "aggregate",
                            f"plan.required_lanes declares lane '{item}' with no matching shard matrix",
                            "Only lanes derived from the validated plan shards may be required",
                        )
                    )
            merged_lanes: List[str] = list(ALWAYS_REQUIRED_LANES)
            for item in [*raw_req, *planned_lanes]:
                if isinstance(item, str) and item and item not in merged_lanes:
                    merged_lanes.append(item)
            required_lanes = merged_lanes

    expected_head = args.expected_head or git_id.get("pr_head_sha", "")
    requested_head_commit = _coalesce_text(
        getattr(args, "expected_head_commit", None),
        os.environ.get("FM_EXPECTED_HEAD_COMMIT", ""),
    )
    if requested_head_commit and not HEX40_RE.match(requested_head_commit):
        checks.append(
            make_check(
                "gate:expected-head-commit-invalid",
                "CC4",
                "POLICY_REFUSAL",
                0,
                "aggregate",
                f"--expected-head-commit must be an exact 40-hex SHA, got {requested_head_commit!r}",
            )
        )
        requested_head_commit = ""
    if merge_group:
        if requested_head_commit and expected_head and requested_head_commit != expected_head:
            checks.append(
                make_check(
                    "gate:expected-head-commit-mismatch",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "aggregate",
                    f"--expected-head-commit ({requested_head_commit}) != merge_group head ({expected_head})",
                )
            )
        expected_head_commit = expected_head
    else:
        expected_head_commit = (
            requested_head_commit or git_id.get("head_commit", "") or expected_head
        )
    expected_tree = args.expected_tree or git_id.get("tested_tree", "")
    expected_base = args.expected_base or git_id.get("base_sha", "")
    expected_merge_base = git_id.get("merge_base", "") or expected_base

    if plan is not None:
        plan_git = plan.get("git", {})
        if not isinstance(plan_git, dict):
            plan_git = {}
        if expected_head and plan_git.get("pr_head_sha") != expected_head:
            checks.append(
                make_check(
                    "gate:plan-head-binding",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "aggregate",
                    f"plan pr_head_sha {plan_git.get('pr_head_sha')} != expected {expected_head}",
                )
            )
        if expected_head_commit and plan_git.get("head_commit") != expected_head_commit:
            checks.append(
                make_check(
                    "gate:plan-head-commit-binding",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "aggregate",
                    f"plan head_commit {plan_git.get('head_commit')} != expected {expected_head_commit}",
                )
            )
        if expected_tree and plan_git.get("tested_tree") != expected_tree:
            checks.append(
                make_check(
                    "gate:plan-tree-drift",
                    "CC4",
                    "CI_OUTAGE",
                    0,
                    "aggregate",
                    f"plan tested_tree {plan_git.get('tested_tree')} != expected {expected_tree}",
                )
            )
        if expected_base and plan_git.get("base_sha") != expected_base:
            checks.append(
                make_check(
                    "gate:plan-base-drift",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "aggregate",
                    f"plan base_sha {plan_git.get('base_sha')} != expected {expected_base}",
                )
            )
        if expected_base and plan_git.get("merge_base") != expected_base:
            checks.append(
                make_check(
                    "gate:plan-merge-base-drift",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "aggregate",
                    f"plan merge_base {plan_git.get('merge_base')} != expected {expected_base}",
                )
            )

    missing_prov_flags: List[str] = []
    if not args.producer_manifest:
        missing_prov_flags.append("--producer-manifest")
    if not args.expected_producer_json:
        missing_prov_flags.append("--expected-producer-json")
    if missing_prov_flags:
        checks.append(
            make_check(
                "gate:producer-provenance-missing",
                "CC4",
                "POLICY_REFUSAL",
                0,
                "aggregate",
                f"required producer provenance flag(s) missing: {', '.join(missing_prov_flags)}",
                "Supply both --producer-manifest and --expected-producer-json from independently verified CI metadata",
            )
        )

    expected_producer: Optional[Dict[str, Any]] = None
    if args.expected_producer_json:
        try:
            parsed_ep = json.loads(args.expected_producer_json)
            if not isinstance(parsed_ep, dict) or not parsed_ep:
                raise ValueError("expected non-empty JSON object")
            expected_producer = parsed_ep
        except (json.JSONDecodeError, ValueError) as exc:
            checks.append(
                make_check(
                    "gate:expected-producer-json",
                    "CC4",
                    "CI_OUTAGE",
                    0,
                    "aggregate",
                    f"invalid --expected-producer-json: {exc}",
                )
            )

    producer_manifest: Optional[Dict[str, Any]] = None
    if args.producer_manifest:
        mpath = Path(args.producer_manifest)
        try:
            loaded_m = json.loads(mpath.read_text(encoding="utf-8"))
            if not isinstance(loaded_m, dict):
                raise ValueError("manifest must be a JSON object")
            producer_manifest = loaded_m
        except (OSError, json.JSONDecodeError, ValueError) as exc:
            checks.append(
                make_check(
                    "gate:producer-manifest",
                    "CC4",
                    "CI_OUTAGE",
                    0,
                    str(mpath),
                    f"unreadable or malformed --producer-manifest: {exc}",
                )
            )

    verdicts_dir = Path(args.verdicts_dir)
    observed_by_lane: Dict[str, Tuple[Dict[str, Any], Path]] = {}
    if verdicts_dir.is_dir():
        for vfile in sorted(verdicts_dir.rglob("verdict-*.json")):
            if vfile.name == "verdict-final.json":
                continue
            try:
                vobj = json.loads(vfile.read_text(encoding="utf-8"))
                if (
                    not isinstance(vobj, dict)
                    or vobj.get("schema") != "fm-ci-verdict.v1"
                    or not isinstance(vobj.get("lane"), str)
                    or not vobj["lane"]
                ):
                    raise ValueError("schema != fm-ci-verdict.v1 or missing string lane")
            except (OSError, json.JSONDecodeError, ValueError) as exc:
                checks.append(
                    make_check(
                        f"gate:artifact-{vfile.name}",
                        "CC4",
                        "CI_OUTAGE",
                        0,
                        str(vfile),
                        f"malformed verdict artifact {vfile.name}: {exc}",
                    )
                )
                continue
            lane = vobj["lane"]
            if lane in observed_by_lane:
                checks.append(
                    make_check(
                        f"gate:duplicate-{lane}",
                        "CC4",
                        "CI_OUTAGE",
                        0,
                        str(vfile),
                        f"duplicate verdict artifact for lane '{lane}'",
                    )
                )
                continue
            observed_by_lane[lane] = (vobj, vfile)
    else:
        checks.append(
            make_check(
                "gate:verdicts-dir",
                "CC4",
                "CI_OUTAGE",
                0,
                str(verdicts_dir),
                f"verdicts directory missing: {verdicts_dir}",
            )
        )

    lane_explicit_non_pass: Dict[str, bool] = {}
    for req_lane in required_lanes:
        if req_lane not in observed_by_lane:
            checks.append(
                make_check(
                    f"gate:missing-{req_lane}",
                    "CC4",
                    "CI_OUTAGE",
                    0,
                    "aggregate",
                    f"required lane verdict missing: {req_lane}",
                )
            )
            continue

        vobj, vpath = observed_by_lane[req_lane]
        if expected_producer is not None and producer_manifest is not None:
            prov_err = _verify_producer_provenance(
                req_lane, vpath, verdicts_dir, producer_manifest, expected_producer
            )
            if prov_err is not None:
                checks.append(prov_err)

        if vobj.get("merge_eligible") is not True and vobj.get("class") != "CI_OUTAGE":
            checks.append(
                make_check(
                    f"gate:ineligible-{req_lane}",
                    "CC4",
                    "POLICY_REFUSAL",
                    0,
                    "aggregate",
                    f"lane '{req_lane}' verdict is not merge_eligible",
                )
            )

        vgit = vobj.get("git", {}) if isinstance(vobj.get("git"), dict) else {}
        checks.extend(
            verify_lane_identity(
                req_lane,
                vgit,
                expected_base,
                expected_merge_base,
                expected_head,
                expected_head_commit,
                expected_tree,
            )
        )

        child_checks = vobj.get("checks", [])
        has_non_pass_child = False
        if isinstance(child_checks, list):
            for child in child_checks:
                if not isinstance(child, dict):
                    continue
                c_cls = child.get("class", "CI_OUTAGE")
                if c_cls != "PASS":
                    has_non_pass_child = True
                checks.append(
                    make_check(
                        f"{req_lane}/{child.get('id', 'unknown')}",
                        str(child.get("contract", "CC4")),
                        c_cls,
                        int(child.get("duration_ms", 0)),
                        str(child.get("command", "")),
                        str(child.get("message", "")),
                        str(child.get("remediation", "")),
                        str(child.get("output_tail", "")),
                    )
                )

        if vobj.get("class") != "PASS" and not has_non_pass_child:
            checks.append(
                make_check(
                    f"gate:lane-status-{req_lane}",
                    "CC4",
                    "CI_OUTAGE",
                    0,
                    "aggregate",
                    f"lane '{req_lane}' reported class={vobj.get('class')} without failing child checks",
                )
            )
            has_non_pass_child = True

        lane_explicit_non_pass[req_lane] = has_non_pass_child

    mandatory_jobs = {"plan", "contracts-linux", "contracts-macos"}
    if args.needs_json:
        try:
            needs = json.loads(args.needs_json)
            if not isinstance(needs, dict):
                raise ValueError("needs-json must be a JSON object")
        except (json.JSONDecodeError, ValueError) as exc:
            checks.append(
                make_check(
                    "gate:needs-json",
                    "CC4",
                    "CI_OUTAGE",
                    0,
                    "aggregate",
                    f"invalid --needs-json: {exc}",
                )
            )
            needs = {}

        known_jobs: Dict[str, List[str]] = {
            "plan": ["plan-policy"],
            "contracts-linux": ["contracts-linux"],
            "contracts-macos": ["contracts-macos"],
            "changed-linux": [
                lane for lane in required_lanes if lane.startswith("changed-linux-")
            ],
            "changed-macos": [
                lane for lane in required_lanes if lane.startswith("changed-macos-")
            ],
        }
        valid_results = {"success", "failure", "cancelled", "skipped", "neutral"}
        for job_name, job_info in sorted(needs.items()):
            if job_name not in known_jobs:
                checks.append(
                    make_check(
                        "gate:needs-json-unknown",
                        "CC4",
                        "POLICY_REFUSAL",
                        0,
                        "aggregate",
                        f"--needs-json contains unknown upstream job '{job_name}'",
                        "Only the PR Gate workflow jobs may appear in needs",
                    )
                )
                continue
            if not isinstance(job_info, dict):
                checks.append(
                    make_check(
                        f"gate:needs-json-result-{job_name}",
                        "CC4",
                        "CI_OUTAGE",
                        0,
                        "aggregate",
                        f"--needs-json entry for '{job_name}' must be an object",
                    )
                )
                continue
            result = job_info.get("result")
            if not isinstance(result, str) or result not in valid_results:
                checks.append(
                    make_check(
                        f"gate:needs-json-result-{job_name}",
                        "CC4",
                        "CI_OUTAGE",
                        0,
                        "aggregate",
                        f"--needs-json entry for '{job_name}' has invalid result {result!r}",
                    )
                )
                continue
            if result == "success":
                continue

            corr = known_jobs[job_name]
            if result == "skipped":
                if job_name in mandatory_jobs or corr:
                    detail = (
                        "mandatory job"
                        if job_name in mandatory_jobs
                        else f"planned lane(s) {', '.join(corr)}"
                    )
                    checks.append(
                        make_check(
                            f"gate:job-{job_name}",
                            "CC4",
                            "CI_OUTAGE",
                            0,
                            "aggregate",
                            f"upstream job '{job_name}' was skipped despite {detail}",
                        )
                    )
                # Unplanned changed-* lanes may skip only when the validated plan
                # proves no work was selected; corr is empty in that case.
                continue

            all_uploaded = bool(corr) and all(l in observed_by_lane for l in corr)
            any_non_pass = any(lane_explicit_non_pass.get(l, False) for l in corr)
            if all_uploaded and any_non_pass:
                continue

            checks.append(
                make_check(
                    f"gate:job-{job_name}",
                    "CC4",
                    "CI_OUTAGE",
                    0,
                    "aggregate",
                    f"upstream job '{job_name}' ended with result='{result}'",
                )
            )

    event_metadata, event_checks = resolve_event_metadata(args, git_id)
    checks.extend(event_checks)

    dur = int((time.monotonic() - t0) * 1000)
    top_class = worst_class([c["class"] for c in checks]) if checks else "PASS"
    verdict = build_verdict(
        "pr-gate",
        git_id,
        checks,
        dur,
        merge_eligible=(top_class == "PASS"),
        extra={
            "required_lanes": required_lanes,
            "observed_lanes": sorted(observed_by_lane.keys()),
            **event_metadata,
        },
    )

    if args.out:
        _write_text(Path(args.out), json.dumps(verdict, indent=2) + "\n")

    summary = render_markdown_summary(verdict)
    sys.stdout.write(summary)
    if args.summary_out:
        _write_text(Path(args.summary_out), summary, append=True)

    return int(verdict["exit_code"])


ARTIFACT_ATTEMPT_RE = re.compile(r"^(?P<base>.+)-a(?P<attempt>[1-9][0-9]*)$")


JOB_NAME_CHANGED_LINUX_RE = re.compile(r"^Changed \(Linux (?P<lane_id>[A-Za-z0-9._-]+)\)$")
JOB_NAME_CHANGED_MACOS_RE = re.compile(r"^Changed \(macOS Bash 3\.2 (?P<lane_id>[A-Za-z0-9._-]+)\)$")


def _job_name_to_lane(name: str) -> Optional[str]:
    if name == "Plan and policy":
        return "plan-policy"
    if name == "Contracts (Linux)":
        return "contracts-linux"
    if name == "Contracts (macOS Bash 3.2)":
        return "contracts-macos"
    m = JOB_NAME_CHANGED_LINUX_RE.match(name)
    if m:
        return f"changed-linux-{m.group('lane_id')}"
    m = JOB_NAME_CHANGED_MACOS_RE.match(name)
    if m:
        return f"changed-macos-{m.group('lane_id')}"
    return None


def _is_strict_int(val: Any) -> bool:
    return isinstance(val, int) and not isinstance(val, bool)


def _parse_iso_ts(val: Any) -> Optional[float]:
    if not isinstance(val, str) or not val:
        return None
    try:
        return datetime.datetime.fromisoformat(val.replace("Z", "+00:00")).timestamp()
    except ValueError:
        return None


def derive_lane_run_attempts(
    jobs_payload: Any,
    expected_run_id: int,
    max_attempt: int,
    run_started_at: Optional[str] = None,
) -> Dict[str, int]:
    """Derive each lane's exact latest execution run_attempt from /jobs?filter=all.

    On a partial rerun (`gh run rerun --failed` or `--job`), GitHub Actions
    clones carried-over successful jobs onto the new `run_attempt` while
    preserving their original `started_at`. Across all attempt records for a
    lane (`filter=all`), the lane's exact latest execution attempt is the
    minimum `run_attempt` whose `started_at` equals the lane's latest
    `started_at` (a single integer, never a permissive range).
    - If a lane's latest record is not `conclusion == "success"` or lacks a
      parseable `started_at`, fail closed to `max_attempt`.
    - Only jobs whose `run_id` is a strict non-bool int matching
      `expected_run_id` and whose `run_attempt` is a strict non-bool int in
      `[1, max_attempt]` are accepted.
    """
    if isinstance(jobs_payload, dict):
        pages: List[Any] = [jobs_payload]
    elif isinstance(jobs_payload, list):
        pages = jobs_payload
    else:
        raise ValueError("jobs JSON must be an object or list of page objects")

    del run_started_at  # exact per-attempt history from filter=all supersedes timestamp heuristic
    records_by_lane: Dict[str, List[Tuple[int, Optional[float], str]]] = {}
    for page in pages:
        if not isinstance(page, dict):
            continue
        for job in page.get("jobs", []):
            if not isinstance(job, dict):
                continue
            j_run_id = job.get("run_id")
            if not _is_strict_int(j_run_id) or j_run_id != expected_run_id:
                continue
            jname = job.get("name")
            attempt = job.get("run_attempt")
            if not isinstance(jname, str) or not _is_strict_int(attempt):
                continue
            if attempt < 1 or attempt > max_attempt:
                continue
            lane = _job_name_to_lane(jname)
            if not lane:
                continue
            records_by_lane.setdefault(lane, []).append(
                (attempt, _parse_iso_ts(job.get("started_at")), str(job.get("conclusion") or ""))
            )

    lane_attempts: Dict[str, int] = {}
    for lane, recs in records_by_lane.items():
        # Find the highest run_attempt record for this lane.
        latest_attempt = max(r[0] for r in recs)
        latest_recs = [r for r in recs if r[0] == latest_attempt]
        latest_ts = max((r[1] for r in latest_recs if r[1] is not None), default=None)
        latest_ok = all(r[2] == "success" for r in latest_recs)
        if latest_ts is None or not latest_ok:
            lane_attempts[lane] = max_attempt
            continue
        # Exact execution attempt is the smallest run_attempt that shares latest_ts.
        matching_attempts = [r[0] for r in recs if r[1] == latest_ts]
        lane_attempts[lane] = min(matching_attempts) if matching_attempts else max_attempt
    return lane_attempts


def build_provenance_manifest(
    artifacts_dir: Path,
    run_data: Dict[str, Any],
    artifacts_payload: Any,
    expected_run_id: Optional[int] = None,
    stage_dir: Optional[Path] = None,
) -> Dict[str, Any]:
    """Build per-lane provenance manifest from GitHub Actions API responses.

    Each lane's `run_attempt` is derived strictly from the `-a<N>` suffix of
    non-expired API artifacts whose `workflow_run.id` matches `expected_run_id`
    (never stamped from `run_data["run_attempt"]` or caller environment).
    When multiple verified attempts exist for a lane (e.g. after `--failed`),
    selects the highest verified attempt <= current run_attempt and optionally
    stages only the selected per-lane artifact directories into `stage_dir`.
    """
    if not isinstance(run_data, dict):
        raise ValueError("run JSON must be an object")

    obs_repo = (run_data.get("repository") or {}).get("full_name", "")
    obs_workflow_path = run_data.get("path", "")
    obs_run_id = run_data.get("id")
    target_run_id = expected_run_id if expected_run_id is not None else obs_run_id
    max_attempt = run_data.get("run_attempt")
    if not _is_strict_int(max_attempt) or max_attempt < 1:
        max_attempt = None

    if isinstance(artifacts_payload, dict):
        pages: List[Any] = [artifacts_payload]
    elif isinstance(artifacts_payload, list):
        pages = artifacts_payload
    else:
        raise ValueError("artifacts JSON must be an object or list of page objects")

    verified_artifacts: Dict[str, Tuple[str, int]] = {}
    for page in pages:
        if not isinstance(page, dict):
            continue
        for art in page.get("artifacts", []):
            if not isinstance(art, dict) or art.get("expired"):
                continue
            wrun = art.get("workflow_run") or {}
            wrun_id = wrun.get("id") if isinstance(wrun, dict) else None
            if not _is_strict_int(wrun_id) or wrun_id != target_run_id:
                continue
            name = art.get("name")
            if not isinstance(name, str) or not name:
                continue
            m = ARTIFACT_ATTEMPT_RE.match(name)
            if not m:
                continue
            base = m.group("base")
            attempt = int(m.group("attempt"))
            if base == "fm-gate-verdict-final":
                continue
            if max_attempt is not None and attempt > max_attempt:
                continue
            verified_artifacts[name] = (base, attempt)

    lanes: Dict[str, Dict[str, Any]] = {}
    selected_dirs: Dict[str, Tuple[int, Path]] = {}
    if artifacts_dir.is_dir():
        # Bind each downloaded verdict file strictly to its own per-artifact
        # directory (`actions/download-artifact` with `merge-multiple: false`),
        # rejecting unisolated top-level files or files placed inside another
        # lane's artifact directory.
        for art_dir in sorted(artifacts_dir.iterdir()):
            if not art_dir.is_dir():
                continue
            art_name = art_dir.name
            art_meta = verified_artifacts.get(art_name)
            if art_meta is None:
                continue
            base, attempt = art_meta
            if base == "fm-gate-plan-policy":
                expected_lane = "plan-policy"
            elif base.startswith("fm-gate-verdict-"):
                expected_lane = base[len("fm-gate-verdict-") :]
            else:
                continue
            vfile = art_dir / f"verdict-{expected_lane}.json"
            if not vfile.is_file():
                continue
            prev = selected_dirs.get(expected_lane)
            if prev is not None and attempt <= prev[0]:
                continue
            selected_dirs[expected_lane] = (attempt, art_dir)
            lanes[expected_lane] = {
                "repository": obs_repo,
                "workflow_path": obs_workflow_path,
                "run_id": obs_run_id,
                "run_attempt": attempt,
                "artifact_name": art_name,
                "artifact_path": f"{art_name}/{vfile.name}",
                "filename": vfile.name,
                "sha256": hashlib.sha256(vfile.read_bytes()).hexdigest(),
            }

    if stage_dir is not None:
        if stage_dir.exists():
            shutil.rmtree(stage_dir)
        stage_dir.mkdir(parents=True, exist_ok=True)
        for lane_key, (_, src_dir) in sorted(selected_dirs.items()):
            dst_dir = stage_dir / src_dir.name
            shutil.copytree(src_dir, dst_dir)
            if lane_key == "plan-policy" and (src_dir / "plan.json").is_file():
                shutil.copy2(src_dir / "plan.json", stage_dir / "plan.json")

    return {"lanes": lanes}


def cmd_build_provenance_manifest(args: argparse.Namespace) -> int:
    try:
        run_data = json.loads(Path(args.run_json).read_text(encoding="utf-8"))
        artifacts_payload = json.loads(Path(args.artifacts_json).read_text(encoding="utf-8"))
        stage_path = Path(args.stage_dir) if args.stage_dir else None
        manifest = build_provenance_manifest(
            Path(args.artifacts_dir),
            run_data,
            artifacts_payload,
            expected_run_id=args.expected_run_id,
            stage_dir=stage_path,
        )
        if args.expected_producer_out:
            obs_repo = (run_data.get("repository") or {}).get("full_name", "")
            obs_run_id = run_data.get("id")
            obs_attempt = run_data.get("run_attempt")
            expected_producer: Dict[str, Any] = {
                "repository": obs_repo,
                "workflow_path": ".github/workflows/pr-gate.yml",
                "run_id": obs_run_id,
                "run_attempt": obs_attempt,
            }
            if args.jobs_json and _is_strict_int(obs_run_id) and _is_strict_int(obs_attempt):
                jobs_payload = json.loads(Path(args.jobs_json).read_text(encoding="utf-8"))
                target_run_id = args.expected_run_id if args.expected_run_id is not None else obs_run_id
                lane_attempts = derive_lane_run_attempts(
                    jobs_payload,
                    target_run_id,
                    obs_attempt,
                    run_started_at=run_data.get("run_started_at"),
                )
                if lane_attempts:
                    expected_producer["lane_run_attempts"] = lane_attempts
            _write_text(
                Path(args.expected_producer_out),
                json.dumps(expected_producer, indent=2, sort_keys=True) + "\n",
            )
    except (OSError, json.JSONDecodeError, ValueError) as exc:
        print(f"ci outage: failed building provenance manifest: {exc}", file=sys.stderr)
        return EXIT_CI_OUTAGE

    encoded = json.dumps(manifest, indent=2, sort_keys=True) + "\n"
    if args.out:
        _write_text(Path(args.out), encoded)
    else:
        sys.stdout.write(encoded)
    return EXIT_PASS


def verify_plan_completeness(
    plan: Dict[str, Any],
    expected_tests: Sequence[str],
    repo: Optional[Path] = None,
) -> Tuple[bool, str]:
    """Verify delivered plan.json schedules every expected test suite and complete chunk coverage."""
    units = plan.get("changed_units", [])
    by_script: Dict[str, List[Dict[str, Any]]] = {}
    for unit in units:
        by_script.setdefault(str(unit.get("script", "")), []).append(unit)
    for req in expected_tests:
        if req not in by_script:
            return False, f"MISSING_REQUIRED_TEST_SUITE: {req}"
    if repo is not None:
        for script, s_units in by_script.items():
            has_cases = any(u.get("cases") for u in s_units)
            if has_cases or script == SLACK_EDGE_SCRIPT:
                script_path = repo / script
                if script_path.is_file():
                    expected_cases = TEST_FUNC_RE.findall(
                        script_path.read_text(encoding="utf-8", errors="replace")
                    )
                    if expected_cases:
                        seen_cases: List[str] = []
                        dup_cases: List[str] = []
                        for su in s_units:
                            for cname in su.get("cases", []):
                                if cname in seen_cases:
                                    dup_cases.append(cname)
                                else:
                                    seen_cases.append(cname)
                        if dup_cases:
                            return False, f"DUPLICATE_CHUNK_CASES({script}): {dup_cases}"
                        missing_cases = [c for c in expected_cases if c not in seen_cases]
                        if missing_cases:
                            return False, f"MISSING_CHUNK_CASES({script}): {missing_cases}"
    required_lanes = set(plan.get("required_lanes", []))
    assigned_lin = {uid for s in plan.get("linux_shards", []) for uid in s.get("units", [])}
    assigned_mac = {uid for s in plan.get("macos_shards", []) for uid in s.get("units", [])}
    for s in plan.get("linux_shards", []):
        if f"changed-linux-{s.get('lane_id')}" not in required_lanes:
            return False, f"MISSING_REQUIRED_LANE: changed-linux-{s.get('lane_id')}"
    for s in plan.get("macos_shards", []):
        if f"changed-macos-{s.get('lane_id')}" not in required_lanes:
            return False, f"MISSING_REQUIRED_LANE: changed-macos-{s.get('lane_id')}"
    for unit in units:
        uid = str(unit.get("id", ""))
        if unit.get("portable_linux", True) and uid not in assigned_lin:
            return False, f"UNASSIGNED_LINUX_UNIT: {uid}"
        if plan.get("flags", {}).get("has_shell_or_py") and unit.get("portable_macos", True):
            if uid not in assigned_mac:
                return False, f"UNASSIGNED_MACOS_UNIT: {uid}"
    return True, "ok"


M6_QUEUE_BRANCH_RE = re.compile(r"^gh-readonly-queue/main/pr-([0-9]+)-")
M6_SUBJECT_PR_RE = re.compile(r"(?:\(#([0-9]+)\)|Merge pull request #([0-9]+))")


def _extract_commit_pr_refs(commit: Dict[str, Any]) -> List[int]:
    if isinstance(commit.get("attributed_prs"), list):
        return [int(x) for x in commit["attributed_prs"] if _is_strict_int(x)]
    found: List[int] = []
    for key in ("pr", "pull_request"):
        val = commit.get(key)
        if _is_strict_int(val) and int(val) not in found:
            found.append(int(val))
    text = f"{commit.get('subject', '')}\n{commit.get('body', '')}"
    for m in M6_SUBJECT_PR_RE.finditer(text):
        num = int(m.group(1) or m.group(2))
        if num not in found:
            found.append(num)
    return found


def _resolve_run_formation_base(
    run: Dict[str, Any], main_first_parents: Sequence[Dict[str, Any]]
) -> Tuple[str, Optional[str], Optional[str], str]:
    """Compute formation-time base oracle B_indep(R) and apply 1-second tie rule."""
    t_commit = _parse_iso_ts(run.get("commit_committer_at"))
    t_suite = _parse_iso_ts(run.get("suite_created_at"))
    t_run = _parse_iso_ts(run.get("created_at"))
    stamps = [t for t in (t_commit, t_suite, t_run) if t is not None]
    if not stamps:
        return "Unverified", None, None, "missing formation timestamps"
    t_form = min(stamps)
    ancestors = set(run.get("first_parent_ancestors") or [m["sha"] for m in main_first_parents])
    strict_cands = [
        m
        for m in main_first_parents
        if m.get("sha") in ancestors
        and (
            m.get("pre_cutover")
            or (_parse_iso_ts(m.get("merged_at")) is not None and _parse_iso_ts(m.get("merged_at")) < t_form)
        )
    ]
    tie_cands = [
        m
        for m in main_first_parents
        if m.get("sha") in ancestors
        and not m.get("pre_cutover")
        and _parse_iso_ts(m.get("merged_at")) == t_form
    ]
    b_strict = strict_cands[-1]["sha"] if strict_cands else None
    plan_base = run.get("plan_base_sha")
    if tie_cands:
        b_tie = tie_cands[-1]
        if b_tie.get("subsecond_proven"):
            resolved_tie = b_tie["sha"] if b_tie.get("merged_before_form") else b_strict
            if plan_base != resolved_tie:
                return "Failed", resolved_tie, b_tie["sha"], f"plan base {plan_base} != proven tie base {resolved_tie}"
            return "Passed", resolved_tie, b_tie["sha"], "ok"
        valid_ties = {x for x in (b_strict, b_tie["sha"]) if x}
        if plan_base not in valid_ties:
            return "Failed", b_strict, b_tie["sha"], f"plan base {plan_base} outside 1s tie set {sorted(valid_ties)}"
        return "Unverified", b_strict, b_tie["sha"], "indeterminate 1s merge/formation tie"
    if not b_strict:
        return "Unverified", None, None, "no strict pre-formation ancestor found"
    if plan_base != b_strict:
        return "Failed", b_strict, None, f"narrowed plan base {plan_base} != B_indep {b_strict}"
    return "Passed", b_strict, None, "ok"


def _run_matches_episode(
    pr_num: int,
    episode: Dict[str, Any],
    run: Dict[str, Any],
    b_indep: str,
) -> bool:
    t_enq = _parse_iso_ts(episode.get("enqueued_at"))
    t_term = _parse_iso_ts(episode.get("terminal_at"))
    t_run = _parse_iso_ts(run.get("created_at"))
    if t_enq is None or t_term is None or t_run is None:
        return False
    if not (t_enq <= t_run < t_term):
        return False
    branch_m = M6_QUEUE_BRANCH_RE.match(str(run.get("head_branch", "")))
    branch_pr = int(branch_m.group(1)) if branch_m else None
    run_prs = {int(x) for x in run.get("pull_requests", []) if _is_strict_int(x)}
    if branch_pr is not None:
        run_prs.add(branch_pr)
    ep_sha = episode.get("ep_head_sha")
    ep_patch = episode.get("patch_id")
    ep_tree = episode.get("tree_sha")
    ep_merged = episode.get("merged_commit_sha")

    commits = run.get("commits", [])
    delta = run.get("delta_commits")
    if delta is None or isinstance(delta, (str, bytes)):
        return False
    try:
        delta_set = set(delta)
    except TypeError:
        return False
    for commit in commits:
        c_sha = commit.get("sha")
        if not c_sha or c_sha not in delta_set:
            continue
        if c_sha == b_indep:
            continue
        state_ok = (
            (ep_sha and c_sha == ep_sha)
            or (ep_patch and commit.get("patch_id") == ep_patch)
            or (ep_tree and commit.get("tree_sha") == ep_tree)
        )
        if not state_ok:
            continue
        c_prs = _extract_commit_pr_refs(commit)
        other_prs = [p for p in c_prs if p != pr_num]
        if ep_merged and c_sha == ep_merged:
            return True
        if pr_num in c_prs and not other_prs:
            return True
        if pr_num in run_prs and not other_prs and not c_prs:
            return True
    return False


def _evaluate_run_skip_and_clock(
    run: Dict[str, Any],
    expected_tests_fn: Any,
) -> Tuple[str, str]:
    if run.get("diff_truncated"):
        return "Unverified", "truncated compare diff without untruncated git diff"
    changed_files = list(run.get("changed_files", []))
    expected_tests = list(expected_tests_fn(changed_files)) if changed_files else []
    flags = compute_flags(changed_files)
    lanes = run.get("lanes", {})
    plan_units = list(run.get("plan_changed_units", []))
    plan_linux_shards = list(run.get("plan_linux_shards", []))
    plan_macos_shards = list(run.get("plan_macos_shards", []))
    plan_scripts = {u.get("script") if isinstance(u, dict) else str(u) for u in plan_units}
    for lane_name, active, shard_list in (
        ("changed-linux", bool(expected_tests), plan_linux_shards),
        ("changed-macos", bool(expected_tests and flags["has_shell_or_py"]), plan_macos_shards),
    ):
        lane_state = lanes.get(lane_name, "missing")
        if lane_state == "skipped":
            if plan_scripts or shard_list or expected_tests:
                return "Failed", f"{lane_name} skipped despite non-empty plan shards/units or expected tests"
        elif (active or shard_list) and lane_state != "success":
            return "Failed", f"{lane_name} state={lane_state!r} expected='success'"
    if expected_tests and not plan_scripts:
        return "Failed", f"empty plan_changed_units despite expected tests {expected_tests}"
    for req_test in expected_tests:
        if req_test not in plan_scripts:
            return "Failed", f"plan omitted required test {req_test}"

    t_run = _parse_iso_ts(run.get("created_at"))
    t_suite = _parse_iso_ts(run.get("suite_created_at"))
    obs_candidates = [t for t in (t_run, t_suite) if t is not None]
    if not obs_candidates:
        return "Unverified", "missing run and check_suite created_at"
    t_obs = min(obs_candidates)
    completed = [_parse_iso_ts(j.get("completed_at")) for j in run.get("jobs", [])]
    completed_valid = [t for t in completed if t is not None]
    if not completed_valid:
        return "Unverified", "missing job completed_at timestamps"
    t_end = max(completed_valid)

    t_req = _parse_iso_ts(run.get("t_req_at"))
    if t_req is not None and (t_end - t_req) > MERGE_GROUP_BUDGET_S:
        return "Failed", f"turnaround {t_end - t_req:.2f}s > {MERGE_GROUP_BUDGET_S:.0f}s from t_req"
    if (t_end - t_obs) > MERGE_GROUP_BUDGET_S:
        return "Failed", f"observable turnaround {t_end - t_obs:.2f}s > {MERGE_GROUP_BUDGET_S:.0f}s"
    if t_req is None or t_req > t_obs:
        return "Unverified", "missing independent t_req(R) <= min(run, suite)"
    if run.get("conclusion") != "success":
        return "Failed", f"run conclusion={run.get('conclusion')!r}"
    return "Passed", f"turnaround={t_end - t_req:.2f}s"


def evaluate_merge_group_cohort(
    pr_episodes: Sequence[Dict[str, Any]],
    runs: Sequence[Dict[str, Any]],
    main_first_parents: Sequence[Dict[str, Any]],
    expected_tests_fn: Any = None,
    window_elapsed_s: float = 0.0,
    cohort_window_s: float = 7 * 86400.0,
    repo: Optional[Path] = None,
) -> Dict[str, Any]:
    """Deterministic M6 after-merge cohort evaluator (first 10 distinct qualifying PRs)."""
    del window_elapsed_s, cohort_window_s
    target_repo = repo if repo is not None else Path(__file__).resolve().parents[1]
    if expected_tests_fn is None:
        weights = load_weight_hints(target_repo)
        expected_tests_fn = lambda files: select_changed_tests(target_repo, files, weights)

    qualifying_prs: List[int] = []
    has_code_pr = False
    excluded_episodes: List[Dict[str, Any]] = []
    indeterminate_reasons: List[str] = []
    failure_reasons: List[str] = []
    episode_results: List[Dict[str, Any]] = []

    for pr_rec in pr_episodes:
        pr_num = int(pr_rec["pr"])
        if pr_num not in qualifying_prs and len(qualifying_prs) >= 10:
            continue
        episodes = list(pr_rec.get("episodes", []))
        pr_qualified = False
        for ep_idx, ep in enumerate(episodes):
            is_qual = bool(ep.get("checks_requested") or ep.get("merged_at"))
            if not is_qual:
                if ep.get("removal_proven_pre_request") is True:
                    excluded_episodes.append({"pr": pr_num, "episode": ep_idx, "status": "Excluded"})
                    continue
                if ep.get("removed_at") is not None:
                    indeterminate_reasons.append(f"PR #{pr_num} episode {ep_idx}: indeterminate removal")
                    episode_results.append({"pr": pr_num, "episode": ep_idx, "verdict": "Unverified"})
                    continue
                continue

            pr_qualified = True
            matched = []
            for run in runs:
                base_status, b_strict, b_tie, base_reason = _resolve_run_formation_base(run, main_first_parents)
                b_ref = b_strict or b_tie or run.get("plan_base_sha") or ""
                if not b_ref:
                    if _run_matches_episode(pr_num, ep, run, ""):
                        sc_status, sc_reason = _evaluate_run_skip_and_clock(run, expected_tests_fn)
                        if sc_status == "Failed":
                            matched.append(("Failed", sc_reason, run.get("id")))
                        else:
                            indeterminate_reasons.append(f"PR #{pr_num} run {run.get('id')}: {base_reason}")
                            matched.append(("Unverified", base_reason, run.get("id")))
                    continue
                if not _run_matches_episode(pr_num, ep, run, b_ref):
                    continue
                if base_status == "Failed":
                    matched.append(("Failed", base_reason, run.get("id")))
                    continue
                sc_status, sc_reason = _evaluate_run_skip_and_clock(run, expected_tests_fn)
                if base_status == "Unverified" and sc_status != "Failed":
                    matched.append(("Unverified", base_reason, run.get("id")))
                else:
                    matched.append((sc_status, sc_reason, run.get("id")))

            if not matched:
                msg = f"PR #{pr_num} episode {ep_idx}: no matching merge_group run"
                failure_reasons.append(msg)
                episode_results.append({"pr": pr_num, "episode": ep_idx, "verdict": "Failed", "reason": msg})
            elif any(m[0] == "Failed" for m in matched):
                f_item = next(m for m in matched if m[0] == "Failed")
                failure_reasons.append(f"PR #{pr_num} run {f_item[2]}: {f_item[1]}")
                episode_results.append({"pr": pr_num, "episode": ep_idx, "verdict": "Failed", "reason": f_item[1]})
            elif any(m[0] == "Passed" for m in matched):
                episode_results.append({"pr": pr_num, "episode": ep_idx, "verdict": "Passed"})
            else:
                u_item = matched[0]
                indeterminate_reasons.append(f"PR #{pr_num} run {u_item[2]}: {u_item[1]}")
                episode_results.append({"pr": pr_num, "episode": ep_idx, "verdict": "Unverified", "reason": u_item[1]})

        if pr_qualified and pr_num not in qualifying_prs:
            qualifying_prs.append(pr_num)
            if pr_rec.get("is_code_pr", True):
                has_code_pr = True

    if failure_reasons:
        verdict = "Failed"
    elif indeterminate_reasons or len(qualifying_prs) < 10 or not has_code_pr:
        verdict = "Unverified"
    else:
        verdict = "Passed"

    return {
        "verdict": verdict,
        "qualifying_prs": qualifying_prs,
        "excluded_episodes": excluded_episodes,
        "failure_reasons": failure_reasons,
        "indeterminate_reasons": indeterminate_reasons,
        "episode_results": episode_results,
    }


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(prog="ci/pr-gate.py")
    sub = parser.add_subparsers(dest="subcommand", required=True)

    p_plan = sub.add_parser("plan")
    p_plan.add_argument("--repo", default=".")
    p_plan.add_argument("--base", default=None)
    p_plan.add_argument("--include-worktree", action="store_true")
    p_plan.add_argument("--out", default=None)
    p_plan.add_argument("--github-output", default=None)
    p_plan.set_defaults(func=cmd_plan)

    p_run = sub.add_parser("run")
    p_run.add_argument("--repo", default=".")
    p_run.add_argument(
        "--lane",
        required=True,
        choices=(
            "local",
            "plan-policy",
            "contracts",
            "contracts-linux",
            "contracts-macos",
            "changed",
        ),
    )
    p_run.add_argument("--base", default=None)
    p_run.add_argument("--plan", default=None)
    p_run.add_argument("--shard", default=None)
    p_run.add_argument("--jobs", type=int, default=0)
    p_run.add_argument("--include-worktree", action="store_true")
    p_run.add_argument("--contracts-only", action="store_true")
    p_run.add_argument("--out", default=None)
    p_run.add_argument("--summary-out", default=None)
    p_run.set_defaults(func=cmd_run)

    p_agg = sub.add_parser("aggregate")
    p_agg.add_argument("--plan", required=True)
    p_agg.add_argument("--verdicts-dir", required=True)
    p_agg.add_argument("--expected-head", default=None)
    p_agg.add_argument("--expected-tree", default=None)
    p_agg.add_argument("--expected-base", default=None)
    p_agg.add_argument("--expected-head-commit", default=None)
    p_agg.add_argument("--event-name", default=None)
    p_agg.add_argument("--pr-number", default=None)
    p_agg.add_argument("--repository-id", default=None)
    p_agg.add_argument("--base-ref", default=None)
    p_agg.add_argument("--run-id", default=None)
    p_agg.add_argument("--run-attempt", default=None)
    p_agg.add_argument("--needs-json", default=None)
    p_agg.add_argument("--producer-manifest", default=None)
    p_agg.add_argument("--expected-producer-json", default=None)
    p_agg.add_argument("--out", default=None)
    p_agg.add_argument("--summary-out", default=None)
    p_agg.set_defaults(func=cmd_aggregate)

    p_prov = sub.add_parser("build-provenance-manifest")
    p_prov.add_argument("--artifacts-dir", required=True)
    p_prov.add_argument("--run-json", required=True)
    p_prov.add_argument("--artifacts-json", required=True)
    p_prov.add_argument("--jobs-json", default=None)
    p_prov.add_argument("--expected-run-id", type=int, default=None)
    p_prov.add_argument("--stage-dir", default=None)
    p_prov.add_argument("--expected-producer-out", default=None)
    p_prov.add_argument("--out", default=None)
    p_prov.set_defaults(func=cmd_build_provenance_manifest)

    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    sys.exit(main())
