#!/usr/bin/env python3
"""Universal immutable Definition-of-Done contract and isolated assessment outcome registry.

Usage:
  fm-dod-registry.py register --dod-id ID --contract PATH --stage STAGE --repo REPO
    [--linear-id ID] [--task-id ID] [--capability-ids CSV] [--slice-id ID]
    [--reviewer-model MODEL] [--approved-by WHO] [--supersedes-dod-id ID]
    [--tier0] [--scope home|repo] [--repo-root PATH] [--registry PATH] [--json]
  fm-dod-registry.py resolve DOD_ID [--scope home|repo] [--repo-root PATH] [--registry PATH] [--json]
  fm-dod-registry.py record-outcome --dod-id ID --verdict PASS|FAIL|BLOCKED|UNVERIFIED
    --repo REPO --commit-sha SHA --surface-tree-sha SHA
    --reader-model MODEL --author-families CSV_OR_JSON --skill-receipt-sha256 SHA64
    [--isolated|--no-isolated] [--round N] [--pr-url URL] [--v3-evidence-receipt-sha SHA]
    [--criteria-grades JSON] [--assumption-grades JSON] [--failure-fingerprints JSON_OR_CSV]
    [--regression-fixture-path PATH] [--override-reason TEXT] [--report-path PATH]
    [--diff-path PATH] [--serialize-fixture]
    [--scope home|repo] [--repo-root PATH] [--registry PATH] [--json]
  fm-dod-registry.py verify-carryover (--dod-id ID | --contract-sha256 SHA64)
    (--surface-tree-sha SHA | --repo-root PATH --commit REV)
    [--author-families CSV_OR_JSON] [--scope home|repo] [--repo-root PATH]
    [--registry PATH] [--json]
  fm-dod-registry.py render [--scope home|repo] [--repo-root PATH] [--registry PATH] [--json]

Storage and immutability:
  - Home-private scope (--scope home, default): contracts live at <FM_HOME>/data/dod/<DOD-ID>.md,
    ledger at <FM_HOME>/data/dod/dod-registry.jsonl, and regression fixtures at
    <FM_HOME>/data/regression-fixtures/.
  - Repo-tracked scope (--scope repo --repo-root <repo>): contracts live at
    <repo>/docs/canon/.build-ledger/dod/<DOD-ID>.md, ledger at
    <repo>/docs/canon/.build-ledger/dod/dod-registry.jsonl, and regression fixtures at
    <repo>/docs/canon/.build-ledger/regression-fixtures/.
  - Revisions use -r1, -r2, ... on amendment (--supersedes-dod-id) and never overwrite prior
    revisions. register runs check_contract.py --stage export and fails closed on invalid or
    pending contracts. resolve re-hashes contract_path and fails closed with
    CONTRACT_DRIFT_UNREGISTERED if even 1 byte changed without a new -r<N> registration.
  - Every FAIL outcome or non-empty override_reason automatically serializes an immutable
    regression fixture (input_state, contract, bad_output, override_reason) and populates
    regression_fixture_path on the appended event="assessed" row.
  - All JSONL appends use locked O_APPEND + O_NOFOLLOW + fsync (schema_version: "fm-dod-registry.v1").
"""

from __future__ import annotations

import argparse
import contextlib
from datetime import datetime, timezone
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import stat
import subprocess
import sys

BIN = Path(__file__).resolve().parent
REPO = BIN.parent
CHECK_CONTRACT = REPO / "skills" / "define-done-and-grading" / "scripts" / "check_contract.py"
SCHEMA_VERSION = "fm-dod-registry.v1"
FIXTURE_SCHEMA_VERSION = "fm-regression-fixture.v1"
VALID_STAGES = ("design", "prototype", "test-lock", "implementation", "live-activation")
VALID_VERDICTS = ("PASS", "FAIL", "BLOCKED", "UNVERIFIED")
DOD_ID_RE = re.compile(r"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}$")
HEX_SHA_RE = re.compile(r"^[0-9a-f]{40}|[0-9a-f]{64}$")
HEX_SHA64_RE = re.compile(r"^[0-9a-f]{64}$")

_CHECK_CONTRACT_MOD = []
_REVIEW_RECORD_MOD = []
_REVIEW_RUNNER_MOD = []


class RegistryError(Exception):
    """Typed registry error with stable machine code and exit status."""

    def __init__(self, code: str, message: str, exit_code: int = 1):
        super().__init__(message)
        self.code = code
        self.exit_code = exit_code


def _load_check_contract():
    if not _CHECK_CONTRACT_MOD:
        if not CHECK_CONTRACT.is_file():
            raise RegistryError("CHECK_CONTRACT_MISSING", f"check_contract.py is missing at {CHECK_CONTRACT}", 2)
        spec = importlib.util.spec_from_file_location("fm_check_contract", CHECK_CONTRACT)
        module = importlib.util.module_from_spec(spec)
        sys.modules["fm_check_contract"] = module
        spec.loader.exec_module(module)
        _CHECK_CONTRACT_MOD.append(module)
    return _CHECK_CONTRACT_MOD[0]


def _load_review_record():
    if not _REVIEW_RECORD_MOD:
        rr = BIN / "fm-review-record.py"
        if not rr.is_file():
            raise RegistryError("REVIEW_RECORD_MISSING", f"fm-review-record.py is missing at {rr}", 2)
        spec = importlib.util.spec_from_file_location("fm_review_record_for_dod", rr)
        module = importlib.util.module_from_spec(spec)
        sys.modules["fm_review_record_for_dod"] = module
        spec.loader.exec_module(module)
        _REVIEW_RECORD_MOD.append(module)
    return _REVIEW_RECORD_MOD[0]


def _load_review_runner():
    if not _REVIEW_RUNNER_MOD:
        rr = BIN / "fm-review-runner.py"
        if not rr.is_file():
            raise RegistryError("REVIEW_RUNNER_MISSING", f"fm-review-runner.py is missing at {rr}", 2)
        spec = importlib.util.spec_from_file_location("fm_review_runner_for_dod", rr)
        module = importlib.util.module_from_spec(spec)
        sys.modules["fm_review_runner_for_dod"] = module
        spec.loader.exec_module(module)
        _REVIEW_RUNNER_MOD.append(module)
    return _REVIEW_RUNNER_MOD[0]


def verify_mandatory_pass_grades(reg_row: dict, criteria_grades: dict[str, str]) -> None:
    """Require every mandatory criterion in the registered contract to be graded Passed."""
    missing_or_failed = []
    for item in reg_row.get("criteria_manifest") or []:
        cid = item.get("id", "")
        tier = str(item.get("tier", "")).lower()
        if not cid or tier != "mandatory":
            continue
        grade = str((criteria_grades or {}).get(cid, "")).strip()
        if grade != "Passed":
            missing_or_failed.append(f"{cid}={grade or 'missing'}")
    if missing_or_failed:
        raise RegistryError(
            "CARRYOVER_MANDATORY_CRITERION_NOT_PASSED",
            f"PASS outcome invalid because mandatory criteria did not pass: {', '.join(missing_or_failed)}",
            1,
        )


def verify_isolated_pass_artifacts(
    report_path_str: str,
    expected_receipt_sha: str,
    reader_model: str,
    expected_report_sha: str = "",
    expected_contract_sha: str = "",
    expected_target_shas: tuple[str, ...] = (),
) -> tuple[str, str, str]:
    """Re-hash report.md and sibling session-record.jsonl and verify PASS verdict, target/contract binding, skill load, and served model."""
    if not report_path_str:
        raise RegistryError(
            "CARRYOVER_UNVERIFIED_RECEIPT",
            "isolated PASS requires a readable --report-path beside session-record.jsonl",
            1,
        )
    report_path = Path(report_path_str)
    try:
        report_bytes = read_regular_file_bytes(report_path, "review report")
    except RegistryError as exc:
        raise RegistryError(
            "CARRYOVER_REPORT_TAMPERED",
            f"isolated review report is missing or unreadable at {report_path}: {exc}",
            1,
        ) from exc
    if not report_bytes.strip():
        raise RegistryError("CARRYOVER_REPORT_TAMPERED", f"isolated review report is empty: {report_path}", 1)
    report_sha = sha256_bytes(report_bytes)
    if expected_report_sha and report_sha != expected_report_sha.lower():
        raise RegistryError(
            "CARRYOVER_REPORT_TAMPERED",
            f"review report {report_path} changed after PASS (expected {expected_report_sha[:12]}, got {report_sha[:12]})",
            1,
        )

    # Bind report verdict and head to the claimed PASS target (prevents replaying a FAIL or another tree's report).
    report_lines = [ln.strip() for ln in report_bytes.decode("utf-8", errors="replace").splitlines() if ln.strip()]
    if not report_lines:
        raise RegistryError("CARRYOVER_REPORT_TAMPERED", f"isolated review report is blank: {report_path}", 1)
    m_first = re.match(r"^VERDICT:\s*PASS\s+head=([0-9a-f]{40}|[0-9a-f]{64})$", report_lines[0], re.IGNORECASE)
    m_last = re.match(r"^VERDICT:\s*PASS$", report_lines[-1], re.IGNORECASE)
    if not m_first or not m_last:
        raise RegistryError(
            "CARRYOVER_UNVERIFIED_RECEIPT",
            f"review report at {report_path} does not carry VERDICT: PASS head=<sha> ... VERDICT: PASS",
            1,
        )
    report_head = m_first.group(1).lower()
    norm_targets = {s.lower() for s in expected_target_shas if s}
    if norm_targets and report_head not in norm_targets:
        raise RegistryError(
            "CARRYOVER_UNVERIFIED_RECEIPT",
            f"review report head={report_head[:12]} does not match target binding {sorted(t[:12] for t in norm_targets)}",
            1,
        )

    receipt_path = report_path.parent / "session-record.jsonl"
    try:
        receipt_bytes = read_regular_file_bytes(receipt_path, "session-record.jsonl skill receipt")
    except RegistryError as exc:
        raise RegistryError(
            "CARRYOVER_UNVERIFIED_RECEIPT",
            f"missing or unreadable session-record.jsonl beside {report_path}: {exc}",
            1,
        ) from exc
    if not receipt_bytes.strip():
        raise RegistryError("CARRYOVER_UNVERIFIED_RECEIPT", f"session-record.jsonl is empty: {receipt_path}", 1)
    actual_receipt_sha = sha256_bytes(receipt_bytes)
    if actual_receipt_sha != expected_receipt_sha.lower():
        raise RegistryError(
            "CARRYOVER_RECEIPT_MISMATCH",
            f"session-record.jsonl sha256 ({actual_receipt_sha[:12]}) does not match recorded skill_receipt_sha256 ({expected_receipt_sha[:12]})",
            1,
        )

    receipt_text = receipt_bytes.decode("utf-8", errors="replace")
    entries = []
    try:
        for raw_line in receipt_text.splitlines():
            if not raw_line.strip():
                continue
            obj = json.loads(raw_line)
            if not isinstance(obj, dict):
                raise RegistryError("CARRYOVER_UNVERIFIED_RECEIPT", f"session-record.jsonl contains non-object entry: {receipt_path}", 1)
            entries.append(obj)
    except (UnicodeError, ValueError) as exc:
        raise RegistryError("CARRYOVER_UNVERIFIED_RECEIPT", f"session-record.jsonl is malformed JSONL: {exc}", 1) from exc
    if not entries:
        raise RegistryError("CARRYOVER_UNVERIFIED_RECEIPT", f"session-record.jsonl has no JSON records: {receipt_path}", 1)

    if expected_contract_sha and expected_contract_sha.lower() not in receipt_text.lower():
        raise RegistryError(
            "CARRYOVER_UNVERIFIED_RECEIPT",
            f"session-record.jsonl is not bound to contract sha256 {expected_contract_sha[:12]}",
            1,
        )
    if norm_targets and not any(t in receipt_text.lower() for t in norm_targets):
        raise RegistryError(
            "CARRYOVER_UNVERIFIED_RECEIPT",
            f"session-record.jsonl is not bound to target {sorted(t[:12] for t in norm_targets)}",
            1,
        )

    runner_mod = _load_review_runner()
    expected_family = derive_model_family(reader_model)
    verified_harness = False
    served_seen: list[str] = []
    for harness_cls in runner_mod.HARNESSES.values():
        loads = harness_cls.loads(entries)
        served = harness_cls.served(entries)
        if served:
            served_seen.extend(served)
        if loads and served:
            served_fams = {derive_model_family(m) for m in served}
            if reader_model in served or (expected_family != "unknown" and expected_family in served_fams):
                verified_harness = True
                break
    if not verified_harness:
        raise RegistryError(
            "CARRYOVER_UNVERIFIED_RECEIPT",
            f"session-record.jsonl does not prove assess-done-and-grade load by {reader_model} (served={sorted(set(served_seen))})",
            1,
        )
    return report_sha, str(receipt_path), actual_receipt_sha


def derive_model_family(model_id: str) -> str:
    rr = _load_review_record()
    try:
        return rr.model(model_id, "reader_model")
    except rr.RecordError as exc:
        raise RegistryError("INVALID_MODEL", str(exc), 2) from exc


def utc_now_iso() -> str:
    return datetime.now(timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")


def read_regular_file_bytes(path: Path, label: str = "file") -> bytes:
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(str(path), flags)
    except FileNotFoundError as exc:
        raise RegistryError("FILE_NOT_FOUND", f"{label} does not exist: {path}", 1) from exc
    except OSError as exc:
        raise RegistryError("FILE_UNREADABLE", f"{label} cannot be opened safely (symlink or permission error): {path} ({exc})", 1) from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise RegistryError("NOT_REGULAR_FILE", f"{label} must be a regular non-symlink file: {path}", 2)
        with os.fdopen(fd, "rb", closefd=True) as handle:
            fd = -1
            data = handle.read()
        if b"\x00" in data:
            raise RegistryError("NUL_BYTES", f"{label} contains NUL bytes: {path}", 2)
        return data
    finally:
        if fd >= 0:
            with contextlib.suppress(OSError):
                os.close(fd)


def sha256_bytes(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def resolve_storage_paths(scope: str, repo_root: str | None, registry_override: str | None) -> tuple[Path, Path, Path]:
    """Return (dod_dir, registry_path, fixtures_dir)."""
    if scope == "repo":
        if not repo_root:
            raise RegistryError("INVALID_INPUT", "--repo-root is required when --scope repo", 2)
        root = Path(repo_root).resolve()
        if not root.is_dir():
            raise RegistryError("INVALID_INPUT", f"--repo-root does not exist: {repo_root}", 2)
        ledger_root = root / "docs" / "canon" / ".build-ledger"
        dod_dir = ledger_root / "dod"
        fixtures_dir = ledger_root / "regression-fixtures"
    else:
        fm_home = os.environ.get("FM_HOME", "").strip()
        data_override = os.environ.get("FM_DATA_OVERRIDE", "").strip()
        if data_override:
            data_dir = Path(data_override)
        elif fm_home:
            data_dir = Path(fm_home) / "data"
        else:
            data_dir = REPO / "data"
        if not data_dir.is_absolute():
            raise RegistryError("INVALID_INPUT", f"resolved data directory must be absolute: {data_dir}", 2)
        dod_dir = data_dir / "dod"
        fixtures_dir = data_dir / "regression-fixtures"

    reg_env = os.environ.get("FM_DOD_REGISTRY", "").strip()
    reg_raw = registry_override or reg_env
    if reg_raw:
        registry_path = Path(reg_raw)
        if not registry_path.is_absolute():
            registry_path = Path.cwd() / registry_path
        dod_dir = registry_path.parent
        fixtures_dir = dod_dir.parent / "regression-fixtures"
    else:
        registry_path = dod_dir / "dod-registry.jsonl"
    return dod_dir, registry_path, fixtures_dir


@contextlib.contextmanager
def open_registry(registry_path: Path, write: bool):
    if write:
        registry_path.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    flags = os.O_RDWR | os.O_APPEND | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    if write:
        flags |= os.O_CREAT
    try:
        fd = os.open(str(registry_path), flags, 0o600)
    except FileNotFoundError:
        if write:
            raise
        yield None
        return
    except OSError as exc:
        raise RegistryError("REGISTRY_UNAVAILABLE", f"cannot open registry {registry_path}: {exc}", 1) from exc
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode) or st.st_nlink != 1:
            raise RegistryError("REGISTRY_UNSAFE", f"registry must be a regular single-link file: {registry_path}", 1)
        fcntl.flock(fd, fcntl.LOCK_EX if write else fcntl.LOCK_SH)
        yield fd
    finally:
        os.close(fd)


def read_all_rows(fd) -> list[dict]:
    if fd is None:
        return []
    rows = []
    with os.fdopen(os.dup(fd), "rb") as stream:
        stream.seek(0)
        for lineno, raw in enumerate(stream, start=1):
            if not raw.endswith(b"\n"):
                raise RegistryError("REGISTRY_CORRUPT", f"dod-registry.jsonl line {lineno} is incomplete (missing newline)", 1)
            try:
                row = json.loads(raw.decode("utf-8"))
            except (UnicodeError, ValueError) as exc:
                raise RegistryError("REGISTRY_CORRUPT", f"dod-registry.jsonl line {lineno} is invalid JSON: {exc}", 1) from exc
            if not isinstance(row, dict) or row.get("schema_version") != SCHEMA_VERSION:
                raise RegistryError("REGISTRY_CORRUPT", f"dod-registry.jsonl line {lineno} has unsupported schema_version", 1)
            rows.append(row)
    return rows


def append_row(fd, row: dict) -> None:
    payload = (json.dumps(row, separators=(",", ":"), ensure_ascii=True) + "\n").encode("ascii")
    written = os.write(fd, payload)
    if written != len(payload):
        raise RegistryError("PARTIAL_WRITE", "partial write to dod-registry.jsonl; preserve history before retrying", 1)
    os.fsync(fd)


def parse_csv_or_json_list(raw: str | None) -> list[str]:
    if not raw or not raw.strip():
        return []
    s = raw.strip()
    if s.startswith("["):
        try:
            parsed = json.loads(s)
        except ValueError as exc:
            raise RegistryError("INVALID_INPUT", f"expected JSON list or CSV, got invalid JSON: {exc}", 2) from exc
        if not isinstance(parsed, list) or any(not isinstance(x, str) for x in parsed):
            raise RegistryError("INVALID_INPUT", "JSON list must contain strings only", 2)
        return [x.strip() for x in parsed if x.strip()]
    return [part.strip() for part in s.split(",") if part.strip()]


def parse_json_dict(raw: str | None, field_name: str) -> dict[str, str]:
    if not raw or not raw.strip():
        return {}
    try:
        parsed = json.loads(raw)
    except ValueError as exc:
        raise RegistryError("INVALID_INPUT", f"{field_name} must be a JSON object: {exc}", 2) from exc
    if not isinstance(parsed, dict):
        raise RegistryError("INVALID_INPUT", f"{field_name} must be a JSON object", 2)
    return {str(k): str(v) for k, v in parsed.items()}


def run_check_contract_export(contract_path: Path, repo_root: Path | None) -> dict:
    if not CHECK_CONTRACT.is_file():
        raise RegistryError("CHECK_CONTRACT_MISSING", f"check_contract.py missing at {CHECK_CONTRACT}", 2)
    cmd = [sys.executable, str(CHECK_CONTRACT), str(contract_path), "--stage", "export", "--json"]
    if repo_root is not None:
        cmd.extend(["--repo-root", str(repo_root)])
    proc = subprocess.run(cmd, capture_output=True, text=True, check=False)
    try:
        payload = json.loads(proc.stdout)
    except ValueError as exc:
        detail = (proc.stderr.strip() or proc.stdout.strip() or f"exit {proc.returncode}")[:300]
        raise RegistryError("CONTRACT_CHECK_ERROR", f"check_contract.py --stage export failed to emit JSON: {detail}", 1) from exc
    if proc.returncode != 0 or not isinstance(payload, dict) or payload.get("ok") is not True:
        issues = payload.get("issues", []) if isinstance(payload, dict) else []
        errs = [f"{i.get('code')}: {i.get('message')}" for i in issues if i.get("severity") == "error"]
        summary = "; ".join(errs[:5]) if errs else f"exit {proc.returncode}"
        raise RegistryError("CONTRACT_EXPORT_INVALID", f"check_contract.py --stage export rejected {contract_path}: {summary}", 1)
    return payload


def extract_contract_metadata(raw_text: str) -> tuple[list[dict], list[str], str, str]:
    """Return (criteria_manifest, assumptions, contract_review_exit, reviewer_model_from_contract)."""
    cc = _load_check_contract()
    sections, _, cards, _, _ = cc.parse_sections_and_cards(raw_text)
    criteria_manifest = []
    for card in cards:
        auth_raw = (card.fields.get("Authority") or "").strip()
        auth_tokens, _ = cc.parse_authority_strict(auth_raw)
        authority = "; ".join(sorted(auth_tokens)) if auth_tokens else auth_raw
        criteria_manifest.append({
            "id": card.cid,
            "tier": card.tier,
            "authority": authority,
        })
    assumptions: list[str] = []
    for _, line in sections.get("Assumptions", []):
        m = cc.ASSUMPTION_ROW_RE.match(line.strip())
        if m:
            aid = m.group("id1") or m.group("id2") or m.group("id3")
            if aid and aid not in assumptions:
                assumptions.append(aid)
    exit_tok = cc._extract_contract_exit(raw_text) or ""
    reviewer_in_doc = ""
    for _, line in sections.get("Contract Review", []):
        m_rev = re.match(r"^-\s+\*{0,2}Reviewer\*{0,2}:\s*(.+?)\s*$", line, re.IGNORECASE)
        if m_rev:
            reviewer_in_doc = m_rev.group(1).strip()
    return criteria_manifest, assumptions, exit_tok, reviewer_in_doc


def git_rev_parse(repo_root: Path, rev: str) -> str:
    proc = subprocess.run(
        ["git", "-C", str(repo_root), "rev-parse", "--verify", rev],
        capture_output=True, text=True, check=False,
        env={**os.environ, "GIT_NO_REPLACE_OBJECTS": "1", "GIT_GRAFT_FILE": os.devnull},
    )
    if proc.returncode != 0 or not proc.stdout.strip():
        raise RegistryError("GIT_REV_ERROR", f"git rev-parse {rev} failed in {repo_root}: {proc.stderr.strip()}", 2)
    return proc.stdout.strip()


def write_immutable_contract(dest: Path, raw_bytes: bytes) -> None:
    if os.path.lexists(str(dest)):
        raise RegistryError(
            "DOD_REVISION_IMMUTABLE",
            f"contract revision already exists at {dest}; mint a new -r<N> DOD-ID with --supersedes-dod-id",
            2,
        )
    dest.parent.mkdir(mode=0o755, parents=True, exist_ok=True)
    tmp = dest.with_name(f".{dest.name}.{os.getpid()}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, "O_NOFOLLOW", 0), 0o644)
    try:
        with os.fdopen(fd, "wb", closefd=True) as fh:
            fd = -1
            fh.write(raw_bytes)
            fh.flush()
            os.fsync(fh.fileno())
        os.chmod(str(tmp), 0o444)
        os.link(str(tmp), str(dest))
    except FileExistsError as exc:
        raise RegistryError(
            "DOD_REVISION_IMMUTABLE",
            f"contract revision already exists at {dest}; mint a new -r<N> DOD-ID with --supersedes-dod-id",
            2,
        ) from exc
    finally:
        if fd >= 0:
            with contextlib.suppress(OSError):
                os.close(fd)
        with contextlib.suppress(OSError):
            os.unlink(str(tmp))


def serialize_regression_fixture(
    fixtures_dir: Path,
    reg_row: dict,
    assessed_row: dict,
    report_path: str | None = None,
    diff_path: str | None = None,
) -> Path:
    """Serialize (input_state, contract, bad_output, override_reason) into an immutable CI regression fixture."""
    fixtures_dir.mkdir(mode=0o755, parents=True, exist_ok=True)
    dod_id = assessed_row["dod_id"]
    tb = assessed_row["target_binding"]
    sha12 = (tb.get("commit_sha") or tb.get("surface_tree_sha") or "unknown")[:12]
    kind = "override" if assessed_row.get("override_reason") else assessed_row["verdict"].lower()

    report_excerpt = ""
    if report_path:
        rp = Path(report_path)
        if rp.is_file() and not rp.is_symlink():
            report_excerpt = rp.read_text(encoding="utf-8", errors="replace")[:8192]
    diff_excerpt = ""
    if diff_path:
        dp = Path(diff_path)
        if dp.is_file() and not dp.is_symlink():
            diff_excerpt = dp.read_text(encoding="utf-8", errors="replace")[:8192]

    fixture_doc = {
        "schema_version": FIXTURE_SCHEMA_VERSION,
        "dod_id": dod_id,
        "contract": {
            "contract_path": reg_row["contract_path"],
            "contract_sha256": reg_row["contract_sha256"],
            "stage": reg_row["stage"],
            "criteria_manifest": reg_row["criteria_manifest"],
        },
        "input_state": {
            "repo": tb.get("repo", ""),
            "commit_sha": tb.get("commit_sha", ""),
            "surface_tree_sha": tb.get("surface_tree_sha", ""),
            "pr_url": tb.get("pr_url", ""),
            "diff_excerpt": diff_excerpt,
        },
        "bad_output": {
            "verdict": assessed_row["verdict"],
            "grades": assessed_row["grades"],
            "failure_fingerprints": assessed_row["failure_fingerprints"],
            "reader_model": assessed_row["reviewer_receipt"]["reader_model"],
            "skill_receipt_sha256": assessed_row["reviewer_receipt"]["skill_receipt_sha256"],
            "report_excerpt": report_excerpt,
        },
        "override_reason": assessed_row.get("override_reason") or "",
        "created_at": assessed_row["assessed_at"],
    }
    encoded = (json.dumps(fixture_doc, indent=2, sort_keys=True) + "\n").encode("utf-8")
    content_tag = sha256_bytes(encoded)[:10]
    safe_dod = re.sub(r"[^A-Za-z0-9._-]", "_", dod_id)
    dest = fixtures_dir / f"{safe_dod}-{sha12}-{kind}-{content_tag}.json"
    if not dest.exists():
        tmp = dest.with_name(f".{dest.name}.{os.getpid()}.tmp")
        tmp.write_bytes(encoded)
        os.chmod(str(tmp), 0o444)
        os.replace(str(tmp), str(dest))
    return dest


def resolve_contract_disk_path(
    stored_path: str,
    repo_root: Path | None = None,
    registry_path: Path | None = None,
) -> Path:
    """Resolve stored contract_path: repo-relative paths resolve against --repo-root or the repo ledger root."""
    cpath = Path(stored_path)
    if cpath.is_absolute():
        return cpath
    if repo_root is not None:
        return (repo_root / cpath).resolve()
    if registry_path is not None:
        parts = registry_path.resolve().parts
        if len(parts) >= 5 and parts[-4:-1] == ("docs", "canon", ".build-ledger") or (
            len(parts) >= 5 and parts[-5:-1] == ("docs", "canon", ".build-ledger", "dod")
        ):
            inferred_root = registry_path.resolve().parents[4]
            return (inferred_root / cpath).resolve()
        return (registry_path.resolve().parent / cpath).resolve()
    return cpath.resolve()


def resolve_registered(
    rows: list[dict],
    dod_id: str,
    repo_root: Path | None = None,
    registry_path: Path | None = None,
) -> dict:
    reg = next((r for r in rows if r.get("event") == "registered" and r.get("dod_id") == dod_id), None)
    if reg is None:
        raise RegistryError("DOD_NOT_REGISTERED", f"DOD-ID '{dod_id}' is not registered in dod-registry.jsonl", 1)
    cpath = resolve_contract_disk_path(reg["contract_path"], repo_root=repo_root, registry_path=registry_path)
    try:
        current_bytes = read_regular_file_bytes(cpath, f"registered contract for {dod_id}")
    except RegistryError as exc:
        raise RegistryError(
            "CONTRACT_DRIFT_UNREGISTERED",
            f"CONTRACT_DRIFT_UNREGISTERED: registered contract for {dod_id} is missing or unreadable at {cpath} ({exc})",
            1,
        ) from exc
    actual_sha = sha256_bytes(current_bytes)
    expected_sha = reg["contract_sha256"]
    if actual_sha != expected_sha:
        raise RegistryError(
            "CONTRACT_DRIFT_UNREGISTERED",
            f"CONTRACT_DRIFT_UNREGISTERED: {dod_id} at {cpath} changed on disk (expected {expected_sha}, got {actual_sha}); register a new -r<N> revision with --supersedes-dod-id {dod_id}",
            1,
        )
    resolved = dict(reg)
    resolved["resolved_contract_path"] = str(cpath)
    return resolved


def check_cross_family_coverage(reader_families: list[str], author_families: list[str]) -> tuple[bool, str]:
    """Enforce Firstmate cross-family independence (matching fm-review-record.py)."""
    known_readers = {f for f in reader_families if f and f != "unknown"}
    if not known_readers:
        return False, "reader family is unknown"
    if not author_families:
        return True, ""
    norm_authors = {f.strip().lower() for f in author_families if f.strip()}
    if "unknown" in norm_authors:
        if len(known_readers) < 2:
            return False, "unknown author family requires isolated PASS from two distinct known reader families"
        return True, ""
    known_authors = norm_authors - {"unknown"}
    mixed = len(known_authors) >= 2
    for af in sorted(known_authors):
        if known_readers - {af}:
            continue
        if mixed and af in known_readers:
            continue
        return False, f"author family '{af}' is not covered by an independent reader family (readers: {sorted(known_readers)})"
    return True, ""


def cmd_register(args) -> dict:
    if not DOD_ID_RE.fullmatch(args.dod_id):
        raise RegistryError("INVALID_INPUT", f"invalid --dod-id '{args.dod_id}'", 2)
    if args.stage not in VALID_STAGES:
        raise RegistryError("INVALID_INPUT", f"invalid --stage '{args.stage}'", 2)
    if args.supersedes_dod_id and not DOD_ID_RE.fullmatch(args.supersedes_dod_id):
        raise RegistryError("INVALID_INPUT", f"invalid --supersedes-dod-id '{args.supersedes_dod_id}'", 2)

    src_path = Path(args.contract).resolve()
    raw_bytes = read_regular_file_bytes(src_path, "contract")
    raw_text = raw_bytes.decode("utf-8")

    repo_root_path = Path(args.repo_root).resolve() if args.repo_root else None
    run_check_contract_export(src_path, repo_root_path)

    criteria_manifest, assumptions, review_exit, doc_reviewer = extract_contract_metadata(raw_text)
    if not criteria_manifest:
        raise RegistryError("CONTRACT_EXPORT_INVALID", "contract has zero parsed DoD criteria", 1)
    if review_exit == "pending" or not review_exit:
        raise RegistryError("CONTRACT_EXPORT_INVALID", "Contract Review Exit is pending or missing", 1)
    if review_exit == "NOT RUN" and not args.tier0:
        if "tier-0" not in raw_text.lower() and "tier 0" not in raw_text.lower():
            raise RegistryError(
                "CONTRACT_REVIEW_REQUIRED",
                "Contract Review Exit is 'NOT RUN' without --tier0 or explicit Tier-0 unambiguous-fix basis",
                1,
            )

    dod_dir, registry_path, _ = resolve_storage_paths(args.scope, args.repo_root, args.registry)
    dest_path = (dod_dir / f"{args.dod_id}.md").resolve()

    with open_registry(registry_path, write=True) as fd:
        rows = read_all_rows(fd)
        if any(r.get("event") == "registered" and r.get("dod_id") == args.dod_id for r in rows):
            raise RegistryError(
                "DOD_ALREADY_REGISTERED",
                f"DOD-ID '{args.dod_id}' is already registered; mint a new -r<N> revision with --supersedes-dod-id {args.dod_id}",
                2,
            )
        if args.supersedes_dod_id:
            if not any(r.get("event") == "registered" and r.get("dod_id") == args.supersedes_dod_id for r in rows):
                raise RegistryError(
                    "SUPERSEDED_DOD_NOT_FOUND",
                    f"--supersedes-dod-id '{args.supersedes_dod_id}' is not registered",
                    2,
                )
        created_dest = False
        if src_path != dest_path:
            write_immutable_contract(dest_path, raw_bytes)
            created_dest = True
        else:
            os.chmod(str(dest_path), 0o444)

        stored_contract_path = str(dest_path)
        if args.scope == "repo" and repo_root_path is not None:
            try:
                stored_contract_path = dest_path.relative_to(repo_root_path).as_posix()
            except ValueError:
                stored_contract_path = str(dest_path)

        contract_sha = sha256_bytes(raw_bytes)
        row = {
            "schema_version": SCHEMA_VERSION,
            "event": "registered",
            "dod_id": args.dod_id,
            "work_ref": {
                "repo": args.repo,
                "linear_id": args.linear_id or "",
                "task_id": args.task_id or "",
                "capability_ids": parse_csv_or_json_list(args.capability_ids),
                "slice_id": args.slice_id or "",
            },
            "stage": args.stage,
            "contract_path": stored_contract_path,
            "contract_sha256": contract_sha,
            "criteria_manifest": criteria_manifest,
            "assumptions": assumptions,
            "adoption": {
                "contract_review_exit": review_exit,
                "reviewer_model": args.reviewer_model or doc_reviewer or ("tier0-fast-path" if args.tier0 else ""),
                "approved_by": args.approved_by or "",
                "supersedes_dod_id": args.supersedes_dod_id or "",
            },
            "registered_at": utc_now_iso(),
        }
        try:
            append_row(fd, row)
        except Exception:
            if created_dest:
                with contextlib.suppress(OSError):
                    os.chmod(str(dest_path), 0o644)
                    os.unlink(str(dest_path))
            raise
    return {"ok": True, "record": row, "registry_path": str(registry_path)}


def cmd_resolve(args) -> dict:
    if not DOD_ID_RE.fullmatch(args.dod_id):
        raise RegistryError("INVALID_INPUT", f"invalid dod_id '{args.dod_id}'", 2)
    repo_root_path = Path(args.repo_root).resolve() if args.repo_root else None
    _, registry_path, _ = resolve_storage_paths(args.scope, args.repo_root, args.registry)
    with open_registry(registry_path, write=False) as fd:
        rows = read_all_rows(fd)
        reg = resolve_registered(rows, args.dod_id, repo_root=repo_root_path, registry_path=registry_path)
        assessments = [
            r for r in rows
            if r.get("event") == "assessed" and r.get("dod_id") == args.dod_id
            and r.get("contract_sha256") == reg["contract_sha256"]
        ]
    return {
        "ok": True,
        "record": reg,
        "latest_assessment": assessments[-1] if assessments else None,
        "assessment_count": len(assessments),
        "registry_path": str(registry_path),
    }


def cmd_record_outcome(args) -> dict:
    if not DOD_ID_RE.fullmatch(args.dod_id):
        raise RegistryError("INVALID_INPUT", f"invalid --dod-id '{args.dod_id}'", 2)
    if args.verdict not in VALID_VERDICTS:
        raise RegistryError("INVALID_INPUT", f"invalid --verdict '{args.verdict}'", 2)
    if args.commit_sha and not HEX_SHA_RE.fullmatch(args.commit_sha.lower()):
        raise RegistryError("INVALID_INPUT", "--commit-sha must be a 40- or 64-hex commit SHA", 2)
    if args.base_sha and not HEX_SHA_RE.fullmatch(args.base_sha.lower()):
        raise RegistryError("INVALID_INPUT", "--base-sha must be a 40- or 64-hex commit SHA", 2)
    if not HEX_SHA_RE.fullmatch(args.surface_tree_sha.lower()):
        raise RegistryError("INVALID_INPUT", "--surface-tree-sha must be a 40- or 64-hex Git tree SHA", 2)
    if not HEX_SHA64_RE.fullmatch(args.skill_receipt_sha256.lower()):
        raise RegistryError("INVALID_INPUT", "--skill-receipt-sha256 must be a 64-hex sha256 digest", 2)
    if args.v3_evidence_receipt_sha and not HEX_SHA64_RE.fullmatch(args.v3_evidence_receipt_sha.lower()):
        raise RegistryError("INVALID_INPUT", "--v3-evidence-receipt-sha must be a 64-hex sha256 digest", 2)
    if args.round < 1:
        raise RegistryError("INVALID_INPUT", "--round must be >= 1", 2)

    reader_family = derive_model_family(args.reader_model)
    author_families = parse_csv_or_json_list(args.author_families)
    criteria_grades = parse_json_dict(args.criteria_grades, "--criteria-grades")
    assumption_grades = parse_json_dict(args.assumption_grades, "--assumption-grades")
    fingerprints = parse_csv_or_json_list(args.failure_fingerprints)
    repo_root_path = Path(args.repo_root).resolve() if args.repo_root else None

    _, registry_path, fixtures_dir = resolve_storage_paths(args.scope, args.repo_root, args.registry)
    with open_registry(registry_path, write=True) as fd:
        rows = read_all_rows(fd)
        reg = resolve_registered(rows, args.dod_id, repo_root=repo_root_path, registry_path=registry_path)

        if args.verdict == "PASS":
            verify_mandatory_pass_grades(reg, criteria_grades)

        report_sha256 = ""
        session_record_path = ""
        target_shas = tuple(s for s in (args.commit_sha.lower(), args.surface_tree_sha.lower()) if s)
        if args.verdict == "PASS" and bool(args.isolated):
            report_sha256, session_record_path, _ = verify_isolated_pass_artifacts(
                args.report_path,
                args.skill_receipt_sha256.lower(),
                args.reader_model,
                expected_contract_sha=reg["contract_sha256"],
                expected_target_shas=target_shas,
            )
        elif args.report_path:
            rp = Path(args.report_path)
            if rp.is_file() and not rp.is_symlink():
                report_sha256 = sha256_bytes(read_regular_file_bytes(rp, "review report"))

        reviewer_receipt = {
            "reader_model": args.reader_model,
            "reader_family": reader_family,
            "author_families": author_families,
            "isolated": bool(args.isolated),
            "skill_receipt_sha256": args.skill_receipt_sha256.lower(),
            "round": args.round,
        }
        if report_sha256:
            reviewer_receipt["report_sha256"] = report_sha256
        if session_record_path:
            reviewer_receipt["session_record_path"] = session_record_path

        target_binding = {
            "repo": args.repo,
            "commit_sha": (args.commit_sha or "").lower(),
            "surface_tree_sha": args.surface_tree_sha.lower(),
            "pr_url": args.pr_url or "",
            "v3_evidence_receipt_sha": (args.v3_evidence_receipt_sha or "").lower(),
        }
        if args.base_sha:
            target_binding["base_sha"] = args.base_sha.lower()

        row = {
            "schema_version": SCHEMA_VERSION,
            "event": "assessed",
            "dod_id": args.dod_id,
            "contract_sha256": reg["contract_sha256"],
            "target_binding": target_binding,
            "reviewer_receipt": reviewer_receipt,
            "verdict": args.verdict,
            "grades": {
                "criteria": criteria_grades,
                "assumptions": assumption_grades,
            },
            "failure_fingerprints": fingerprints,
            "regression_fixture_path": args.regression_fixture_path or "",
            "override_reason": args.override_reason or "",
            "assessed_at": utc_now_iso(),
        }
        if args.report_path:
            row["report_path"] = args.report_path

        need_fixture = (
            args.serialize_fixture
            or args.verdict == "FAIL"
            or bool(row["override_reason"])
        )
        if need_fixture:
            if row["regression_fixture_path"]:
                fx_bytes = read_regular_file_bytes(Path(row["regression_fixture_path"]), "regression fixture")
                try:
                    fx_doc = json.loads(fx_bytes.decode("utf-8"))
                except (UnicodeError, ValueError) as exc:
                    raise RegistryError("FIXTURE_INVALID", f"supplied --regression-fixture-path is invalid JSON: {exc}", 2) from exc
                if not isinstance(fx_doc, dict) or fx_doc.get("schema_version") != FIXTURE_SCHEMA_VERSION:
                    raise RegistryError("FIXTURE_INVALID", "supplied --regression-fixture-path lacks fm-regression-fixture.v1 schema", 2)
            else:
                fixture_path = serialize_regression_fixture(
                    fixtures_dir, reg, row, report_path=args.report_path, diff_path=args.diff_path
                )
                row["regression_fixture_path"] = str(fixture_path)

        append_row(fd, row)
    return {"ok": True, "record": row, "registry_path": str(registry_path)}


def cmd_verify_carryover(args) -> dict:
    if not args.dod_id and not args.contract_sha256:
        raise RegistryError("INVALID_INPUT", "supply --dod-id or --contract-sha256", 2)
    if args.contract_sha256 and not HEX_SHA64_RE.fullmatch(args.contract_sha256.lower()):
        raise RegistryError("INVALID_INPUT", "--contract-sha256 must be a 64-hex sha256 digest", 2)
    if args.base_sha and not HEX_SHA_RE.fullmatch(args.base_sha.lower()):
        raise RegistryError("INVALID_INPUT", "--base-sha must be a 40- or 64-hex commit SHA", 2)

    tree_sha = (args.surface_tree_sha or "").lower()
    if not tree_sha:
        if not args.repo_root or not args.commit:
            raise RegistryError("INVALID_INPUT", "supply --surface-tree-sha or both --repo-root and --commit", 2)
        tree_sha = git_rev_parse(Path(args.repo_root).resolve(), f"{args.commit}^{{tree}}").lower()
    elif not HEX_SHA_RE.fullmatch(tree_sha):
        raise RegistryError("INVALID_INPUT", "--surface-tree-sha must be a 40- or 64-hex Git tree SHA", 2)

    author_families = parse_csv_or_json_list(args.author_families)
    if not author_families:
        raise RegistryError(
            "CARRYOVER_AUTHOR_FAMILIES_MISSING",
            "verify-carryover requires non-empty --author-families to prove cross-family independence",
            1,
        )
    repo_root_path = Path(args.repo_root).resolve() if args.repo_root else None
    _, registry_path, _ = resolve_storage_paths(args.scope, args.repo_root, args.registry)
    with open_registry(registry_path, write=False) as fd:
        rows = read_all_rows(fd)
        if args.dod_id:
            reg = resolve_registered(rows, args.dod_id, repo_root=repo_root_path, registry_path=registry_path)
            target_contract_sha = reg["contract_sha256"]
            if args.contract_sha256 and args.contract_sha256.lower() != target_contract_sha:
                raise RegistryError(
                    "CONTRACT_SHA_MISMATCH",
                    f"supplied --contract-sha256 does not match registered {args.dod_id} ({target_contract_sha})",
                    1,
                )
            matching_regs = {args.dod_id: reg}
        else:
            target_contract_sha = args.contract_sha256.lower()
            matching_regs = {}
            saw_drift_exc = None
            for r in rows:
                if r.get("event") == "registered" and r.get("contract_sha256") == target_contract_sha:
                    try:
                        resolved_r = resolve_registered(rows, r["dod_id"], repo_root=repo_root_path, registry_path=registry_path)
                        matching_regs[r["dod_id"]] = resolved_r
                    except RegistryError as exc:
                        if exc.code == "CONTRACT_DRIFT_UNREGISTERED":
                            saw_drift_exc = exc
                        else:
                            raise
            if not matching_regs:
                if saw_drift_exc is not None:
                    raise saw_drift_exc
                raise RegistryError(
                    "DOD_NOT_REGISTERED",
                    f"no registered contract matches contract_sha256 {target_contract_sha}",
                    1,
                )

        matching_outcomes = [
            r for r in rows
            if r.get("event") == "assessed"
            and r.get("dod_id") in matching_regs
            and r.get("contract_sha256") == target_contract_sha
            and (r.get("target_binding") or {}).get("surface_tree_sha") == tree_sha
        ]
        if not matching_outcomes:
            raise RegistryError(
                "CARRYOVER_NOT_FOUND",
                f"no assessed outcome for contract_sha256={target_contract_sha[:12]} surface_tree_sha={tree_sha[:12]}",
                1,
            )

        # Find outcomes after the latest FAIL (a FAIL invalidates earlier PASSes on the same tree).
        last_fail_idx = max((i for i, r in enumerate(matching_outcomes) if r.get("verdict") == "FAIL"), default=-1)
        if last_fail_idx == len(matching_outcomes) - 1:
            raise RegistryError(
                "CARRYOVER_STANDING_FAIL",
                f"latest assessment for surface_tree_sha={tree_sha[:12]} is FAIL; carry-over refused",
                1,
            )
        post_fail = matching_outcomes[last_fail_idx + 1:]
        qualifying_passes = []
        last_verify_exc = None
        req_base = args.base_sha.lower() if args.base_sha else ""
        for row in post_fail:
            if row.get("verdict") != "PASS":
                continue
            rcpt = row.get("reviewer_receipt") or {}
            if rcpt.get("isolated") is not True:
                continue
            tb = row.get("target_binding") or {}
            if req_base and (tb.get("base_sha") or "").lower() != req_base:
                last_verify_exc = RegistryError(
                    "CARRYOVER_BASE_MISMATCH",
                    f"isolated PASS for {row['dod_id']} reviewed base {(tb.get('base_sha') or 'none')[:12]}, not required merge-base {req_base[:12]}",
                    1,
                )
                continue
            receipt_sha = str(rcpt.get("skill_receipt_sha256", ""))
            report_sha = str(rcpt.get("report_sha256", ""))
            report_path_str = str(row.get("report_path", ""))
            if not HEX_SHA64_RE.fullmatch(receipt_sha) or not HEX_SHA64_RE.fullmatch(report_sha) or not report_path_str:
                last_verify_exc = RegistryError(
                    "CARRYOVER_UNVERIFIED_RECEIPT",
                    f"isolated PASS for {row['dod_id']} lacks hash-bound report_path and session-record.jsonl receipt",
                    1,
                )
                continue
            re_fam = derive_model_family(str(rcpt.get("reader_model", "")))
            if re_fam == "unknown":
                continue
            try:
                verify_mandatory_pass_grades(matching_regs[row["dod_id"]], (row.get("grades") or {}).get("criteria") or {})
                target_shas = tuple(s for s in (str(tb.get("commit_sha", "")).lower(), tree_sha) if s)
                verify_isolated_pass_artifacts(
                    report_path_str,
                    receipt_sha,
                    str(rcpt.get("reader_model", "")),
                    expected_report_sha=report_sha,
                    expected_contract_sha=target_contract_sha,
                    expected_target_shas=target_shas,
                )
            except RegistryError as exc:
                last_verify_exc = exc
                continue
            qualifying_passes.append((row, re_fam))

        if not qualifying_passes:
            if last_verify_exc is not None:
                raise last_verify_exc
            raise RegistryError(
                "CARRYOVER_NO_ISOLATED_PASS",
                f"no isolated skill-receipt-verified PASS exists for surface_tree_sha={tree_sha[:12]}",
                1,
            )

        reader_fams = [fam for _, fam in qualifying_passes]
        covered, why = check_cross_family_coverage(reader_fams, author_families)
        if not covered:
            raise RegistryError("CARRYOVER_UNCOVERED_FAMILY", f"isolated PASS cannot carry over: {why}", 1)

        chosen_row, chosen_fam = qualifying_passes[-1]
        rcpt = chosen_row["reviewer_receipt"]
        return {
            "ok": True,
            "dod_id": chosen_row["dod_id"],
            "contract_sha256": target_contract_sha,
            "surface_tree_sha": tree_sha,
            "commit_sha": (chosen_row.get("target_binding") or {}).get("commit_sha", ""),
            "reader_model": rcpt["reader_model"],
            "reader_family": chosen_fam,
            "all_reader_models": [r["reviewer_receipt"]["reader_model"] for r, _ in qualifying_passes],
            "skill_receipt_sha256": rcpt["skill_receipt_sha256"],
            "assessed_at": chosen_row["assessed_at"],
            "grades": chosen_row.get("grades", {}),
            "report_path": chosen_row.get("report_path", ""),
            "registry_path": str(registry_path),
        }


def cmd_render(args) -> dict:
    repo_root_path = Path(args.repo_root).resolve() if args.repo_root else None
    _, registry_path, _ = resolve_storage_paths(args.scope, args.repo_root, args.registry)
    with open_registry(registry_path, write=False) as fd:
        rows = read_all_rows(fd)
    regs = [r for r in rows if r.get("event") == "registered"]
    outcomes_by_dod: dict[str, list[dict]] = {}
    for r in rows:
        if r.get("event") == "assessed":
            outcomes_by_dod.setdefault(r["dod_id"], []).append(r)

    items = []
    for reg in regs:
        dod_id = reg["dod_id"]
        cpath = resolve_contract_disk_path(reg["contract_path"], repo_root=repo_root_path, registry_path=registry_path)
        try:
            actual_sha = sha256_bytes(read_regular_file_bytes(cpath, dod_id))
            drift = "clean" if actual_sha == reg["contract_sha256"] else "CONTRACT_DRIFT_UNREGISTERED"
        except RegistryError:
            drift = "CONTRACT_DRIFT_UNREGISTERED"
        outs = outcomes_by_dod.get(dod_id, [])
        latest = outs[-1] if outs else None
        fixtures = [o["regression_fixture_path"] for o in outs if o.get("regression_fixture_path")]
        overrides = [o["override_reason"] for o in outs if o.get("override_reason")]
        latest_verdict = "UNASSESSED"
        if latest:
            latest_verdict = f"{latest['verdict']} (overridden)" if latest.get("override_reason") else latest["verdict"]
        items.append({
            "dod_id": dod_id,
            "repo": (reg.get("work_ref") or {}).get("repo", ""),
            "stage": reg.get("stage", ""),
            "contract_sha256": reg["contract_sha256"],
            "contract_status": drift,
            "criteria_count": len(reg.get("criteria_manifest") or []),
            "latest_verdict": latest_verdict,
            "latest_tree_sha": (latest.get("target_binding") or {}).get("surface_tree_sha", "") if latest else "",
            "latest_reader": (latest.get("reviewer_receipt") or {}).get("reader_model", "") if latest else "",
            "assessments": len(outs),
            "regression_fixtures": fixtures,
            "overrides": overrides,
        })
    return {"ok": True, "schema_version": SCHEMA_VERSION, "registry_path": str(registry_path), "items": items}


def render_markdown(data: dict) -> str:
    lines = [
        "# DoD Contract & Outcome Registry",
        "",
        f"Ledger: `{data['registry_path']}` (`{data['schema_version']}`)",
        "",
        "| DOD-ID | Repo | Stage | Contract | Latest Verdict | Tree SHA | Reader | Fixtures | Overrides |",
        "| --- | --- | --- | --- | --- | --- | --- | --- | --- |",
    ]
    for it in data["items"]:
        tree = it["latest_tree_sha"][:12] if it["latest_tree_sha"] else "-"
        reader = it["latest_reader"] or "-"
        lines.append(
            f"| `{it['dod_id']}` | {it['repo'] or '-'} | {it['stage']} | {it['contract_status']} | "
            f"{it['latest_verdict']} | `{tree}` | {reader} | {len(it['regression_fixtures'])} | {len(it['overrides'])} |"
        )
    return "\n".join(lines) + "\n"


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    def add_common(p):
        p.add_argument("--scope", choices=("home", "repo"), default="home")
        p.add_argument("--repo-root", default=None)
        p.add_argument("--registry", default=None)
        p.add_argument("--json", action="store_true")

    p_reg = sub.add_parser("register", help="Validate via check_contract.py --stage export and register immutable contract.")
    add_common(p_reg)
    p_reg.add_argument("--dod-id", required=True)
    p_reg.add_argument("--contract", required=True)
    p_reg.add_argument("--stage", required=True, choices=VALID_STAGES)
    p_reg.add_argument("--repo", required=True)
    p_reg.add_argument("--linear-id", default="")
    p_reg.add_argument("--task-id", default="")
    p_reg.add_argument("--capability-ids", default="")
    p_reg.add_argument("--slice-id", default="")
    p_reg.add_argument("--reviewer-model", default="")
    p_reg.add_argument("--approved-by", default="")
    p_reg.add_argument("--supersedes-dod-id", default="")
    p_reg.add_argument("--tier0", action="store_true", help="Allow unambiguous Tier-0 fix to skip pre-code LLM contract review when export check passes.")

    p_res = sub.add_parser("resolve", help="Resolve DOD-ID and fail closed with CONTRACT_DRIFT_UNREGISTERED on 1-byte drift.")
    add_common(p_res)
    p_res.add_argument("dod_id")

    p_rec = sub.add_parser("record-outcome", help="Append isolated assess-done-and-grade outcome row and auto-serialize failure/override fixtures.")
    add_common(p_rec)
    p_rec.add_argument("--dod-id", required=True)
    p_rec.add_argument("--verdict", required=True, choices=VALID_VERDICTS)
    p_rec.add_argument("--repo", required=True)
    p_rec.add_argument("--commit-sha", default="")
    p_rec.add_argument("--base-sha", default="")
    p_rec.add_argument("--surface-tree-sha", required=True)
    p_rec.add_argument("--pr-url", default="")
    p_rec.add_argument("--v3-evidence-receipt-sha", default="")
    p_rec.add_argument("--reader-model", required=True)
    p_rec.add_argument("--author-families", default="")
    p_rec.add_argument("--isolated", action=argparse.BooleanOptionalAction, default=True)
    p_rec.add_argument("--skill-receipt-sha256", required=True)
    p_rec.add_argument("--round", type=int, default=1)
    p_rec.add_argument("--criteria-grades", default="{}")
    p_rec.add_argument("--assumption-grades", default="{}")
    p_rec.add_argument("--failure-fingerprints", default="")
    p_rec.add_argument("--regression-fixture-path", default="")
    p_rec.add_argument("--override-reason", default="")
    p_rec.add_argument("--report-path", default="")
    p_rec.add_argument("--diff-path", default="")
    p_rec.add_argument("--serialize-fixture", action="store_true")

    p_cov = sub.add_parser("verify-carryover", help="Verify an exact (contract_sha256, surface_tree_sha) isolated PASS for zero-duplicate PR carry-over.")
    add_common(p_cov)
    p_cov.add_argument("--dod-id", default="")
    p_cov.add_argument("--contract-sha256", default="")
    p_cov.add_argument("--surface-tree-sha", default="")
    p_cov.add_argument("--base-sha", default="")
    p_cov.add_argument("--commit", default="")
    p_cov.add_argument("--author-families", default="")

    p_ren = sub.add_parser("render", help="Render deterministic receipt-computed DoD registry status table.")
    add_common(p_ren)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    handlers = {
        "register": cmd_register,
        "resolve": cmd_resolve,
        "record-outcome": cmd_record_outcome,
        "verify-carryover": cmd_verify_carryover,
        "render": cmd_render,
    }
    try:
        result = handlers[args.command](args)
    except RegistryError as exc:
        if args.json:
            print(json.dumps({"ok": False, "code": exc.code, "message": str(exc)}, separators=(",", ":")))
        else:
            print(f"error: {exc.code}: {exc}", file=sys.stderr)
        return exc.exit_code

    if args.json:
        print(json.dumps(result, separators=(",", ":"), sort_keys=True))
    elif args.command == "render":
        sys.stdout.write(render_markdown(result))
    elif args.command == "register":
        rec = result["record"]
        print(f"registered: {rec['dod_id']} sha256={rec['contract_sha256']} path={rec['contract_path']}")
    elif args.command == "resolve":
        rec = result["record"]
        print(f"resolved: {rec['dod_id']} sha256={rec['contract_sha256']} path={rec['contract_path']}")
    elif args.command == "record-outcome":
        rec = result["record"]
        extra = f" fixture={rec['regression_fixture_path']}" if rec.get("regression_fixture_path") else ""
        print(f"assessed: {rec['dod_id']} verdict={rec['verdict']} tree={rec['target_binding']['surface_tree_sha'][:12]}{extra}")
    elif args.command == "verify-carryover":
        print(
            f"carryover: PASS dod_id={result['dod_id']} tree={result['surface_tree_sha'][:12]} "
            f"reader={result['reader_model']} receipt={result['skill_receipt_sha256'][:12]}"
        )
    return 0


if __name__ == "__main__":
    sys.exit(main())
