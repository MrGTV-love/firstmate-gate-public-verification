#!/usr/bin/env python3
"""Deterministic readiness, custody, and verification gate for Rows 1-3 design gates.

Usage:
  fm-guard-readiness.py check --record-dir DIR --repo-dir REPO --base SHA --head SHA
      [--scope SCOPE] [--eval-scope SCOPE] [--hook-scope SCOPE] [--require-scope]
      [--config-file PATH] [--derived-author-families CSV] [--meta-file PATH]
      [--seal-file PATH] [--state-dir DIR] [--task-id ID] [--require-seal]
      [--trusted-eval-receipt PATH] [--expect-eval-run ID] [--eval-custody-dir DIR]
      [--eval-checker-sha256 HEX] [--freeze-snapshot PATH] [--pr-url URL]
      [--base-tip SHA] [--snapshot-nonce NONCE] [--live-data-dir DIR]
      [--auto] [--json]
  fm-guard-readiness.py classify-diff --repo-dir REPO --base SHA --head SHA [--json]
  fm-guard-readiness.py classify-intake --brief PATH [--contract PATH]
      [--repo-dir REPO] [--owned-path PATH]...
      [--reconcile --task-id ID --guard-scope SCOPE --eval-scope SCOPE --hook-scope SCOPE]
      [--json]
  fm-guard-readiness.py run-pre-code-check --task-id ID --record-dir DIR --repo-dir REPO
      --base SHA [--head REF] [--state-dir DIR] [--config-dir DIR]
      [--author-models CSV] [--model MODEL] [--round N]
      [--eval-custody-dir DIR] [--eval-checker-sha256 HEX]
      [--allow-late --late-reason TEXT] [--json]
  fm-guard-readiness.py run-eval --task-id ID --record-dir DIR --repo-dir REPO
      --head SHA [--base SHA] [--config-dir DIR] [--state-dir DIR]
      --candidate-cmd CMD [--config-id CFG] [--run-id RUN]
      [--eval-custody-dir DIR] [--eval-checker-sha256 HEX] [--json]

Exit codes:
  0  ready / passed (or out of scope under --auto)
  1  blocked, refused, or unreadable/malformed evidence
  2  usage, removed flag/subcommand, or invalid CLI input
"""
import argparse
import json
import os
from pathlib import Path
import re
import stat
import sys

BIN = Path(__file__).resolve().parent
TRIGGERS_JSON = BIN.parent / ".agents" / "skills" / "agent-skill-trigger-index" / "triggers.json"
DEFAULT_GUARD_DESIGN_SKILL = Path.home() / ".agents" / "skills" / "guard-design" / "SKILL.md"
SHA256_RE = re.compile(r"^[0-9a-f]{64}$")
COMMIT_SHA_RE = re.compile(r"^[0-9a-f]{40}$|^[0-9a-f]{64}$")
ID_RE = re.compile(r"^[A-Za-z][A-Za-z0-9_.-]*$")
LOCATION_RE = re.compile(r"^([^:\s][^:]*)::([A-Za-z_][A-Za-z0-9_]*)$")
PR_URL_RE = re.compile(r"^https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/pull/([1-9][0-9]*)/?$")
VALID_SCOPES = {"strict", "standard", "exempt-p12"}
VALID_EVAL_HOOK_SCOPES = {"strict", "standard"}
VALID_FAULT_KINDS = {"absent", "unreadable", "failed", "stale", "malformed", "forged"}
VALID_VERDICTS = {"PASS", "PASS WITH NOTES"}
DESIGN_CLOSURE_SCHEMA = "fm-design-closure.v1"
DESIGN_CLOSURE_FIELDS = frozenset({
    "schema",
    "record_dir",
    "review_sha256",
    "plan_sha256",
    "design_sha256",
    "approval_reference",
})
HOOK_MODES_REQ = ("intended_event", "nearby_non_event", "failure_and_interruption", "repeat_and_composition", "cost_and_side_effects")
ROUTINE_REGISTRY_FIELDS = frozenset({"sites", "test", "layer_note", "telemetry_note", "fail_direction_note", "budget_reason", "remedy_verified", "emitters", "version"})
HOOK_MANIFEST_EXACT = frozenset({
    ".claude/settings.json",
    ".claude/settings.local.json",
    ".agents/hooks.json",
    ".codex/hooks.json",
    ".cursor/hooks.json",
    ".gemini/settings.json",
    ".pre-commit-config.yaml",
    ".pre-commit-config.yml",
    ".pre-commit-hooks.yaml",
})
HOOK_MANIFEST_RE = (
    re.compile(r"^\.claude/mods/.+/hooks/hooks\.json$"),
    re.compile(r"^\.grok/hooks/[^/]+\.json$"),
)

_RECORD_MODULE = []
_RUNNER_MODULE = []
_EMPTY_SET = frozenset()
_EXTENDED_STDLIB_LOADED = False
PurePosixPath = ast = hashlib = importlib = pwd = secrets = shutil = subprocess = tempfile = time = unicodedata = None


def _load_extended_stdlib():
    """Defer heavy stdlib imports outside classify-intake cold starts."""
    global _EXTENDED_STDLIB_LOADED, PurePosixPath, ast, hashlib, importlib, pwd, secrets, shutil, subprocess, tempfile, time, unicodedata
    if _EXTENDED_STDLIB_LOADED:
        return
    from pathlib import PurePosixPath as _PurePosixPath
    import ast as _ast
    import hashlib as _hashlib
    import importlib as _importlib
    import importlib.util  # noqa: F401
    import pwd as _pwd
    import secrets as _secrets
    import shutil as _shutil
    import subprocess as _subprocess
    import tempfile as _tempfile
    import time as _time
    import unicodedata as _unicodedata

    PurePosixPath = _PurePosixPath
    ast = _ast
    hashlib = _hashlib
    importlib = _importlib
    pwd = _pwd
    secrets = _secrets
    shutil = _shutil
    subprocess = _subprocess
    tempfile = _tempfile
    time = _time
    unicodedata = _unicodedata
    _EXTENDED_STDLIB_LOADED = True


def load_record_module():
    _load_extended_stdlib()
    if not _RECORD_MODULE:
        spec = importlib.util.spec_from_file_location("fm_review_record", BIN / "fm-review-record.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _RECORD_MODULE.append(module)
    return _RECORD_MODULE[0]


def load_runner_module():
    _load_extended_stdlib()
    if not _RUNNER_MODULE:
        spec = importlib.util.spec_from_file_location("fm_review_runner", BIN / "fm-review-runner.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _RUNNER_MODULE.append(module)
    return _RUNNER_MODULE[0]


def derive_model_family(model_id):
    mod = load_record_module()
    try:
        return mod.model(model_id, "model")
    except Exception:
        return "unknown"


def clean_git_env():
    strip_exact = {
        "GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR",
        "GIT_OBJECT_DIRECTORY", "GIT_ALTERNATE_OBJECT_DIRECTORIES",
        "GIT_CONFIG_PARAMETERS", "GIT_CONFIG_COUNT", "GIT_CONFIG_GLOBAL",
        "GIT_CONFIG_SYSTEM",
    }
    env = {
        k: v for k, v in os.environ.items()
        if k not in strip_exact and not k.startswith(("GIT_CONFIG_KEY_", "GIT_CONFIG_VALUE_"))
    }
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_GRAFT_FILE"] = os.devnull
    return env


def git_run(repo_dir, *args):
    _load_extended_stdlib()
    return subprocess.run(
        ["git", "-C", str(repo_dir), *args],
        capture_output=True, text=True, check=False, env=clean_git_env(),
    )


def git_run_bytes(repo_dir, *args):
    _load_extended_stdlib()
    return subprocess.run(
        ["git", "-C", str(repo_dir), *args],
        capture_output=True, check=False, env=clean_git_env(),
    )


def read_regular_file_stat(path):
    """Open a regular, non-symlink file with O_NOFOLLOW|O_NONBLOCK and return (bytes, mtime, mtime_ns)."""
    try:
        fd = os.open(str(path), os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
    except OSError as exc:
        raise OSError(f"{path} cannot be opened as a regular non-symlink file ({exc.strerror or exc})") from exc
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            raise OSError(f"{path} is not a regular file")
        with os.fdopen(fd, "rb") as stream:
            fd = -1
            data = stream.read()
        return data, info.st_mtime, info.st_mtime_ns
    finally:
        if fd >= 0:
            os.close(fd)


def read_regular_file(path):
    data, mtime, _ = read_regular_file_stat(path)
    return data, mtime


def snapshot_input(path, include_mtime=False):
    """Read one input file ONCE, returning (exists, raw_bytes, mtime, error, digest_marker)."""
    _load_extended_stdlib()
    if path is None:
        return False, None, None, None, "absent"
    p = Path(path)
    if not os.path.lexists(str(p)):
        return False, None, None, None, "absent"
    try:
        data, mtime, mtime_ns = read_regular_file_stat(p)
        digest = hashlib.sha256(data).hexdigest()
        marker = f"{digest}:{mtime_ns}" if include_mtime else digest
        return True, data, mtime, None, marker
    except OSError as exc:
        return True, None, None, exc, "unreadable"


def _reject_nonstandard_json_constant(token):
    raise ValueError(f"non-standard JSON constant {token!r} is not allowed")


def _reject_duplicate_json_keys(pairs):
    obj = {}
    for key, val in pairs:
        if key in obj:
            raise ValueError(f"duplicate JSON object key {key!r}")
        obj[key] = val
    return obj


def strict_json_loads(text):
    """Parse strict RFC 8259 JSON, rejecting duplicate object keys and NaN/Infinity constants."""
    return json.loads(
        text,
        object_pairs_hook=_reject_duplicate_json_keys,
        parse_constant=_reject_nonstandard_json_constant,
    )


def _atomic_write_readonly(path, content_bytes, mode=0o444):
    _load_extended_stdlib()
    path = Path(path)
    path.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    if path.exists() and not path.is_symlink():
        try:
            os.chmod(path, 0o600)
        except OSError:
            pass
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    fd = os.open(str(tmp), os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    try:
        with os.fdopen(fd, "wb") as handle:
            fd = -1
            handle.write(content_bytes)
        os.chmod(tmp, mode)
        os.replace(tmp, path)
    finally:
        if fd >= 0:
            os.close(fd)
        if tmp.exists():
            try:
                os.unlink(tmp)
            except OSError:
                pass


def _is_symlink_free_dir(path, root_boundary=None):
    """Verify path exists as a directory with zero symlink components from root_boundary (or /)."""
    p = Path(os.path.abspath(str(path)))
    stop = Path(os.path.abspath(str(root_boundary))) if root_boundary else None
    cur = p
    chain = []
    while True:
        chain.append(cur)
        if stop is not None and cur == stop:
            break
        if cur.parent == cur:
            break
        cur = cur.parent
    for comp in reversed(chain):
        try:
            st = os.lstat(str(comp))
        except OSError as exc:
            return False, f"{comp} is unreadable or absent ({exc})"
        if stat.S_ISLNK(st.st_mode):
            if sys.platform == "darwin" and str(comp) in ("/var", "/tmp"):
                continue
            return False, f"{comp} is a symlink"
        if not stat.S_ISDIR(st.st_mode):
            return False, f"{comp} is not a directory"
    return True, None


def _is_under_any(path_real, roots):
    p_str = os.path.realpath(str(path_real))
    for r in roots:
        if not r:
            continue
        r_str = os.path.realpath(str(r))
        if p_str == r_str or p_str.startswith(r_str.rstrip("/") + "/"):
            return True
    return False


def _temp_root_paths(pw_tmp):
    """Return configured and OS temporary root directory paths."""
    return [r for r in ("/tmp", "/private/tmp", "/var/tmp", os.environ.get("TMPDIR", ""), pw_tmp) if r and r != "/"]


def _is_worker_writable_task_temp(path_obj, task_id, temp_roots, pw_tmp):
    """Return True when path_obj resides inside a worker-writable task or harness temp tree."""
    pw_tmp_real = os.path.realpath(pw_tmp) if pw_tmp else ""
    uid_claude_prefix = f"claude-{os.getuid()}"
    for cand_raw in dict.fromkeys([os.path.abspath(str(path_obj)), os.path.realpath(str(path_obj))]):
        cand_p = Path(cand_raw)
        for tr in temp_roots:
            for tr_form in dict.fromkeys([os.path.abspath(str(tr)), os.path.realpath(str(tr))]):
                if tr_form == "/":
                    continue
                if cand_raw != tr_form and not cand_raw.startswith(tr_form.rstrip("/") + "/"):
                    continue
                rel_parts = cand_p.relative_to(tr_form).parts
                if not rel_parts or rel_parts[0] == uid_claude_prefix:
                    return True
                if task_id:
                    if tr_form in (pw_tmp, pw_tmp_real) and task_id in rel_parts[0]:
                        return True
                    if any(seg.startswith(f"fm-{task_id}") for seg in rel_parts):
                        return True
    return False


def _is_isolated_test_home_state_receipt(receipt_path, ctx, record_dir, temp_roots):
    """Permit temp-located receipt only at canonical <home>/state/<task>.eval-runner-receipt.json."""
    state_dir = ctx.get("state_dir")
    task_id = ctx.get("task_id") or ""
    if state_dir is None or not task_id or state_dir.name != "state":
        return False
    rdir = Path(os.path.abspath(str(record_dir)))
    if (
        os.path.islink(str(state_dir))
        or os.path.islink(str(receipt_path))
        or os.path.islink(str(rdir))
        or os.path.islink(str(rdir.parent))
    ):
        return False
    try:
        expected_receipt = state_dir / f"{task_id}.eval-runner-receipt.json"
        if os.path.realpath(str(receipt_path)) != os.path.realpath(str(expected_receipt)):
            return False
        state_parent_real = os.path.realpath(str(state_dir.parent))
        rdir_real = Path(os.path.realpath(str(rdir)))
    except OSError:
        return False
    if state_parent_real in {os.path.realpath(str(t)) for t in temp_roots}:
        return False
    if rdir_real.parent.name == "data":
        return rdir_real.name == task_id and os.path.realpath(str(state_dir)) == os.path.realpath(str(rdir_real.parent.parent / "state"))
    if rdir_real.parent.name == f"{task_id}.readiness-verified":
        return os.path.realpath(str(state_dir)) == os.path.realpath(str(rdir_real.parent.parent))
    return False


def _is_forbidden_eval_receipt(receipt_path, ctx, repo_dir, record_dir, data_dir, pw_tmp, explicit_rec, live_data_dir=None):
    """Return True when eval receipt sits inside worker-writable, explicit temp, or non-sibling temp paths."""
    state_dir = ctx.get("state_dir")
    state_data_dir = (state_dir.parent / "data") if state_dir is not None else None
    live_data_parent = Path(live_data_dir).parent if live_data_dir and Path(live_data_dir).parent.name == "data" else None
    worker_roots = [repo_dir, record_dir, data_dir, live_data_dir, live_data_parent, state_data_dir]
    if _is_under_any(receipt_path, worker_roots):
        return True
    if os.path.islink(str(receipt_path)) or (not explicit_rec and state_dir is not None and os.path.islink(str(state_dir))):
        return True
    temp_roots = _temp_root_paths(pw_tmp)
    if not _is_under_any(receipt_path, temp_roots):
        return False
    if explicit_rec:
        return True
    if _is_worker_writable_task_temp(receipt_path, ctx.get("task_id") or "", temp_roots, pw_tmp):
        return True
    return not _is_isolated_test_home_state_receipt(receipt_path, ctx, record_dir, temp_roots)


def _strict_int_nonneg(val):
    return isinstance(val, int) and not isinstance(val, bool) and val >= 0


def normalize_repo_path(raw_path):
    """Normalize repo path to NFC lowercase POSIX form, preserving leading dots on dotfiles."""
    if raw_path.isascii():
        p = raw_path.replace("\\", "/")
    else:
        _load_extended_stdlib()
        p = unicodedata.normalize("NFC", raw_path).replace("\\", "/")
    while p.startswith("./"):
        p = p[2:]
    p = p.lstrip("/")
    return p.lower()


def _iter_repo_tree(repo_dir, ref):
    res = git_run_bytes(repo_dir, "ls-tree", "-r", "-z", ref)
    if res.returncode != 0:
        err = res.stderr.decode("utf-8", errors="replace").strip()
        return None, f"git ls-tree failed for {ref}: {err or f'exit {res.returncode}'}"
    tree = {}
    for entry in res.stdout.split(b"\x00"):
        if not entry:
            continue
        head_part, sep, raw_path_b = entry.partition(b"\t")
        if not sep:
            return None, f"malformed ls-tree entry at {ref}"
        parts = head_part.decode("ascii", errors="replace").split(" ")
        if len(parts) != 3:
            return None, f"malformed ls-tree metadata at {ref}"
        mode, obj_type, oid = parts
        raw_path = raw_path_b.decode("utf-8", errors="surrogateescape")
        tree[normalize_repo_path(raw_path)] = (mode, obj_type, oid, raw_path)
    return tree, None


def _read_blob_from_entry(repo_dir, ref, entry):
    if entry is None:
        return None, None
    mode, obj_type, oid, orig_path = entry
    if mode == "120000":
        return None, f"{ref}:{orig_path} is a symlink (mode 120000)"
    if obj_type != "blob":
        return None, f"{ref}:{orig_path} is not a blob (type={obj_type})"
    cat = git_run_bytes(repo_dir, "cat-file", "blob", oid)
    if cat.returncode != 0:
        err = cat.stderr.decode("utf-8", errors="replace").strip()
        return None, f"git cat-file blob failed for {ref}:{orig_path} ({oid}): {err or f'exit {cat.returncode}'}"
    return cat.stdout, None


def _read_git_path_strict(repo_dir, ref, rel_path):
    res = git_run_bytes(repo_dir, "ls-tree", "-z", ref, "--", rel_path)
    if res.returncode != 0:
        err = res.stderr.decode("utf-8", errors="replace").strip()
        return False, None, f"git ls-tree failed on {ref}:{rel_path}: {err or f'exit {res.returncode}'}"
    if not res.stdout:
        return False, None, None
    first = next((item for item in res.stdout.split(b"\x00") if item), None)
    if not first or b"\t" not in first:
        return True, None, f"malformed ls-tree output on {ref}:{rel_path}"
    meta_b, _, orig_b = first.partition(b"\t")
    parts = meta_b.decode("ascii", errors="replace").split(" ")
    if len(parts) != 3:
        return True, None, f"malformed ls-tree entry on {ref}:{rel_path}"
    mode, obj_type, oid = parts
    raw_bytes, err = _read_blob_from_entry(repo_dir, ref, (mode, obj_type, oid, orig_b.decode("utf-8", errors="replace")))
    return True, raw_bytes, err


def _is_strict_guard_entry(entry):
    if not isinstance(entry, dict):
        return False
    harm = entry.get("harm")
    tier = entry.get("tier")
    return (isinstance(harm, str) and harm.strip().lower() == "irreversible") or (
        isinstance(tier, str) and tier.strip().upper() == "A"
    )


def _is_dynamic_row1_guard(entry):
    if _is_strict_guard_entry(entry):
        return True
    dec = entry.get("decision")
    return isinstance(dec, str) and dec.strip().lower() in ("deny", "refuse", "block")


def _guard_contract(entry):
    if isinstance(entry, dict):
        entry = {k: v for k, v in entry.items() if k not in ROUTINE_REGISTRY_FIELDS}
    return json.dumps(entry, sort_keys=True)


def parse_row_scope_token(raw_scope, field_name="guard_design_scope", valid_values=VALID_SCOPES):
    """Normalize structured Row 1-3 --scope metadata token; refuse unrecognized non-empty tokens."""
    val = (raw_scope or "").strip().lower()
    if not val:
        return None, None
    if val not in valid_values:
        return "invalid", f"{field_name} has unrecognized value {val!r}"
    return val, None


def parse_scope_token(raw_scope):
    """Normalize structured Row 1 --scope metadata token; refuse unrecognized non-empty tokens."""
    return parse_row_scope_token(raw_scope, "guard_design_scope", VALID_SCOPES)


def registry_has_strict_diff(repo_dir, merge_base, head):
    """True when merge_base..head adds or deletes an irreversible or tier-A guard in docs/guards/registry.json, or changes a non-routine contract field on one."""
    _load_extended_stdlib()
    diff = git_run_bytes(repo_dir, "diff", "--name-only", "-z", "--no-renames", merge_base, head, "--", "docs/guards/registry.json")
    if diff.returncode != 0:
        return True, "cannot inspect docs/guards/registry.json diff"
    if not diff.stdout:
        return False, None
    base_guards = {}
    base_found, base_raw, base_err = _read_git_path_strict(repo_dir, merge_base, "docs/guards/registry.json")
    if base_err:
        return True, f"base docs/guards/registry.json at merge-base unreadable: {base_err}"
    if base_found:
        try:
            base_reg = strict_json_loads(base_raw.decode("utf-8"))
            if isinstance(base_reg, dict) and isinstance(base_reg.get("guards"), list):
                for entry in base_reg["guards"]:
                    if isinstance(entry, dict) and isinstance(entry.get("id"), str) and entry["id"].strip():
                        base_guards[entry["id"]] = entry
            else:
                return True, "base docs/guards/registry.json at merge-base could not be parsed as strict JSON"
        except (ValueError, UnicodeError, TypeError, AttributeError):
            return True, "base docs/guards/registry.json at merge-base could not be parsed as strict JSON"
    head_found, head_raw, head_err = _read_git_path_strict(repo_dir, head, "docs/guards/registry.json")
    if head_err:
        return True, f"modified docs/guards/registry.json at head unreadable: {head_err}"
    if not head_found:
        if any(_is_strict_guard_entry(bentry) for bentry in base_guards.values()):
            return True, None
        return False, None
    try:
        head_reg = strict_json_loads(head_raw.decode("utf-8"))
    except (ValueError, UnicodeError):
        return True, "modified docs/guards/registry.json at head is not valid JSON"
    if not isinstance(head_reg, dict) or not isinstance(head_reg.get("guards"), list):
        return True, "modified docs/guards/registry.json at head has invalid guards list"
    head_guards = {}
    for idx, entry in enumerate(head_reg["guards"]):
        if not isinstance(entry, dict):
            return True, f"modified docs/guards/registry.json guards[{idx}] is not an object"
        gid = entry.get("id")
        if not isinstance(gid, str) or not gid.strip():
            return True, f"modified docs/guards/registry.json guards[{idx}] has missing or invalid id"
        if gid in head_guards:
            return True, f"modified docs/guards/registry.json contains duplicate guard id {gid!r}"
        head_guards[gid] = entry
    valid_harms = {"irreversible", "reversible"}
    valid_tiers = {"A", "B", "C"}
    strict_found = False
    for gid, entry in head_guards.items():
        base_entry = base_guards.get(gid)
        if json.dumps(base_entry, sort_keys=True) == json.dumps(entry, sort_keys=True):
            continue
        harm_raw = entry.get("harm")
        tier_raw = entry.get("tier")
        if not isinstance(harm_raw, str) or harm_raw.strip().lower() not in valid_harms:
            return True, f"modified docs/guards/registry.json guard {gid!r} has missing or invalid harm classification {harm_raw!r}"
        if not isinstance(tier_raw, str) or tier_raw.strip().upper() not in valid_tiers:
            return True, f"modified docs/guards/registry.json guard {gid!r} has missing or invalid tier classification {tier_raw!r}"
        if _guard_contract(base_entry) == _guard_contract(entry):
            continue
        if _is_strict_guard_entry(entry) or _is_strict_guard_entry(base_entry):
            strict_found = True
    for gid, bentry in base_guards.items():
        if gid not in head_guards and _is_strict_guard_entry(bentry):
            strict_found = True
    return strict_found, None


def _is_hook_manifest_path(norm_path):
    if norm_path in HOOK_MANIFEST_EXACT:
        return True
    return any(p.match(norm_path) for p in HOOK_MANIFEST_RE)


def _strip_script_comments(text, parent_norm):
    """Drop comment-only lines so prose references (for example `# ... bin/fm-spawn.sh`) do not pollute helper discovery."""
    low = parent_norm.lower()
    if low.endswith((".sh", ".bash", ".py", ".yaml", ".yml", ".toml", ".conf")):
        return "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("#"))
    if low.endswith((".mjs", ".js", ".ts")):
        return "\n".join(ln for ln in text.splitlines() if not ln.lstrip().startswith("//"))
    return text


def _extract_script_tokens(text, parent_norm):
    """Extract repo-relative script or helper paths referenced in a manifest or wrapper script."""
    _load_extended_stdlib()
    text = _strip_script_comments(text, parent_norm)
    out = set()
    parent_dir = str(PurePosixPath(parent_norm).parent)
    for m in re.finditer(r"(?:\$\{?(?:ROOT|FM_ROOT|SCRIPT_DIR|BIN|FM_HOME|CLAUDE_PROJECT_DIR)[^/\"'\s]*\}?/)?(bin/[A-Za-z0-9_.-]+\.(?:sh|py|mjs|js|ts|pl))", text):
        out.add(normalize_repo_path(m.group(1)))
    for m in re.finditer(r"(?:\$\{?(?:SCRIPT_DIR|BIN)\}?|dirname[^)]*\))[)\"'\s]*/([A-Za-z0-9_.-]+\.(?:sh|py|mjs|js|ts|pl))", text):
        cand = f"{parent_dir}/{m.group(1)}" if parent_dir != "." else m.group(1)
        out.add(normalize_repo_path(cand))
    for m in re.finditer(r"(?:^|[\s\"'=(])(\.(?:/|\.\./)[A-Za-z0-9_./-]+\.(?:sh|py|mjs|js|ts|pl))", text):
        joined = str(PurePosixPath(parent_dir).joinpath(m.group(1))) if parent_dir != "." else m.group(1)
        parts = []
        for seg in joined.split("/"):
            if seg in ("", "."):
                continue
            if seg == ".." and parts:
                parts.pop()
            elif seg != "..":
                parts.append(seg)
        if parts:
            out.add(normalize_repo_path("/".join(parts)))
    for m in re.finditer(r"(?:^|[\s\"'=(])([A-Za-z0-9_.-]+(?:/[A-Za-z0-9_.-]+)+\.(?:sh|py|mjs|js|ts|pl))", text):
        cand = normalize_repo_path(m.group(1))
        if not cand.startswith("tests/"):
            out.add(cand)
    return out


def _collect_json_strings(obj, out):
    if isinstance(obj, str):
        out.append(obj)
    elif isinstance(obj, list):
        for item in obj:
            _collect_json_strings(item, out)
    elif isinstance(obj, dict):
        for v in obj.values():
            _collect_json_strings(v, out)


def _expand_one_hop_helpers(repo_dir, ref, tree, seed_paths):
    expanded = set(seed_paths)
    for norm_p in sorted(seed_paths):
        entry = tree.get(norm_p)
        if entry is None:
            continue
        blob, err = _read_blob_from_entry(repo_dir, ref, entry)
        if err:
            return None, err
        text = blob.decode("utf-8", errors="replace")
        for tok in _extract_script_tokens(text, norm_p):
            if tok in tree or tok.startswith("bin/"):
                expanded.add(tok)
    return expanded, None


def _dynamic_inventory_at_ref(repo_dir, ref):
    _load_extended_stdlib()
    tree, err = _iter_repo_tree(repo_dir, ref)
    if err:
        return None, None, err
    row1, row3 = set(), set()
    reg_entry = tree.get("docs/guards/registry.json")
    if reg_entry is not None:
        raw, rerr = _read_blob_from_entry(repo_dir, ref, reg_entry)
        if rerr:
            return None, None, rerr
        try:
            reg = strict_json_loads(raw.decode("utf-8"))
        except (ValueError, UnicodeError) as exc:
            return None, None, f"{ref}:docs/guards/registry.json invalid JSON: {exc}"
        if not isinstance(reg, dict) or not isinstance(reg.get("guards"), list):
            return None, None, f"{ref}:docs/guards/registry.json missing guards list"
        for entry in reg["guards"]:
            if not isinstance(entry, dict) or not _is_dynamic_row1_guard(entry):
                continue
            owner = entry.get("owner")
            if isinstance(owner, str):
                for part in owner.split(","):
                    tok = normalize_repo_path(part.strip())
                    if tok:
                        row1.add(tok)
            for key in ("sites", "emitters"):
                items = entry.get(key)
                if isinstance(items, list):
                    for item in items:
                        fp = item.get("file") if isinstance(item, dict) else (item if isinstance(item, str) else None)
                        if isinstance(fp, str) and fp.strip():
                            row1.add(normalize_repo_path(fp.strip()))
    for norm_m, m_entry in tree.items():
        if not _is_hook_manifest_path(norm_m):
            continue
        m_raw, merr = _read_blob_from_entry(repo_dir, ref, m_entry)
        if merr:
            return None, None, merr
        m_text = m_raw.decode("utf-8", errors="replace")
        if norm_m.endswith(".json"):
            try:
                parsed = strict_json_loads(m_text)
            except (ValueError, UnicodeError) as exc:
                return None, None, f"{ref}:{norm_m} invalid JSON: {exc}"
            strings = []
            _collect_json_strings(parsed, strings)
            for s in strings:
                row3.update(_extract_script_tokens(s, norm_m))
        else:
            row3.update(_extract_script_tokens(m_text, norm_m))
    row1, err1 = _expand_one_hop_helpers(repo_dir, ref, tree, row1)
    if err1:
        return None, None, err1
    row3, err3 = _expand_one_hop_helpers(repo_dir, ref, tree, row3)
    if err3:
        return None, None, err3
    return row1, row3, None


def _is_non_test_non_doc_path(norm_p):
    if norm_p.startswith("tests/") or "/templates/" in f"/{norm_p}" or norm_p.startswith("templates/"):
        return False
    return not norm_p.endswith(".md")


def _is_excluded_repo_path(norm_p):
    return norm_p.startswith("tests/") or "/templates/" in f"/{norm_p}" or norm_p.startswith("templates/")


def _classify_single_path(norm_p, row1_dyn, row3_dyn, strict_reg_diff):
    """Classify one normalized repo path into triggered design-gate rows."""
    if norm_p.startswith("tests/") or "/templates/" in f"/{norm_p}" or norm_p.startswith("templates/"):
        return set()
    rows = set()
    # Row 1: guard-design
    if norm_p in row1_dyn:
        rows.add("guard")
    elif norm_p == "docs/guards/registry.json":
        if strict_reg_diff:
            rows.add("guard")
    elif (
        re.match(r"^\.github/(workflows|v3)/", norm_p)
        or norm_p.startswith("scripts/ci/")
        or norm_p.startswith("docs/guards/")
        or re.match(r"^bin/fm-.*guard.*\.(py|sh|mjs|js|ts)$", norm_p)
        or re.match(
            r"^bin/fm-(prepush-check\.sh|pr-auto-review\.py|pr-merge\.sh|merge-local\.sh|"
            r"dod-lib\.sh|dod-registry\.py|review-record\.py|review-runner\.py|role-lib\.sh|"
            r"write-confinement\.py|slot-provision-lib\.sh|enforcement-plane\.py)$",
            norm_p,
        )
        or norm_p == ".agents/skills/agent-skill-trigger-index/triggers.json"
        or (
            _is_non_test_non_doc_path(norm_p)
            and (
                re.match(r"^(?:.*/)?[^/]*(?:baseline|allowlist)[^/]*\.(json|ya?ml|toml|txt|tsv|csv|py|sh|mjs|js|ts)$", norm_p)
                or re.match(r"^config/.*(baseline|allowlist)", norm_p)
            )
        )
    ):
        rows.add("guard")
    # Row 2: eval-design
    if (
        re.search(r"(^|/)(eval-plan\.json|eval-plan\.sha256|runner-receipt\.json|check_evidence\.py)$", norm_p)
        or re.search(r"(^|/)(eval|evals|evaluation|evaluations|benchmark|benchmarks|scorer|scorers)/", norm_p)
        or re.match(r"^docs/(review-rubric\.md|cold-verifier-constitution\.md|cold-verifier-backtest-.*\.json)$", norm_p)
        or (
            re.match(r"^(bin|scripts|src|\.agents/skills)/", norm_p)
            and re.search(r"(^|/)(.*[-_])?(eval|benchmark|scorer|rubric)([-_.][a-z0-9_-]+)?\.(py|sh|mjs|js|ts|json|ya?ml|toml)$", norm_p)
        )
    ):
        rows.add("eval")
    # Row 3: hook-design
    if norm_p in row3_dyn or (
        re.match(r"^\.pre-commit-(config|hooks)\.ya?ml$", norm_p)
        or norm_p.startswith(".githooks/")
        or re.match(r"^\.(claude|codex|cursor|gemini|grok|agents)/hooks(\.json|/)", norm_p)
        or re.match(r"^\.claude/(settings(\.local)?\.json|mods/.*/hooks/)", norm_p)
        or re.match(r"^\.(omp|pi)/extensions/", norm_p)
        or norm_p.startswith(".opencode/plugins/")
        or re.match(r"^bin/fm-.*(hook|rewake|pretool|posttool|turnend|sessionstart|stop-autoarm|hold-release).*\.(sh|py|mjs|js|ts)$", norm_p)
    ):
        rows.add("hook")
    return rows


def classify_diff_paths(repo_dir, merge_base, head):
    """Classify merge_base..head changed/renamed/deleted paths into Rows 1-3 using clean Git env, dot-preserving normalization, and dynamic inventory."""
    _load_extended_stdlib()
    diff = git_run_bytes(repo_dir, "diff", "--name-only", "-z", "--no-renames", merge_base, head, "--")
    if diff.returncode != 0:
        err = diff.stderr.decode("utf-8", errors="replace").strip()
        return {"ok": False, "error": f"git diff failed: {err or f'exit {diff.returncode}'}"}
    raw_paths = [p.decode("utf-8", errors="surrogateescape") for p in diff.stdout.split(b"\x00") if p]
    if not raw_paths:
        return {
            "ok": True,
            "paths": [],
            "rows": [],
            "by_row": {"guard": [], "eval": [], "hook": []},
            "strict_registry_diff": False,
        }
    strict_reg_diff, reg_err = registry_has_strict_diff(repo_dir, merge_base, head)
    if reg_err:
        return {"ok": False, "error": reg_err}
    b_r1, b_r3, b_err = _dynamic_inventory_at_ref(repo_dir, merge_base)
    if b_err:
        return {"ok": False, "error": b_err}
    h_r1, h_r3, h_err = _dynamic_inventory_at_ref(repo_dir, head)
    if h_err:
        return {"ok": False, "error": h_err}
    row1_dyn = b_r1 | h_r1
    row3_dyn = b_r3 | h_r3
    by_row = {"guard": [], "eval": [], "hook": []}
    norm_paths = []
    for rp in raw_paths:
        np = normalize_repo_path(rp)
        norm_paths.append(np)
        for row in _classify_single_path(np, row1_dyn, row3_dyn, strict_reg_diff):
            by_row[row].append(np)
    rows = sorted(r for r, plist in by_row.items() if plist)
    return {
        "ok": True,
        "paths": norm_paths,
        "rows": rows,
        "by_row": by_row,
        "strict_registry_diff": strict_reg_diff,
    }


def _extract_intake_text(brief_text, contract_text):
    """Extract only Captain's intent, Firstmate spec (before Out of scope), Design gates, and contract Scope."""
    chunks = []
    lines = brief_text.splitlines()
    section = None
    for raw in lines:
        s = raw.strip()
        if s.startswith("# ") or s == "## Definition Of Done (task)":
            if s != "# Task":
                section = None
            continue
        if s == "## Captain's intent":
            section = "intent"
            continue
        if s == "## Firstmate spec":
            section = "spec"
            continue
        if s.startswith("### Out of scope") or s.startswith("Egress needs:"):
            if section in ("intent", "spec"):
                section = None
            continue
        if s.startswith("Design gates:"):
            chunks.append(s)
            continue
        if section in ("intent", "spec") and s not in ("{TASK}", "{FIRSTMATE_SPEC}"):
            chunks.append(raw)
    if contract_text:
        in_scope = False
        for raw in contract_text.splitlines():
            s = raw.strip()
            if s.startswith("### Out of scope"):
                in_scope = False
                continue
            if re.match(r"^(?:-\s*)?Scope\s*:", s, re.IGNORECASE) or re.match(r"^##\s+Scope\b", s, re.IGNORECASE):
                if "### Out of scope" in s and "is outside this task" in s:
                    continue
                in_scope = True
                chunks.append(raw)
                continue
            if s.startswith("## "):
                in_scope = False
                continue
            if in_scope:
                chunks.append(raw)
    return "\n".join(chunks)


def _extract_design_gate_markers(brief_text):
    declared = {}
    for line in brief_text.splitlines():
        if line.startswith("Design gates:"):
            for key in ("guard", "eval", "hook"):
                m = re.search(rf"\b{key}=(strict|standard|exempt-p12)\b", line)
                if m:
                    declared[key] = m.group(1).lower()
    return declared


_TRIGGERS_ROW_MAP = {
    "guard-design-gate": "guard",
    "eval-design-gate": "eval",
    "hook-design-gate": "hook",
}
_FALLBACK_DESIGN_TRIGGERS = {
    "guard": (
        r"\bguard-design\b|--guard-design\b|docs/guards/|\.github/(workflows|v3)/|scripts/ci/|triggers\.json|"
        r"\b(add|change|create|design|establish|fix|harden|modify|refactor|update|tighten|weaken|remove|loosen|enforce|implement|ship|build|write)\b"
        r"[^\n]{0,80}\b(guards?|ratchets?|enforcement[- ]gates?|merge[- ]gates?|pre-?push|allowlists?|deny[- ]?lists?|baseline)\b",
        "i",
    ),
    "eval": (
        r"\beval-design\b|--eval-design\b|check_evidence\.py|eval-plan\.json|eval-custody|"
        r"\b(eval[-_ ]?(suite|plan|scorer|rubric|benchmark|gate)|calibration\s+witness(?:es)?|min_itt_pass_rate)\b|"
        r"\b(benchmarks?|scorers?|rubrics?)\b[^\n]{0,80}\b(add|build|change|create|design|establish|fix|harden|update|modify|refactor|calibrate|promot(?:e|ion)|gate|regression|ship|tune|write|implement)\b|"
        r"\b(add|build|change|create|design|establish|fix|harden|update|modify|refactor|calibrate|write|implement|ship|tune|wire)\b"
        r"[^\n]{0,80}\b(eval(?:uation)?s?\b|benchmarks?|scorers?|rubrics?|evals?/)",
        "i",
    ),
    "hook": (
        r"\bhook-design\b|--hook-design\b|\.pre-commit-(?:config|hooks)\.ya?ml|\.githooks/|"
        r"\.(?:claude|codex|cursor|gemini|grok|agents)/hooks(?:\.json|/)|\.claude/(?:settings(?:\.local)?\.json|mods/[^\s]+/hooks/)|"
        r"\.(?:omp|pi)/extensions/|\.opencode/plugins/|bin/fm-agy-rewake\.sh|"
        r"\b(add|build|change|create|design|establish|fix|harden|implement|modify|refactor|register|ship|update|wire|write)\b"
        r"[^\n]{0,80}\b(hooks?|PreToolUse|PostToolUse|SessionStart|SessionEnd|TurnEnd|UserPromptSubmit|rewake|autoarm|hold-release)\b",
        "i",
    ),
}


def _load_design_gate_triggers():
    """Compile Row 1-3 mandatory trigger regexes from triggers.json (or embedded fallback when triggers.json is absent)."""
    if not os.path.lexists(str(TRIGGERS_JSON)):
        return {
            row: re.compile(pat, re.I if "i" in flags else 0)
            for row, (pat, flags) in _FALLBACK_DESIGN_TRIGGERS.items()
        }, None
    try:
        raw, _ = read_regular_file(TRIGGERS_JSON)
        doc = strict_json_loads(raw.decode("utf-8"))
    except (OSError, UnicodeError, ValueError) as exc:
        return None, f"triggers.json unavailable or invalid: {exc}"
    if not isinstance(doc, dict) or doc.get("schema") != "fm-mandatory-triggers.v1" or not isinstance(doc.get("triggers"), list):
        return None, "triggers.json must declare schema 'fm-mandatory-triggers.v1' with a triggers list"
    compiled = {}
    for entry in doc["triggers"]:
        if not isinstance(entry, dict):
            continue
        row = _TRIGGERS_ROW_MAP.get(entry.get("id"))
        if not row:
            continue
        pat = entry.get("pattern")
        flags_raw = entry.get("flags", "")
        if not isinstance(pat, str) or not pat.strip() or not isinstance(flags_raw, str):
            return None, f"triggers.json entry {entry.get('id')!r} has invalid pattern or flags"
        try:
            compiled[row] = re.compile(pat, re.I if "i" in flags_raw else 0)
        except re.error as exc:
            return None, f"triggers.json entry {entry.get('id')!r} failed to compile: {exc}"
    missing = [tid for tid, row in _TRIGGERS_ROW_MAP.items() if row not in compiled]
    if missing:
        return None, f"triggers.json missing required design-gate trigger(s): {', '.join(missing)}"
    return compiled, None


_INTAKE_SLASH_PATH_RE = re.compile(r"[`\s\"'(]([A-Za-z0-9_.*-]+(?:/[A-Za-z0-9_.*-]+)+)[`\s\"'),;.]?")
_INTAKE_PATH_TRIGGERS = (
    ("guard", re.compile(r"\bguard-design\b|--guard-design\b|docs/guards/|\.github/(workflows|v3)/|scripts/ci/|triggers\.json|\b(guard|ratchet|enforcement[- ]plane|enforcement[- ]gate|merge[- ]gate|pre-?push check|allowlist|deny[- ]?list|pre-code seal)\b", re.I)),
    ("eval", re.compile(r"\beval-design\b|--eval-design\b|check_evidence\.py|eval-plan\.json|eval-custody|review-rubric\.md|cold-verifier-constitution\.md|\b(eval[-_ ]?(suite|plan|scorer|rubric|benchmark|gate)|calibration witness(?:es)?|min_itt_pass_rate|held[-_ ]out (?:corpus|cases|dataset))\b|\b(?:a|an|the|new|custom|model|release|eval(?:uation)?)\s+(?:benchmarks?|scorers?|rubrics?)\b|\b(?:benchmark|scorer|rubric)\s+(?:for|suite|harness|runner|pipeline)\b", re.I)),
    ("hook", re.compile(r"\bhook-design\b|--hook-design\b|\.pre-commit-(?:config|hooks)\.ya?ml|\.githooks/|\.(?:claude|codex|cursor|gemini|grok|agents)/hooks|\.(?:claude/settings|claude/mods/[^/\s]+/hooks)|\.omp/extensions/|\.pi/extensions/|\.opencode/plugins/|bin/fm-agy-rewake\.sh|\b(PreToolUse|PostToolUse|SessionStart|SessionEnd|TurnEnd|UserPromptSubmit|hook handler|harness hook)\b|\b(?:a|an|the|new|custom|pre[- ]?commit|post[- ]?commit|pre[- ]?push|git|harness|claude|codex|omp|pi|opencode|turn[- ]?end|session[- ]?start|session[- ]?end)\s+hooks?\b|\bhooks?\s+(?:to|that|for)\s+(?:intercept|block|deny|enforce|rewake|arm|validate|guard)\b", re.I)),
)


def classify_intake(brief_path, contract_path=None, repo_dir=None, owned_paths=()):
    """Classify a pending ship brief/contract/owned_paths into Rows 1-3 before worktree allocation."""
    trigger_rxs, trig_err = _load_design_gate_triggers()
    if trig_err:
        return {"ok": False, "error": trig_err}
    try:
        brief_bytes, _ = read_regular_file(brief_path)
        brief_text = brief_bytes.decode("utf-8")
    except (OSError, UnicodeError) as exc:
        return {"ok": False, "error": f"brief unreadable: {exc}"}
    contract_text = ""
    if contract_path and os.path.lexists(str(contract_path)):
        try:
            cbytes, _ = read_regular_file(contract_path)
            contract_text = cbytes.decode("utf-8")
        except (OSError, UnicodeError) as exc:
            return {"ok": False, "error": f"contract unreadable: {exc}"}
    elif not contract_path:
        m_con = re.search(r"^contract=(.+)$", brief_text, re.MULTILINE)
        if m_con:
            c_cand = Path(m_con.group(1).strip())
            if os.path.lexists(str(c_cand)):
                try:
                    cbytes, _ = read_regular_file(c_cand)
                    contract_text = cbytes.decode("utf-8")
                except (OSError, UnicodeError) as exc:
                    return {"ok": False, "error": f"contract {c_cand} unreadable: {exc}"}
    declared = _extract_design_gate_markers(brief_text)
    intake_text = _extract_intake_text(brief_text, contract_text)
    owned_norm = [normalize_repo_path(op) for op in owned_paths]
    text_norm = [normalize_repo_path(m.group(1)) for m in _INTAKE_SLASH_PATH_RE.finditer(intake_text)]
    # Only query git HEAD^{tree} and dynamic inventory when owned_paths has a non-excluded path
    # or intake_text names a slash path not already decided by static prefix/pattern rules.
    need_dynamic = any(not _is_excluded_repo_path(np) for np in owned_norm) or any(
        not _is_excluded_repo_path(np) and not _classify_single_path(np, _EMPTY_SET, _EMPTY_SET, True)
        for np in text_norm
    )
    row1_dyn, row3_dyn = _EMPTY_SET, _EMPTY_SET
    if need_dynamic and repo_dir and git_run(repo_dir, "cat-file", "-e", "HEAD^{tree}").returncode == 0:
        r1, r3, derr = _dynamic_inventory_at_ref(repo_dir, "HEAD")
        if derr:
            return {"ok": False, "error": derr}
        row1_dyn, row3_dyn = r1, r3
    matched = {"guard": [], "eval": [], "hook": []}
    for np in owned_norm:
        for r in _classify_single_path(np, row1_dyn, row3_dyn, True):
            matched[r].append(np)
    for np in text_norm:
        for r in _classify_single_path(np, row1_dyn, row3_dyn, True):
            if np not in matched[r]:
                matched[r].append(np)
    for row in ("guard", "eval", "hook"):
        hit = trigger_rxs[row].search(intake_text)
        if hit and hit.group(0) not in matched[row]:
            matched[row].append(hit.group(0))
    for row, rx in _INTAKE_PATH_TRIGGERS:
        hit = rx.search(intake_text)
        if hit and hit.group(0) not in matched[row]:
            matched[row].append(hit.group(0))
    rows = sorted(r for r, mlist in matched.items() if mlist)
    return {"ok": True, "rows": rows, "declared_scopes": declared, "matched_tokens": matched}


def reconcile_intake_scopes(doc, task_id="", guard_scope="", eval_scope="", hook_scope=""):
    """Reconcile detected Rows 1-3 intake surfaces against declared brief and CLI scopes."""
    if not doc.get("ok"):
        return False, "", doc.get("error") or "classify-intake failed", "classify"
    declared = doc.get("declared_scopes") or {}
    detected = set(doc.get("rows") or [])
    matched = doc.get("matched_tokens") or {}
    out = {}
    problems = []
    specs = (
        ("guard", guard_scope, declared.get("guard", ""), "--guard-design", "--guard-design-scope", "Row 1 guard-design"),
        ("eval", eval_scope, declared.get("eval", ""), "--eval-design", "--eval-design-scope", "Row 2 eval-design"),
        ("hook", hook_scope, declared.get("hook", ""), "--hook-design", "--hook-design-scope", "Row 3 hook-design"),
    )
    for row, cli_val, br_val, bflag, sflag, label in specs:
        if cli_val and br_val and cli_val != br_val:
            problems.append(f"{label} scope mismatch for {task_id}: brief declares {br_val!r} while spawn passed {cli_val!r}")
        eff = cli_val or br_val
        if row in detected:
            exempt = row == "guard" and eff == "exempt-p12"
            if not eff or (eff == "standard" and not exempt):
                toks = ", ".join(matched.get(row) or [])
                problems.append(
                    f"{label} surface detected ({toks}) without strict declaration (got {eff or 'unset'!r}); "
                    f"re-scaffold mutating ship work with bin/fm-brief.sh ... {bflag} strict and spawn with {sflag} strict "
                    f"(or use a read-only --scout brief with guard-design + hook-audit skills delivering data/{task_id}/report.md; "
                    f"or --guard-design-scope exempt-p12 for approved P12)"
                )
        out[row] = eff
    if problems:
        return False, "", "; ".join(problems), "reconcile"
    return True, f"{out['guard']}|{out['eval']}|{out['hook']}", "", ""


def _canon_path(p):
    return os.path.realpath(os.path.abspath(str(p)))


def _derive_repo_state_groups(repo_dir_str, repo_real):
    """Return (enclosed_states, repo_states, has_pool_seg, error)."""
    enclosed, enc_keys = [], set()
    repo_states, rep_keys = [], set()
    has_pool_seg = False
    if repo_real:
        for par in Path(repo_real).parents:
            if par.name in (".pool", ".treehouse"):
                has_pool_seg = True
                cand = par.parent / "state"
                if os.path.islink(str(cand)):
                    return [], [], has_pool_seg, f"enclosing worker state directory {cand} must not be a symlink"
                if os.path.isdir(str(cand)):
                    k = _canon_path(cand)
                    if k not in enc_keys:
                        enc_keys.add(k)
                        enclosed.append(cand)
            elif par.name == ".repair-worktrees":
                cand = par.parent / "state"
                if os.path.islink(str(cand)):
                    return [], [], has_pool_seg, f"derived state directory {cand} must not be a symlink"
                if os.path.isdir(str(cand)):
                    k = _canon_path(cand)
                    if k not in enc_keys and k not in rep_keys:
                        rep_keys.add(k)
                        repo_states.append(cand)
        if repo_dir_str and git_run(repo_dir_str, "rev-parse", "--is-inside-work-tree").returncode == 0:
            cd_res = git_run(repo_dir_str, "rev-parse", "--path-format=absolute", "--git-common-dir")
            if cd_res.returncode == 0 and cd_res.stdout.strip():
                c_parent = Path(cd_res.stdout.strip()).parent
                for cand in (c_parent / "state", c_parent.parent.parent / "state" if c_parent.parent.name == "projects" else None):
                    if cand is None:
                        continue
                    if os.path.islink(str(cand)):
                        return [], [], has_pool_seg, f"derived state directory {cand} must not be a symlink"
                    if os.path.isdir(str(cand)):
                        k = _canon_path(cand)
                        if k not in enc_keys and k not in rep_keys:
                            rep_keys.add(k)
                            repo_states.append(cand)
    return enclosed, repo_states, has_pool_seg, None


def _derive_repo_state_candidates(repo_dir_str, repo_real):
    enc, rep, _, _ = _derive_repo_state_groups(repo_dir_str, repo_real)
    return enc + rep


def _co_resident_downgrade_error(repo_real, probe_match, matches):
    """Return an error string if selecting probe_match beside co-resident matches relaxes kind or Row 1-3 scope."""
    _, ptid, _, pvals = probe_match
    pkind = (pvals.get("kind") or "").strip().lower()
    pguard = (pvals.get("guard_design_scope") or "").strip().lower()
    peval = (pvals.get("eval_design_scope") or "").strip().lower()
    phook = (pvals.get("hook_design_scope") or "").strip().lower()
    for _, otid, _, ovals in matches:
        if otid == ptid:
            continue
        okind = (ovals.get("kind") or "").strip().lower()
        oguard = (ovals.get("guard_design_scope") or "").strip().lower()
        oeval = (ovals.get("eval_design_scope") or "").strip().lower()
        ohook = (ovals.get("hook_design_scope") or "").strip().lower()
        if pkind == "scout" and okind != "scout":
            return f"multiple state/*.meta entries claim worktree {repo_real}"
        if (
            (oguard == "strict" and pguard != "strict")
            or (oeval == "strict" and peval != "strict")
            or (ohook == "strict" and phook != "strict")
        ):
            return f"multiple state/*.meta entries claim worktree {repo_real}"
        if pguard == "exempt-p12" and okind != "scout" and oguard != "exempt-p12":
            return f"multiple state/*.meta entries claim worktree {repo_real}"
    return None


def _is_unrelaxed_ship_meta(vals):
    kind = (vals.get("kind") or "").strip().lower()
    guard = (vals.get("guard_design_scope") or "").strip().lower()
    ev = (vals.get("eval_design_scope") or "").strip().lower()
    hk = (vals.get("hook_design_scope") or "").strip().lower()
    return kind in ("", "ship") and guard not in ("standard", "exempt-p12") and ev != "standard" and hk != "standard"


def _scan_state_dir_for_worktree(st_dir, repo_real, allow_same_home_tid=""):
    """Return ([(st_dir, tid, meta_path, vals)], error)."""
    if not st_dir or os.path.islink(str(st_dir)) or not os.path.isdir(str(st_dir)) or not repo_real:
        return [], None
    matches = []
    first_unreadable_other = None
    for fn in sorted(os.listdir(str(st_dir))):
        if not fn.endswith(".meta"):
            continue
        tid = fn[:-5]
        cand_m = Path(st_dir) / fn
        is_probe = bool(allow_same_home_tid and tid == allow_same_home_tid)
        if os.path.islink(str(cand_m)):
            if is_probe:
                return [], f"task metadata {cand_m} must not be a symlink"
            try:
                raw_txt = cand_m.read_text(encoding="utf-8", errors="replace")
            except OSError:
                raw_txt = ""
            if any(ln.startswith("worktree=") and _canon_path(ln.split("=", 1)[1].strip()) == repo_real for ln in raw_txt.splitlines()):
                return [], f"task metadata {cand_m} must not be a symlink"
            continue
        vals, verr = _read_meta_scopes_strict(cand_m)
        if verr or not vals:
            if verr:
                if is_probe:
                    return [], verr
                try:
                    raw, _ = read_regular_file(cand_m)
                    for ln in raw.decode("utf-8", errors="replace").splitlines():
                        if ln.startswith("worktree=") and os.path.realpath(ln.split("=", 1)[1].strip()) == repo_real:
                            return [], verr
                except OSError:
                    if first_unreadable_other is None:
                        first_unreadable_other = verr
            continue
        mw = vals.get("worktree", "")
        if mw and os.path.realpath(mw) == repo_real:
            matches.append((Path(st_dir), tid, cand_m, vals))
    if not allow_same_home_tid:
        if first_unreadable_other is not None:
            return [], first_unreadable_other
        if len(matches) > 1:
            return [], f"multiple state/*.meta entries claim worktree {repo_real}"
        return matches, None
    probe_match = next((m for m in matches if m[1] == allow_same_home_tid), None)
    if probe_match is None:
        if first_unreadable_other is not None:
            return [], first_unreadable_other
        if len(matches) > 1:
            return [], f"multiple state/*.meta entries claim worktree {repo_real}"
        return matches, None
    if first_unreadable_other is not None and not _is_unrelaxed_ship_meta(probe_match[3]):
        return [], first_unreadable_other
    if len(matches) > 1:
        dw_err = _co_resident_downgrade_error(repo_real, probe_match, matches)
        if dw_err:
            return [], dw_err
    return [probe_match], None


def _resolve_state_context(args):
    """Resolve (state_dir, config_dir, task_id, seal_path, meta_path, receipt_path, require_seal, error)."""
    rdir_raw = str(getattr(args, "record_dir", "") or "").strip()
    rdir = Path(rdir_raw)
    arg_tid = (getattr(args, "task_id", "") or "").strip()
    env_tid = (os.environ.get("FM_TASK_ID") or "").strip()
    explicit_state = (getattr(args, "state_dir", "") or "").strip()
    explicit_meta = (getattr(args, "meta_file", "") or "").strip()
    explicit_seal = (getattr(args, "seal_file", "") or "").strip()
    explicit_receipt = (getattr(args, "trusted_eval_receipt", "") or "").strip()
    req_seal_flag = bool(getattr(args, "require_seal", False))
    require_scope = bool(getattr(args, "require_scope", False))
    repo_dir_str = (getattr(args, "repo_dir", "") or "").strip()
    repo_real = os.path.realpath(repo_dir_str) if repo_dir_str and os.path.exists(repo_dir_str) else ""
    in_confined_wt = bool(os.environ.get("FM_WRITE_CONFINEMENT", "").strip()) or (
        bool(repo_real) and any(seg in (".pool", ".treehouse") for seg in Path(repo_real).parts)
    )

    state_ovr = (os.environ.get("FM_STATE_OVERRIDE") or "").strip()
    fm_home = (os.environ.get("FM_HOME") or "").strip()
    data_ovr = (os.environ.get("FM_DATA_OVERRIDE") or "").strip()
    cfg_ovr = (os.environ.get("FM_CONFIG_OVERRIDE") or "").strip()
    fm_home_st = str(Path(fm_home) / "state") if fm_home else ""
    env_st = state_ovr or fm_home_st
    derived_from_record = rdir.parent.name[:-len(".readiness-verified")] if rdir.parent.name.endswith(".readiness-verified") else (
        rdir.name if rdir.parent.name == "data" else ""
    )
    probe_tid = arg_tid or env_tid or derived_from_record
    rec_sib_st = rdir.parent.parent if rdir.parent.name.endswith(".readiness-verified") else (
        rdir.parent.parent / "state" if rdir.parent.name == "data" else None
    )

    context_error = None
    state_dir = None
    auth_tid = ""
    auth_meta = None
    auth_state = None
    auth_home = None

    if not require_scope:
        enc_states, rep_states, has_pool_seg, drv_err = _derive_repo_state_groups(repo_dir_str, repo_real)
        if drv_err:
            context_error = drv_err
        existing_state_keys = set()
        for c in (
            explicit_state,
            state_ovr,
            fm_home_st,
            str(rec_sib_st) if rec_sib_st is not None else "",
            *(str(s) for s in rep_states),
        ):
            if not c:
                continue
            c_abs = os.path.abspath(str(c))
            if os.path.islink(c_abs):
                existing_state_keys.add(f"symlink:{c_abs}")
            elif os.path.isdir(c_abs):
                existing_state_keys.add(_canon_path(c_abs))
        same_home_tid = probe_tid if (not has_pool_seg and not enc_states and probe_tid and len(existing_state_keys) <= 1) else ""
        enc_matches, rep_matches = [], []
        if not context_error:
            for st in enc_states:
                ms, merr = _scan_state_dir_for_worktree(st, repo_real, allow_same_home_tid="")
                if merr:
                    context_error = merr
                    break
                enc_matches.extend(ms)
        if not context_error:
            for st in rep_states:
                ms, merr = _scan_state_dir_for_worktree(st, repo_real, allow_same_home_tid=same_home_tid)
                if merr:
                    context_error = merr
                    break
                rep_matches.extend(ms)
        if not context_error and len({(_canon_path(m[0]), m[1]) for m in (enc_matches + rep_matches)}) > 1:
            context_error = f"conflicting state/*.meta entries claim worktree {repo_real}"

        if not context_error:
            if enc_states:
                auth_state = enc_matches[0][0] if enc_matches else enc_states[0]
                auth_home = auth_state.parent
                if enc_matches:
                    auth_tid, auth_meta = enc_matches[0][1], enc_matches[0][2]
                elif rep_matches:
                    context_error = f"repository state metadata conflicts with enclosing worker state {auth_state}"
            elif has_pool_seg:
                context_error = f"enclosing worker worktree {repo_real} lacks authoritative supervisor state directory"
            elif rep_matches:
                auth_state = rep_matches[0][0]
                auth_home = auth_state.parent
                auth_tid, auth_meta = rep_matches[0][1], rep_matches[0][2]

        if not context_error and auth_state is not None:
            auth_st_real = _canon_path(auth_state)
            auth_home_real = _canon_path(auth_home)
            auth_data_real = _canon_path(auth_home / "data")
            auth_cfg_real = _canon_path(auth_home / "config")
            if explicit_state and _canon_path(explicit_state) != auth_st_real:
                context_error = f"--state-dir {explicit_state!r} mismatches authoritative supervisor state {auth_state}"
            elif state_ovr and _canon_path(state_ovr) != auth_st_real:
                context_error = f"FM_STATE_OVERRIDE {state_ovr!r} mismatches authoritative supervisor state {auth_state}"
            elif fm_home and _canon_path(fm_home) != auth_home_real:
                context_error = f"FM_HOME {fm_home!r} mismatches authoritative supervisor home {auth_home}"
            elif data_ovr and _canon_path(data_ovr) != auth_data_real:
                context_error = f"FM_DATA_OVERRIDE {data_ovr!r} mismatches authoritative supervisor data {auth_home / 'data'}"
            elif cfg_ovr and _canon_path(cfg_ovr) != auth_cfg_real:
                context_error = f"FM_CONFIG_OVERRIDE {cfg_ovr!r} mismatches authoritative supervisor config {auth_home / 'config'}"
            elif env_tid and arg_tid and env_tid != arg_tid:
                context_error = f"FM_TASK_ID {env_tid!r} mismatches --task-id {arg_tid!r}"
            elif auth_tid and arg_tid and arg_tid != auth_tid:
                context_error = f"--task-id {arg_tid!r} mismatches authoritative worktree task {auth_tid!r}"
            elif auth_tid and env_tid and env_tid != auth_tid:
                context_error = f"FM_TASK_ID {env_tid!r} mismatches authoritative worktree task {auth_tid!r}"
            elif explicit_meta:
                em_real = _canon_path(explicit_meta)
                if str(Path(em_real).parent) != auth_st_real or (auth_meta is not None and em_real != _canon_path(auth_meta)):
                    context_error = f"--meta-file {explicit_meta!r} is outside authoritative supervisor state {auth_state}"
            elif explicit_seal:
                es_real = _canon_path(explicit_seal)
                eff_t = auth_tid or arg_tid or env_tid
                if str(Path(es_real).parent) != auth_st_real or (eff_t and Path(es_real).name != f"{eff_t}.pre-code-seal.json"):
                    context_error = f"--seal-file {explicit_seal!r} is outside authoritative supervisor state {auth_state}"
            elif explicit_receipt:
                er_real = _canon_path(explicit_receipt)
                eff_t = auth_tid or arg_tid or env_tid
                if str(Path(er_real).parent) != auth_st_real or (eff_t and Path(er_real).name != f"{eff_t}.eval-runner-receipt.json"):
                    context_error = f"--trusted-eval-receipt {explicit_receipt!r} is outside authoritative supervisor state {auth_state}"
            if not context_error and rdir_raw:
                eff_t = auth_tid or arg_tid or env_tid
                rdir_real = _canon_path(rdir)
                rdir_p = Path(rdir_real)
                sentinel_real = _canon_path(Path(repo_real) / ".git" / "fm-nonexistent-design-gate-record") if repo_real else ""
                is_data_child = (rdir_p.parent == Path(auth_data_real)) and (not eff_t or rdir_p.name == eff_t)
                is_rv_pack = (
                    rdir_p.parent == (Path(auth_st_real) / f"{eff_t}.readiness-verified")
                    if eff_t else (rdir_p.parent.parent == Path(auth_st_real) and rdir_p.parent.name.endswith(".readiness-verified"))
                )
                is_sentinel = bool(sentinel_real) and rdir_real == sentinel_real and not os.path.lexists(str(rdir))
                if not (is_data_child or is_rv_pack or is_sentinel):
                    context_error = f"--record-dir {args.record_dir!r} is outside authoritative supervisor home {auth_home}"
                elif rec_sib_st is not None and _canon_path(rec_sib_st) != auth_st_real:
                    context_error = f"--record-dir sibling state {rec_sib_st} mismatches authoritative supervisor state {auth_state}"
            state_dir = auth_state
        elif not context_error:
            if explicit_state and state_ovr and _canon_path(explicit_state) != _canon_path(state_ovr):
                context_error = f"--state-dir {explicit_state!r} mismatches FM_STATE_OVERRIDE {state_ovr!r}"
            elif rep_states:
                rep_key_set = {_canon_path(s) for s in rep_states}
                for label, sval in (("--state-dir", explicit_state), ("FM_STATE_OVERRIDE", state_ovr), ("FM_HOME state", fm_home_st), ("--record-dir sibling state", str(rec_sib_st) if rec_sib_st else "")):
                    if sval and os.path.isdir(sval) and _canon_path(sval) not in rep_key_set:
                        context_error = f"{label} {sval!r} conflicts with repository state {rep_states[0]}"
                        break
            if not context_error and repo_real and not explicit_meta:
                cand_dirs, seen_keys = [], set()
                for cand in (explicit_state, state_ovr, fm_home_st, str(rec_sib_st) if rec_sib_st is not None else "", *(str(s) for s in rep_states)):
                    if not cand:
                        continue
                    if os.path.islink(os.path.abspath(cand)):
                        context_error = f"state directory {cand!r} must not be a symlink"
                        break
                    k = _canon_path(cand)
                    if k not in seen_keys:
                        seen_keys.add(k)
                        cand_dirs.append(Path(cand))
                if not context_error:
                    wt_matches = []
                    for st_cand in cand_dirs:
                        ms, merr = _scan_state_dir_for_worktree(st_cand, repo_real, allow_same_home_tid=same_home_tid)
                        if merr:
                            context_error = merr
                            break
                        wt_matches.extend(ms)
                    if not context_error:
                        if len(wt_matches) > 1:
                            context_error = f"multiple state/*.meta entries claim worktree {repo_real}"
                        elif len(wt_matches) == 1:
                            matched_st, auth_tid, auth_meta = wt_matches[0][0], wt_matches[0][1], wt_matches[0][2]
                            m_key = _canon_path(matched_st)
                            if explicit_state and _canon_path(explicit_state) != m_key:
                                context_error = f"--state-dir {explicit_state!r} mismatches authoritative worktree state {matched_st}"
                            elif state_ovr and _canon_path(state_ovr) != m_key:
                                context_error = f"FM_STATE_OVERRIDE {state_ovr!r} mismatches authoritative worktree state {matched_st}"
                            elif rec_sib_st is not None and os.path.isdir(str(rec_sib_st)) and _canon_path(rec_sib_st) != m_key:
                                context_error = f"--record-dir sibling state {rec_sib_st} mismatches authoritative worktree state {matched_st}"
                            elif arg_tid and arg_tid != auth_tid:
                                context_error = f"--task-id {arg_tid!r} mismatches authoritative worktree task {auth_tid!r}"
                            elif env_tid and env_tid != auth_tid:
                                context_error = f"FM_TASK_ID {env_tid!r} mismatches authoritative worktree task {auth_tid!r}"
                            state_dir = matched_st

    if state_dir is None:
        state_dir = Path(explicit_state) if explicit_state else None
        if state_dir is None:
            if rdir.parent.name.endswith(".readiness-verified"):
                state_dir = rdir.parent.parent
            elif rdir.parent.name == "data":
                sib_st = rdir.parent.parent / "state"
                if env_st and any(
                    os.path.lexists(str(Path(env_st) / f"{probe_tid}{suf}"))
                    for suf in (".meta", ".pre-code-seal.json", ".eval-runner-receipt.json", ".readiness-verified")
                ):
                    state_dir = Path(env_st)
                elif os.path.isdir(str(sib_st)):
                    state_dir = sib_st
                elif env_st and (req_seal_flag or arg_tid or env_tid or os.path.isdir(env_st)):
                    state_dir = Path(env_st)
            elif env_st and (os.path.isdir(env_st) or req_seal_flag or arg_tid or env_tid):
                state_dir = Path(env_st)
            else:
                repo_cands = _derive_repo_state_candidates(repo_dir_str, repo_real)
                if repo_cands:
                    state_dir = repo_cands[0]

    if not context_error and env_tid and arg_tid and env_tid != arg_tid and not explicit_meta and not require_scope:
        context_error = f"FM_TASK_ID {env_tid!r} mismatches --task-id {arg_tid!r}"

    task_id = auth_tid or arg_tid or env_tid or derived_from_record
    meta_path = Path(explicit_meta) if explicit_meta else (
        auth_meta if auth_meta is not None else (state_dir / f"{task_id}.meta" if state_dir and task_id else None)
    )
    if (
        not context_error
        and not explicit_meta
        and not require_scope
        and auth_meta is None
        and (arg_tid or env_tid)
        and meta_path is not None
        and os.path.lexists(str(meta_path))
        and repo_real
    ):
        vals, verr = _read_meta_scopes_strict(meta_path)
        if verr:
            context_error = verr
        elif vals and vals.get("worktree") and os.path.realpath(vals["worktree"]) != repo_real:
            context_error = f"task {task_id!r} metadata belongs to worktree {vals['worktree']!r}, not {repo_real!r}"

    seal_path = Path(explicit_seal) if explicit_seal else (state_dir / f"{task_id}.pre-code-seal.json" if state_dir and task_id else None)
    receipt_path = Path(explicit_receipt) if explicit_receipt else (state_dir / f"{task_id}.eval-runner-receipt.json" if state_dir and task_id else None)
    config_dir = Path(cfg_ovr) if cfg_ovr else (
        state_dir.parent / "config" if state_dir is not None else (
            Path(fm_home) / "config" if fm_home else None
        )
    )
    seal_needed = bool(
        req_seal_flag
        or explicit_seal
        or explicit_meta
        or bool(arg_tid)
        or bool(env_tid)
        or in_confined_wt
        or (meta_path is not None and os.path.lexists(str(meta_path)))
        or (seal_path is not None and os.path.lexists(str(seal_path)))
    )
    return {
        "task_id": task_id,
        "state_dir": state_dir,
        "config_dir": config_dir,
        "meta_path": meta_path,
        "seal_path": seal_path,
        "receipt_path": receipt_path,
        "require_seal": seal_needed,
        "error": context_error,
    }


def _read_meta_scopes_strict(meta_path):
    """Read guard/eval/hook scope and pre_code_seal/pr keys from regular non-symlink state/<id>.meta."""
    if meta_path is None or not os.path.lexists(str(meta_path)):
        return {}, None
    try:
        raw, _ = read_regular_file(meta_path)
        lines = raw.decode("utf-8").splitlines()
    except (OSError, UnicodeError) as exc:
        return None, f"task metadata {meta_path} unavailable: {exc}"
    vals = {}
    for key in ("guard_design_scope", "eval_design_scope", "hook_design_scope", "pre_code_seal", "pr", "kind", "mode", "worktree"):
        matches = [ln.split("=", 1)[1].strip() for ln in lines if ln.startswith(f"{key}=")]
        if key in ("guard_design_scope", "eval_design_scope", "hook_design_scope", "pre_code_seal", "pr"):
            if len(matches) > 1:
                return None, f"task metadata {meta_path} has duplicate or conflicting {key} entries"
        if matches:
            vals[key] = matches[-1]
    return vals, None


def resolve_active_rows(args, record_dir, repo_dir, merge_base, head, snap_fn, meta_vals=None):
    """Reconcile Row 1-3 scope declarations, P12 exemptions, scope conflicts, and diff-triggered rows."""
    scope_token, scope_err = parse_scope_token(getattr(args, "scope", "") or (meta_vals or {}).get("guard_design_scope", ""))
    if scope_err:
        return False, True, set(), {}, [scope_err]
    eval_raw = getattr(args, "eval_scope", "") or (meta_vals or {}).get("eval_design_scope", "")
    eval_token, eval_err = parse_row_scope_token(eval_raw, "eval_design_scope", VALID_EVAL_HOOK_SCOPES)
    if eval_err:
        return False, True, set(), {}, [eval_err]
    hook_raw = getattr(args, "hook_scope", "") or (meta_vals or {}).get("hook_design_scope", "")
    hook_token, hook_err = parse_row_scope_token(hook_raw, "hook_design_scope", VALID_EVAL_HOOK_SCOPES)
    if hook_err:
        return False, True, set(), {}, [hook_err]

    diff_info = classify_diff_paths(repo_dir, merge_base, head)
    if not diff_info.get("ok"):
        return False, True, set(), {}, [diff_info.get("error") or "diff classification failed"]
    diff_rows = set(diff_info["rows"])
    strict_reg_diff = bool(diff_info.get("strict_registry_diff"))

    if scope_token == "standard" and ("guard" in diff_rows or strict_reg_diff):
        return False, True, set(), {}, [
            "conflicting scope: guard_design_scope declares standard while diff adds, modifies, or deletes a Row 1 strict guard, workflow, or gate"
        ]
    if eval_token == "standard" and "eval" in diff_rows:
        return False, True, set(), {}, [
            "conflicting scope: eval_design_scope declares standard while diff touches Row 2 eval/benchmark/scorer surface"
        ]
    if hook_token == "standard" and "hook" in diff_rows:
        return False, True, set(), {}, [
            "conflicting scope: hook_design_scope declares standard while diff touches Row 3 harness hook surface"
        ]

    eval_plan_exists = os.path.lexists(str(Path(record_dir) / "eval-plan.json"))
    active = set()
    if scope_token != "exempt-p12" and (scope_token == "strict" or "guard" in diff_rows or strict_reg_diff):
        active.add("guard")
    if eval_token == "strict" or "eval" in diff_rows or eval_plan_exists:
        active.add("eval")
    if hook_token == "strict" or "hook" in diff_rows:
        active.add("hook")

    # P12 exempts only Row 1 (guard-design); never suppress Row 2 or Row 3 diff gates or readiness checks when active.
    if args.auto and scope_token == "exempt-p12" and not active:
        return True, False, set(), {"guard": scope_token, "eval": eval_token, "hook": hook_token, "diff": diff_info}, []

    readiness_snap = snap_fn("readiness")
    has_readiness = readiness_snap[0]
    require_scope = bool(getattr(args, "require_scope", False))
    if require_scope and not has_readiness and scope_token not in VALID_SCOPES and eval_token != "strict" and hook_token != "strict":
        return False, True, set(), {}, [
            "cross-home landing requires originating readiness_dir with readiness.json or explicit guard_design_scope=standard|exempt-p12"
        ]

    if has_readiness and not active:
        active.add("guard")

    if args.auto and not active:
        return True, False, set(), {"guard": scope_token, "eval": eval_token, "hook": hook_token, "diff": diff_info}, []
    if not args.auto and not active:
        active.add("guard")
    return True, True, active, {"guard": scope_token, "eval": eval_token, "hook": hook_token, "diff": diff_info}, []


def _leading_indent_cols(s):
    col = 0
    for ch in s:
        if ch == " ":
            col += 1
        elif ch == "\t":
            col += 4 - (col % 4)
        else:
            break
    return col


def _parse_single_header_block(lines, start_idx):
    header_re = re.compile(r"^\s*(Model|Verdict|Plan-SHA256|Eval-Plan-SHA256|Design-SHA256|Round):\s*(.+?)\s*$", re.IGNORECASE)
    heading_re = re.compile(r"^[ ]{0,3}#{1,6}(?:[ \t]+.*|[ \t]*)$")
    idx = start_idx
    started = False
    fields = {"model": [], "verdict": [], "plan-sha256": [], "eval-plan-sha256": [], "design-sha256": [], "round": []}
    while idx < len(lines):
        raw_line = lines[idx]
        s = raw_line.strip()
        if not s:
            idx += 1
            if started:
                break
            continue
        if not started and _leading_indent_cols(raw_line) >= 4:
            break
        if not started and heading_re.match(raw_line):
            idx += 1
            continue
        m = header_re.match(raw_line)
        if not m:
            break
        started = True
        idx += 1
        key = m.group(1).lower()
        val = m.group(2).strip()
        fields[key].append(val)
    return fields, idx, started


def design_closure_receipt_path(review_bytes):
    """Resolve the operator design-closure receipt by OS account home from pwd (never $HOME)."""
    _load_extended_stdlib()
    pw_dir = Path(pwd.getpwuid(os.getuid()).pw_dir)
    review_sha = hashlib.sha256(review_bytes).hexdigest()
    return pw_dir / ".config" / "firstmate" / "design-closures" / f"{review_sha}.json", review_sha


def _validate_design_closure(
    review_bytes, record_dir, expected_plan_sha, expected_design_sha,
    receipt_snap=None, repo_dir=None,
):
    """Validate the detached operator authorization for an exact Round 3/3 review record."""
    _load_extended_stdlib()
    if record_dir is None:
        return ["pre-code-check.md Round 3/3 requires a design-closure receipt but no canonical record directory was supplied"]
    receipt_path, review_sha = design_closure_receipt_path(review_bytes)
    try:
        receipt_real = _canon_path(receipt_path)
    except OSError as exc:
        return [f"design closure receipt {receipt_path} cannot be resolved: {exc}"]
    worker_roots = [str(r) for r in (repo_dir, record_dir) if r]
    if worker_roots and _is_under_any(receipt_real, worker_roots):
        return [f"design closure receipt {receipt_path} must resolve outside the worker-writable repo or record directory"]
    try:
        if receipt_snap is not None:
            exists, raw, _, exc, _ = receipt_snap
            if not exists:
                raise FileNotFoundError(str(receipt_path))
            if exc is not None or raw is None:
                raise exc or OSError("unreadable")
        else:
            raw, _ = read_regular_file(receipt_path)
    except OSError as exc:
        return [f"design closure receipt {receipt_path} unavailable: {exc}"]
    ok_custody, custody_err = _check_safe_owner_mode(receipt_path)
    if not ok_custody:
        return [f"design closure receipt {receipt_path} failed protected ownership/ancestry check: {custody_err}"]
    try:
        obj = strict_json_loads(raw.decode("utf-8"))
    except (UnicodeError, ValueError) as exc:
        return [f"design closure receipt {receipt_path} is not valid strict JSON: {exc}"]
    if not isinstance(obj, dict):
        return [f"design closure receipt {receipt_path} must be a JSON object"]
    reasons = []
    if set(obj) != DESIGN_CLOSURE_FIELDS:
        missing = sorted(DESIGN_CLOSURE_FIELDS - set(obj))
        unexpected = sorted(set(obj) - DESIGN_CLOSURE_FIELDS)
        reasons.append(
            f"design closure receipt {receipt_path} must carry exactly {sorted(DESIGN_CLOSURE_FIELDS)} "
            f"(missing={missing}, unexpected={unexpected})"
        )
        return reasons
    if obj.get("schema") != DESIGN_CLOSURE_SCHEMA:
        reasons.append(f"design closure receipt schema must be {DESIGN_CLOSURE_SCHEMA!r}, got {obj.get('schema')!r}")
    expected_record = _canon_path(record_dir)
    if obj.get("record_dir") != expected_record:
        reasons.append(f"design closure receipt record_dir must be canonical record directory {expected_record!r}")
    if obj.get("review_sha256") != review_sha:
        reasons.append("design closure receipt review_sha256 does not match the exact pre-code-check.md bytes")
    plan_val = obj.get("plan_sha256")
    if not isinstance(plan_val, str) or not SHA256_RE.match(plan_val) or plan_val != expected_plan_sha:
        reasons.append("design closure receipt plan_sha256 does not match case-plan.json")
    design_val = obj.get("design_sha256")
    if not expected_design_sha:
        reasons.append("design closure receipt cannot bind design.md (unavailable or unreadable)")
    elif not isinstance(design_val, str) or not SHA256_RE.match(design_val) or design_val != expected_design_sha:
        reasons.append("design closure receipt design_sha256 does not match design.md")
    approval = obj.get("approval_reference")
    if not isinstance(approval, str) or not approval.strip():
        reasons.append("design closure receipt approval_reference must be a nonblank string")
    return reasons


def parse_pre_code_headers(
    pre_check_path,
    expected_plan_sha,
    design_path,
    check_snap=None,
    design_snap=None,
    expected_eval_sha=None,
    return_meta=False,
    record_dir=None,
    repo_dir=None,
    closure_snap=None,
):
    """Parse ordinary 1/2 or append-only 1/2 -> 2/2, plus an authorized exact 1/2 FAIL -> 2/2 FAIL -> 3/3 PASS closure.

    A Round 3/3 closure is accepted only with a detached operator receipt under
    <pwd home>/.config/firstmate/design-closures/<review sha>.json that binds the exact
    review bytes, canonical record directory, current plan and design hashes, schema,
    and a nonblank approval reference.
    """
    _load_extended_stdlib()
    def _ret(reasons_list, models_list, mtime_val, extra=None):
        if return_meta:
            return reasons_list, models_list, mtime_val, extra or {}
        return reasons_list, models_list, mtime_val

    try:
        if check_snap is not None:
            exists, raw, check_mtime, exc, _ = check_snap
            if not exists:
                raise FileNotFoundError(str(pre_check_path))
            if exc is not None or raw is None:
                raise exc or OSError("unreadable")
        else:
            raw, check_mtime = read_regular_file(pre_check_path)
        text = raw.decode("utf-8")
    except (OSError, UnicodeError) as exc:
        return _ret([f"pre-code-check.md unavailable: {exc}"], [], None)

    lines = text.splitlines()
    r1_fields, r1_body_start, r1_started = _parse_single_header_block(lines, 0)
    fence_re = re.compile(r"^\s*(?:```|~~~)")
    col0_round_re = re.compile(r"^Round:\s*([0-9]+)\s*/\s*([0-9]+)\s*$", re.IGNORECASE)
    any_round_re = re.compile(r"^\s*Round:\s*([0-9]+)\s*/\s*([0-9]+)\s*$", re.IGNORECASE)
    body_verdict_re = re.compile(r"^Verdict:\s*(.+?)\s*$", re.IGNORECASE)

    # Reject fenced Round headers anywhere after r1_body_start or before.
    in_fence = False
    round_markers = []
    for i, raw_line in enumerate(lines):
        if fence_re.match(raw_line):
            in_fence = not in_fence
            continue
        if i >= r1_body_start:
            rm_any = any_round_re.match(raw_line)
            if rm_any:
                if in_fence or not col0_round_re.match(raw_line):
                    return _ret([f"pre-code-check.md has indented or fenced Round header at line {i + 1}"], [], check_mtime)
                round_markers.append((i, int(rm_any.group(1)), int(rm_any.group(2))))

    reasons = []
    rounds_to_check = []
    closure_round = False
    header_re = re.compile(r"^\s*(Model|Verdict|Plan-SHA256|Eval-Plan-SHA256|Design-SHA256|Round):\s*(.+?)\s*$", re.IGNORECASE)
    append_message = "pre-code-check.md only permits append-only Round 1/2 followed by Round 2/2"
    closure_message = "pre-code-check.md only permits an authorized design closure as exact Round 1/2 FAIL, Round 2/2 FAIL, Round 3/3 PASS"

    def _block_start(marker_idx, lower_bound):
        start = marker_idx
        while start > lower_bound and lines[start - 1].strip() and header_re.match(lines[start - 1]):
            start -= 1
        return start

    if r1_started and r1_fields["round"]:
        if len(r1_fields["round"]) != 1:
            return _ret(["pre-code-check.md Round 1 header has duplicate Round: lines"], [], check_mtime)
        rm1 = col0_round_re.match(f"Round: {r1_fields['round'][0]}")
        if not rm1 or int(rm1.group(1)) != 1 or int(rm1.group(2)) != 2:
            return _ret([f"pre-code-check.md initial Round header must be 'Round: 1/2', got {r1_fields['round'][0]!r}"], [], check_mtime)
        if not round_markers:
            rounds_to_check.append((1, r1_fields, lines[r1_body_start:], True))
        else:
            if len(round_markers) > 2 or round_markers[0][1] != 2 or round_markers[0][2] != 2:
                return _ret([append_message], [], check_mtime)
            r2_start = _block_start(round_markers[0][0], r1_body_start)
            r2_fields, r2_body_start, r2_started = _parse_single_header_block(lines, r2_start)
            if not r2_started or len(r2_fields["round"]) != 1:
                return _ret(["pre-code-check.md Round 2/2 header block malformed"], [], check_mtime)
            if len(round_markers) == 1:
                rounds_to_check.append((1, r1_fields, lines[r1_body_start:r2_start], False))
                rounds_to_check.append((2, r2_fields, lines[r2_body_start:], True))
            else:
                if round_markers[1][1] != 3 or round_markers[1][2] != 3:
                    return _ret([closure_message], [], check_mtime)
                r3_marker = round_markers[1][0]
                if r3_marker <= r2_body_start:
                    return _ret([closure_message], [], check_mtime)
                r3_start = _block_start(r3_marker, r2_body_start)
                r3_fields, r3_body_start, r3_started = _parse_single_header_block(lines, r3_start)
                if not r3_started or len(r3_fields["round"]) != 1:
                    return _ret(["pre-code-check.md Round 3/3 header block malformed"], [], check_mtime)
                rounds_to_check.append((1, r1_fields, lines[r1_body_start:r2_start], False))
                rounds_to_check.append((2, r2_fields, lines[r2_body_start:r3_start], False))
                rounds_to_check.append((3, r3_fields, lines[r3_body_start:], True))
                closure_round = True
    else:
        if round_markers:
            return _ret(["pre-code-check.md cannot append Round 2/2 without leading Round: 1/2 header"], [], check_mtime)
        rounds_to_check.append((1, r1_fields, lines[r1_body_start:], True))

    auth_models = []
    auth_verdict = None
    auth_round = 1
    expected_design_sha = None
    for rnum, fields, body_lines, is_final in rounds_to_check:
        models = fields["model"]
        h_verdicts = [v.upper() for v in fields["verdict"]]
        b_verdicts = []
        for ln in body_lines:
            vm = body_verdict_re.match(ln.strip())
            if vm:
                b_verdicts.append(vm.group(1).strip().upper())
        p_shas = [v.lower() for v in fields["plan-sha256"]]
        e_shas = [v.lower() for v in fields["eval-plan-sha256"]]
        d_shas = [v.lower() for v in fields["design-sha256"]]
        if not models:
            reasons.append("pre-code-check.md missing Model: header")
        if not h_verdicts:
            reasons.append("pre-code-check.md missing Verdict: header")
        else:
            all_v = h_verdicts + b_verdicts
            allowed_v = VALID_VERDICTS if is_final else (VALID_VERDICTS | {"FAIL"})
            bad = [v for v in all_v if v not in allowed_v]
            if bad or len(set(all_v)) > 1:
                reasons.append(f"pre-code-check.md has invalid or conflicting Verdict headers: {all_v}")
        if closure_round:
            want = {1: "FAIL", 2: "FAIL", 3: "PASS"}.get(rnum)
            got = h_verdicts + b_verdicts
            if want and (not got or any(v != want for v in got)):
                reasons.append(
                    f"pre-code-check.md authorized design closure requires Round {rnum} verdict exactly {want}, got {got}"
                )
        if is_final:
            if not p_shas or len(set(p_shas)) != 1 or (expected_plan_sha and p_shas[0] != expected_plan_sha):
                reasons.append("pre-code-check.md Plan-SHA256 header missing or does not match case-plan.json")
            if expected_eval_sha:
                if not e_shas or len(set(e_shas)) != 1 or e_shas[0] != expected_eval_sha:
                    reasons.append("pre-code-check.md Eval-Plan-SHA256 header missing or does not match eval-plan.json")
            design_exists = design_snap[0] if design_snap is not None else os.path.lexists(str(design_path))
            if design_exists:
                try:
                    if design_snap is not None:
                        _, dbytes, _, dexc, _ = design_snap
                        if dexc is not None or dbytes is None:
                            raise dexc or OSError("unreadable")
                    else:
                        dbytes, _ = read_regular_file(design_path)
                    exp_d = hashlib.sha256(dbytes).hexdigest()
                    expected_design_sha = exp_d
                    if not d_shas or len(set(d_shas)) != 1 or d_shas[0] != exp_d:
                        reasons.append("pre-code-check.md Design-SHA256 header missing or does not match design.md")
                except OSError as exc:
                    reasons.append(f"design.md unreadable: {exc}")
            auth_models = models
            auth_verdict = h_verdicts[0] if h_verdicts else None
            auth_round = rnum
        else:
            if not p_shas or any(not SHA256_RE.match(s) for s in p_shas):
                reasons.append(f"pre-code-check.md Round {rnum} Plan-SHA256 header missing or invalid")
    if closure_round:
        reasons.extend(_validate_design_closure(
            raw, record_dir, expected_plan_sha, expected_design_sha,
            receipt_snap=closure_snap, repo_dir=repo_dir,
        ))
    return _ret(reasons, auth_models, check_mtime, {"round": auth_round, "verdict": auth_verdict, "closure_round": closure_round})


def verify_plan_hash(record_dir, readiness, plan_snap=None, sha_snap=None):
    """Check case-plan.json, case-plan.sha256, and readiness.plan_sha256 match exactly."""
    _load_extended_stdlib()
    reasons = []
    plan_path = Path(record_dir) / "case-plan.json"
    sha_path = Path(record_dir) / "case-plan.sha256"
    plan_obj, actual_sha, sha_mtime = None, None, None
    try:
        if plan_snap is not None:
            exists, plan_bytes, _, exc, _ = plan_snap
            if not exists:
                raise FileNotFoundError(str(plan_path))
            if exc is not None or plan_bytes is None:
                raise exc or OSError("unreadable")
        else:
            plan_bytes, _ = read_regular_file(plan_path)
        actual_sha = hashlib.sha256(plan_bytes).hexdigest()
        parsed = strict_json_loads(plan_bytes.decode("utf-8"))
        if not isinstance(parsed, dict):
            reasons.append("case-plan.json top-level value must be a JSON object")
        elif parsed.get("schema") != "fm-case-plan.v1":
            reasons.append(f"case-plan.json schema must be 'fm-case-plan.v1', got {parsed.get('schema')!r}")
        else:
            plan_obj = parsed
    except (OSError, UnicodeError, ValueError) as exc:
        reasons.append(f"case-plan.json unavailable or invalid: {exc}")
    try:
        if sha_snap is not None:
            exists, sha_bytes, sha_mtime, exc, _ = sha_snap
            if not exists:
                raise FileNotFoundError(str(sha_path))
            if exc is not None or sha_bytes is None:
                raise exc or OSError("unreadable")
        else:
            sha_bytes, sha_mtime = read_regular_file(sha_path)
        tokens = sha_bytes.decode("utf-8").split()
        recorded = tokens[0].lower() if tokens else ""
        if not SHA256_RE.match(recorded):
            reasons.append("case-plan.sha256 does not contain a valid 64-hex SHA-256 digest")
        elif actual_sha and recorded != actual_sha:
            reasons.append("case-plan.sha256 does not match case-plan.json bytes")
    except (OSError, UnicodeError) as exc:
        reasons.append(f"case-plan.sha256 unavailable: {exc}")
    declared_sha = readiness.get("plan_sha256")
    if not isinstance(declared_sha, str) or not SHA256_RE.match(declared_sha):
        reasons.append("readiness.json plan_sha256 must be a 64-hex lowercase SHA-256")
    elif actual_sha and declared_sha != actual_sha:
        reasons.append("readiness.json plan_sha256 does not match case-plan.json")
    return reasons, plan_obj, actual_sha, sha_mtime


def verify_config_hash(readiness, config_path, explicit, config_snap=None):
    reasons = []
    declared = readiness.get("config_sha256")
    if not isinstance(declared, str) or not SHA256_RE.match(declared):
        reasons.append("readiness.json config_sha256 must be a 64-hex lowercase SHA-256")
        return reasons
    if config_path is None:
        return reasons
    try:
        if config_snap is not None:
            exists, raw, _, exc, _ = config_snap
            if not exists:
                if not explicit:
                    return reasons
                raise FileNotFoundError(str(config_path))
            if exc is not None or raw is None:
                raise exc or OSError("unreadable")
        else:
            if not explicit and not os.path.lexists(str(config_path)):
                return reasons
            raw, _ = read_regular_file(config_path)
    except OSError as exc:
        if explicit:
            reasons.append(f"effective config file unavailable: {exc}")
        else:
            reasons.append(f"default guard-design config unreadable: {exc}")
        return reasons
    actual = hashlib.sha256(raw).hexdigest()
    if declared != actual:
        reasons.append("readiness.json config_sha256 does not match effective guard-design skill digest")
    return reasons


def verify_head_binding(readiness, head):
    declared = readiness.get("head_sha")
    if not isinstance(declared, str) or declared != head:
        return [f"readiness.json head_sha ({declared!r}) does not match target head {head}"]
    return []


def verify_base_binding(readiness, merge_base):
    declared = readiness.get("base_sha")
    if not isinstance(declared, str) or declared != merge_base:
        return [f"readiness.json base_sha ({declared!r}) does not match merge-base {merge_base}"]
    return []


def verify_plan_timing(sha_mtime, earliest_author_epoch, readiness, plan_obj):
    if sha_mtime is None or earliest_author_epoch is None:
        return []
    late_plan = readiness.get("late_plan")
    if late_plan is not None and not isinstance(late_plan, bool):
        return ["readiness.json late_plan must be a boolean"]
    if sha_mtime <= earliest_author_epoch:
        return []
    if late_plan is True:
        reason = readiness.get("late_reason")
        if not isinstance(reason, str) or not reason.strip():
            return ["late_plan is true but readiness.json late_reason is missing or empty"]
        if not isinstance(plan_obj, dict) or plan_obj.get("late_plan_disclosed") is not True:
            return ["late_plan is true but case-plan.json does not set late_plan_disclosed: true"]
        return []
    return [f"case-plan.sha256 mtime ({int(sha_mtime)}) is after earliest commit author time ({earliest_author_epoch}); set late_plan=true with late_reason and late_plan_disclosed=true in case-plan.json"]


def verify_pre_code_timing(check_mtime, earliest_author_epoch, readiness, plan_obj):
    if check_mtime is None or earliest_author_epoch is None or check_mtime <= earliest_author_epoch:
        return []
    reason = readiness.get("late_reason")
    if (
        readiness.get("late_plan") is True
        and isinstance(reason, str)
        and reason.strip()
        and isinstance(plan_obj, dict)
        and plan_obj.get("late_plan_disclosed") is True
    ):
        return []
    return [f"pre-code-check.md mtime ({int(check_mtime)}) is after earliest commit author time ({earliest_author_epoch}); pre-code check must run before first implementation commit unless late_plan=true with late_reason and late_plan_disclosed=true in case-plan.json"]


def verify_reviewer_independence(reviewer_models, author_models, derived_author_families):
    reasons = []
    if not isinstance(author_models, list) or not author_models:
        return ["readiness.json author_models must be a non-empty list"]
    known_author_families = set()
    has_unknown_author = False
    for am in author_models:
        if not isinstance(am, str) or not am.strip():
            reasons.append("readiness.json author_models contains empty or non-string entry")
            continue
        fam = derive_model_family(am)
        if fam == "unknown":
            has_unknown_author = True
        else:
            known_author_families.add(fam)
    for df in derived_author_families:
        df_clean = df.strip().lower()
        if not df_clean:
            continue
        if df_clean == "unknown":
            has_unknown_author = True
        elif df_clean not in known_author_families:
            reasons.append(f"readiness.json author_models omits derived author family {df_clean!r}")
            known_author_families.add(df_clean)
    if not reviewer_models:
        return reasons
    reviewer_families = set()
    for rm in reviewer_models:
        fam = derive_model_family(rm)
        if fam == "unknown":
            reasons.append(f"pre-code-check.md Model {rm!r} has unknown model family")
        else:
            reviewer_families.add(fam)
    qualifying = reviewer_families - known_author_families
    if has_unknown_author:
        if len(qualifying) < 2:
            reasons.append("unknown author family requires at least two distinct known pre-code reviewer families outside all known author families")
    else:
        if not qualifying:
            reasons.append("pre-code-check.md requires at least one known reviewer family outside all known author families")
    return reasons


def _extract_session_served_models_and_prompts(jsonl_bytes):
    """Parse child session-record.jsonl extracting non-<synthetic> served models and user prompt strings."""
    try:
        text = jsonl_bytes.decode("utf-8")
    except UnicodeError:
        return None, None, "session-record.jsonl is not valid UTF-8"
    entries = []
    for raw_ln in text.splitlines():
        if not raw_ln.strip():
            continue
        try:
            obj = strict_json_loads(raw_ln)
        except ValueError as exc:
            return None, None, f"session-record.jsonl contains malformed line: {exc}"
        if not isinstance(obj, dict):
            return None, None, "session-record.jsonl line is not a JSON object"
        entries.append(obj)
    if not entries:
        return None, None, "session-record.jsonl is empty"

    rr = load_runner_module()
    served = set()
    prompts = []
    saw_model_field = False
    has_missing_model = False

    for entry in entries:
        etype = entry.get("type")
        msg = entry.get("message") if isinstance(entry.get("message"), dict) else {}
        if etype == "user" or msg.get("role") == "user":
            content = msg.get("content")
            if isinstance(content, str):
                prompts.append(content)
            elif isinstance(content, list):
                for blk in content:
                    if isinstance(blk, dict) and isinstance(blk.get("text"), str):
                        prompts.append(blk["text"])
        if etype == "assistant" and not entry.get("isSidechain"):
            saw_model_field = True
            nm = rr.served_name(msg.get("model"))
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
        elif etype == "message" and msg.get("role") == "assistant":
            saw_model_field = True
            nm = rr.served_name(msg.get("model"), msg.get("provider"))
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
        elif etype == "PLANNER_RESPONSE" and entry.get("source") == "MODEL":
            saw_model_field = True
            nm = rr.served_name(entry.get("model"))
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
            if isinstance(entry.get("prompt"), str):
                prompts.append(entry["prompt"])
        elif etype == "assistant/message":
            saw_model_field = True
            src = ((entry.get("data") or {}).get("message") or {}).get("source") or {}
            prov = src.get("provider")
            if prov == "deepseek-official":
                prov = "deepseek"
            nm = rr.served_name(src.get("model"), prov)
            if nm is None:
                has_missing_model = True
            elif nm:
                served.add(nm)
        if isinstance(entry.get("prompt"), str):
            prompts.append(entry["prompt"])

    if not saw_model_field or has_missing_model or not served:
        return None, None, "session-record.jsonl lacks authenticated non-<synthetic> served model entries"
    return sorted(served), prompts, None


def verify_pre_code_seal_and_timing(
    repo_dir,
    merge_base,
    head,
    commit_times,
    ctx,
    readiness,
    plan_obj,
    plan_sha,
    eval_sha,
    design_bytes,
    pre_check_bytes,
    pre_check_models,
    check_mtime,
    sha_mtime,
):
    """Verify supervisor state/<id>.pre-code-seal.json custody, session record binding, commit timestamps, and timing."""
    _load_extended_stdlib()
    reasons = []
    now_epoch = time.time()
    future_skew_s = 300
    for at_epoch, ct_epoch in commit_times:
        if at_epoch > now_epoch + future_skew_s or ct_epoch > now_epoch + future_skew_s:
            return [f"commit timestamp ({max(at_epoch, ct_epoch)}) is unreasonably in the future (> now + {future_skew_s}s)"]
    min_commit_epoch = min(min(at_epoch, ct_epoch) for at_epoch, ct_epoch in commit_times)

    if not ctx["require_seal"]:
        reasons.extend(verify_plan_timing(sha_mtime, min_commit_epoch, readiness, plan_obj))
        reasons.extend(verify_pre_code_timing(check_mtime, min_commit_epoch, readiness, plan_obj))
        return reasons

    seal_path = ctx["seal_path"]
    if seal_path is None or not os.path.lexists(str(seal_path)):
        return ["missing supervisor state/<id>.pre-code-seal.json for sealed task"]
    try:
        seal_bytes, _ = read_regular_file(seal_path)
        seal = strict_json_loads(seal_bytes.decode("utf-8"))
    except (OSError, UnicodeError, ValueError) as exc:
        return [f"supervisor seal {seal_path} unavailable or invalid: {exc}"]
    if not isinstance(seal, dict) or seal.get("schema") != "fm-pre-code-seal.v1":
        return ["supervisor pre-code-seal schema must be 'fm-pre-code-seal.v1'"]
    if seal.get("task_id") and ctx["task_id"] and seal.get("task_id") != ctx["task_id"]:
        reasons.append(f"pre-code-seal task_id ({seal.get('task_id')!r}) does not match {ctx['task_id']!r}")
    if plan_sha and seal.get("case_plan_sha256") != plan_sha:
        reasons.append("pre-code-seal case_plan_sha256 does not match case-plan.json")
    if eval_sha and seal.get("eval_plan_sha256") != eval_sha:
        reasons.append("pre-code-seal eval_plan_sha256 does not match eval-plan.json")
    if design_bytes is not None:
        d_sha = hashlib.sha256(design_bytes).hexdigest()
        if seal.get("design_sha256") != d_sha:
            reasons.append("pre-code-seal design_sha256 does not match design.md")
    if pre_check_bytes is not None:
        c_sha = hashlib.sha256(pre_check_bytes).hexdigest()
        if seal.get("pre_code_check_sha256") != c_sha:
            reasons.append("pre-code-seal pre_code_check_sha256 does not match pre-code-check.md")

    seal_kind = seal.get("seal_kind")
    if seal_kind not in ("pre-code", "late-plan"):
        reasons.append(f"pre-code-seal seal_kind must be 'pre-code' or 'late-plan', got {seal_kind!r}")

    base_at_seal = seal.get("base_sha_at_seal", "")
    if not isinstance(base_at_seal, str) or not COMMIT_SHA_RE.match(base_at_seal):
        reasons.append("pre-code-seal missing valid base_sha_at_seal")
    else:
        anc = git_run(repo_dir, "merge-base", "--is-ancestor", base_at_seal, merge_base)
        if anc.returncode != 0:
            anc_h = git_run(repo_dir, "merge-base", "--is-ancestor", base_at_seal, head)
            if anc_h.returncode != 0:
                reasons.append(f"pre-code-seal base_sha_at_seal {base_at_seal[:12]} is not an ancestor of {merge_base[:12]}")

    sealed_epoch = seal.get("sealed_epoch")
    if not _strict_int_nonneg(sealed_epoch):
        reasons.append("pre-code-seal sealed_epoch must be a non-negative integer")
    elif seal_kind == "pre-code":
        if seal.get("head_commits_at_seal") != 0 or seal.get("pre_code_clean_worktree") is not True:
            reasons.append("pre-code-seal must record head_commits_at_seal=0 and pre_code_clean_worktree=true for seal_kind='pre-code'")
        if min_commit_epoch < sealed_epoch:
            reasons.append(f"commit timestamp ({min_commit_epoch}) predates supervisor pre-code seal ({sealed_epoch})")
        if readiness.get("late_plan") is True:
            reasons.append("readiness.json sets late_plan=true while supervisor seal is 'pre-code'")
    elif seal_kind == "late-plan":
        if readiness.get("late_plan") is not True or not isinstance(readiness.get("late_reason"), str) or not readiness["late_reason"].strip():
            reasons.append("supervisor seal is 'late-plan' but readiness.json omits late_plan=true or late_reason")
        if not isinstance(plan_obj, dict) or plan_obj.get("late_plan_disclosed") is not True:
            reasons.append("supervisor seal is 'late-plan' but case-plan.json omits late_plan_disclosed=true")

    state_dir = ctx["state_dir"]
    rec_rel_str = seal.get("session_receipt_path")
    rec_sha = seal.get("session_receipt_sha256")
    if not isinstance(rec_rel_str, str) or not rec_rel_str.strip() or not isinstance(rec_sha, str) or not SHA256_RE.match(rec_sha):
        reasons.append("pre-code-seal missing session_receipt_path or session_receipt_sha256")
        return reasons
    rec_path = Path(rec_rel_str)
    if not rec_path.is_absolute() and state_dir is not None:
        rec_path = state_dir / rec_rel_str
    if state_dir is None or not _is_under_any(rec_path, [state_dir]) or not rec_path.name.startswith(f"{ctx['task_id'] or ''}"):
        reasons.append(f"pre-code-seal session_receipt_path {rec_rel_str!r} must reside strictly inside supervisor state_dir")
        return reasons
    if rec_path.is_symlink():
        reasons.append("session-record.jsonl receipt cannot be a symlink")
        return reasons
    try:
        sess_bytes, _ = read_regular_file(rec_path)
    except OSError as exc:
        reasons.append(f"archived pre-code session receipt {rec_path} unavailable: {exc}")
        return reasons
    if hashlib.sha256(sess_bytes).hexdigest() != rec_sha:
        reasons.append("archived pre-code session receipt sha256 mismatch against supervisor seal")
        return reasons
    served, prompts, sess_err = _extract_session_served_models_and_prompts(sess_bytes)
    if sess_err:
        reasons.append(sess_err)
        return reasons
    auth_served = seal.get("authenticated_served_models")
    if not isinstance(auth_served, list) or sorted(auth_served) != served:
        reasons.append("pre-code-seal authenticated_served_models does not match archived session receipt")
    header_fams = {derive_model_family(m) for m in pre_check_models}
    served_fams = {derive_model_family(m) for m in served}
    if "unknown" in served_fams or not (served_fams & header_fams):
        reasons.append(f"pre-code-check.md Model families ({sorted(header_fams)}) do not match authenticated served_models ({served})")
    joined_prompts = "\n".join(prompts)
    missing_bindings = []
    if ctx["task_id"] and ctx["task_id"] not in joined_prompts:
        missing_bindings.append("task_id")
    if plan_sha and plan_sha not in joined_prompts:
        missing_bindings.append("Plan-SHA256")
    if eval_sha and eval_sha not in joined_prompts:
        missing_bindings.append("Eval-Plan-SHA256")
    if design_bytes is not None:
        d_sha = hashlib.sha256(design_bytes).hexdigest()
        if d_sha not in joined_prompts:
            missing_bindings.append("Design-SHA256")
    if missing_bindings:
        reasons.append(f"archived pre-code session receipt lacks prompt-digest binding for: {', '.join(missing_bindings)}")
    return reasons


def _check_safe_owner_mode(path_obj, require_uid0=False):
    cur = Path(os.path.abspath(str(path_obj)))
    my_uid = os.getuid()
    while True:
        try:
            st = os.lstat(str(cur))
        except OSError as exc:
            return False, f"{cur} cannot be stat'd ({exc})"
        if stat.S_ISLNK(st.st_mode):
            if sys.platform == "darwin" and str(cur) in ("/var", "/tmp"):
                cur = cur.parent
                continue
            return False, f"{cur} is a symlink"
        if (st.st_mode & 0o022) != 0:
            return False, f"{cur} is group- or world-writable ({oct(st.st_mode & 0o777)})"
        if require_uid0 and st.st_uid != 0:
            return False, f"{cur} is not owned by uid 0"
        if st.st_uid not in (0, my_uid):
            return False, f"{cur} has untrusted owner uid {st.st_uid}"
        if cur.parent == cur:
            break
        cur = cur.parent
    return True, None


def _resolve_protected_eval_checker(repo_dir, record_dir, data_dir=None, expected_sha=None):
    """Resolve canonical check_evidence.py ignoring $HOME completely and enforcing sha256 pinning."""
    _load_extended_stdlib()
    if os.environ.get("FM_EVAL_CHECK_EVIDENCE"):
        return None, None, "FM_EVAL_CHECK_EVIDENCE override is forbidden; check_evidence.py must come from protected supervisor or system installation"
    pw_dir = Path(pwd.getpwuid(os.getuid()).pw_dir)
    forbidden = [repo_dir, record_dir, data_dir, "/tmp", "/private/tmp", "/var/tmp", os.environ.get("TMPDIR", ""), str(pw_dir / "tmp")]
    candidates = [
        (Path("/usr/local/share/firstmate/skills/eval-design/check_evidence.py"), True),
        (BIN.parent / "skills" / "eval-design" / "check_evidence.py", False),
        (BIN.parent / ".agents" / "skills" / "eval-design" / "check_evidence.py", False),
        (pw_dir / ".agents" / "skills" / "eval-design" / "check_evidence.py", False),
        (pw_dir / ".gemini" / "skills" / "eval-design" / "check_evidence.py", False),
    ]
    if os.environ.get("FM_TEST_SEAM") == "1":
        candidates.append((BIN.parent / "tests" / "fixtures" / "eval-design" / "check_evidence.py", False))
    for cand, req_uid0 in candidates:
        if not os.path.lexists(str(cand)):
            continue
        if _is_under_any(cand, [repo_dir, record_dir, data_dir]):
            return None, None, f"checker candidate {cand} resides inside worker-writable tree"
        try:
            real_cand = Path(os.path.realpath(str(cand)))
        except OSError as exc:
            return None, None, f"checker {cand} cannot be resolved: {exc}"
        if _is_under_any(real_cand, forbidden):
            return None, None, f"resolved checker {real_cand} sits inside forbidden writable directory"
        if cand.is_symlink():
            ok_p, err_p = _check_safe_owner_mode(cand.parent, require_uid0=req_uid0)
            if not ok_p:
                return None, None, f"checker symlink parent unsafe: {err_p}"
        ok_r, err_r = _check_safe_owner_mode(real_cand, require_uid0=req_uid0)
        if not ok_r:
            return None, None, f"checker permission check failed: {err_r}"
        try:
            raw, _ = read_regular_file(real_cand)
        except OSError as exc:
            return None, None, f"checker {real_cand} unreadable: {exc}"
        actual_sha = hashlib.sha256(raw).hexdigest()
        if expected_sha and actual_sha != expected_sha.lower():
            return None, None, f"check_evidence.py SHA-256 ({actual_sha}) does not match pinned {expected_sha.lower()}"
        return real_cand, actual_sha, None
    return None, None, "protected canonical check_evidence.py not found in system or pw_dir skill installation"


def _hash_calibration_dir(calib_dir):
    _load_extended_stdlib()
    ok_d, err_d = _is_symlink_free_dir(calib_dir, root_boundary=calib_dir.parent)
    if not ok_d:
        return None, err_d
    entries = []
    for cur_root, dirs, files in os.walk(str(calib_dir), followlinks=False):
        dirs.sort()
        files.sort()
        for dn in dirs:
            dp = Path(cur_root) / dn
            if dp.is_symlink():
                return None, f"symlink in calibration dir: {dp}"
        for fn in files:
            fp = Path(cur_root) / fn
            try:
                raw, _ = read_regular_file(fp)
            except OSError as exc:
                return None, f"unreadable calibration file {fp}: {exc}"
            rel = str(fp.relative_to(calib_dir)).replace("\\", "/")
            entries.append((rel, hashlib.sha256(raw).hexdigest()))
    if not entries:
        return None, f"calibration directory {calib_dir} is empty"
    manifest = json.dumps(sorted(entries), separators=(",", ":")).encode("utf-8")
    return hashlib.sha256(manifest).hexdigest(), None


def _load_eval_custody(custody_root, eval_id, repo_dir, record_dir, head):
    """Verify symlink-free config/eval-custody/<eval_id>, compute custody digests, and check anti-contamination."""
    _load_extended_stdlib()
    if not eval_id or not ID_RE.match(eval_id):
        return None, f"invalid eval_id {eval_id!r}"
    if custody_root is None:
        return None, "missing config/eval-custody directory"
    ok_root, err_root = _is_symlink_free_dir(custody_root, root_boundary=custody_root.parent)
    if not ok_root:
        return None, f"unsafe eval-custody root: {err_root}"
    cdir = custody_root / eval_id
    ok_cdir, err_cdir = _is_symlink_free_dir(cdir, root_boundary=custody_root)
    if not ok_cdir:
        return None, f"unsafe eval custody directory {cdir}: {err_cdir}"
    digests = {}
    raws = {}
    for key, fname in (("held_out_digest", "held-out-cases.jsonl"), ("answer_key_sha256", "answer-key.json"), ("rubric_sha256", "rubric.md")):
        fp = cdir / fname
        try:
            st = os.lstat(str(fp))
        except OSError as exc:
            return None, f"eval custody missing {fp}: {exc}"
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode) or st.st_nlink > 1:
            return None, f"eval custody file {fp} must be a single-link regular non-symlink file"
        raw, _ = read_regular_file(fp)
        digests[key] = hashlib.sha256(raw).hexdigest()
        raws[key] = raw
    calib_sha, calib_err = _hash_calibration_dir(cdir / "calibration")
    if calib_err:
        return None, calib_err
    digests["calibration_digest"] = calib_sha
    forbidden_hashes = {digests["held_out_digest"], digests["answer_key_sha256"], digests["rubric_sha256"]}

    tree, terr = _iter_repo_tree(repo_dir, head)
    if terr:
        return None, terr
    for norm_p, entry in tree.items():
        if "config/eval-custody" in norm_p or "eval-custody/" in norm_p:
            return None, f"anti-contamination refusal: custody path committed in repo at {norm_p}"
        blob, berr = _read_blob_from_entry(repo_dir, head, entry)
        if berr:
            return None, berr
        if hashlib.sha256(blob).hexdigest() in forbidden_hashes:
            return None, f"anti-contamination refusal: custody file contents committed at {norm_p}"
    for item in Path(record_dir).iterdir():
        if os.path.lexists(str(item)) and not item.is_dir():
            try:
                rbytes, _ = read_regular_file(item)
            except OSError:
                continue
            if hashlib.sha256(rbytes).hexdigest() in forbidden_hashes:
                return None, f"anti-contamination refusal: custody contents leaked into {item}"
    return {"dir": cdir, "digests": digests, "raws": raws}, None


def _load_pinned_checker_sha(config_dir, explicit_sha, seal):
    _load_extended_stdlib()
    pins = []
    if explicit_sha:
        if not SHA256_RE.match(explicit_sha.lower()):
            return None, "--eval-checker-sha256 must be 64-hex"
        pins.append(explicit_sha.lower())
    if config_dir is not None:
        pin_file = config_dir / "eval-checker.sha256"
        if os.path.lexists(str(pin_file)):
            try:
                pbytes, _ = read_regular_file(pin_file)
                tok = pbytes.decode("utf-8").split()[0].lower()
                if not SHA256_RE.match(tok):
                    return None, f"{pin_file} does not hold a valid 64-hex sha256"
                pins.append(tok)
            except (OSError, UnicodeError, IndexError) as exc:
                return None, f"config/eval-checker.sha256 unreadable: {exc}"
    if isinstance(seal, dict) and seal.get("eval_checker_sha256"):
        pins.append(str(seal["eval_checker_sha256"]).lower())
    if len(set(pins)) > 1:
        return None, f"conflicting eval_checker_sha256 pins: {sorted(set(pins))}"
    return (pins[0] if pins else None), None


def verify_eval_readiness(args, record_dir, repo_dir, head, ctx, readiness, seal_obj):
    """Verify Row 2 eval-design pre-code plan, held-out custody, anti-contamination, supervisor receipt, and protected check_evidence.py."""
    _load_extended_stdlib()
    reasons = []
    ep_path = Path(record_dir) / "eval-plan.json"
    ep_sha_path = Path(record_dir) / "eval-plan.sha256"
    try:
        ep_bytes, _ = read_regular_file(ep_path)
        ep_sha = hashlib.sha256(ep_bytes).hexdigest()
        eval_plan = strict_json_loads(ep_bytes.decode("utf-8"))
        if not isinstance(eval_plan, dict):
            raise ValueError("eval-plan.json must be a JSON object")
    except (OSError, UnicodeError, ValueError) as exc:
        return [f"eval-plan.json unavailable or invalid: {exc}"], None
    try:
        sh_bytes, _ = read_regular_file(ep_sha_path)
        rec_sha = sh_bytes.decode("utf-8").split()[0].lower()
        if rec_sha != ep_sha:
            reasons.append("eval-plan.sha256 does not match eval-plan.json bytes")
    except (OSError, UnicodeError, IndexError) as exc:
        reasons.append(f"eval-plan.sha256 unavailable: {exc}")
        rec_sha = ""
    if readiness.get("eval_plan_sha256") != ep_sha:
        reasons.append("readiness.json eval_plan_sha256 does not match eval-plan.json")

    pw_tmp = str(Path(pwd.getpwuid(os.getuid()).pw_dir) / "tmp")
    data_dir = record_dir.parent if record_dir.parent.name == "data" else None
    custody_dir_arg = getattr(args, "eval_custody_dir", "") or ""
    custody_root = Path(custody_dir_arg) if custody_dir_arg else (
        (ctx["config_dir"] / "eval-custody") if ctx["config_dir"] is not None else None
    )
    if custody_dir_arg and _is_under_any(custody_dir_arg, [repo_dir, record_dir, data_dir, "/tmp", "/private/tmp", "/var/tmp", os.environ.get("TMPDIR", ""), pw_tmp]):
        reasons.append("standalone --eval-custody-dir cannot reside inside worker-writable or temporary directories")
    pinned_checker_sha, pin_err = _load_pinned_checker_sha(
        ctx["config_dir"], getattr(args, "eval_checker_sha256", "") or "", seal_obj
    )
    if pin_err:
        reasons.append(pin_err)
    elif ctx["require_seal"] and not pinned_checker_sha:
        reasons.append("Row 2 strict verification requires config/eval-checker.sha256 pin")

    checker_path, checker_sha, chk_err = _resolve_protected_eval_checker(
        repo_dir, record_dir, data_dir=data_dir,
        expected_sha=pinned_checker_sha,
    )
    if chk_err:
        reasons.append(chk_err)

    custody_info, cust_err = _load_eval_custody(custody_root, eval_plan.get("eval_id"), repo_dir, record_dir, head)
    if cust_err:
        reasons.append(cust_err)
    else:
        dig = custody_info["digests"]
        for k in ("held_out_digest", "answer_key_sha256", "rubric_sha256", "calibration_digest"):
            if eval_plan.get(k) != dig[k]:
                reasons.append(f"eval-plan.json {k} does not match supervisor custody")
            if isinstance(seal_obj, dict) and seal_obj.get(k) != dig[k]:
                reasons.append(f"pre-code-seal {k} does not match supervisor custody")

    receipt_path = ctx["receipt_path"]
    if receipt_path is None or not os.path.lexists(str(receipt_path)):
        reasons.append("supervisor eval runner receipt (state/<id>.eval-runner-receipt.json) is missing")
        return reasons, ep_sha
    explicit_rec = bool(getattr(args, "trusted_eval_receipt", "") or "")
    live_data_dir = getattr(args, "live_data_dir", "") or ""
    if _is_forbidden_eval_receipt(
        receipt_path, ctx, repo_dir, record_dir, data_dir, pw_tmp, explicit_rec, live_data_dir=live_data_dir
    ):
        reasons.append(f"eval runner receipt {receipt_path} cannot sit inside worker-writable or temp paths")
        return reasons, ep_sha
    try:
        rec_bytes, _ = read_regular_file(receipt_path)
        receipt = strict_json_loads(rec_bytes.decode("utf-8"))
        if not isinstance(receipt, dict):
            raise ValueError("receipt must be a JSON object")
    except (OSError, UnicodeError, ValueError) as exc:
        reasons.append(f"eval runner receipt unavailable or invalid: {exc}")
        return reasons, ep_sha

    # Reject worker-forged data/<id>/runner-receipt.json mismatching supervisor receipt.
    local_rec = Path(record_dir) / "runner-receipt.json"
    if os.path.lexists(str(local_rec)):
        try:
            lr_bytes, _ = read_regular_file(local_rec)
            if hashlib.sha256(lr_bytes).hexdigest() != hashlib.sha256(rec_bytes).hexdigest():
                reasons.append("data/<id>/runner-receipt.json diverges from authoritative supervisor eval-runner-receipt.json")
        except OSError:
            reasons.append("data/<id>/runner-receipt.json is unreadable or a symlink")

    tree_proc = git_run(repo_dir, "rev-parse", "--verify", f"{head}^{{tree}}")
    head_tree = tree_proc.stdout.strip() if tree_proc.returncode == 0 else ""
    if receipt.get("exit_status") != 0:
        reasons.append(f"eval runner receipt recorded non-zero candidate exit_status {receipt.get('exit_status')!r}")
    if receipt.get("surface_tree_sha") != head_tree:
        reasons.append("eval runner receipt surface_tree_sha does not match target head tree")
    neg_ctrls = receipt.get("calibration_negative_controls")
    if not isinstance(neg_ctrls, dict) or neg_ctrls.get("ok") is not True:
        reasons.append("eval runner receipt failed calibration_negative_controls")
    expected_cfg = eval_plan.get("expected_config") or receipt.get("config")
    expected_run = getattr(args, "expect_eval_run", "") or readiness.get("eval_run_id")
    if not isinstance(expected_run, str) or not expected_run.strip():
        reasons.append("readiness.json missing eval_run_id (or --expect-eval-run)")
    elif receipt.get("run_id") != expected_run:
        reasons.append(f"eval runner receipt run_id ({receipt.get('run_id')!r}) does not match expected {expected_run!r}")
    if not isinstance(expected_cfg, str) or not expected_cfg.strip() or receipt.get("config") != expected_cfg:
        reasons.append("eval runner receipt config does not match expected_config")

    if not reasons and checker_path is not None and custody_info is not None:
        cmd = [
            sys.executable, str(checker_path), str(ep_path), str(receipt_path),
            "--expect-plan", ep_sha,
            "--expect-revision", head,
            "--expect-config", expected_cfg,
            "--expect-held-out", custody_info["digests"]["held_out_digest"],
            "--expect-run", expected_run,
        ]
        chk = subprocess.run(cmd, capture_output=True, text=True, check=False)
        if chk.returncode != 0:
            msg = (chk.stderr or chk.stdout).strip().replace("\n", "; ")
            reasons.append(f"check_evidence.py blocked Row 2 readiness: {msg[:300]}")
    return reasons, ep_sha


def verify_hook_surface(plan_obj, readiness):
    """Enforce pre-code Row 3 hook_surface metadata and failure-mode criteria trace in case-plan.json."""
    if not isinstance(plan_obj, dict):
        return ["case-plan.json unavailable for hook_surface check"]
    hs = plan_obj.get("hook_surface")
    if not isinstance(hs, dict):
        return ["Row 3 hook-design requires case-plan.json hook_surface object"]
    reasons = []
    for k in ("harness", "event", "registration", "role", "timeout_disposition"):
        val = hs.get(k)
        if not isinstance(val, str) or not val.strip():
            reasons.append(f"case-plan.json hook_surface.{k} must be a non-empty string")
    fmc = hs.get("failure_mode_cases")
    nar = hs.get("not_applicable_reasons") if isinstance(hs.get("not_applicable_reasons"), dict) else {}
    if not isinstance(fmc, dict):
        reasons.append("case-plan.json hook_surface.failure_mode_cases must be an object")
        return reasons
    declared_cases = {
        c.get("id") for c in (plan_obj.get("required_cases") or []) if isinstance(c, dict) and isinstance(c.get("id"), str)
    }
    passing_rows = {
        t.get("plan_row")
        for t in (readiness.get("criteria_trace") or [])
        if isinstance(t, dict) and t.get("result") == "pass" and isinstance(t.get("plan_row"), str)
    }
    for cat in HOOK_MODES_REQ:
        na_msg = nar.get(cat)
        if isinstance(na_msg, str) and na_msg.strip():
            continue
        ref = fmc.get(cat)
        ids = [ref] if isinstance(ref, str) else (ref if isinstance(ref, list) else [])
        ids = [x for x in ids if isinstance(x, str) and x.strip()]
        if not ids:
            reasons.append(f"hook_surface.failure_mode_cases missing case or not_applicable_reasons for {cat!r}")
            continue
        for cid in ids:
            if cid not in declared_cases:
                reasons.append(f"hook_surface.failure_mode_cases[{cat}] references undeclared required_case {cid!r}")
            elif cid not in passing_rows:
                reasons.append(f"hook_surface.failure_mode_cases[{cat}] case {cid!r} lacks passing criteria_trace")
    return reasons


def check_criteria_trace(plan_obj, readiness):
    """Reconcile criteria_trace against all contract_criteria IDs and required_cases IDs in case-plan.json."""
    reasons = []
    if not isinstance(plan_obj, dict):
        return ["case-plan.json invalid; cannot reconcile criteria_trace"]
    for key in ("callers", "routes", "states"):
        items = plan_obj.get(key)
        if not isinstance(items, list) or not items or not all(
            (isinstance(it, str) and it.strip()) or (isinstance(it, dict) and any(isinstance(v, str) and v.strip() for v in it.values()))
            for it in items
        ):
            reasons.append(f"case-plan.json {key} must be a non-empty list of non-empty entries")
    raw_criteria = plan_obj.get("contract_criteria")
    raw_cases = plan_obj.get("required_cases")
    if not isinstance(raw_criteria, list) or not raw_criteria:
        reasons.append("case-plan.json contract_criteria must be a non-empty list")
        raw_criteria = []
    if not isinstance(raw_cases, list) or not raw_cases:
        reasons.append("case-plan.json required_cases must be a non-empty list")
        raw_cases = []
    declared_criteria, seen_c = [], set()
    for idx, item in enumerate(raw_criteria):
        cid = item.get("id") if isinstance(item, dict) else None
        if not isinstance(cid, str) or not ID_RE.match(cid):
            reasons.append(f"case-plan.json contract_criteria[{idx}] has invalid id {cid!r}")
            continue
        if cid in seen_c:
            reasons.append(f"case-plan.json contract_criteria contains duplicate id {cid!r}")
            continue
        seen_c.add(cid)
        declared_criteria.append(cid)
    declared_cases, seen_r = [], set()
    for idx, item in enumerate(raw_cases):
        rid = item.get("id") if isinstance(item, dict) else None
        if not isinstance(rid, str) or not ID_RE.match(rid):
            reasons.append(f"case-plan.json required_cases[{idx}] has invalid id {rid!r}")
            continue
        if rid in seen_r:
            reasons.append(f"case-plan.json required_cases contains duplicate id {rid!r}")
            continue
        seen_r.add(rid)
        declared_cases.append(rid)

    trace = readiness.get("criteria_trace")
    if not isinstance(trace, list) or not trace:
        reasons.append("readiness.json criteria_trace must be a non-empty list")
        return reasons
    seen_pairs, covered_criteria, covered_cases = set(), set(), set()
    case_set = set(declared_cases)
    for idx, item in enumerate(trace):
        if not isinstance(item, dict):
            reasons.append(f"criteria_trace[{idx}] must be an object")
            continue
        cid, prow, cmd, obs, res = item.get("id"), item.get("plan_row"), item.get("test_command"), item.get("observed"), item.get("result")
        for fname, fval in (("id", cid), ("plan_row", prow), ("test_command", cmd), ("observed", obs)):
            if not isinstance(fval, str) or not fval.strip():
                reasons.append(f"criteria_trace[{idx}].{fname} must be a non-empty string")
        if res != "pass":
            reasons.append(f"criteria_trace[{idx}] ({cid}/{prow}) result is {res!r}, must be 'pass'")
            continue
        if isinstance(cid, str) and isinstance(prow, str):
            pair = (cid, prow)
            if pair in seen_pairs:
                reasons.append(f"criteria_trace contains duplicate (id, plan_row) pair {pair}")
            seen_pairs.add(pair)
            if case_set and prow not in case_set:
                reasons.append(f"criteria_trace[{idx}] references undeclared plan_row {prow!r}")
            else:
                covered_cases.add(prow)
            covered_criteria.add(cid)
    missing_criteria = [c for c in declared_criteria if c not in covered_criteria]
    if missing_criteria:
        reasons.append(f"criteria_trace omits declared contract criteria: {', '.join(missing_criteria)}")
    missing_cases = [r for r in declared_cases if r not in covered_cases]
    if missing_cases:
        reasons.append(f"criteria_trace omits declared required case rows: {', '.join(missing_cases)}")
    return reasons


def blob_contains_symbol(path_str, content, symbol):
    _load_extended_stdlib()
    if path_str.endswith(".py"):
        try:
            tree = ast.parse(content)
        except SyntaxError:
            return False
        return any(isinstance(n, (ast.FunctionDef, ast.AsyncFunctionDef, ast.ClassDef)) and n.name == symbol for n in ast.walk(tree))
    return re.search(rf"(?<![A-Za-z0-9_]){re.escape(symbol)}(?![A-Za-z0-9_])", content) is not None


def check_decision_faults(plan_obj, readiness, repo_dir, merge_base, head):
    reasons = []
    if not isinstance(plan_obj, dict):
        return ["case-plan.json invalid; cannot reconcile decision_point_faults"]
    raw_dps = plan_obj.get("decision_points")
    if not isinstance(raw_dps, list) or not raw_dps:
        reasons.append("case-plan.json decision_points must be a non-empty list")
        raw_dps = []
    declared = {}
    for idx, item in enumerate(raw_dps):
        if not isinstance(item, dict):
            reasons.append(f"case-plan.json decision_points[{idx}] must be an object")
            continue
        did, loc = item.get("id"), item.get("location")
        if not isinstance(did, str) or not ID_RE.match(did):
            reasons.append(f"case-plan.json decision_points[{idx}] has invalid id {did!r}")
            continue
        if did in declared:
            reasons.append(f"case-plan.json declares duplicate decision id {did!r}")
            continue
        if not isinstance(loc, str) or not LOCATION_RE.match(loc):
            reasons.append(f"case-plan.json decision {did!r} location {loc!r} must use '<repo-relative-path>::<symbol>'")
            continue
        declared[did] = loc
    faults = readiness.get("decision_point_faults")
    if not isinstance(faults, list) or not faults:
        reasons.append("readiness.json decision_point_faults must be a non-empty list")
        return reasons
    diff = git_run_bytes(repo_dir, "diff", "--name-only", "-z", "--no-renames", "--diff-filter=AM", merge_base, head)
    if diff.returncode != 0:
        return ["cannot compute changed files in merge_base..head"]
    changed_files = {p.decode("utf-8", errors="surrogateescape") for p in diff.stdout.split(b"\x00") if p}
    blob_cache = {}
    covered = set()
    for idx, item in enumerate(faults):
        if not isinstance(item, dict):
            reasons.append(f"decision_point_faults[{idx}] must be an object")
            continue
        did, loc, branch, fkind = item.get("decision_id"), item.get("location"), item.get("branch"), item.get("fault_kind")
        tcmd, obs, res, ccmd, cobs = item.get("test_command"), item.get("observed"), item.get("result"), item.get("control_command"), item.get("control_observed")
        entry_ok = True
        for fname, fval in (("decision_id", did), ("location", loc), ("branch", branch), ("test_command", tcmd), ("observed", obs), ("control_command", ccmd), ("control_observed", cobs)):
            if not isinstance(fval, str) or not fval.strip():
                reasons.append(f"decision_point_faults[{idx}].{fname} must be a non-empty string")
                entry_ok = False
        if not isinstance(fkind, str) or fkind not in VALID_FAULT_KINDS:
            reasons.append(f"decision_point_faults[{idx}].fault_kind ({fkind!r}) must be one of {sorted(VALID_FAULT_KINDS)}")
            entry_ok = False
        if res != "pass":
            reasons.append(f"decision_point_faults[{idx}] ({did}) result is {res!r}, must be 'pass'")
            continue
        if not isinstance(did, str) or did not in declared:
            reasons.append(f"decision_point_faults[{idx}] references undeclared decision_id {did!r}")
            continue
        if loc != declared[did]:
            reasons.append(f"decision_point_faults[{idx}] location {loc!r} does not match declared {declared[did]!r} for {did!r}")
            continue
        m = LOCATION_RE.match(loc)
        rel_path, symbol = m.group(1), m.group(2)
        if rel_path not in changed_files:
            reasons.append(f"decision {did!r} path {rel_path!r} is not added or modified in {merge_base[:12]}..{head[:12]}")
            continue
        if rel_path not in blob_cache:
            found, blob_b, berr = _read_git_path_strict(repo_dir, head, rel_path)
            blob_cache[rel_path] = None if (not found or berr) else blob_b.decode("utf-8", errors="replace")
        blob = blob_cache[rel_path]
        if blob is None:
            reasons.append(f"decision {did!r} path {rel_path!r} unreadable or missing in {head[:12]}")
            continue
        if not blob_contains_symbol(rel_path, blob, symbol):
            reasons.append(f"decision {did!r} symbol {symbol!r} not found in {head[:12]}:{rel_path}")
            continue
        if entry_ok:
            covered.add(did)
    missing = [d for d in declared if d not in covered]
    if missing:
        reasons.append(f"decision_point_faults omits declared decision points: {', '.join(missing)}")
    return reasons


def _load_ledger_rows_for_pr(state_dir, pr_url):
    ledger_path = Path(state_dir) / "review-records.jsonl"
    if not os.path.lexists(str(ledger_path)):
        return [], None
    try:
        raw, _ = read_regular_file(ledger_path)
        text = raw.decode("utf-8")
    except (OSError, UnicodeError) as exc:
        return None, f"review-records.jsonl unreadable: {exc}"
    canon = pr_url.rstrip("/")
    rows = []
    for ln in text.splitlines():
        if not ln.strip():
            continue
        try:
            obj = strict_json_loads(ln)
        except ValueError as exc:
            return None, f"review-records.jsonl malformed row: {exc}"
        if not isinstance(obj, dict):
            return None, "review-records.jsonl non-object row"
        if str(obj.get("pr", "")).rstrip("/") == canon:
            rows.append(obj)
    return rows, None


def _gh_pr_view_live(pr_url):
    _load_extended_stdlib()
    gh_bin = os.environ.get("FM_PR_GH_BIN") or "gh"
    proc = subprocess.run(
        [gh_bin, "pr", "view", pr_url, "--json", "state,isDraft,mergeStateStatus,headRefOid,baseRefOid"],
        capture_output=True, text=True, check=False,
    )
    if proc.returncode != 0:
        return None, f"gh pr view failed for {pr_url}: {(proc.stderr or proc.stdout).strip()[:160]}"
    try:
        view = strict_json_loads(proc.stdout)
    except ValueError as exc:
        return None, f"gh pr view returned invalid JSON: {exc}"
    if not isinstance(view, dict) or not COMMIT_SHA_RE.match(str(view.get("headRefOid", ""))):
        return None, "gh pr view missing valid headRefOid"
    return view, None


def _load_committed_revoked_pending(rv_dir, sha):
    committed_pairs = set()
    committed_p = rv_dir / f"{sha}.committed.json"
    if os.path.lexists(str(committed_p)):
        try:
            cb, _ = read_regular_file(committed_p)
            cobj = strict_json_loads(cb.decode("utf-8"))
            entries = cobj.get("entries") if isinstance(cobj, dict) else (cobj if isinstance(cobj, list) else None)
            if not isinstance(entries, list):
                return None, None, None, f"{committed_p} invalid committed entries list"
            for item in entries:
                if not isinstance(item, dict) or not SHA256_RE.match(str(item.get("report_sha256", ""))) or not SHA256_RE.match(str(item.get("snapshot_sha256", ""))):
                    return None, None, None, f"{committed_p} malformed entry"
                committed_pairs.add((item["report_sha256"], item["snapshot_sha256"]))
        except (OSError, UnicodeError, ValueError) as exc:
            return None, None, None, f"{committed_p} unreadable or corrupt: {exc}"
    revoked_shas = set()
    revoked_p = rv_dir / f"{sha}.revoked.json"
    if os.path.lexists(str(revoked_p)):
        try:
            rb, _ = read_regular_file(revoked_p)
            robj = strict_json_loads(rb.decode("utf-8"))
            entries = robj.get("entries") if isinstance(robj, dict) else (robj if isinstance(robj, list) else None)
            if not isinstance(entries, list):
                return None, None, None, f"{revoked_p} invalid revoked entries list"
            for item in entries:
                if isinstance(item, dict) and isinstance(item.get("report_sha256"), str):
                    revoked_shas.add(item["report_sha256"])
        except (OSError, UnicodeError, ValueError) as exc:
            return None, None, None, f"{revoked_p} unreadable or corrupt: {exc}"
    pending_shas = set()
    pending_uncommitted = False
    for pfile in sorted(rv_dir.glob(f"{sha}.pending.*.json")):
        pending_uncommitted = True
        try:
            pb, _ = read_regular_file(pfile)
            pobj = strict_json_loads(pb.decode("utf-8"))
            if isinstance(pobj, dict) and isinstance(pobj.get("report_sha256"), str):
                pending_shas.add(pobj["report_sha256"])
        except (OSError, UnicodeError, ValueError) as exc:
            return None, None, None, f"{pfile} unreadable or corrupt: {exc}"
    return committed_pairs, revoked_shas, (pending_shas, pending_uncommitted), None


def _resolve_head_tree_sha(repo_dir, head):
    """Resolve commit head's tree SHA under clean Git env, returning (sha, error)."""
    tree_proc = git_run(repo_dir, "rev-parse", "--verify", f"{head}^{{tree}}")
    head_tree = tree_proc.stdout.strip()
    if tree_proc.returncode != 0 or not COMMIT_SHA_RE.match(head_tree):
        return "", "cannot resolve surface_tree_sha at head"
    return head_tree, None


def verify_readiness_snapshot(
    ctx,
    repo_dir,
    record_dir,
    base_arg,
    merge_base,
    head,
    active_rows,
    meta_vals,
    freeze_path=None,
    args=None,
    built_result=None,
):
    """Freeze immutable <head>.json snapshot or verify snapshot, live gh pr view base, and all contributing read_head PASS rows."""
    if freeze_path:
        head_tree, tree_err = _resolve_head_tree_sha(repo_dir, head)
        if tree_err:
            return [tree_err]
        snap_nonce = (getattr(args, "snapshot_nonce", "") or "") or secrets.token_hex(16)
        pr_url = (getattr(args, "pr_url", "") or (meta_vals or {}).get("pr", "")).strip()
        base_tip = (getattr(args, "base_tip", "") or base_arg).strip()
        pack_real = os.path.realpath(str(record_dir))
        pack_digests = {}
        for item in sorted(Path(pack_real).iterdir()):
            if os.path.lexists(str(item)):
                if item.is_symlink() or not item.is_file():
                    return [f"frozen pack contains invalid entry {item}"]
                b, _ = read_regular_file(item)
                pack_digests[item.name] = hashlib.sha256(b).hexdigest()
        live_dir = (getattr(args, "live_data_dir", "") or "").strip()
        live_digests = {}
        if live_dir:
            for k in sorted((built_result or {}).get("input_digests", {}).keys()):
                if k == "config":
                    continue
                fname = {
                    "case_plan": "case-plan.json",
                    "case_plan_md": "case-plan.md",
                    "case_plan_sha": "case-plan.sha256",
                    "eval_plan": "eval-plan.json",
                    "eval_plan_sha": "eval-plan.sha256",
                    "design": "design.md",
                    "pre_code_check": "pre-code-check.md",
                    "readiness": "readiness.json",
                }.get(k)
                if fname:
                    _, _, _, _, dmark = snapshot_input(Path(live_dir) / fname, include_mtime=k in ("case_plan_sha", "pre_code_check"))
                    live_digests[k] = dmark
        snap_doc = {
            "schema": "fm-readiness-snapshot.v1",
            "task_id": ctx["task_id"],
            "pr_url": pr_url,
            "snapshot_nonce": snap_nonce,
            "base_tip_sha": base_tip,
            "base_sha": merge_base,
            "head_sha": head,
            "surface_tree_sha": head_tree,
            "pack_dir": pack_real,
            "pack_digests": pack_digests,
            "live_data_dir": live_dir,
            "input_digests": dict((built_result or {}).get("input_digests") or {}),
            "live_input_digests": live_digests,
            "active_rows": sorted(active_rows),
        }
        snap_bytes = (json.dumps(snap_doc, sort_keys=True, indent=2) + "\n").encode("utf-8")
        _atomic_write_readonly(freeze_path, snap_bytes, mode=0o444)
        built_result["snapshot_sha256"] = hashlib.sha256(snap_bytes).hexdigest()
        built_result["snapshot_nonce"] = snap_nonce
        return []

    state_dir = ctx["state_dir"]
    task_id = ctx["task_id"]
    if state_dir is None or not task_id:
        return []
    rv_dir = state_dir / f"{task_id}.readiness-verified"
    rv_exists = os.path.lexists(str(rv_dir))
    if not rv_exists and not bool(active_rows):
        return []
    head_tree, tree_err = _resolve_head_tree_sha(repo_dir, head)
    if tree_err:
        return [tree_err]
    pr_meta = ((meta_vals or {}).get("pr") or "").strip()
    pr_is_gh = bool(PR_URL_RE.match(pr_meta))
    all_rows, lerr = _load_ledger_rows_for_pr(state_dir, pr_meta) if pr_is_gh else ([], None)
    if lerr:
        return [lerr]
    read_head = head
    if any(r.get("kind") == "review" and r.get("head") == head and not r.get("repair_lane") for r in all_rows):
        read_head = head
    else:
        prev = next((r for r in reversed(all_rows) if r.get("kind") == "review" and not r.get("repair_lane")), None)
        if prev and isinstance(prev.get("head"), str) and prev["head"] != head:
            prev_head = prev["head"]
            if git_run(repo_dir, "cat-file", "-e", f"{prev_head}^{{commit}}").returncode == 0:
                mt = git_run(repo_dir, "merge-tree", "--write-tree", "--no-messages", merge_base, prev_head)
                if mt.returncode == 0 and mt.stdout.strip() == head_tree:
                    read_head = prev_head
    pass_rows = [
        r for r in all_rows
        if r.get("kind") == "review" and r.get("head") == read_head and r.get("verdict") == "PASS" and not r.get("repair_lane")
    ]
    if not rv_exists and not (bool(active_rows) and pr_is_gh and bool(pass_rows)):
        return []

    ok_rv, err_rv = _is_symlink_free_dir(rv_dir, root_boundary=state_dir)
    if not ok_rv:
        return [f"readiness-verified custody error: {err_rv}"]
    snap_path = rv_dir / f"{head}.json"
    if not os.path.lexists(str(snap_path)):
        return [f"missing frozen readiness snapshot {snap_path}"]
    try:
        snap_bytes, _ = read_regular_file(snap_path)
        snap = strict_json_loads(snap_bytes.decode("utf-8"))
        if not isinstance(snap, dict) or snap.get("schema") != "fm-readiness-snapshot.v1":
            raise ValueError("invalid snapshot schema")
    except (OSError, UnicodeError, ValueError) as exc:
        return [f"readiness snapshot {snap_path} unreadable or invalid: {exc}"]
    snap_sha = hashlib.sha256(snap_bytes).hexdigest()
    if snap.get("head_sha") != head or snap.get("base_sha") != merge_base or snap.get("surface_tree_sha") != head_tree:
        return ["readiness snapshot head_sha, base_sha, or surface_tree_sha does not match current target"]

    pr_url = str(snap.get("pr_url") or pr_meta or "").strip()
    if not PR_URL_RE.match(pr_url):
        return ["readiness snapshot missing valid GitHub pr_url"]
    view, verr = _gh_pr_view_live(pr_url)
    if verr:
        return [verr]
    live_head = str(view.get("headRefOid", ""))
    live_base = str(view.get("baseRefOid", ""))
    if live_head != head:
        return [f"live PR head {live_head} moved away from snapshot head {head}"]
    if live_base != snap.get("base_tip_sha") or (COMMIT_SHA_RE.match(base_arg) and live_base != base_arg):
        return [f"live PR base {live_base} moved after snapshot capture (expected {snap.get('base_tip_sha')})"]

    pack_dir = Path(str(snap.get("pack_dir") or ""))
    expected_pack = os.path.realpath(str(rv_dir / f"{head}.pack"))
    if os.path.realpath(str(pack_dir)) != expected_pack or not _is_symlink_free_dir(pack_dir, root_boundary=rv_dir)[0]:
        return [f"snapshot pack_dir {pack_dir} is missing or outside {expected_pack}"]
    for fname, exp_dig in (snap.get("pack_digests") or {}).items():
        fp = pack_dir / fname
        try:
            fb, _ = read_regular_file(fp)
        except OSError as exc:
            return [f"snapshot pack file {fp} missing or unreadable: {exc}"]
        if hashlib.sha256(fb).hexdigest() != exp_dig:
            return [f"snapshot pack file {fp} digest changed"]

    live_root = Path(str(snap.get("live_data_dir") or "")) if snap.get("live_data_dir") else (
        record_dir if record_dir.parent.name == "data" else None
    )
    if live_root and os.path.lexists(str(live_root)):
        if os.path.islink(str(live_root)):
            return [f"live task data directory {live_root} cannot be a symlink"]
        file_map = {
            "case_plan": "case-plan.json",
            "case_plan_md": "case-plan.md",
            "case_plan_sha": "case-plan.sha256",
            "eval_plan": "eval-plan.json",
            "eval_plan_sha": "eval-plan.sha256",
            "design": "design.md",
            "pre_code_check": "pre-code-check.md",
            "readiness": "readiness.json",
        }
        for key, exp_val in (snap.get("input_digests") or {}).items():
            if key == "closure_receipt":
                try:
                    review_bytes, _ = read_regular_file(live_root / "pre-code-check.md")
                    receipt_path, _ = design_closure_receipt_path(review_bytes)
                    _, _, _, _, live_val = snapshot_input(receipt_path, False)
                except OSError as exc:
                    return [f"live design closure receipt changed after readiness snapshot was frozen ({exc})"]
                if live_val != exp_val:
                    return ["live design closure receipt changed after readiness snapshot was frozen"]
                continue
            if key not in file_map:
                continue
            _, _, _, _, live_val = snapshot_input(live_root / file_map[key], include_mtime=key in ("case_plan_sha", "pre_code_check"))
            if live_val != exp_val:
                return [f"live data input {file_map[key]} changed after readiness snapshot was frozen"]

    read_snap_path = rv_dir / f"{read_head}.json"
    if not os.path.lexists(str(read_snap_path)):
        return [f"missing readiness snapshot {read_snap_path} for reviewed head {read_head}"]
    try:
        rs_bytes, _ = read_regular_file(read_snap_path)
        read_snap = strict_json_loads(rs_bytes.decode("utf-8"))
        read_snap_sha = hashlib.sha256(rs_bytes).hexdigest()
    except (OSError, UnicodeError, ValueError) as exc:
        return [f"reviewed head snapshot {read_snap_path} unreadable: {exc}"]

    committed_pairs, revoked_shas, pending_info, st_err = _load_committed_revoked_pending(rv_dir, read_head)
    if st_err:
        return [st_err]
    pending_shas, pending_uncommitted = pending_info
    if pending_uncommitted and not pass_rows:
        return [f"pending uncommitted review transaction present for {read_head}"]

    if not pass_rows:
        return []

    expected_rep_dir = os.path.realpath(str(rv_dir / read_head))
    reasons = []
    for row in pass_rows:
        rep_str = str(row.get("report") or "")
        row_rep_sha = str(row.get("report_sha256") or "")
        if not rep_str or not SHA256_RE.match(row_rep_sha):
            reasons.append(f"PASS row at {read_head[:12]} missing report path or digest")
            continue
        rep_p = Path(rep_str)
        if rep_p.is_symlink() or os.path.realpath(str(rep_p.parent)) != expected_rep_dir:
            reasons.append(f"PASS report {rep_str} sits outside kernel-denied {expected_rep_dir}")
            continue
        try:
            rep_bytes, _ = read_regular_file(rep_p)
        except OSError as exc:
            reasons.append(f"PASS report {rep_str} unreadable: {exc}")
            continue
        actual_rep_sha = hashlib.sha256(rep_bytes).hexdigest()
        if actual_rep_sha != row_rep_sha:
            reasons.append(f"PASS report {rep_str} digest mismatch against review-records.jsonl")
            continue
        if actual_rep_sha in pending_shas:
            reasons.append(f"PASS report {rep_p.name} is still uncommitted in pending transaction")
            continue
        if actual_rep_sha in revoked_shas:
            reasons.append(f"PASS report {rep_p.name} was revoked due to snapshot drift")
            continue
        if (actual_rep_sha, read_snap_sha) not in committed_pairs:
            reasons.append(f"PASS report {rep_p.name} is missing post-record authorization in {read_head}.committed.json")
            continue
        emb = re.search(r"<!--\s*verified-snapshot:\s*([0-9a-f]{64})\s+nonce=([A-Za-z0-9._-]+)\s*-->", rep_bytes.decode("utf-8", errors="replace"))
        if not emb or emb.group(1) != read_snap_sha or emb.group(2) != str(read_snap.get("snapshot_nonce", "")):
            reasons.append(f"PASS report {rep_p.name} lacks matching verified-snapshot attestation")
            continue
        if read_head == head and read_snap_sha != snap_sha:
            reasons.append(f"PASS report {rep_p.name} snapshot digest does not match live head snapshot")
    return reasons


def run_check(args):
    _load_extended_stdlib()
    record_dir = Path(args.record_dir)
    repo_dir = Path(args.repo_dir)
    base = args.base
    head = args.head
    config_path = Path(args.config_file) if getattr(args, "config_file", "") else DEFAULT_GUARD_DESIGN_SKILL
    explicit_config = bool(getattr(args, "config_file", ""))
    design_path = record_dir / "design.md"
    plan_path = record_dir / "case-plan.json"
    sha_path = record_dir / "case-plan.sha256"
    eval_plan_path = record_dir / "eval-plan.json"
    eval_sha_path = record_dir / "eval-plan.sha256"
    pre_check_path = record_dir / "pre-code-check.md"
    readiness_path = record_dir / "readiness.json"

    input_paths = {
        "case_plan": (plan_path, False),
        "case_plan_md": (record_dir / "case-plan.md", False),
        "case_plan_sha": (sha_path, True),
        "eval_plan": (eval_plan_path, False),
        "eval_plan_sha": (eval_sha_path, False),
        "design": (design_path, False),
        "pre_code_check": (pre_check_path, True),
        "readiness": (readiness_path, False),
        "config": (config_path, False),
    }
    snaps = {}
    start_digests = {}

    def get_snap(name):
        if name not in snaps:
            p, inc_mtime = input_paths[name]
            snap = snapshot_input(p, inc_mtime)
            snaps[name] = snap
            start_digests[name] = snap[4]
        return snaps[name]

    def build_result(ok, in_scope, reasons, plan_sha="", readiness_sha="", watch_keys=None, active_rows=()):
        final_ok = ok
        final_reasons = list(reasons)
        keys_to_watch = list(watch_keys) if watch_keys is not None else list(start_digests.keys())
        if final_ok:
            changed = [
                name for name in keys_to_watch
                if snapshot_input(input_paths[name][0], input_paths[name][1])[4] != start_digests[name]
            ]
            if changed:
                final_ok = False
                final_reasons.append(f"guard readiness input changed during validation: {', '.join(sorted(changed))}")
        watched_digests = {name: start_digests[name] for name in keys_to_watch if name in start_digests}
        vec = dict(watched_digests)
        vec["in_scope"] = in_scope
        vec["scope"] = (getattr(args, "scope", "") or "").strip().lower()
        inputs_sha = hashlib.sha256(json.dumps(vec, sort_keys=True, separators=(",", ":")).encode("ascii")).hexdigest()
        return {
            "schema": "fm-guard-readiness-result.v1",
            "ok": final_ok,
            "in_scope": in_scope,
            "active_rows": sorted(active_rows),
            "reasons": final_reasons,
            "plan_sha256": plan_sha,
            "readiness_sha256": readiness_sha,
            "inputs_sha256": inputs_sha,
            "input_digests": watched_digests,
            "config_path": str(config_path),
        }

    ctx = _resolve_state_context(args)
    if ctx.get("error"):
        return build_result(False, True, [ctx["error"]], watch_keys=())
    if getattr(args, "require_scope", False) and not getattr(args, "meta_file", ""):
        meta_vals, meta_err = {}, None
    else:
        meta_vals, meta_err = _read_meta_scopes_strict(ctx["meta_path"])
        if meta_err:
            return build_result(False, True, [meta_err], watch_keys=())

    for label, ref in (("base", base), ("head", head)):
        if git_run(repo_dir, "cat-file", "-e", f"{ref}^{{commit}}").returncode != 0:
            return build_result(False, True, [f"{label} commit {ref} is not reachable in {repo_dir}"], watch_keys=())
    mb_res = git_run(repo_dir, "merge-base", base, head)
    if mb_res.returncode != 0 or not COMMIT_SHA_RE.match(mb_res.stdout.strip()):
        return build_result(False, True, [f"cannot compute merge-base of {base} and {head} in {repo_dir}"], watch_keys=())
    merge_base = mb_res.stdout.strip()

    ok_res, in_scope, active_rows, _, row_reasons = resolve_active_rows(
        args, record_dir, repo_dir, merge_base, head, get_snap, meta_vals=meta_vals
    )
    ok_watch = ("readiness",) if "readiness" in start_digests else ()
    if not ok_res:
        return build_result(False, True, row_reasons, watch_keys=ok_watch)
    if not in_scope:
        if not getattr(args, "freeze_snapshot", ""):
            snap_reasons = verify_readiness_snapshot(
                ctx, repo_dir, record_dir, base, merge_base, head, active_rows, meta_vals
            )
            if snap_reasons:
                return build_result(False, True, snap_reasons, watch_keys=ok_watch)
        return build_result(True, False, [], watch_keys=ok_watch, active_rows=active_rows)

    readiness_snap = get_snap("readiness")
    plan_snap = get_snap("case_plan")
    get_snap("case_plan_md")
    sha_snap = get_snap("case_plan_sha")
    design_snap = get_snap("design")
    pre_check_snap = get_snap("pre_code_check")
    closure_snap = None
    if pre_check_snap[0] and pre_check_snap[3] is None and pre_check_snap[1] is not None:
        if re.search(rb"(?im)^Round:\s*3\s*/\s*3\s*\r?$", pre_check_snap[1]):
            try:
                closure_receipt_path, _ = design_closure_receipt_path(pre_check_snap[1])
            except OSError:
                closure_receipt_path = None
            if closure_receipt_path is not None:
                input_paths["closure_receipt"] = (closure_receipt_path, False)
                closure_snap = get_snap("closure_receipt")
    config_snap = get_snap("config")
    if "eval" in active_rows:
        get_snap("eval_plan")
        get_snap("eval_plan_sha")

    log_res = git_run(repo_dir, "log", "--format=%at %ct", f"{merge_base}..{head}")
    if log_res.returncode != 0:
        return build_result(False, True, [f"cannot read commit log for {merge_base}..{head}"], active_rows=active_rows)
    commit_times = []
    for line in log_res.stdout.splitlines():
        parts = line.strip().split()
        if len(parts) == 2 and parts[0].isdigit() and parts[1].isdigit():
            commit_times.append((int(parts[0]), int(parts[1])))
    if not commit_times:
        return build_result(False, True, [f"commit range {merge_base}..{head} is empty"], active_rows=active_rows)

    reasons = []
    try:
        r_exists, readiness_bytes, _, r_exc, _ = readiness_snap
        if not r_exists:
            raise FileNotFoundError(str(readiness_path))
        if r_exc is not None or readiness_bytes is None:
            raise r_exc or OSError("unreadable")
        readiness_sha = hashlib.sha256(readiness_bytes).hexdigest()
        readiness = strict_json_loads(readiness_bytes.decode("utf-8"))
        if not isinstance(readiness, dict):
            raise ValueError("top-level JSON must be an object")
    except (OSError, UnicodeError, ValueError) as exc:
        return build_result(False, True, [f"readiness.json unavailable or invalid: {exc}"], active_rows=active_rows)

    if readiness.get("schema") != "fm-guard-readiness.v1":
        reasons.append(f"readiness.json schema must be 'fm-guard-readiness.v1', got {readiness.get('schema')!r}")
    if readiness.get("tier") != "strict":
        reasons.append(f"readiness.json tier must be 'strict', got {readiness.get('tier')!r}")
    harm = readiness.get("harm_record")
    if not isinstance(harm, str) or not harm.strip():
        reasons.append("readiness.json harm_record must be a non-empty string")
    probe = readiness.get("pre_code_probe")
    if (
        not isinstance(probe, dict)
        or not isinstance(probe.get("command"), str)
        or not probe["command"].strip()
        or not isinstance(probe.get("observed"), str)
        or not probe["observed"].strip()
    ):
        reasons.append("readiness.json pre_code_probe must include non-empty command and observed")

    plan_reasons, plan_obj, plan_sha, sha_mtime = verify_plan_hash(record_dir, readiness, plan_snap=plan_snap, sha_snap=sha_snap)
    reasons.extend(plan_reasons)
    reasons.extend(verify_config_hash(readiness, config_path, explicit_config, config_snap=config_snap))
    reasons.extend(verify_head_binding(readiness, head))
    reasons.extend(verify_base_binding(readiness, merge_base))

    seal_obj = None
    if ctx["seal_path"] is not None and os.path.lexists(str(ctx["seal_path"])):
        try:
            sb, _ = read_regular_file(ctx["seal_path"])
            seal_obj = strict_json_loads(sb.decode("utf-8"))
        except (OSError, UnicodeError, ValueError):
            seal_obj = None

    eval_sha = None
    if "eval" in active_rows:
        eval_reasons, eval_sha = verify_eval_readiness(args, record_dir, repo_dir, head, ctx, readiness, seal_obj)
        reasons.extend(eval_reasons)

    if "hook" in active_rows:
        reasons.extend(verify_hook_surface(plan_obj, readiness))

    check_reasons, reviewer_models, check_mtime = parse_pre_code_headers(
        pre_check_path, plan_sha, design_path, check_snap=pre_check_snap, design_snap=design_snap,
        expected_eval_sha=eval_sha, record_dir=record_dir, repo_dir=repo_dir, closure_snap=closure_snap,
    )
    reasons.extend(check_reasons)

    design_bytes = design_snap[1] if design_snap[0] and design_snap[3] is None else None
    pre_check_bytes = pre_check_snap[1] if pre_check_snap[0] and pre_check_snap[3] is None else None
    reasons.extend(verify_pre_code_seal_and_timing(
        repo_dir, merge_base, head, commit_times, ctx, readiness, plan_obj, plan_sha, eval_sha,
        design_bytes, pre_check_bytes, reviewer_models, check_mtime, sha_mtime,
    ))

    derived_raw = getattr(args, "derived_author_families", "") or ""
    derived_families = derived_raw.split(",") if derived_raw else []
    reasons.extend(verify_reviewer_independence(reviewer_models, readiness.get("author_models"), derived_families))
    reasons.extend(check_criteria_trace(plan_obj, readiness))
    reasons.extend(check_decision_faults(plan_obj, readiness, repo_dir, merge_base, head))

    res = build_result(not reasons, True, reasons, plan_sha=plan_sha or "", readiness_sha=readiness_sha, active_rows=active_rows)
    if res["ok"]:
        snap_reasons = verify_readiness_snapshot(
            ctx, repo_dir, record_dir, base, merge_base, head, active_rows, meta_vals,
            freeze_path=getattr(args, "freeze_snapshot", "") or None,
            args=args, built_result=res,
        )
        if snap_reasons:
            res["ok"] = False
            res["reasons"].extend(snap_reasons)
    return res


def _ensure_unconfined_supervisor(state_dir, task_id):
    if sys.platform == "darwin" and (BIN / "fm-write-confinement.py").is_file() and state_dir and task_id:
        chk = subprocess.run(
            [sys.executable, str(BIN / "fm-write-confinement.py"), "--check-active", str(state_dir), task_id],
            capture_output=True, text=True, check=False,
        )
        if chk.returncode == 0:
            return "worker write confinement is active; pre-code seals and eval runs are supervisor-only"
    if state_dir is None or os.path.islink(str(state_dir)):
        return "supervisor state_dir missing or symlinked"
    try:
        Path(state_dir).mkdir(parents=True, exist_ok=True, mode=0o700)
        probe = Path(state_dir) / f".sup-probe-{os.getpid()}-{secrets.token_hex(4)}"
        fd = os.open(str(probe), os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
        os.close(fd)
        os.unlink(str(probe))
    except OSError as exc:
        return f"state_dir {state_dir} not writable by supervisor ({exc})"
    return None


def _check_pre_code_worktree_clean(repo_dir, record_dir, allow_late=False):
    _load_extended_stdlib()
    if allow_late:
        return None
    repo_real = os.path.realpath(str(repo_dir))
    rec_real = os.path.realpath(str(record_dir))
    rec_in_repo = rec_real == repo_real or rec_real.startswith(repo_real.rstrip("/") + "/")
    allowed_doc_names = {
        "case-plan.json", "case-plan.md", "case-plan.sha256",
        "eval-plan.json", "eval-plan.sha256", "design.md", "contract.md",
        "pre-code-check.md",
    }
    st_proc = git_run_bytes(
        repo_dir, "status", "--porcelain=v1", "-z", "--untracked-files=all", "--ignored=matching", "--ignore-submodules=none"
    )
    if st_proc.returncode != 0:
        return f"git status failed in {repo_dir}"

    def _allowed_ignored_file(rel_posix):
        abs_p = Path(repo_real) / rel_posix
        try:
            st = os.lstat(str(abs_p))
        except OSError:
            return False
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            return False
        p_obj = PurePosixPath(rel_posix)
        if p_obj.name == ".DS_Store":
            return True
        if p_obj.parent.name == "__pycache__" and p_obj.suffix in (".pyc", ".pyo"):
            return True
        if rec_in_repo and _is_under_any(abs_p, [rec_real]) and (st.st_mode & 0o111) == 0 and p_obj.name in allowed_doc_names:
            return True
        return False

    for token in st_proc.stdout.split(b"\x00"):
        if not token:
            continue
        line = token.decode("utf-8", errors="surrogateescape")
        if len(line) < 4:
            return f"unexpected git status token: {line!r}"
        code = line[:2]
        rel = line[3:]
        if code != "!!":
            abs_p = Path(repo_real) / rel
            if code == "??" and rec_in_repo and _is_under_any(abs_p, [rec_real]) and _allowed_ignored_file(rel):
                continue
            return f"worktree has uncommitted or untracked changes before seal: {line!r}"
        target = Path(repo_real) / rel
        if os.path.islink(str(target)):
            return f"ignored symlink forbidden in pre-seal worktree: {rel}"
        if target.is_dir():
            walk_err = []
            def _on_walk_err(exc):
                walk_err.append(str(exc))
            for cur_root, dirs, files in os.walk(str(target), followlinks=False, onerror=_on_walk_err):
                for dn in dirs:
                    dp = Path(cur_root) / dn
                    if dp.is_symlink():
                        return f"symlink directory inside ignored path {dp}"
                for fn in files:
                    fp = Path(cur_root) / fn
                    rel_child = str(fp.relative_to(repo_real)).replace("\\", "/")
                    if not _allowed_ignored_file(rel_child):
                        return f"non-bytecode ignored file inside {rel}: {rel_child}"
            if walk_err:
                return f"unreadable ignored directory {rel}: {walk_err[0]}"
        elif not _allowed_ignored_file(rel):
            return f"disallowed ignored file in pre-seal worktree: {rel}"
    return None


def _select_pre_code_reviewer(config_dir, author_models, explicit_model=""):
    rr = load_runner_module()
    if config_dir is None:
        return None, "missing supervisor config_dir"
    try:
        rules = strict_json_loads((config_dir / "crew-dispatch.json").read_text(encoding="utf-8")).get("rules", [])
    except (OSError, UnicodeError, ValueError) as exc:
        return None, f"config/crew-dispatch.json unreadable: {exc}"
    matching = [r for r in rules if isinstance(r, dict) and str(r.get("when", "")).startswith("Isolated independent quality review")]
    if len(matching) != 1:
        return None, f"config/crew-dispatch.json missing unique isolated quality review rule"
    entries = [e for tier in ("use", "fallback") for e in (matching[0].get(tier) or []) if isinstance(e, dict) and isinstance(e.get("model"), str)]
    author_fams = {derive_model_family(m) for m in author_models if m}
    for entry in entries:
        m = entry["model"]
        if explicit_model and m != explicit_model:
            continue
        fam = derive_model_family(m)
        if fam == "unknown" or fam in author_fams:
            continue
        if entry.get("harness") in rr.HARNESSES:
            return entry, None
    return None, "no cross-family reviewer entry in config/crew-dispatch.json"


def _copy_if_regular(src, dest, mode=0o444):
    if not os.path.lexists(str(src)):
        return None, None
    raw, _ = read_regular_file(src)
    _atomic_write_readonly(dest, raw, mode=mode)
    return raw, hashlib.sha256(raw).hexdigest()


def run_pre_code_check(args):
    """Sole supervisor producer of authenticated pre-code-check.md and state/<id>.pre-code-seal.json."""
    _load_extended_stdlib()
    task_id = args.task_id
    record_dir = Path(args.record_dir)
    repo_dir = Path(args.repo_dir)
    state_dir = Path(args.state_dir) if args.state_dir else (record_dir.parent.parent / "state")
    config_dir = Path(args.config_dir) if args.config_dir else (state_dir.parent / "config")

    err = _ensure_unconfined_supervisor(state_dir, task_id)
    if err:
        return {"ok": False, "reason": err}
    if args.allow_late and not (args.late_reason or "").strip():
        return {"ok": False, "reason": "--allow-late requires non-empty --late-reason"}
    if not os.path.isdir(str(repo_dir)) or os.path.islink(str(repo_dir)):
        return {"ok": False, "reason": f"repo_dir {repo_dir} unavailable"}
    mb = git_run(repo_dir, "merge-base", args.base, args.head)
    hd = git_run(repo_dir, "rev-parse", "--verify", f"{args.head}^{{commit}}")
    if mb.returncode != 0 or hd.returncode != 0:
        return {"ok": False, "reason": f"cannot resolve base {args.base} or head {args.head}"}
    merge_base, head_sha = mb.stdout.strip(), hd.stdout.strip()
    cnt_res = git_run(repo_dir, "rev-list", "--count", f"{merge_base}..{head_sha}")
    commit_count = int(cnt_res.stdout.strip()) if cnt_res.returncode == 0 and cnt_res.stdout.strip().isdigit() else -1
    if not args.allow_late and commit_count != 0:
        return {"ok": False, "reason": f"pre-code seal requires 0 commits between {merge_base[:12]} and {head_sha[:12]} (found {commit_count})"}

    dirty_err = _check_pre_code_worktree_clean(repo_dir, record_dir, allow_late=args.allow_late)
    if dirty_err:
        return {"ok": False, "reason": dirty_err}

    plan_bytes, _ = read_regular_file(record_dir / "case-plan.json")
    plan_sha = hashlib.sha256(plan_bytes).hexdigest()
    plan_obj = strict_json_loads(plan_bytes.decode("utf-8"))
    if not isinstance(plan_obj, dict) or plan_obj.get("schema") != "fm-case-plan.v1":
        return {"ok": False, "reason": "case-plan.json invalid or wrong schema"}
    sha_bytes, _ = read_regular_file(record_dir / "case-plan.sha256")
    if sha_bytes.decode("utf-8").split()[0].lower() != plan_sha:
        return {"ok": False, "reason": "case-plan.sha256 mismatch"}

    eval_bytes = eval_sha = eval_plan_obj = None
    eval_fields = {}
    if os.path.lexists(str(record_dir / "eval-plan.json")):
        eval_bytes, _ = read_regular_file(record_dir / "eval-plan.json")
        eval_sha = hashlib.sha256(eval_bytes).hexdigest()
        eval_plan_obj = strict_json_loads(eval_bytes.decode("utf-8"))
        ep_sh, _ = read_regular_file(record_dir / "eval-plan.sha256")
        if ep_sh.decode("utf-8").split()[0].lower() != eval_sha:
            return {"ok": False, "reason": "eval-plan.sha256 mismatch"}
        custody_root = Path(args.eval_custody_dir) if args.eval_custody_dir else (config_dir / "eval-custody")
        cinfo, cerr = _load_eval_custody(custody_root, eval_plan_obj.get("eval_id"), repo_dir, record_dir, head_sha)
        if cerr:
            return {"ok": False, "reason": cerr}
        pinned_sha, perr = _load_pinned_checker_sha(config_dir, args.eval_checker_sha256, None)
        if perr:
            return {"ok": False, "reason": perr}
        _, checker_sha, chk_err = _resolve_protected_eval_checker(repo_dir, record_dir, expected_sha=pinned_sha)
        if chk_err:
            return {"ok": False, "reason": chk_err}
        eval_fields = {**cinfo["digests"], "eval_checker_sha256": checker_sha, "expected_config": eval_plan_obj.get("expected_config", "")}

    meta_vals, _ = _read_meta_scopes_strict(state_dir / f"{task_id}.meta")
    authors = [a.strip() for a in (args.author_models or "").split(",") if a.strip()]
    if not authors and meta_vals and meta_vals.get("model"):
        authors = [meta_vals["model"]]
    if not authors:
        authors = ["claude-opus-4-6"]
    rev_entry, rerr = _select_pre_code_reviewer(config_dir, authors, explicit_model=args.model)
    if rerr:
        return {"ok": False, "reason": rerr}

    round_num = args.round
    if round_num not in (1, 2):
        return {"ok": False, "reason": "--round must be 1 or 2"}
    existing_pre = record_dir / "pre-code-check.md"
    existing_pre_text = ""
    if round_num == 2:
        if not os.path.lexists(str(existing_pre)):
            return {"ok": False, "reason": "--round 2 requires existing Round 1/2 pre-code-check.md"}
        raw_ep, _ = read_regular_file(existing_pre)
        existing_pre_text = raw_ep.decode("utf-8")

    staging = state_dir / f"{task_id}.pre-code-staging-{os.getpid()}"
    if os.path.lexists(str(staging)):
        shutil.rmtree(staging, ignore_errors=True)
    staging.mkdir(parents=True, mode=0o700)
    rr = load_runner_module()
    scratch = Path(tempfile.mkdtemp(prefix=f"fm-precode-{task_id}-"))
    try:
        _copy_if_regular(record_dir / "case-plan.json", staging / "case-plan.json")
        _copy_if_regular(record_dir / "case-plan.sha256", staging / "case-plan.sha256")
        design_bytes, design_sha = _copy_if_regular(record_dir / "design.md", staging / "design.md")
        _copy_if_regular(record_dir / "contract.md", staging / "contract.md")
        if eval_bytes is not None:
            _copy_if_regular(record_dir / "eval-plan.json", staging / "eval-plan.json")
            _copy_if_regular(record_dir / "eval-plan.sha256", staging / "eval-plan.sha256")
        for sf in staging.iterdir():
            shutil.copy2(sf, scratch / sf.name)
            os.chmod(scratch / sf.name, 0o444)

        prompt_lines = [
            f"Pre-code review for task_id: {task_id} (Round: {round_num}/2)",
            f"Plan-SHA256: {plan_sha}",
            f"Eval-Plan-SHA256: {eval_sha}" if eval_sha else "",
            f"Design-SHA256: {design_sha}" if design_sha else "",
            "Review staged case-plan.json, eval-plan.json (if present), design.md, and contract.md.",
            "Write pre-code-check.md in this directory with leading headers:",
            f"Model: {rev_entry['model']}",
            f"Round: {round_num}/2" if (round_num == 2 or existing_pre_text) else "",
            "Verdict: PASS | PASS WITH NOTES | FAIL",
            f"Plan-SHA256: {plan_sha}",
            f"Eval-Plan-SHA256: {eval_sha}" if eval_sha else "",
            f"Design-SHA256: {design_sha}" if design_sha else "",
        ]
        prompt_text = "\n".join(ln for ln in prompt_lines if ln)
        harness_cls = rr.HARNESSES[rev_entry["harness"]]
        home_ns = argparse.Namespace(home=state_dir.parent, config=config_dir, state=state_dir, data=record_dir.parent)
        harness = harness_cls(home_ns, scratch)
        cmd, env = harness.command(scratch, rev_entry["model"], rev_entry.get("effort", ""), prompt_text)
        proc = subprocess.run(cmd, cwd=str(scratch), env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
        rec_file = harness.record(proc.stdout or "")
        if rec_file is None or not os.path.lexists(str(rec_file)) or Path(rec_file).is_symlink():
            return {"ok": False, "reason": f"pre-code reviewer child left no valid session record (rc={proc.returncode})"}
        sess_bytes, _ = read_regular_file(rec_file)
        served, prompts, sess_err = _extract_session_served_models_and_prompts(sess_bytes)
        if sess_err:
            return {"ok": False, "reason": sess_err}
        if verify_reviewer_independence(served, authors, []):
            return {"ok": False, "reason": f"child served_models {served} failed cross-family independence against {authors}"}
        joined_p = "\n".join(prompts)
        if task_id not in joined_p or plan_sha not in joined_p or (design_sha and design_sha not in joined_p) or (eval_sha and eval_sha not in joined_p):
            return {"ok": False, "reason": "child session transcript missing prompt-digest binding"}

        cand_md = None
        for cname in ("pre-code-check.md", "review.md"):
            if os.path.lexists(str(scratch / cname)):
                raw_c, _ = read_regular_file(scratch / cname)
                cand_md = raw_c.decode("utf-8")
                break
        if cand_md is None:
            return {"ok": False, "reason": "pre-code reviewer produced no pre-code-check.md"}

        combined_md = cand_md if round_num == 1 else (existing_pre_text.rstrip() + "\n\n" + cand_md.lstrip())
        tmp_check = staging / "pre-code-check.md"
        _atomic_write_readonly(tmp_check, combined_md.encode("utf-8"), mode=0o600)
        p_reasons, p_models, _, p_meta = parse_pre_code_headers(
            tmp_check, plan_sha, staging / "design.md", expected_eval_sha=eval_sha, return_meta=True,
            record_dir=record_dir, repo_dir=repo_dir,
        )
        if p_meta.get("closure_round"):
            return {"ok": False, "reason": "automatic Round 3/3 design-closure generation is not permitted; author the exact record and install the operator receipt manually"}
        if p_reasons and p_meta.get("verdict") != "FAIL":
            return {"ok": False, "reason": "; ".join(p_reasons)}
        if p_meta.get("verdict") in VALID_VERDICTS and ({derive_model_family(m) for m in p_models} != {derive_model_family(m) for m in served}):
            return {"ok": False, "reason": "pre-code-check.md Model header family mismatches child served_models"}

        dirty_after = _check_pre_code_worktree_clean(repo_dir, record_dir, allow_late=args.allow_late)
        if dirty_after:
            return {"ok": False, "reason": f"worktree dirtied during pre-code review: {dirty_after}"}
        if not args.allow_late:
            cnt2 = git_run(repo_dir, "rev-list", "--count", f"{merge_base}..{head_sha}")
            if cnt2.returncode != 0 or int(cnt2.stdout.strip() or "-1") != 0:
                return {"ok": False, "reason": "commits landed during pre-code check"}

        sess_dest = state_dir / f"{task_id}.pre-code-session-r{round_num}.jsonl"
        _atomic_write_readonly(sess_dest, sess_bytes, mode=0o444)
        _atomic_write_readonly(existing_pre, combined_md.encode("utf-8"), mode=0o644)
        tree_at_seal = git_run(repo_dir, "rev-parse", "--verify", "HEAD^{tree}").stdout.strip()
        seal_doc = {
            "schema": "fm-pre-code-seal.v1",
            "task_id": task_id,
            "seal_kind": "late-plan" if args.allow_late else "pre-code",
            "late_reason": (args.late_reason or "").strip(),
            "base_sha_at_seal": merge_base,
            "head_commits_at_seal": commit_count,
            "pre_code_clean_worktree": True,
            "worktree_tree_sha": tree_at_seal,
            "sealed_epoch": int(time.time()),
            "case_plan_sha256": plan_sha,
            "eval_plan_sha256": eval_sha or "",
            "design_sha256": design_sha or "",
            "pre_code_check_sha256": hashlib.sha256(combined_md.encode("utf-8")).hexdigest(),
            "round": round_num,
            "pre_code_verdict": p_meta.get("verdict") or ("FAIL" if p_reasons else "PASS"),
            "authenticated_served_models": served,
            "session_receipt_path": str(sess_dest),
            "session_receipt_sha256": hashlib.sha256(sess_bytes).hexdigest(),
            **eval_fields,
        }
        seal_dest = state_dir / f"{task_id}.pre-code-seal.json"
        _atomic_write_readonly(seal_dest, (json.dumps(seal_doc, indent=2, sort_keys=True) + "\n").encode("utf-8"), mode=0o444)
        return {"ok": True, "seal_path": str(seal_dest), "session_receipt_path": str(sess_dest), "round": round_num, "verdict": seal_doc["pre_code_verdict"]}
    finally:
        shutil.rmtree(staging, ignore_errors=True)
        shutil.rmtree(scratch, ignore_errors=True)


def _export_readonly_git_archive(repo_dir, head_sha, dest_dir):
    dest_dir.mkdir(parents=True, exist_ok=True, mode=0o700)
    arch = subprocess.run(
        ["git", "-C", str(repo_dir), "archive", "--format=tar", head_sha],
        capture_output=True, check=False, env=clean_git_env(),
    )
    if arch.returncode != 0:
        return f"git archive failed for {head_sha}"
    ext = subprocess.run(["tar", "-xf", "-", "-C", str(dest_dir)], input=arch.stdout, capture_output=True, check=False)
    if ext.returncode != 0:
        return "tar extract failed for git archive"
    for root_p, dirs, files in os.walk(str(dest_dir), followlinks=False):
        for fn in files:
            fp = Path(root_p) / fn
            if not fp.is_symlink():
                os.chmod(fp, 0o444)
        for dn in dirs:
            dp = Path(root_p) / dn
            if not dp.is_symlink():
                os.chmod(dp, 0o555)
    os.chmod(dest_dir, 0o555)
    return None


def _run_confined_candidate(cmd_str, sandbox_in, sandbox_out, source_dir, deny_paths, env_extra):
    sb_profile = sandbox_in.parent / "candidate.sb"
    argv = ["/bin/bash", "-c", cmd_str]
    if sys.platform == "darwin":
        if not os.path.exists("/usr/bin/sandbox-exec"):
            return None, "Darwin sandbox-exec unavailable for Row 2 candidate confinement"

        def _sb_rx(pat):
            return "(regex #" + json.dumps(pat, ensure_ascii=False).replace("\\\\", "\\") + ")"

        rules = [
            "(version 1)",
            "(allow default)",
            "(deny network-outbound)",
            "(deny file-write* (subpath \"/\"))",
            f"(allow file-write* (literal \"/dev/null\") (subpath {json.dumps(os.path.abspath(str(sandbox_out)))}) (subpath {json.dumps(os.path.realpath(str(sandbox_out)))}))",
        ]
        for dp in deny_paths:
            if not dp:
                continue
            for dp_form in dict.fromkeys([os.path.abspath(str(dp)), os.path.realpath(str(dp))]):
                rules.append(f"(deny file-read* (subpath {json.dumps(dp_form)}))")
                dp_p = Path(dp_form)
                if dp_p.name and dp_p.parent != dp_p:
                    ci_tail = "".join(f"[{c.lower()}{c.upper()}]" if c.isalpha() else re.escape(c) for c in dp_p.name)
                    rules.append("(deny file-read* " + _sb_rx("^" + re.escape(str(dp_p.parent)) + "/" + ci_tail + r"(/.*)?$") + ")")
        sb_profile.write_text("\n".join(rules) + "\n", encoding="utf-8")
        run_cmd = ["/usr/bin/sandbox-exec", "-f", str(sb_profile), *argv]
    elif sys.platform.startswith("linux"):
        if not shutil.which("bwrap"):
            return None, "bwrap unavailable on Linux for Row 2 candidate confinement"
        run_cmd = [
            "bwrap", "--unshare-net", "--ro-bind", "/", "/", "--dev", "/dev", "--proc", "/proc",
            "--bind", str(sandbox_out), str(sandbox_out),
        ]
        norm_denies = []
        for dp in deny_paths:
            if not dp:
                continue
            for dp_form in dict.fromkeys([os.path.abspath(str(dp)), os.path.realpath(str(dp))]):
                if os.path.exists(dp_form) and dp_form not in norm_denies:
                    norm_denies.append(dp_form)
        norm_denies.sort(key=lambda p: (len(Path(p).parts), p))
        mounted_denies = []
        for dp_form in norm_denies:
            if any(dp_form == m or dp_form.startswith(m.rstrip("/") + "/") for m in mounted_denies):
                continue
            mounted_denies.append(dp_form)
            run_cmd.extend(["--tmpfs", dp_form])
        run_cmd.extend(argv)
    else:
        return None, f"unsupported platform {sys.platform} for Row 2 candidate confinement"

    env = {
        "PATH": os.environ.get("PATH", "/usr/bin:/bin"),
        "PYTHONDONTWRITEBYTECODE": "1",
        "FM_EVAL_INPUT_DIR": str(sandbox_in),
        "FM_EVAL_OUTPUT_DIR": str(sandbox_out),
        "FM_EVAL_SOURCE_DIR": str(source_dir),
        **env_extra,
    }
    proc = subprocess.run(run_cmd, cwd=str(source_dir), env=env, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False)
    return proc, None


def run_eval_suite(args):
    """Privilege-separated Row 2 eval runner: confined candidate execution + supervisor custody scoring and receipt minting."""
    _load_extended_stdlib()
    task_id = args.task_id
    record_dir = Path(args.record_dir)
    repo_dir = Path(args.repo_dir)
    state_dir = Path(args.state_dir) if args.state_dir else (record_dir.parent.parent / "state")
    config_dir = Path(args.config_dir) if args.config_dir else (state_dir.parent / "config")

    sup_err = _ensure_unconfined_supervisor(state_dir, task_id)
    if sup_err:
        return {"ok": False, "reason": sup_err}
    hd = git_run(repo_dir, "rev-parse", "--verify", f"{args.head}^{{commit}}")
    if hd.returncode != 0:
        return {"ok": False, "reason": f"head {args.head} unreachable"}
    head_sha = hd.stdout.strip()
    head_tree = git_run(repo_dir, "rev-parse", "--verify", f"{head_sha}^{{tree}}").stdout.strip()

    ep_bytes, _ = read_regular_file(record_dir / "eval-plan.json")
    ep_sha = hashlib.sha256(ep_bytes).hexdigest()
    eval_plan = strict_json_loads(ep_bytes.decode("utf-8"))
    ep_sh, _ = read_regular_file(record_dir / "eval-plan.sha256")
    if ep_sh.decode("utf-8").split()[0].lower() != ep_sha:
        return {"ok": False, "reason": "eval-plan.sha256 mismatch"}

    seal_path = state_dir / f"{task_id}.pre-code-seal.json"
    if not os.path.lexists(str(seal_path)):
        return {"ok": False, "reason": "pre-code seal required before run-eval"}
    seal_obj = strict_json_loads(read_regular_file(seal_path)[0].decode("utf-8"))
    if seal_obj.get("eval_plan_sha256") != ep_sha:
        return {"ok": False, "reason": "eval-plan.json diverges from supervisor pre-code seal"}

    custody_root = Path(args.eval_custody_dir) if args.eval_custody_dir else (config_dir / "eval-custody")
    cinfo, cerr = _load_eval_custody(custody_root, eval_plan["eval_id"], repo_dir, record_dir, head_sha)
    if cerr:
        return {"ok": False, "reason": cerr}
    dig = cinfo["digests"]
    for k in ("held_out_digest", "answer_key_sha256", "rubric_sha256", "calibration_digest"):
        if eval_plan.get(k) != dig[k] or seal_obj.get(k) != dig[k]:
            return {"ok": False, "reason": f"eval custody {k} mismatch against plan or seal"}

    pinned_sha, perr = _load_pinned_checker_sha(config_dir, args.eval_checker_sha256, seal_obj)
    if perr:
        return {"ok": False, "reason": perr}
    checker_path, _, chk_err = _resolve_protected_eval_checker(repo_dir, record_dir, expected_sha=pinned_sha)
    if chk_err:
        return {"ok": False, "reason": chk_err}

    run_id = args.run_id or f"eval-run-{secrets.token_hex(6)}"
    cfg_id = args.config_id or eval_plan.get("expected_config") or "default"
    work_root = Path(tempfile.mkdtemp(prefix=f"fm-eval-run-{task_id}-"))
    source_dir = work_root / "source"
    sandbox_in = work_root / "sandbox-in"
    sandbox_out = work_root / "sandbox-out"
    sandbox_in.mkdir(parents=True, mode=0o755)
    sandbox_out.mkdir(parents=True, mode=0o700)

    try:
        arch_err = _export_readonly_git_archive(repo_dir, head_sha, source_dir)
        if arch_err:
            return {"ok": False, "reason": arch_err}
        strip_keys = {"expected", "answer", "ground_truth", "label", "rubric"}
        unlabeled_cases = []
        for raw_ln in cinfo["raws"]["held_out_digest"].decode("utf-8").splitlines():
            if not raw_ln.strip():
                continue
            obj = strict_json_loads(raw_ln)
            unlabeled_cases.append({k: v for k, v in obj.items() if k not in strip_keys})
        (sandbox_in / "held-out-prompts.jsonl").write_text(
            "".join(json.dumps(c) + "\n" for c in unlabeled_cases), encoding="utf-8"
        )
        os.chmod(sandbox_in / "held-out-prompts.jsonl", 0o444)

        answer_key = strict_json_loads(cinfo["raws"]["answer_key_sha256"].decode("utf-8"))
        cal_cfg = answer_key.get("calibration") or {}
        cal_inputs = []
        cdir = cinfo["dir"] / "calibration"
        for cname in sorted(os.listdir(str(cdir))):
            cp = cdir / cname
            if cp.is_file() and cname.endswith((".json", ".jsonl")):
                txt = read_regular_file(cp)[0].decode("utf-8")
                if cname.endswith(".jsonl"):
                    for ln in txt.splitlines():
                        if ln.strip():
                            row = strict_json_loads(ln)
                            cal_inputs.append({k: v for k, v in row.items() if k not in strip_keys})
        (sandbox_in / "calibration-inputs.jsonl").write_text(
            "".join(json.dumps(c) + "\n" for c in cal_inputs), encoding="utf-8"
        )
        os.chmod(sandbox_in / "calibration-inputs.jsonl", 0o444)

        deny_paths = [custody_root, state_dir, record_dir, record_dir.parent if record_dir.parent.name == "data" else None]
        proc, sb_err = _run_confined_candidate(
            args.candidate_cmd, sandbox_in, sandbox_out, source_dir, deny_paths,
            {"FM_EVAL_REVISION": head_sha, "FM_EVAL_CONFIG": cfg_id, "FM_EVAL_EVAL_ID": eval_plan["eval_id"]},
        )
        if sb_err:
            return {"ok": False, "reason": sb_err}

        cal_out_path = sandbox_out / "calibration-outputs.json"
        ho_out_path = sandbox_out / "held-out-outputs.json"
        cal_outputs = strict_json_loads(read_regular_file(cal_out_path)[0].decode("utf-8")) if os.path.lexists(str(cal_out_path)) else {}
        ho_outputs = strict_json_loads(read_regular_file(ho_out_path)[0].decode("utf-8")) if os.path.lexists(str(ho_out_path)) else {}

        calibration_result = {}
        cal_ok = proc.returncode == 0
        for scorer in eval_plan["scorers"]:
            sc_cal = cal_cfg.get(scorer) or {}
            sc_got = (cal_outputs.get(scorer) if isinstance(cal_outputs, dict) else {}) or {}
            g_ok = sc_got.get("green_ref") == sc_cal.get("green_ref", "pass") and sc_got.get("green_alt_ref") == sc_cal.get("green_alt_ref", "pass")
            r_ok = sc_got.get("red_ref") == sc_cal.get("red_ref", "reject") and sc_got.get("red_superficial_ref") == sc_cal.get("red_superficial_ref", "reject")
            if not (g_ok and r_ok):
                cal_ok = False
            calibration_result[scorer] = {
                "green_status": "pass" if g_ok else "fail",
                "green_ref": f"{run_id}#{scorer}-green-ref",
                "green_alt_ref": f"{run_id}#{scorer}-green-alt-ref",
                "red_status": "reject" if r_ok else "accept",
                "red_ref": f"{run_id}#{scorer}-red-ref",
                "red_superficial_ref": f"{run_id}#{scorer}-red-superficial-ref",
            }
        neg_expected = answer_key.get("calibration_negative_controls") or []
        neg_got = (cal_outputs.get("negative_controls") if isinstance(cal_outputs, dict) else {}) or {}
        neg_failures = [nc for nc in neg_expected if neg_got.get(nc) != "reject"]
        neg_controls_res = {"ok": not neg_failures and proc.returncode == 0, "checked": len(neg_expected), "failures": neg_failures}

        cases_expected = answer_key.get("cases") or {}
        assigned = len(cases_expected)
        completed, passing, errors = 0, 0, 0
        results = {}
        for cid, exp_obj in cases_expected.items():
            got = ho_outputs.get(cid) if isinstance(ho_outputs, dict) else None
            if proc.returncode != 0 or not isinstance(got, dict) or got.get("error") or got.get("status") == "error":
                errors += 1
                results[cid] = {"status": "fail", "observation": f"candidate error or crash (rc={proc.returncode})", "run_ref": f"{run_id}#{cid}"}
                continue
            completed += 1
            want_verdict = exp_obj.get("expected")
            passed_case = got.get("prediction") == want_verdict
            if passed_case:
                passing += 1
            results[cid] = {
                "status": "pass" if passed_case else "fail",
                "observation": str(got.get("observation") or f"prediction={got.get('prediction')!r}, expected={want_verdict!r}"),
                "run_ref": f"{run_id}#{cid}",
            }

        req_ok = all(results.get(rc_id, {}).get("status") == "pass" for rc_id in eval_plan["required_cases"])
        itt_rate = (passing / assigned) if assigned > 0 else 0.0
        promote_ok = bool(cal_ok and neg_controls_res["ok"] and req_ok and assigned > 0 and itt_rate >= float(eval_plan["min_itt_pass_rate"]))
        receipt_doc = {
            "schema": "fm-eval-runner-receipt.v1",
            "eval_id": eval_plan["eval_id"],
            "plan_sha256": ep_sha,
            "revision": head_sha,
            "surface_tree_sha": head_tree,
            "config": cfg_id,
            "held_out_digest": dig["held_out_digest"],
            "answer_key_sha256": dig["answer_key_sha256"],
            "rubric_sha256": dig["rubric_sha256"],
            "calibration_digest": dig["calibration_digest"],
            "run_id": run_id,
            "exit_status": proc.returncode,
            "stderr_tail": (proc.stderr or "")[-500:],
            "contaminated": False,
            "assigned_runs": assigned,
            "completed_runs": completed,
            "passing_runs": passing,
            "error_runs": errors,
            "decision_verdict": "promote" if promote_ok else "reject",
            "calibration": calibration_result,
            "calibration_negative_controls": neg_controls_res,
            "results": results,
        }
        receipt_dest = state_dir / f"{task_id}.eval-runner-receipt.json"
        _atomic_write_readonly(receipt_dest, (json.dumps(receipt_doc, indent=2, sort_keys=True) + "\n").encode("utf-8"), mode=0o444)
        chk = subprocess.run(
            [
                sys.executable, str(checker_path), str(record_dir / "eval-plan.json"), str(receipt_dest),
                "--expect-plan", ep_sha, "--expect-revision", head_sha, "--expect-config", cfg_id,
                "--expect-held-out", dig["held_out_digest"], "--expect-run", run_id,
            ],
            capture_output=True, text=True, check=False,
        )
        return {
            "ok": promote_ok and chk.returncode == 0,
            "receipt_path": str(receipt_dest),
            "run_id": run_id,
            "decision_verdict": receipt_doc["decision_verdict"],
            "checker_exit": chk.returncode,
            "checker_output": (chk.stderr or chk.stdout).strip(),
        }
    finally:
        for root_p, dirs, files in os.walk(str(work_root), followlinks=False):
            for dp in dirs:
                try:
                    os.chmod(Path(root_p) / dp, 0o700)
                except OSError:
                    pass
        shutil.rmtree(work_root, ignore_errors=True)


def emit_outcome(result, as_json, record_dir):
    if as_json:
        print(json.dumps(result, separators=(",", ":")))
    elif result["ok"]:
        status = "ready" if result["in_scope"] else "out-of-scope"
        print(f"guard-readiness: {status}")
    else:
        detail = "; ".join(result["reasons"])
        print(f"REFUSED: guard=guard-readiness-gate rule=strict-pre-review-readiness missing={detail}")
        print(f"completing-command: python3 bin/fm-guard-readiness.py check --record-dir {record_dir} --repo-dir <worktree> --base <base> --head <head>")


def _reject_removed_args(argv):
    removed = {"--eval-checker", "--runner", "--session-record", "--staged-manifest"}
    for tok in argv:
        flag = tok.split("=", 1)[0]
        if flag in removed:
            return f"removed override flag {flag} is forbidden for security custody"
    return None


def main(argv=None):
    raw_argv = list(sys.argv[1:] if argv is None else argv)
    if raw_argv and raw_argv[0] == "seal":
        msg = "seal subcommand has been removed; use supervisor run-pre-code-check"
        if "--json" in raw_argv:
            print(json.dumps({"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [msg]}, separators=(",", ":")))
        else:
            print(f"error: {msg}", file=sys.stderr)
        return 2
    rem_err = _reject_removed_args(raw_argv)
    if rem_err:
        if "--json" in raw_argv:
            print(json.dumps({"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [rem_err]}, separators=(",", ":")))
        else:
            print(f"error: {rem_err}", file=sys.stderr)
        return 2

    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="command", required=True)

    chk = sub.add_parser("check", help="validate Strict-tier Rows 1-3 readiness records")
    chk.add_argument("--record-dir", required=True)
    chk.add_argument("--repo-dir", required=True)
    chk.add_argument("--base", required=True)
    chk.add_argument("--head", required=True)
    chk.add_argument("--scope", default="")
    chk.add_argument("--eval-scope", default="")
    chk.add_argument("--hook-scope", default="")
    chk.add_argument("--require-scope", action="store_true")
    chk.add_argument("--config-file", default="")
    chk.add_argument("--derived-author-families", default="")
    chk.add_argument("--meta-file", default="")
    chk.add_argument("--seal-file", default="")
    chk.add_argument("--state-dir", default="")
    chk.add_argument("--task-id", default="")
    chk.add_argument("--require-seal", action="store_true")
    chk.add_argument("--trusted-eval-receipt", default="")
    chk.add_argument("--expect-eval-run", default="")
    chk.add_argument("--eval-custody-dir", default="")
    chk.add_argument("--eval-checker-sha256", default="")
    chk.add_argument("--freeze-snapshot", default="")
    chk.add_argument("--pr-url", default="")
    chk.add_argument("--base-tip", default="")
    chk.add_argument("--snapshot-nonce", default="")
    chk.add_argument("--live-data-dir", default="")
    chk.add_argument("--auto", action="store_true")
    chk.add_argument("--json", action="store_true")

    cdiff = sub.add_parser("classify-diff", help="classify git merge_base..head paths into Rows 1-3")
    cdiff.add_argument("--repo-dir", required=True)
    cdiff.add_argument("--base", required=True)
    cdiff.add_argument("--head", required=True)
    cdiff.add_argument("--json", action="store_true")

    cint = sub.add_parser("classify-intake", help="classify brief/contract/owned-paths into Rows 1-3")
    cint.add_argument("--brief", required=True)
    cint.add_argument("--contract", default="")
    cint.add_argument("--repo-dir", default="")
    cint.add_argument("--owned-path", action="append", default=[])
    cint.add_argument("--reconcile", action="store_true")
    cint.add_argument("--task-id", default="")
    cint.add_argument("--guard-scope", default="")
    cint.add_argument("--eval-scope", default="")
    cint.add_argument("--hook-scope", default="")
    cint.add_argument("--json", action="store_true")

    rpc = sub.add_parser("run-pre-code-check", help="run authenticated supervisor pre-code review and write state seal")
    rpc.add_argument("--task-id", required=True)
    rpc.add_argument("--record-dir", required=True)
    rpc.add_argument("--repo-dir", required=True)
    rpc.add_argument("--base", required=True)
    rpc.add_argument("--head", default="HEAD")
    rpc.add_argument("--state-dir", default="")
    rpc.add_argument("--config-dir", default="")
    rpc.add_argument("--author-models", default="")
    rpc.add_argument("--model", default="")
    rpc.add_argument("--round", type=int, default=1)
    rpc.add_argument("--eval-custody-dir", default="")
    rpc.add_argument("--eval-checker-sha256", default="")
    rpc.add_argument("--allow-late", action="store_true")
    rpc.add_argument("--late-reason", default="")
    rpc.add_argument("--json", action="store_true")

    reval = sub.add_parser("run-eval", help="run privilege-separated confined Row 2 evaluation suite")
    reval.add_argument("--task-id", required=True)
    reval.add_argument("--record-dir", required=True)
    reval.add_argument("--repo-dir", required=True)
    reval.add_argument("--head", required=True)
    reval.add_argument("--base", default="")
    reval.add_argument("--config-dir", default="")
    reval.add_argument("--state-dir", default="")
    reval.add_argument("--candidate-cmd", required=True)
    reval.add_argument("--config-id", default="")
    reval.add_argument("--run-id", default="")
    reval.add_argument("--eval-custody-dir", default="")
    reval.add_argument("--eval-checker-sha256", default="")
    reval.add_argument("--json", action="store_true")

    args = parser.parse_args(raw_argv)
    if args.command == "classify-intake":
        res = classify_intake(args.brief, contract_path=args.contract or None, repo_dir=args.repo_dir or None, owned_paths=args.owned_path)
        if args.reconcile:
            ok_rec, pipe_out, err_msg, err_stage = reconcile_intake_scopes(
                res,
                task_id=args.task_id,
                guard_scope=args.guard_scope,
                eval_scope=args.eval_scope,
                hook_scope=args.hook_scope,
            )
            if args.json:
                payload = {
                    "ok": ok_rec,
                    "scopes": pipe_out,
                    "rows": res.get("rows", []),
                    "declared_scopes": res.get("declared_scopes", {}),
                    "matched_tokens": res.get("matched_tokens", {}),
                }
                if not ok_rec:
                    payload["error"] = err_msg
                    payload["stage"] = err_stage
                print(json.dumps(payload, separators=(",", ":")))
            elif ok_rec:
                print(pipe_out)
            else:
                print(err_msg, file=sys.stderr)
            return 0 if ok_rec else 1
        if args.json:
            print(json.dumps(res, separators=(",", ":")))
        else:
            print(f"rows={','.join(res.get('rows', [])) or 'none'}")
        return 0 if res.get("ok") else 1
    _load_extended_stdlib()
    if args.command == "check":
        if not COMMIT_SHA_RE.match(args.base) or not COMMIT_SHA_RE.match(args.head):
            msg = "base and head must be full 40- or 64-hex commit SHAs"
            if args.json:
                print(json.dumps({"schema": "fm-guard-readiness-result.v1", "ok": False, "in_scope": True, "reasons": [msg]}, separators=(",", ":")))
            else:
                print(f"error: {msg}", file=sys.stderr)
            return 2
        result = run_check(args)
        emit_outcome(result, args.json, args.record_dir)
        return 0 if result["ok"] else 1
    if args.command == "classify-diff":
        if not COMMIT_SHA_RE.match(args.base) or not COMMIT_SHA_RE.match(args.head):
            print("error: base and head must be full commit SHAs", file=sys.stderr)
            return 2
        mb = git_run(args.repo_dir, "merge-base", args.base, args.head)
        if mb.returncode != 0:
            res = {"ok": False, "error": "cannot compute merge-base"}
        else:
            res = classify_diff_paths(args.repo_dir, mb.stdout.strip(), args.head)
        if args.json:
            print(json.dumps(res, separators=(",", ":")))
        else:
            print(f"rows={','.join(res.get('rows', [])) or 'none'}")
        return 0 if res.get("ok") else 1
    if args.command == "run-pre-code-check":
        res = run_pre_code_check(args)
        if args.json:
            print(json.dumps(res, separators=(",", ":")))
        elif not res.get("ok"):
            print(f"REFUSED: {res.get('reason')}", file=sys.stderr)
        else:
            print(f"pre-code-seal: {res.get('seal_path')}")
        return 0 if res.get("ok") else 1
    if args.command == "run-eval":
        res = run_eval_suite(args)
        if args.json:
            print(json.dumps(res, separators=(",", ":")))
        elif not res.get("ok"):
            print(f"REFUSED: {res.get('reason') or res.get('checker_output')}", file=sys.stderr)
        else:
            print(f"eval-receipt: {res.get('receipt_path')}")
        return 0 if res.get("ok") else 1
    return 2


if __name__ == "__main__":
    sys.exit(main())
