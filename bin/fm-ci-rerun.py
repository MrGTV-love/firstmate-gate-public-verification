#!/usr/bin/env python3
"""Typed Stage-2 PR CI auto-rerun gatekeeper (stdlib-only Python 3.9+).

Inspects an authoritative fm-ci-verdict.v1 verdict and workflow run_attempt and
issues `gh run rerun <run-id> --failed` ONLY when:
  - verdict.schema == "fm-ci-verdict.v1"
  - verdict.exit_code == 30 (CI_OUTAGE)
  - run_attempt == 1

Fail-closed guarantees:
  - Live runs always fetch fm-gate-verdict-final and run_attempt directly from
    GitHub for the exact requested --run-id; --verdict and --attempt are
    permitted only with --dry-run.
  - Unreadable, missing, unbound, or non-fm-ci-verdict.v1 verdicts never rerun
    and never fall back to check runs from other workflow runs on the same SHA.
  - PASS (exit 0) -> no rerun (exit 0, action=none).
  - PRODUCT_DEFECT (exit 10, including mixed 10+30 runs) -> never rerun (exit 10).
  - POLICY_REFUSAL (exit 20) -> never rerun (exit 20).
  - CI_OUTAGE (exit 30) with run_attempt == 1 -> rerun --failed once (exit 0).
  - CI_OUTAGE (exit 30) with run_attempt >= 2 -> cap reached, never rerun (exit 30).
"""

from __future__ import annotations

import argparse
import json
import os
import re
import subprocess
import sys
import tempfile
from pathlib import Path
from typing import Any, Dict, List, Optional, Sequence, Tuple

EXIT_PASS = 0
EXIT_USAGE = 2
EXIT_PRODUCT_DEFECT = 10
EXIT_POLICY_REFUSAL = 20
EXIT_CI_OUTAGE = 30

VERDICT_SCHEMA = "fm-ci-verdict.v1"
RERUN_SCHEMA = "fm-ci-rerun.v1"
DEFAULT_ARTIFACT_NAME = "fm-gate-verdict-final"

EXIT_TO_CLASS = {
    EXIT_PASS: "PASS",
    EXIT_PRODUCT_DEFECT: "PRODUCT_DEFECT",
    EXIT_POLICY_REFUSAL: "POLICY_REFUSAL",
    EXIT_CI_OUTAGE: "CI_OUTAGE",
}

CLASS_TO_EXIT = {v: k for k, v in EXIT_TO_CLASS.items()}

EXIT_PRECEDENCE = {
    EXIT_PASS: 0,
    EXIT_CI_OUTAGE: 1,
    EXIT_POLICY_REFUSAL: 2,
    EXIT_PRODUCT_DEFECT: 3,
}

REPO_URL_RE = re.compile(
    r"(?:github\.com[:/])([A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+?)(?:\.git)?$"
)
REPO_SLUG_RE = re.compile(r"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$")


def _run_cmd(cmd: Sequence[str]) -> Tuple[int, str, str]:
    try:
        proc = subprocess.run(
            list(cmd),
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
        )
        return proc.returncode, proc.stdout or "", proc.stderr or ""
    except OSError as exc:
        return 127, "", str(exc)


def resolve_repo(explicit_repo: Optional[str]) -> Optional[str]:
    if explicit_repo:
        slug = explicit_repo.strip()
        return slug if REPO_SLUG_RE.match(slug) else None

    env_repo = os.environ.get("GITHUB_REPOSITORY", "").strip()
    if env_repo and REPO_SLUG_RE.match(env_repo):
        return env_repo

    rc, out, _ = _run_cmd(
        ["gh", "repo", "view", "--json", "nameWithOwner", "--jq", ".nameWithOwner"]
    )
    if rc == 0:
        cand = out.strip().splitlines()[0].strip() if out.strip() else ""
        if cand.startswith("{"):
            try:
                parsed = json.loads(out)
                if isinstance(parsed, dict):
                    cand = str(parsed.get("nameWithOwner", "")).strip()
            except json.JSONDecodeError:
                cand = ""
        if REPO_SLUG_RE.match(cand):
            return cand

    rc, out, _ = _run_cmd(["git", "remote", "get-url", "origin"])
    if rc == 0 and out.strip():
        m = REPO_URL_RE.search(out.strip())
        if m:
            return m.group(1)

    return None


def validate_verdict(raw: Any) -> Tuple[Optional[Dict[str, Any]], Optional[str]]:
    if not isinstance(raw, dict):
        return None, "verdict payload is not a JSON object"
    if raw.get("schema") != VERDICT_SCHEMA:
        return (
            None,
            f"unsupported verdict schema {raw.get('schema')!r} (expected {VERDICT_SCHEMA!r})",
        )

    raw_exit = raw.get("exit_code")
    if isinstance(raw_exit, bool) or not isinstance(raw_exit, int):
        return None, f"verdict exit_code must be an integer, got {raw_exit!r}"
    if raw_exit not in EXIT_TO_CLASS:
        return None, f"verdict exit_code {raw_exit} is not in {{0, 10, 20, 30}}"

    expected_class = EXIT_TO_CLASS[raw_exit]
    raw_class = raw.get("class")
    if raw_class is not None and raw_class != expected_class:
        return (
            None,
            f"verdict class {raw_class!r} disagrees with exit_code {raw_exit} ({expected_class})",
        )

    # Defense-in-depth: enforce PRODUCT_DEFECT > POLICY_REFUSAL > CI_OUTAGE > PASS
    # if child checks are present in the verdict payload.
    effective_exit = raw_exit
    checks = raw.get("checks")
    if isinstance(checks, list):
        for chk in checks:
            if not isinstance(chk, dict):
                continue
            chk_exit = chk.get("exit_code")
            if isinstance(chk_exit, bool) or not isinstance(chk_exit, int):
                chk_cls = chk.get("class")
                chk_exit = CLASS_TO_EXIT.get(chk_cls) if isinstance(chk_cls, str) else None
            if chk_exit in EXIT_PRECEDENCE:
                if EXIT_PRECEDENCE[chk_exit] > EXIT_PRECEDENCE[effective_exit]:
                    effective_exit = chk_exit

    normalized = dict(raw)
    normalized["exit_code"] = effective_exit
    normalized["class"] = EXIT_TO_CLASS[effective_exit]
    return normalized, None


def load_verdict_from_file(path: Path) -> Tuple[Optional[Dict[str, Any]], Optional[str], int]:
    try:
        text = path.read_text(encoding="utf-8")
    except OSError as exc:
        return None, f"cannot read verdict file {path}: {exc}", EXIT_CI_OUTAGE

    try:
        parsed = json.loads(text)
    except json.JSONDecodeError as exc:
        return None, f"malformed JSON in verdict file {path}: {exc}", EXIT_POLICY_REFUSAL

    verdict, err = validate_verdict(parsed)
    if err:
        return None, err, EXIT_POLICY_REFUSAL
    return verdict, None, EXIT_PASS


def fetch_run_metadata(repo: str, run_id: str) -> Tuple[Optional[Dict[str, Any]], Optional[str]]:
    rc, out, err = _run_cmd(["gh", "api", f"repos/{repo}/actions/runs/{run_id}"])
    if rc != 0:
        msg = err.strip() or out.strip() or f"gh api exited {rc}"
        return None, f"failed to query run metadata for {repo} run {run_id}: {msg}"

    stripped = out.strip()

    try:
        parsed = json.loads(stripped)
    except json.JSONDecodeError as exc:
        return None, f"malformed JSON from gh api runs/{run_id}: {exc}"

    if not isinstance(parsed, dict):
        return None, f"unexpected non-object run metadata from gh api runs/{run_id}"
    if type(parsed.get("id")) is not int or str(parsed["id"]) != run_id:
        return None, f"GitHub API did not identify requested run {run_id}"
    if type(parsed.get("run_attempt")) is not int or parsed["run_attempt"] < 1:
        return None, f"invalid run_attempt for run {run_id}"
    return parsed, None


def verify_verdict_run_binding(
    verdict: Dict[str, Any],
    run_id: str,
    run_attempt: Optional[int] = None,
) -> Optional[str]:
    raw_run_id = verdict.get("run_id")
    if raw_run_id is not None:
        if isinstance(raw_run_id, bool) or str(raw_run_id).strip() != run_id:
            return (
                f"verdict run_id {raw_run_id!r} does not match requested "
                f"run_id {run_id!r}"
            )

    raw_attempt = verdict.get("run_attempt")
    if raw_attempt is not None:
        if isinstance(raw_attempt, bool) or not isinstance(raw_attempt, int) or raw_attempt < 1:
            return f"verdict run_attempt must be a positive integer, got {raw_attempt!r}"
        if run_attempt is not None and raw_attempt != run_attempt:
            return (
                f"verdict run_attempt {raw_attempt} does not match "
                f"run_attempt {run_attempt}"
            )

    return None


def fetch_verdict_via_gh(
    run_id: str,
    repo: str,
    attempt: int,
) -> Tuple[Optional[Dict[str, Any]], Optional[str], int]:
    """Retrieve only the named final verdict of this run and attempt.

    Never falls back to other runs or check runs on the same head SHA.
    Returns (verdict, error_message, failure_exit_code).
    """
    artifact = f"{DEFAULT_ARTIFACT_NAME}-a{attempt}"
    with tempfile.TemporaryDirectory(prefix="fm-ci-rerun-") as tmp:
        rc, _, dl_err = _run_cmd([
            "gh", "run", "download", run_id, "-n", artifact, "-D", tmp, "-R", repo,
        ])
        if rc == 0:
            path = Path(tmp) / "verdict-final.json"
            if not path.is_file() or path.is_symlink():
                return None, f"{artifact} missing verdict-final.json", EXIT_POLICY_REFUSAL
            return load_verdict_from_file(path)

    return (
        None,
        f"cannot retrieve {artifact} artifact for run {run_id}: {dl_err.strip()}",
        EXIT_CI_OUTAGE,
    )


def emit_result(result: Dict[str, Any], as_json: bool) -> None:
    if as_json:
        sys.stdout.write(json.dumps(result, indent=2) + "\n")
        return

    action = result["action"]
    run_id = result["run_id"]
    v_cls = result.get("verdict_class") or "UNKNOWN"
    attempt = result.get("run_attempt")
    attempt_str = f" attempt={attempt}" if attempt is not None else ""
    cmd = result.get("command") or ""
    reason = result.get("reason") or ""

    if action == "rerun-issued" and result.get("dry_run"):
        sys.stdout.write(f"dry-run: {cmd}\n")
    else:
        line = f"fm-ci-rerun: run={run_id} class={v_cls}{attempt_str} action={action}"
        if reason:
            line += f" ({reason})"
        sys.stdout.write(line + "\n")


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="fm-ci-rerun.py",
        description=(
            "Typed Stage-2 PR CI auto-rerun gatekeeper: retries ONLY exit 30 "
            "(CI_OUTAGE) on run_attempt == 1 with a 1-retry-total cap."
        ),
    )
    parser.add_argument(
        "--run-id",
        required=True,
        help="GitHub Actions workflow run ID to evaluate.",
    )
    parser.add_argument(
        "--repo",
        default=None,
        help="Target repository in owner/repo format (auto-resolved if omitted).",
    )
    parser.add_argument(
        "--verdict",
        default=None,
        help="Optional local fm-ci-verdict.v1 JSON path (only permitted with --dry-run).",
    )
    parser.add_argument(
        "--attempt",
        type=int,
        default=None,
        help="Optional run_attempt override (only permitted with --dry-run; live runs always query gh api).",
    )
    parser.add_argument(
        "--dry-run",
        action="store_true",
        help="Print the exact rerun command without executing gh run rerun.",
    )
    parser.add_argument(
        "--json",
        action="store_true",
        help="Emit structured fm-ci-rerun.v1 JSON output.",
    )
    return parser


def main(argv: Optional[Sequence[str]] = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    run_id = str(args.run_id).strip()
    if not run_id or not run_id.isdigit():
        print(f"usage error: --run-id must be a positive integer, got {args.run_id!r}", file=sys.stderr)
        return EXIT_USAGE

    if args.attempt is not None and args.attempt < 1:
        print(f"usage error: --attempt must be >= 1, got {args.attempt}", file=sys.stderr)
        return EXIT_USAGE

    if args.repo is not None and not REPO_SLUG_RE.match(args.repo.strip()):
        print(f"usage error: --repo must be owner/repo, got {args.repo!r}", file=sys.stderr)
        return EXIT_USAGE

    if not args.dry_run and (args.attempt is not None or args.verdict is not None):
        bad_flags: List[str] = []
        if args.verdict is not None:
            bad_flags.append("--verdict")
        if args.attempt is not None:
            bad_flags.append("--attempt")
        print(
            f"usage error: {', '.join(bad_flags)} may only be used with --dry-run",
            file=sys.stderr,
        )
        return EXIT_USAGE

    explicit_repo = args.repo.strip() if args.repo else None
    resolved_repo: Optional[str] = explicit_repo
    run_attempt = args.attempt

    def make_result(
        action: str,
        exit_code: int,
        reason: str,
        *,
        verdict_class: Optional[str] = None,
        verdict_exit_code: Optional[int] = None,
        run_attempt: Optional[int] = args.attempt,
        rerun: bool = False,
        command: Optional[str] = None,
    ) -> Dict[str, Any]:
        return {
            "schema": RERUN_SCHEMA,
            "run_id": run_id,
            "repo": resolved_repo,
            "verdict_class": verdict_class,
            "verdict_exit_code": verdict_exit_code,
            "run_attempt": run_attempt,
            "action": action,
            "rerun": rerun,
            "dry_run": bool(args.dry_run),
            "command": command,
            "exit_code": exit_code,
            "reason": reason,
        }

    def current_attempt() -> int:
        nonlocal resolved_repo
        resolved_repo = resolved_repo or resolve_repo(None)
        if not resolved_repo:
            raise ValueError("cannot resolve repository to query run_attempt")
        metadata, reason = fetch_run_metadata(resolved_repo, run_id)
        if metadata is None:
            raise ValueError(reason)
        return metadata["run_attempt"]

    # 1. Load and validate authoritative verdict (fail-closed).
    if args.verdict:
        verdict, err, fail_rc = load_verdict_from_file(Path(args.verdict))
    else:
        try:
            run_attempt = current_attempt()
        except ValueError as exc:
            emit_result(make_result("refuse-unknown-attempt", EXIT_CI_OUTAGE, str(exc)), args.json)
            return EXIT_CI_OUTAGE
        verdict, err, fail_rc = fetch_verdict_via_gh(run_id, resolved_repo, run_attempt)

    if verdict is None:
        action = (
            "refuse-invalid-verdict"
            if fail_rc == EXIT_POLICY_REFUSAL
            else "refuse-unreadable-verdict"
        )
        res = make_result(action, fail_rc, err or "unreadable verdict")
        emit_result(res, args.json)
        return fail_rc

    binding_err = verify_verdict_run_binding(verdict, run_id, run_attempt)
    if binding_err is not None:
        res = make_result("refuse-invalid-verdict", EXIT_POLICY_REFUSAL, binding_err)
        emit_result(res, args.json)
        return EXIT_POLICY_REFUSAL

    v_exit = int(verdict["exit_code"])
    v_class = str(verdict["class"])

    # 2. Enforce strict typed decision matrix.
    if v_exit == EXIT_PASS:
        res = make_result(
            "none",
            EXIT_PASS,
            "verdict is PASS; no rerun needed",
            verdict_class=v_class,
            verdict_exit_code=v_exit,
        )
        emit_result(res, args.json)
        return EXIT_PASS

    if v_exit == EXIT_PRODUCT_DEFECT:
        res = make_result(
            "refuse-product-defect",
            EXIT_PRODUCT_DEFECT,
            "PRODUCT_DEFECT (exit 10); never auto-rerun product defects",
            verdict_class=v_class,
            verdict_exit_code=v_exit,
        )
        emit_result(res, args.json)
        return EXIT_PRODUCT_DEFECT

    if v_exit == EXIT_POLICY_REFUSAL:
        res = make_result(
            "refuse-policy",
            EXIT_POLICY_REFUSAL,
            "POLICY_REFUSAL (exit 20); never auto-rerun policy refusals",
            verdict_class=v_class,
            verdict_exit_code=v_exit,
        )
        emit_result(res, args.json)
        return EXIT_POLICY_REFUSAL

    # A local dry-run fixture may omit --attempt. Only outage decisions need it.
    if run_attempt is None:
        try:
            run_attempt = current_attempt()
        except ValueError as exc:
            emit_result(make_result("refuse-unknown-attempt", EXIT_CI_OUTAGE, str(exc)), args.json)
            return EXIT_CI_OUTAGE
        binding_err = verify_verdict_run_binding(verdict, run_id, run_attempt)
        if binding_err:
            emit_result(make_result("refuse-invalid-verdict", EXIT_POLICY_REFUSAL, binding_err), args.json)
            return EXIT_POLICY_REFUSAL

    if run_attempt >= 2:
        res = make_result(
            "cap-reached",
            EXIT_CI_OUTAGE,
            f"CI_OUTAGE on run_attempt {run_attempt}; 1-retry-total cap reached for this revision",
            verdict_class=v_class,
            verdict_exit_code=v_exit,
            run_attempt=run_attempt,
        )
        emit_result(res, args.json)
        return EXIT_CI_OUTAGE

    # run_attempt == 1 and v_exit == 30 -> issue single --failed rerun.
    rerun_cmd = ["gh", "run", "rerun", run_id, "--failed"]
    if resolved_repo:
        rerun_cmd.extend(["--repo", resolved_repo])
    cmd_str = " ".join(rerun_cmd)

    if args.dry_run:
        res = make_result(
            "rerun-issued",
            EXIT_PASS,
            "dry-run: eligible attempt-1 CI_OUTAGE rerun",
            verdict_class=v_class,
            verdict_exit_code=v_exit,
            run_attempt=run_attempt,
            rerun=True,
            command=cmd_str,
        )
        emit_result(res, args.json)
        return EXIT_PASS

    rc, _, err = _run_cmd(rerun_cmd)
    if rc != 0:
        res = make_result(
            "rerun-failed",
            EXIT_CI_OUTAGE,
            f"gh run rerun exited {rc}: {err.strip()}",
            verdict_class=v_class,
            verdict_exit_code=v_exit,
            run_attempt=run_attempt,
            rerun=False,
            command=cmd_str,
        )
        emit_result(res, args.json)
        return EXIT_CI_OUTAGE

    res = make_result(
        "rerun-issued",
        EXIT_PASS,
        "issued single --failed rerun for attempt-1 CI_OUTAGE",
        verdict_class=v_class,
        verdict_exit_code=v_exit,
        run_attempt=run_attempt,
        rerun=True,
        command=cmd_str,
    )
    emit_result(res, args.json)
    return EXIT_PASS


if __name__ == "__main__":
    sys.exit(main())
