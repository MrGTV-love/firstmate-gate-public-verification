#!/usr/bin/env python3
"""Verify out-of-sandbox Ed25519-signed Stage-Zero v3 Evidence Receipts.

Pure Python stdlib + system ``openssl pkeyutl`` verifier with zero third-party
Python dependencies on Firstmate hosts.

Subcommands:
  verify         Verify an Ed25519-signed ``v3-evidence-receipt.v1`` JSON file
                 against a trusted Ed25519 public key, live git tree digests,
                 blocking gate predicates, and mandatory residual-risk
                 disclosures, then append a locked audit entry to
                 ``state/evidence-receipts.jsonl``.
  check-contract Exit 0 if a contract file declares
                 ``v3-evidence-receipt: required``, exit 3 if not declared,
                 or exit 2 on unreadable/invalid input.
  tree-sha256    Compute the deterministic SHA-256 digest of a git subtree
                 (from a commit/tree-ish or the git index) using the shared
                 ``<mode> <blob-sha> <path>\\0`` manifest format.
"""

from __future__ import annotations

import argparse
import base64
import binascii
import fcntl
import hashlib
import json
import os
import re
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

EVIDENCE_RECEIPT_SCHEMA = "v3-evidence-receipt.v1"
PARTITION_WITNESS_SCHEMA = "v3-partition-witness.v1"
MUTANT_SURVIVORS_SCHEMA = "v3-mutant-survivors.v1"
INTERLEAVING_SCHEMA = "v3-interleaving.v1"
PRINCIPAL_WAIVER_BINDING_SCHEMA = "v3-principal-waiver.v1"
AUDIT_SCHEMA = "fm-evidence-receipt-audit.v1"

_GIT_SHA1 = re.compile(r"^[0-9a-f]{40}$")
_SHA256 = re.compile(r"^[0-9a-f]{64}$")
_CONTRACT_REQUIRED_RE = re.compile(r"(?im)^ {0,3}(?:(?:[-*+]|\d+[.)])[ \t]+)?v3-evidence-receipt[ \t]*:[ \t]*required[ \t]*$")
_CONTRACT_LOCKED_TESTS_LINE_RE = re.compile(r"(?im)^ {0,3}(?:(?:[-*+]|\d+[.)])[ \t]+)?v3-locked-tests-sha[ \t]*:([^\r\n]*)$")
_ED25519_SPKI_PREFIX = bytes.fromhex("302a300506032b6570032100")

_RECEIPT_KEYS = frozenset(
    {
        "schema_version",
        "candidate_tree_sha",
        "test_suite_sha",
        "obligation_registry_sha",
        "pure_core",
        "survivors",
        "interleaving",
        "residual_risk_disclosures",
    }
)
_DISCLOSURE_KEYS = (
    "large_instance_optimality_gap",
    "shared_spec_builder_blind_spot",
    "sampling_and_schedule_bound",
)
_SURVIVOR_BUCKETS = frozenset(
    {
        "machine_equivalent",
        "out_of_scope",
        "evidence_gap",
        "principal_waived",
    }
)


class ReceiptError(ValueError):
    """Structured verification failure."""

    def __init__(self, kind: str, message: str) -> None:
        super().__init__(message)
        self.kind = kind
        self.message = message


def _canonical_json_bytes(value: Any) -> bytes:
    return json.dumps(
        value,
        sort_keys=True,
        separators=(",", ":"),
        ensure_ascii=True,
        allow_nan=False,
    ).encode("ascii")


def _sha256_hex(data: bytes) -> str:
    return hashlib.sha256(data).hexdigest()


def _read_regular_file(path: Path, label: str) -> bytes:
    try:
        st = os.lstat(path)
    except OSError as exc:
        raise ReceiptError("unavailable", f"{label}: cannot stat {path}: {exc.strerror or exc}") from None
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
        raise ReceiptError("invalid-input", f"{label}: must be a regular non-symlink file: {path}")
    try:
        return path.read_bytes()
    except OSError as exc:
        raise ReceiptError("unavailable", f"{label}: cannot read {path}: {exc.strerror or exc}") from None


def _strict_json_loads(raw: bytes, label: str) -> Any:
    def _no_dups(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
        out: dict[str, Any] = {}
        for key, val in pairs:
            if key in out:
                raise ReceiptError("not-qualified", f"{label}: duplicate JSON key {key!r}")
            out[key] = val
        return out

    def _no_nonfinite(token: str) -> Any:
        raise ReceiptError("not-qualified", f"{label}: non-finite JSON number {token!r}")

    try:
        text = raw.decode("utf-8")
    except UnicodeDecodeError as exc:
        raise ReceiptError("not-qualified", f"{label}: invalid UTF-8: {exc}") from None
    try:
        return json.loads(text, object_pairs_hook=_no_dups, parse_constant=_no_nonfinite)
    except ReceiptError:
        raise
    except json.JSONDecodeError as exc:
        raise ReceiptError("not-qualified", f"{label}: invalid JSON: {exc}") from None


def _require_non_empty_str(value: Any, field: str) -> str:
    if not isinstance(value, str) or not value.strip():
        raise ReceiptError("not-qualified", f"{field}: must be a non-empty string")
    return value


def _require_int(value: Any, field: str, minimum: int = 0) -> int:
    if isinstance(value, bool) or not isinstance(value, int) or value < minimum:
        raise ReceiptError("not-qualified", f"{field}: must be an integer >= {minimum}")
    return value


def _require_digest(value: Any, field: str, pattern: re.Pattern[str], what: str) -> str:
    if not isinstance(value, str) or pattern.fullmatch(value) is None:
        raise ReceiptError("not-qualified", f"{field}: must be a {what}")
    return value


_OPENSSL_BIN_CACHE: str | None = None


_TRUSTED_OPENSSL_PATHS = (
    "/opt/homebrew/opt/openssl@3/bin/openssl",
    "/usr/local/opt/openssl@3/bin/openssl",
    "/usr/bin/openssl",
    "/bin/openssl",
)


def _find_openssl_bin() -> str:
    global _OPENSSL_BIN_CACHE
    if _OPENSSL_BIN_CACHE is not None:
        return _OPENSSL_BIN_CACHE
    for preferred in _TRUSTED_OPENSSL_PATHS:
        if os.path.isfile(preferred) and os.access(preferred, os.X_OK):
            _OPENSSL_BIN_CACHE = preferred
            return preferred
    raise ReceiptError("unavailable", "trusted system openssl binary not found")


def _assert_ed25519_pubkey_pem(pubkey_pem: bytes, label: str) -> None:
    try:
        text = pubkey_pem.decode("ascii")
    except UnicodeDecodeError:
        raise ReceiptError("not-qualified", f"{label}: public key is not ASCII PEM") from None
    lines = [ln.strip() for ln in text.strip().splitlines() if ln.strip()]
    if len(lines) < 3 or lines[0] != "-----BEGIN PUBLIC KEY-----" or lines[-1] != "-----END PUBLIC KEY-----":
        raise ReceiptError("not-qualified", f"{label}: public key must be a PEM SubjectPublicKeyInfo block")
    try:
        der = base64.b64decode("".join(lines[1:-1]), validate=True)
    except (binascii.Error, ValueError):
        raise ReceiptError("not-qualified", f"{label}: invalid base64 in PEM public key") from None
    if len(der) != 44 or not der.startswith(_ED25519_SPKI_PREFIX):
        raise ReceiptError("not-qualified", f"{label}: public key is not an Ed25519 SPKI key")


def _require_openssl_ed25519_verify(pubkey_pem: bytes, message: bytes, signature: bytes, label: str) -> None:
    _assert_ed25519_pubkey_pem(pubkey_pem, label)
    if len(signature) != 64:
        raise ReceiptError("not-qualified", f"{label}: Ed25519 signature must be 64 raw bytes, got {len(signature)}")
    openssl_bin = _find_openssl_bin()
    with tempfile.TemporaryDirectory(prefix="fm-receipt-verify-") as tmpdir:
        tmp = Path(tmpdir)
        pub_file = tmp / "pub.pem"
        msg_file = tmp / "msg.bin"
        sig_file = tmp / "sig.bin"
        for p, data in ((pub_file, pubkey_pem), (msg_file, message), (sig_file, signature)):
            fd = os.open(p, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
            try:
                os.write(fd, data)
            finally:
                os.close(fd)
        try:
            proc = subprocess.run(
                [
                    openssl_bin,
                    "pkeyutl",
                    "-verify",
                    "-pubin",
                    "-inkey",
                    str(pub_file),
                    "-rawin",
                    "-in",
                    str(msg_file),
                    "-sigfile",
                    str(sig_file),
                ],
                capture_output=True,
                text=True,
                check=False,
            )
        except FileNotFoundError:
            raise ReceiptError("unavailable", "openssl binary not found on PATH") from None
        if proc.returncode != 0 or "Signature Verified Successfully" not in proc.stdout:
            detail = (proc.stderr or proc.stdout).strip() or f"exit {proc.returncode}"
            raise ReceiptError("not-qualified", f"{label}: Ed25519 signature verification failed ({detail})")


def _principal_waiver_binding(row: dict[str, Any]) -> bytes:
    payload = {
        "schema_version": PRINCIPAL_WAIVER_BINDING_SCHEMA,
        "obligation_id": row["obligation_id"],
        "mutant_sha256": row["mutant_sha256"],
        "principal_waiver_id": row["principal_waiver_id"],
        "principal_approved_by": row["principal_attestation"]["principal_approved_by"],
    }
    return _canonical_json_bytes(payload)


def _verify_principal_waiver_row(row: dict[str, Any], index: int, principal_pubkeys: list[bytes]) -> None:
    if not principal_pubkeys:
        raise ReceiptError(
            "not-qualified",
            f"survivors.rows[{index}]: principal_waived row requires trusted --principal-pubkey",
        )
    att = row.get("principal_attestation")
    if not isinstance(att, dict):
        raise ReceiptError("not-qualified", f"survivors.rows[{index}]: missing principal_attestation")
    if set(att.keys()) != {"principal_approved_by", "waiver_sha256", "waiver_signature_b64"}:
        raise ReceiptError(
            "not-qualified",
            f"survivors.rows[{index}].principal_attestation: invalid key set",
        )
    _require_non_empty_str(row.get("obligation_id"), f"survivors.rows[{index}].obligation_id")
    _require_digest(
        row.get("mutant_sha256"),
        f"survivors.rows[{index}].mutant_sha256",
        _SHA256,
        "64-char lowercase hex SHA-256",
    )
    _require_non_empty_str(row.get("principal_waiver_id"), f"survivors.rows[{index}].principal_waiver_id")
    _require_non_empty_str(
        att.get("principal_approved_by"),
        f"survivors.rows[{index}].principal_attestation.principal_approved_by",
    )
    waiver_sha = _require_digest(
        att.get("waiver_sha256"),
        f"survivors.rows[{index}].principal_attestation.waiver_sha256",
        _SHA256,
        "64-char lowercase hex SHA-256",
    )
    sig_b64 = _require_non_empty_str(
        att.get("waiver_signature_b64"),
        f"survivors.rows[{index}].principal_attestation.waiver_signature_b64",
    )
    try:
        sig_bytes = base64.b64decode(sig_b64, validate=True)
    except (binascii.Error, ValueError):
        raise ReceiptError(
            "not-qualified",
            f"survivors.rows[{index}].principal_attestation.waiver_signature_b64: invalid base64",
        ) from None
    if len(sig_bytes) != 64 or base64.b64encode(sig_bytes).decode("ascii") != sig_b64:
        raise ReceiptError(
            "not-qualified",
            f"survivors.rows[{index}].principal_attestation.waiver_signature_b64: must be canonical base64 of 64 bytes",
        )
    binding = _principal_waiver_binding(row)
    if _sha256_hex(binding) != waiver_sha:
        raise ReceiptError(
            "not-qualified",
            f"survivors.rows[{index}].principal_attestation.waiver_sha256: digest mismatch",
        )
    for pub_pem in principal_pubkeys:
        try:
            _require_openssl_ed25519_verify(pub_pem, binding, sig_bytes, f"survivors.rows[{index}]")
            return
        except ReceiptError:
            continue
    raise ReceiptError(
        "not-qualified",
        f"survivors.rows[{index}].principal_attestation: signature did not verify under any trusted principal key",
    )


def validate_receipt_document(doc: Any, principal_pubkeys: list[bytes]) -> dict[str, Any]:
    if not isinstance(doc, dict):
        raise ReceiptError("not-qualified", "receipt: top-level JSON must be an object")
    keys = set(doc.keys())
    if keys != _RECEIPT_KEYS:
        missing = sorted(_RECEIPT_KEYS - keys)
        extra = sorted(keys - _RECEIPT_KEYS)
        raise ReceiptError("not-qualified", f"receipt: key mismatch (missing={missing}, extra={extra})")
    if doc["schema_version"] != EVIDENCE_RECEIPT_SCHEMA:
        raise ReceiptError(
            "not-qualified",
            f"schema_version: expected {EVIDENCE_RECEIPT_SCHEMA!r}, got {doc['schema_version']!r}",
        )
    _require_digest(doc["candidate_tree_sha"], "candidate_tree_sha", _GIT_SHA1, "40-char lowercase hex git SHA")
    _require_digest(doc["test_suite_sha"], "test_suite_sha", _SHA256, "64-char lowercase hex SHA-256")
    _require_digest(doc["obligation_registry_sha"], "obligation_registry_sha", _SHA256, "64-char lowercase hex SHA-256")

    # 1. pure_core (v3_schema.PartitionWitnessReport)
    pure_core = doc["pure_core"]
    if not isinstance(pure_core, dict) or set(pure_core.keys()) != {"schema_version", "witness_counts"}:
        raise ReceiptError("not-qualified", "pure_core: must have exact keys schema_version and witness_counts")
    if pure_core.get("schema_version") != PARTITION_WITNESS_SCHEMA:
        raise ReceiptError("not-qualified", f"pure_core.schema_version: expected {PARTITION_WITNESS_SCHEMA!r}")
    witness_counts = pure_core.get("witness_counts")
    if not isinstance(witness_counts, dict):
        raise ReceiptError("not-qualified", "pure_core.witness_counts: must be an object")
    for part_id, count in witness_counts.items():
        _require_non_empty_str(part_id, "pure_core.witness_counts")
        _require_int(count, f"pure_core.witness_counts.{part_id}", minimum=0)

    # 2. survivors (v3_schema.MutantSurvivorTable)
    survivors = doc["survivors"]
    if not isinstance(survivors, dict) or set(survivors.keys()) != {"schema_version", "rows"}:
        raise ReceiptError("not-qualified", "survivors: must have exact keys schema_version and rows")
    if survivors.get("schema_version") != MUTANT_SURVIVORS_SCHEMA:
        raise ReceiptError("not-qualified", f"survivors.schema_version: expected {MUTANT_SURVIVORS_SCHEMA!r}")
    rows = survivors.get("rows")
    if not isinstance(rows, list):
        raise ReceiptError("not-qualified", "survivors.rows: must be a list")
    row_keys = frozenset(
        {
            "mutant_id",
            "obligation_id",
            "bucket",
            "mutant_sha256",
            "principal_waiver_id",
            "principal_attestation",
        }
    )
    evidence_gaps = 0
    principal_waived = 0
    seen_mutants: set[str] = set()
    for idx, row in enumerate(rows):
        if not isinstance(row, dict):
            raise ReceiptError("not-qualified", f"survivors.rows[{idx}]: must be an object")
        if set(row.keys()) != row_keys:
            missing = sorted(row_keys - set(row.keys()))
            extra = sorted(set(row.keys()) - row_keys)
            raise ReceiptError(
                "not-qualified",
                f"survivors.rows[{idx}]: key mismatch (missing={missing}, extra={extra})",
            )
        mutant_id = _require_non_empty_str(row["mutant_id"], f"survivors.rows[{idx}].mutant_id")
        if mutant_id in seen_mutants:
            raise ReceiptError("not-qualified", f"survivors.rows[{idx}].mutant_id: duplicate mutant_id {mutant_id!r}")
        seen_mutants.add(mutant_id)
        _require_non_empty_str(row["obligation_id"], f"survivors.rows[{idx}].obligation_id")
        if row["mutant_sha256"] is not None:
            _require_digest(
                row["mutant_sha256"],
                f"survivors.rows[{idx}].mutant_sha256",
                _SHA256,
                "64-char lowercase hex SHA-256",
            )
        bucket = row["bucket"]
        if bucket not in _SURVIVOR_BUCKETS:
            raise ReceiptError("not-qualified", f"survivors.rows[{idx}].bucket: invalid bucket {bucket!r}")
        if bucket == "principal_waived":
            _verify_principal_waiver_row(row, idx, principal_pubkeys)
            principal_waived += 1
        else:
            if row["principal_waiver_id"] is not None:
                raise ReceiptError(
                    "not-qualified",
                    f"survivors.rows[{idx}].principal_waiver_id: must be null when bucket is {bucket!r}",
                )
            if row["principal_attestation"] is not None:
                raise ReceiptError(
                    "not-qualified",
                    f"survivors.rows[{idx}].principal_attestation: must be null when bucket is {bucket!r}",
                )
            if bucket == "evidence_gap":
                evidence_gaps += 1
    if evidence_gaps > 0:
        raise ReceiptError(
            "not-qualified",
            f"survivors.rows: {evidence_gaps} unwaived evidence_gap survivor(s) block merge",
        )

    # 3. interleaving (v3_schema.InterleavingReport)
    interleaving = doc["interleaving"]
    if not isinstance(interleaving, dict) or set(interleaving.keys()) != {
        "schema_version",
        "barriers",
        "schedules_explored",
        "violations",
        "replay_seeds",
    }:
        raise ReceiptError("not-qualified", "interleaving: invalid key set")
    if interleaving.get("schema_version") != INTERLEAVING_SCHEMA:
        raise ReceiptError("not-qualified", f"interleaving.schema_version: expected {INTERLEAVING_SCHEMA!r}")
    barriers = interleaving.get("barriers")
    if not isinstance(barriers, list):
        raise ReceiptError("not-qualified", "interleaving.barriers: must be a list")
    barrier_keys = frozenset({"barrier_id", "passed", "violations"})
    seen_barriers: set[str] = set()
    for b_idx, barrier in enumerate(barriers):
        if not isinstance(barrier, dict):
            raise ReceiptError("not-qualified", f"interleaving.barriers[{b_idx}]: must be an object")
        if set(barrier.keys()) != barrier_keys:
            missing = sorted(barrier_keys - set(barrier.keys()))
            extra = sorted(set(barrier.keys()) - barrier_keys)
            raise ReceiptError(
                "not-qualified",
                f"interleaving.barriers[{b_idx}]: key mismatch (missing={missing}, extra={extra})",
            )
        barrier_id = _require_non_empty_str(barrier["barrier_id"], f"interleaving.barriers[{b_idx}].barrier_id")
        if barrier_id in seen_barriers:
            raise ReceiptError(
                "not-qualified",
                f"interleaving.barriers[{b_idx}].barrier_id: duplicate barrier_id {barrier_id!r}",
            )
        seen_barriers.add(barrier_id)
        passed = barrier["passed"]
        if not isinstance(passed, bool):
            raise ReceiptError(
                "not-qualified",
                f"interleaving.barriers[{b_idx}].passed: must be a boolean, got {passed!r}",
            )
        b_viol = _require_int(barrier["violations"], f"interleaving.barriers[{b_idx}].violations", minimum=0)
        if passed != (b_viol == 0):
            raise ReceiptError(
                "not-qualified",
                f"interleaving.barriers[{b_idx}].passed: inconsistent with violations={b_viol}",
            )
        if not passed or b_viol > 0:
            raise ReceiptError(
                "not-qualified",
                f"interleaving.barriers[{b_idx}].violations: {b_viol} violation(s) block merge",
            )
    replay_seeds = interleaving.get("replay_seeds")
    if not isinstance(replay_seeds, list):
        raise ReceiptError("not-qualified", "interleaving.replay_seeds: must be a list")
    for s_idx, seed in enumerate(replay_seeds):
        _require_int(seed, f"interleaving.replay_seeds[{s_idx}]", minimum=0)
    schedules_explored = _require_int(
        interleaving.get("schedules_explored"), "interleaving.schedules_explored", minimum=0
    )
    violations = _require_int(interleaving.get("violations"), "interleaving.violations", minimum=0)
    if violations > 0:
        raise ReceiptError(
            "not-qualified",
            f"interleaving.violations: {violations} concurrency/interleaving violation(s) block merge",
        )

    # 4. residual_risk_disclosures
    disclosures = doc["residual_risk_disclosures"]
    if not isinstance(disclosures, dict):
        raise ReceiptError("not-qualified", "residual_risk_disclosures: must be an object")
    if set(disclosures.keys()) != set(_DISCLOSURE_KEYS):
        raise ReceiptError("not-qualified", "residual_risk_disclosures: must contain the exact 3 mandatory keys")
    for key in _DISCLOSURE_KEYS:
        _require_non_empty_str(disclosures.get(key), f"residual_risk_disclosures.{key}")

    return {
        "candidate_tree_sha": doc["candidate_tree_sha"],
        "test_suite_sha": doc["test_suite_sha"],
        "obligation_registry_sha": doc["obligation_registry_sha"],
        "witness_count": len(witness_counts),
        "survivor_rows": len(rows),
        "principal_waived_verified": principal_waived,
        "schedules_explored": schedules_explored,
    }


_GIT_STRIP_ENV_KEYS = frozenset(
    {
        "GIT_INDEX_FILE",
        "GIT_DIR",
        "GIT_WORK_TREE",
        "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY",
        "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_REPLACE_REF_BASE",
    }
)


def _git_stdout(repo: Path, args: list[str], *, binary: bool = False) -> bytes:
    clean_env = {k: v for k, v in os.environ.items() if k not in _GIT_STRIP_ENV_KEYS}
    proc = subprocess.run(
        ["git", "-C", str(repo), "--no-replace-objects", *args],
        env=clean_env,
        capture_output=True,
        check=False,
    )
    if proc.returncode != 0:
        err = proc.stderr.decode("utf-8", errors="replace").strip()
        raise ReceiptError("unavailable", f"git {' '.join(args)} failed: {err or f'exit {proc.returncode}'}")
    return proc.stdout


def resolve_commit_tree_sha(repo: Path, head_sha: str) -> str:
    if _GIT_SHA1.fullmatch(head_sha) is None:
        raise ReceiptError("invalid-input", f"--head must be a 40-char lowercase hex git SHA, got {head_sha!r}")
    out = _git_stdout(repo, ["rev-parse", "--verify", f"{head_sha}^{{tree}}"]).decode("ascii").strip()
    if _GIT_SHA1.fullmatch(out) is None:
        raise ReceiptError("unavailable", f"unexpected git tree SHA for {head_sha}: {out!r}")
    return out


def compute_subtree_sha256(repo: Path, subpath: str, *, ref: str | None = None, from_index: bool = False) -> str:
    """Compute a deterministic SHA-256 over a git subtree from a ref or index.

    Every entry contributes ``"<mode> <blob-sha> <path>\\0"`` sorted by path so
    ``ref=HEAD`` and ``from_index=True`` match byte-for-byte when the index is
    unmodified and diverge immediately if a single blob is mutated via
    ``git update-index``.
    """
    if from_index:
        raw = _git_stdout(repo, ["ls-files", "-s", "-z", "--", subpath])
        entries: list[tuple[str, str, str]] = []
        for rec in raw.split(b"\0"):
            if not rec:
                continue
            meta, path_b = rec.split(b"\t", 1)
            parts = meta.decode("ascii").split()
            if len(parts) != 3 or parts[2] != "0":
                stage = parts[2] if len(parts) >= 3 else "unknown"
                raise ReceiptError(
                    "not-qualified",
                    f"locked_tests_tree_sha: unmerged index entry (stage {stage}) at {path_b.decode('utf-8', errors='replace')!r}",
                )
            mode, blob = parts[0], parts[1]
            entries.append((path_b.decode("utf-8"), mode, blob))
    else:
        assert ref is not None
        raw = _git_stdout(repo, ["ls-tree", "-r", "--full-tree", "-z", ref, "--", subpath])
        entries = []
        for rec in raw.split(b"\0"):
            if not rec:
                continue
            meta, path_b = rec.split(b"\t", 1)
            parts = meta.decode("ascii").split()
            mode, obj_type, blob = parts[0], parts[1], parts[2]
            if obj_type != "blob":
                continue
            entries.append((path_b.decode("utf-8"), mode, blob))
    if not entries:
        raise ReceiptError("not-qualified", f"locked_tests_tree_sha: subtree {subpath!r} is empty or absent")
    entries.sort(key=lambda item: item[0])
    hasher = hashlib.sha256()
    for path_s, mode, blob in entries:
        hasher.update(f"{mode} {blob} {path_s}\0".encode("utf-8"))
    return hasher.hexdigest()


def _resolve_state_dir() -> Path | None:
    override = os.environ.get("FM_STATE_OVERRIDE")
    if override:
        return Path(override)
    fm_home = os.environ.get("FM_HOME")
    if fm_home:
        return Path(fm_home) / "state"
    return None


def _append_audit_record(state_dir: Path, record: dict[str, Any]) -> None:
    state_dir.mkdir(parents=True, exist_ok=True)
    ledger = state_dir / "evidence-receipts.jsonl"
    line = (json.dumps(record, sort_keys=True, separators=(",", ":"), ensure_ascii=True) + "\n").encode("utf-8")
    fd = os.open(ledger, os.O_WRONLY | os.O_CREAT | os.O_APPEND, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX)
        os.write(fd, line)
    finally:
        try:
            fcntl.flock(fd, fcntl.LOCK_UN)
        finally:
            os.close(fd)


def _find_closing_backticks(text: str, pos: int, tick_len: int) -> int:
    """Return index immediately after the matching closing backtick run, or -1 if unmatched."""
    n = len(text)
    k = pos
    while k < n:
        if text[k] == "`":
            m = k
            while m < n and text[m] == "`":
                m += 1
            if m - k == tick_len:
                return m
            k = m
            continue
        k += 1
    return -1


def _strip_html_comments_in_para(para: str) -> tuple[str, bool]:
    """Strip HTML comments in one paragraph while preserving matched inline backtick code spans."""
    out: list[str] = []
    i = 0
    n = len(para)
    in_comment = False
    while i < n:
        if in_comment:
            end_idx = para.find("-->", i)
            if end_idx == -1:
                return "".join(out), True
            i = end_idx + 3
            in_comment = False
            continue
        if para[i] == "\\" and i + 1 < n:
            out.append(para[i : i + 2])
            i += 2
            continue
        if para[i] == "`":
            j = i
            while j < n and para[j] == "`":
                j += 1
            tick_len = j - i
            close_end = _find_closing_backticks(para, j, tick_len)
            if close_end != -1:
                out.append(para[i:close_end])
                i = close_end
            else:
                out.append(para[i:j])
                i = j
            continue
        if para.startswith("<!--", i):
            in_comment = True
            i += 4
            continue
        out.append(para[i])
        i += 1
    return "".join(out), in_comment


def _strip_fenced_blocks(text: str) -> str:
    """Remove CommonMark fenced code blocks, indented code blocks, and HTML comments (outside matched code spans)."""
    out: list[str] = []
    para_lines: list[str] = []
    fence_char = ""
    fence_len = 0
    fence_max_indent = 3
    fence_container_indent = 0
    in_comment = False
    list_marker_re = re.compile(r"^(?:[-*+]|\d+[.)])[ \t]+")
    atx_heading_re = re.compile(r"^ {0,3}#{1,6}(?:[ \t]|$)")

    def flush_para() -> None:
        nonlocal in_comment
        if not para_lines:
            return
        cleaned, in_comment = _strip_html_comments_in_para("\n".join(para_lines))
        para_lines.clear()
        for cl in cleaned.splitlines():
            if cl.strip() and not cl.expandtabs(4).startswith("    "):
                out.append(cl)

    for line in text.splitlines():
        while True:
            if fence_char:
                expanded = line.expandtabs(4)
                if expanded.strip():
                    indent = len(expanded) - len(expanded.lstrip(" "))
                    if fence_container_indent > 0 and indent < fence_container_indent:
                        fence_char = ""
                        fence_len = 0
                        fence_max_indent = 3
                        fence_container_indent = 0
                        continue
                    if indent <= fence_max_indent:
                        stripped = expanded[indent:]
                        if stripped.startswith(fence_char * fence_len) and stripped.lstrip(fence_char).strip(" \t") == "":
                            fence_char = ""
                            fence_len = 0
                            fence_max_indent = 3
                            fence_container_indent = 0
                break
            if in_comment:
                end_idx = line.find("-->")
                if end_idx == -1:
                    break
                line = line[end_idx + 3 :]
                in_comment = False
                if not line.strip():
                    break
                continue
            if not line.strip():
                flush_para()
                break
            raw_expanded = line.expandtabs(4)
            if raw_expanded.startswith("    "):
                flush_para()
                if in_comment:
                    continue
                break
            raw_indent = len(raw_expanded) - len(raw_expanded.lstrip(" "))
            raw_stripped = raw_expanded[raw_indent:]
            m_list = list_marker_re.match(raw_stripped)
            content_offset = raw_indent + (len(m_list.group(0)) if m_list else 0)
            candidate = raw_stripped[len(m_list.group(0)) :] if m_list else raw_stripped
            if candidate.startswith("```") or candidate.startswith("~~~"):
                ch = candidate[0]
                run = len(candidate) - len(candidate.lstrip(ch))
                info = candidate[run:]
                if run >= 3 and (ch != "`" or "`" not in info):
                    flush_para()
                    if in_comment:
                        continue
                    fence_char = ch
                    fence_len = run
                    fence_max_indent = (content_offset + 3) if m_list else 3
                    fence_container_indent = content_offset if m_list else 0
                    break
            if atx_heading_re.match(raw_expanded):
                flush_para()
                if in_comment:
                    continue
                cleaned, in_comment = _strip_html_comments_in_para(line)
                if cleaned.strip():
                    out.append(cleaned)
                break
            para_lines.append(line)
            break
    flush_para()
    return "\n".join(out)


def _cmd_check_contract(args: argparse.Namespace) -> int:
    contract_path: Path = args.contract
    if not contract_path.exists():
        if args.require_exists or args.require_v3:
            print(f"error: contract not found: {contract_path}", file=sys.stderr)
            return 2
        return 3
    try:
        # Follow supported in-task symlinks accepted by fm-dod-lib.sh / fm-spawn.sh.
        resolved = contract_path.resolve(strict=True)
        if not resolved.is_file():
            raise ReceiptError("invalid-input", f"contract: {contract_path} must be a regular file")
        raw = resolved.read_bytes()
        text = _strip_fenced_blocks(raw.decode("utf-8"))
    except (ReceiptError, OSError, UnicodeDecodeError) as exc:
        print(f"error: {exc}", file=sys.stderr)
        return 2
    declared = _CONTRACT_REQUIRED_RE.search(text) is not None
    if not declared and not args.require_v3:
        return 3
    if args.expected_sha256 is not None:
        if _SHA256.fullmatch(args.expected_sha256) is None:
            print(f"error: invalid pinned contract sha256: {args.expected_sha256!r}", file=sys.stderr)
            return 2
        actual = _sha256_hex(raw)
        if actual != args.expected_sha256:
            print(
                f"error: contract sha256 mismatch for {contract_path}: expected {args.expected_sha256}, got {actual}",
                file=sys.stderr,
            )
            return 2
    if not declared:
        print(
            f"error: task metadata pins v3_evidence_receipt=required, but contract {contract_path} lacks declaration",
            file=sys.stderr,
        )
        return 2
    matches = _CONTRACT_LOCKED_TESTS_LINE_RE.findall(text)
    if matches:
        val = matches[-1].strip()
        if _SHA256.fullmatch(val) is None:
            print(f"error: malformed v3-locked-tests-sha in {contract_path}: {val!r}", file=sys.stderr)
            return 2
        print(val)
    return 0


def _cmd_tree_sha256(args: argparse.Namespace) -> int:
    try:
        digest = compute_subtree_sha256(
            args.repo,
            args.subpath,
            ref=args.ref,
            from_index=args.index,
        )
    except ReceiptError as exc:
        print(f"error: {exc.message}", file=sys.stderr)
        return 1
    print(digest)
    return 0


def _cmd_verify(args: argparse.Namespace) -> int:
    try:
        pubkey_path: Path
        if args.pubkey is not None:
            pubkey_path = args.pubkey
        else:
            fm_home = os.environ.get("FM_HOME")
            if not fm_home:
                raise ReceiptError("invalid-input", "FM_HOME or --pubkey must be set")
            pubkey_path = Path(fm_home) / "config" / "v3-receipt-pubkey.pem"

        pubkey_pem = _read_regular_file(pubkey_path, "pubkey")
        receipt_raw = _read_regular_file(args.receipt, "receipt")
        sig_raw = _read_regular_file(args.sig, "sig")
        principal_pems = [_read_regular_file(p, "principal-pubkey") for p in args.principal_pubkey]

        doc = _strict_json_loads(receipt_raw, "receipt")
        summary = validate_receipt_document(doc, principal_pems)
        canonical = _canonical_json_bytes(doc)

        # Verify Ed25519 signature over canonical JSON bytes via system openssl.
        _require_openssl_ed25519_verify(pubkey_pem, canonical, sig_raw, "evidence-receipt")

        # Verify candidate_tree_sha == live PR head^{tree}.
        head_tree_sha = resolve_commit_tree_sha(args.repo, args.head)
        if summary["candidate_tree_sha"] != head_tree_sha:
            raise ReceiptError(
                "not-qualified",
                f"candidate_tree_sha mismatch: receipt has {summary['candidate_tree_sha']}, "
                f"head {args.head} tree is {head_tree_sha}",
            )

        # Verify authoritative locked /tests digest, HEAD subtree, and live git index.
        expected_tests = _require_digest(
            args.locked_tests_sha,
            "--locked-tests-sha",
            _SHA256,
            "64-char lowercase hex SHA-256",
        )
        if summary["test_suite_sha"] != expected_tests:
            raise ReceiptError(
                "not-qualified",
                f"locked_tests_tree_sha mismatch: receipt has {summary['test_suite_sha']}, "
                f"expected {expected_tests}",
            )
        actual_head_tests = compute_subtree_sha256(args.repo, args.locked_tests_path, ref=args.head)
        if summary["test_suite_sha"] != actual_head_tests:
            raise ReceiptError(
                "not-qualified",
                f"locked_tests_tree_sha mismatch at {args.head}:{args.locked_tests_path}: "
                f"receipt has {summary['test_suite_sha']}, tree has {actual_head_tests}",
            )
        actual_index_tests = compute_subtree_sha256(args.repo, args.locked_tests_path, from_index=True)
        if summary["test_suite_sha"] != actual_index_tests:
            raise ReceiptError(
                "not-qualified",
                f"locked_tests_tree_sha mismatch in git index for {args.locked_tests_path}: "
                f"receipt has {summary['test_suite_sha']}, index has {actual_index_tests}",
            )

        state_dir = _resolve_state_dir()
        if state_dir is None:
            raise ReceiptError("invalid-input", "FM_HOME or FM_STATE_OVERRIDE must be set to record audit ledger")
        audit_record = {
            "schema": AUDIT_SCHEMA,
            "at": int(time.time()),
            "pr": args.pr,
            "task": args.task,
            "head": args.head,
            "candidate_tree_sha": summary["candidate_tree_sha"],
            "test_suite_sha": summary["test_suite_sha"],
            "obligation_registry_sha": summary["obligation_registry_sha"],
            "receipt_sha256": _sha256_hex(canonical),
            "sig_sha256": _sha256_hex(sig_raw),
            "pubkey_sha256": _sha256_hex(pubkey_pem),
            "principal_waived_verified": summary["principal_waived_verified"],
        }
        _append_audit_record(state_dir, audit_record)

        result = {"ok": True, **audit_record}
        if args.json:
            print(json.dumps(result, sort_keys=True))
        else:
            print(
                f"evidence-receipt: PASS head={args.head} "
                f"candidate_tree_sha={summary['candidate_tree_sha']} "
                f"receipt_sha256={audit_record['receipt_sha256']}"
            )
        return 0
    except ReceiptError as exc:
        if args.json:
            print(json.dumps({"ok": False, "error": {"kind": exc.kind, "message": exc.message}}, sort_keys=True))
        else:
            print(f"error: {exc.message}", file=sys.stderr)
        return 2 if exc.kind == "invalid-input" else 1


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(description="Verify Ed25519-signed Stage-Zero v3 Evidence Receipts.")
    sub = parser.add_subparsers(dest="command", required=True)

    p_verify = sub.add_parser("verify", help="Verify an EvidenceReceipt + 64-byte raw Ed25519 signature.")
    p_verify.add_argument("--pr", required=True, help="Canonical PR URL")
    p_verify.add_argument("--head", required=True, help="40-char lowercase hex git commit SHA of PR head")
    p_verify.add_argument("--receipt", required=True, type=Path, help="Path to evidence-receipt.json")
    p_verify.add_argument("--sig", required=True, type=Path, help="Path to 64-byte raw Ed25519 evidence-receipt.sig")
    p_verify.add_argument("--pubkey", type=Path, default=None, help="Ed25519 public key PEM (default: $FM_HOME/config/v3-receipt-pubkey.pem)")
    p_verify.add_argument("--repo", required=True, type=Path, help="Git repository path for exact head^{tree} and index verification")
    p_verify.add_argument("--locked-tests-sha", required=True, help="Authoritative 64-hex SHA-256 of locked /tests tree")
    p_verify.add_argument("--locked-tests-path", default="tests", help="Subtree path in --repo checked against test_suite_sha in HEAD and git index")
    p_verify.add_argument("--principal-pubkey", type=Path, action="append", default=[], help="Trusted Principal Ed25519 public key PEM (repeatable)")
    p_verify.add_argument("--task", default="", help="Optional task ID for audit ledger")
    p_verify.add_argument("--json", action="store_true", help="Emit structured JSON output")
    p_verify.set_defaults(func=_cmd_verify)

    p_cc = sub.add_parser("check-contract", help="Check whether a contract file requires v3-evidence-receipt.")
    p_cc.add_argument("--contract", required=True, type=Path, help="Path to contract.md")
    p_cc.add_argument("--require-exists", action="store_true", help="Fail closed (exit 2) when --contract does not exist")
    p_cc.add_argument("--require-v3", action="store_true", help="Fail closed (exit 2) when trusted task metadata pins v3 receipt requirement")
    p_cc.add_argument("--expected-sha256", default=None, help="Verify pinned 64-hex SHA-256 of the contract file")
    p_cc.set_defaults(func=_cmd_check_contract)

    p_tree = sub.add_parser("tree-sha256", help="Compute deterministic SHA-256 of a git subtree.")
    p_tree.add_argument("--repo", required=True, type=Path)
    p_tree.add_argument("--subpath", required=True)
    group = p_tree.add_mutually_exclusive_group(required=True)
    group.add_argument("--ref", default=None)
    group.add_argument("--index", action="store_true")
    p_tree.set_defaults(func=_cmd_tree_sha256)

    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)
    return int(args.func(args))


if __name__ == "__main__":
    raise SystemExit(main())
