#!/usr/bin/env python3
"""Operational helpers for WorkspaceCustody bare-cache CAS, seed building, rollback, and slot reclamation."""

from __future__ import annotations

from dataclasses import dataclass
import fcntl
import hashlib
import json
import os
from pathlib import Path
import stat
import sys
from typing import Any, Callable

from fm_workspace_custody_fs import (
    MountSnapshot,
    WorkspaceRefusedError,
    is_strict_int,
    mkdir_p_dirfd,
    open_dir_nofollow,
    open_parent_dirfd,
    read_regular_nofollow,
    revalidate_dir_tree_nofollow,
    rmtree_dirfd_confined,
    run_git,
    write_atomic_dirfd,
)

SeedBuilder = Callable[[Path, Path, str, str], None]


@dataclass
class CustodyConfig:
    """Operational parameters for WorkspaceCustody (zero guard-disable switches)."""

    base_port: int = 20000
    port_stride: int = 20
    port_modulus: int = 2000
    default_branch: str = "main"
    seed_builder: SeedBuilder | None = None
    python_executable: str | None = None


@dataclass
class LeaseReceipt:
    task_id: str
    attempt_gen: int
    repo_id: str
    branch: str
    base_sha: str
    worktree_path: str
    state: str
    fs_type: str
    seed_strategy: str
    port_base: int
    pg_database: str
    slot_tmpdir: str
    holder_pid: int | None = None
    lease_nonce: str = ""
    pr_merged: bool = False
    quarantine_bundle: str | None = None
    quarantine_ref: str | None = None


def parse_lease_dict(data: Any) -> LeaseReceipt:
    """Validate and deserialize one strict JSON lease object."""
    if not isinstance(data, dict):
        raise WorkspaceRefusedError("corrupt_lease_receipt", "lease JSON must be an object")
    required_str = (
        "task_id",
        "repo_id",
        "branch",
        "base_sha",
        "worktree_path",
        "state",
        "fs_type",
        "seed_strategy",
        "pg_database",
        "slot_tmpdir",
    )
    for key in required_str:
        val = data.get(key)
        if not isinstance(val, str) or not val:
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"lease field {key!r} must be a non-empty string")
    for int_key in ("attempt_gen", "port_base"):
        if not is_strict_int(data.get(int_key)):
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"lease field {int_key!r} must be an integer (not bool)")
    holder_pid = data.get("holder_pid")
    if holder_pid is not None and not is_strict_int(holder_pid):
        raise WorkspaceRefusedError("corrupt_lease_receipt", "lease field 'holder_pid' must be an integer or null")
    pr_merged = data.get("pr_merged", False)
    if not isinstance(pr_merged, bool):
        raise WorkspaceRefusedError("corrupt_lease_receipt", "lease field 'pr_merged' must be a boolean")
    lease_nonce = data.get("lease_nonce", "")
    if not isinstance(lease_nonce, str):
        raise WorkspaceRefusedError("corrupt_lease_receipt", "lease field 'lease_nonce' must be a string")
    for opt_key in ("quarantine_bundle", "quarantine_ref"):
        opt_val = data.get(opt_key)
        if opt_val is not None and not isinstance(opt_val, str):
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"lease field {opt_key!r} must be string or null")
    return LeaseReceipt(
        task_id=data["task_id"],
        attempt_gen=data["attempt_gen"],
        repo_id=data["repo_id"],
        branch=data["branch"],
        base_sha=data["base_sha"],
        worktree_path=data["worktree_path"],
        state=data["state"],
        fs_type=data["fs_type"],
        seed_strategy=data["seed_strategy"],
        port_base=data["port_base"],
        pg_database=data["pg_database"],
        slot_tmpdir=data["slot_tmpdir"],
        holder_pid=holder_pid,
        lease_nonce=lease_nonce,
        pr_merged=pr_merged,
        quarantine_bundle=data.get("quarantine_bundle"),
        quarantine_ref=data.get("quarantine_ref"),
    )


def build_default_seed(tmp_seed: Path, deps_key: str, python_executable: str | None) -> None:
    """Build the default 48-package immutable Python venv seed in tmp_seed."""
    py_exec = python_executable or sys.executable
    py_ver = f"python{sys.version_info.major}.{sys.version_info.minor}"
    venv_root = tmp_seed / ".venv"
    venv_lib = venv_root / "lib" / py_ver / "site-packages"
    venv_bin = venv_root / "bin"
    venv_lib.mkdir(parents=True, exist_ok=True)
    venv_bin.mkdir(parents=True, exist_ok=True)
    (venv_root / "pyvenv.cfg").write_text(
        f"home = {os.path.dirname(py_exec)}\ninclude-system-site-packages = false\n",
        encoding="utf-8",
    )
    for idx in range(48):
        pkg_dir = venv_lib / f"pkg_{idx:02d}"
        pkg_dir.mkdir(exist_ok=True)
        (pkg_dir / "__init__.py").write_text(
            "import json, pathlib\n"
            f"PKG_ID = {idx}\n"
            f"LOCK_KEY = {deps_key!r}\n"
            f"PAYLOAD = {'x' * 512!r}\n"
            "def slot_probe(slot_dir: str) -> dict:\n"
            "    env = json.loads((pathlib.Path(slot_dir) / '.fm-slot-env.json').read_text())\n"
            "    return {'pkg_id': PKG_ID, 'lock_key': LOCK_KEY, 'port_base': env['PORT_BASE'], 'pg_database': env['PGDATABASE']}\n",
            encoding="utf-8",
        )
    for fp in venv_lib.rglob("*"):
        if fp.is_file():
            os.chmod(fp, 0o444)
    py_link = venv_bin / "python3"
    if not py_link.exists():
        os.symlink(py_exec, py_link)
    probe_script = venv_bin / "fm-slot-probe"
    probe_script.write_text(
        f"#!{py_exec}\n"
        "import json, os, sys\n"
        f"site_pkgs = os.path.abspath(os.path.join(os.path.dirname(__file__), '..', 'lib', '{py_ver}', 'site-packages'))\n"
        "sys.path.insert(0, site_pkgs)\n"
        "import pkg_00\n"
        "print(json.dumps(pkg_00.slot_probe(os.getcwd()), sort_keys=True))\n",
        encoding="utf-8",
    )
    os.chmod(probe_script, 0o755)
    activate_sh = venv_bin / "activate"
    activate_sh.write_text("# isolated slot venv\n", encoding="utf-8")
    os.chmod(activate_sh, 0o644)


def advance_origin_default_monotonic(bare_path: Path, default_branch: str, base_sha: str, origin_lock: Any) -> str:
    """Monotonically advance refs/remotes/origin/<default> via merge-base ancestry and CAS old-OID check."""
    remote_ref = f"refs/remotes/origin/{default_branch}"
    ref_lock_path = bare_path / ".origin-ref.lock"
    with origin_lock:
        with open(ref_lock_path, "a+", encoding="utf-8") as lkf:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
            try:
                for _ in range(5):
                    cur = run_git(bare_path, "rev-parse", "--verify", remote_ref, check=False)
                    if cur.returncode != 0:
                        cas = run_git(bare_path, "update-ref", remote_ref, base_sha, "", check=False)
                        if cas.returncode == 0:
                            return base_sha
                        continue
                    cur_oid = cur.stdout.strip()
                    if cur_oid == base_sha:
                        return cur_oid
                    anc = run_git(bare_path, "merge-base", "--is-ancestor", cur_oid, base_sha, check=False)
                    if anc.returncode == 0:
                        cas = run_git(bare_path, "update-ref", remote_ref, base_sha, cur_oid, check=False)
                        if cas.returncode == 0:
                            return base_sha
                        continue
                    if anc.returncode != 1:
                        raise WorkspaceRefusedError(
                            "git_command_failed",
                            f"merge-base failed checking {cur_oid} -> {base_sha}: {anc.stderr.strip()}",
                        )
                    return cur_oid
                return run_git(bare_path, "rev-parse", "--verify", remote_ref).stdout.strip()
            finally:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)


def allocate_slot_resources(
    leases_dir: Path,
    repo_id: str,
    task_id: str,
    attempt_gen: int,
    config: CustodyConfig,
    read_lease_fn: Callable[[Path], LeaseReceipt],
) -> tuple[int, str]:
    """Allocate globally unique (PORT_BASE, PGDATABASE) across all non-reclaimed leases."""
    alloc_lock = leases_dir / ".resource-alloc.lock"
    digest = hashlib.sha256(f"{task_id}:{attempt_gen}".encode("utf-8")).hexdigest()
    digest_num = int(digest[:8], 16)
    with open(alloc_lock, "a+", encoding="utf-8") as lkf:
        fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
        try:
            used_ports: set[int] = set()
            used_dbs: set[str] = set()
            for lp in leases_dir.glob("*.json"):
                rec = read_lease_fn(lp)
                if rec.state != "reclaimed":
                    used_ports.add(rec.port_base)
                    used_dbs.add(rec.pg_database)
            idx = digest_num % config.port_modulus
            port_base = config.base_port + idx * config.port_stride
            for _ in range(config.port_modulus):
                if port_base not in used_ports:
                    break
                idx = (idx + 1) % config.port_modulus
                port_base = config.base_port + idx * config.port_stride
            else:
                raise WorkspaceRefusedError("resource_exhausted", "no free PORT_BASE available")
            pg_base = f"fm_{repo_id}_{digest[:10]}"
            pg_db = pg_base
            suffix = 1
            while pg_db in used_dbs:
                suffix += 1
                pg_db = f"{pg_base}_{suffix}"
            return port_base, pg_db
        finally:
            fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)


def write_info_exclude(git_dir: Path, expected_dev: int) -> None:
    """Atomically write .venv/, node_modules/, and .fm-slot-env.json to git info/exclude."""
    info_dir = git_dir / "info"
    mkdir_p_dirfd(str(info_dir), expected_dev=expected_dev)
    info_fd, _ = open_parent_dirfd(str(info_dir), expected_dev=expected_dev)
    try:
        write_atomic_dirfd(
            info_fd,
            "exclude",
            b".venv/\nnode_modules/\n.fm-slot-env.json\n",
            expected_dev=expected_dev,
        )
    finally:
        os.close(info_fd)


def rollback_bare_cache(
    resolved_root: str,
    bare_name: str,
    *,
    expected_dev: int,
    expected_parent_identity: tuple[int, int] | None = None,
) -> None:
    """Remove only local un-swapped bare-cache directory or leaf symlink on expected_dev."""
    repos_path = f"{resolved_root}/repos"
    try:
        repos_fd, fresh_parent_id = open_parent_dirfd(repos_path, expected_dev=expected_dev)
    except WorkspaceRefusedError:
        return
    try:
        if expected_parent_identity is not None and fresh_parent_id != expected_parent_identity:
            return
        try:
            st = os.lstat(bare_name, dir_fd=repos_fd)
        except FileNotFoundError:
            return
        if stat.S_ISLNK(st.st_mode):
            os.unlink(bare_name, dir_fd=repos_fd)
            return
        if st.st_dev != expected_dev:
            return
        rmtree_dirfd_confined(repos_fd, bare_name, expected_dev=expected_dev, make_writable=True)
    except OSError as exc:
        raise WorkspaceRefusedError("rollback_failed", f"bare-cache rollback failed for {bare_name!r}: {exc}") from exc
    finally:
        os.close(repos_fd)


def rollback_worktree_registration(
    resolved_bare: str,
    resolved_slot: str,
    *,
    branch: str,
    branch_existed_before: bool,
    admin_before: set[str],
    expected_dev: int,
    expected_parent_identity: tuple[int, int] | None = None,
) -> None:
    """Remove only this attempt's bare worktree admin entry, new branch ref, and local dir/leaf symlink without prune."""
    wt_root = f"{resolved_bare}/worktrees"
    try:
        wt_fd, _ = open_parent_dirfd(wt_root, expected_dev=expected_dev)
    except WorkspaceRefusedError:
        wt_fd = -1
    if wt_fd >= 0:
        try:
            for entry in sorted(os.listdir(wt_fd)):
                est = os.lstat(entry, dir_fd=wt_fd)
                if est.st_dev != expected_dev or not stat.S_ISDIR(est.st_mode) or stat.S_ISLNK(est.st_mode):
                    continue
                matched = entry not in admin_before
                if not matched:
                    entry_fd = open_dir_nofollow(entry, dir_fd=wt_fd)
                    try:
                        gd = read_regular_nofollow(entry_fd, "gitdir").decode("utf-8", errors="replace").strip()
                        if gd == f"{resolved_slot}/.git":
                            matched = True
                    except OSError:
                        pass
                    finally:
                        os.close(entry_fd)
                if matched:
                    rmtree_dirfd_confined(wt_fd, entry, expected_dev=expected_dev, make_writable=True)
        except OSError as exc:
            raise WorkspaceRefusedError("rollback_failed", f"worktree admin rollback failed: {exc}") from exc
        finally:
            os.close(wt_fd)

    if not branch_existed_before:
        has_br = run_git(Path(resolved_bare), "show-ref", "--verify", "--quiet", f"refs/heads/{branch}", check=False)
        if has_br.returncode == 0:
            del_res = run_git(Path(resolved_bare), "update-ref", "-d", f"refs/heads/{branch}", check=False)
            if del_res.returncode != 0:
                raise WorkspaceRefusedError(
                    "rollback_failed",
                    f"failed deleting rollback branch refs/heads/{branch}: {del_res.stderr.strip()}",
                )

    parent_dir = str(Path(resolved_slot).parent)
    slot_name = Path(resolved_slot).name
    try:
        p_fd, fresh_parent_id = open_parent_dirfd(parent_dir, expected_dev=expected_dev)
    except WorkspaceRefusedError:
        return
    try:
        if expected_parent_identity is not None and fresh_parent_id != expected_parent_identity:
            return
        try:
            sst = os.lstat(slot_name, dir_fd=p_fd)
        except FileNotFoundError:
            return
        if stat.S_ISLNK(sst.st_mode):
            os.unlink(slot_name, dir_fd=p_fd)
            return
        if sst.st_dev != expected_dev:
            return
        rmtree_dirfd_confined(p_fd, slot_name, expected_dev=expected_dev, make_writable=True)
    except OSError as exc:
        raise WorkspaceRefusedError("rollback_failed", f"local slot rollback failed for {resolved_slot!r}: {exc}") from exc
    finally:
        os.close(p_fd)


def is_landed_in_origin_main(wt: Path, origin_main_sha: str, receipt: LeaseReceipt) -> bool:
    """Return True when HEAD equals base_sha, is an ancestor of origin_main_sha, or matches squash PR diff."""
    head = run_git(wt, "rev-parse", "--verify", "HEAD").stdout.strip()
    if head == receipt.base_sha:
        return True
    anc = run_git(wt, "merge-base", "--is-ancestor", head, origin_main_sha, check=False)
    if anc.returncode == 0:
        return True
    if anc.returncode != 1:
        raise WorkspaceRefusedError("git_command_failed", f"merge-base failed on {head}: {anc.stderr.strip()}")
    if receipt.pr_merged:
        changed = run_git(wt, "diff", "--name-only", receipt.base_sha, head).stdout.splitlines()
        if changed:
            diff_vs_main = run_git(wt, "diff", head, origin_main_sha, "--", *changed).stdout.strip()
            if not diff_vs_main:
                return True
    return False


def create_quarantine_bundle_and_ref(bare_dir: Path, bundles_dir: Path, wt: Path, receipt: LeaseReceipt) -> tuple[str, str]:
    """Create and verify Git bundle + pin quarantine ref in bare cache before state transition."""
    head = run_git(wt, "rev-parse", "--verify", "HEAD").stdout.strip()
    qref = f"refs/fm/quarantine/{receipt.task_id}/g{receipt.attempt_gen}-{head[:12]}"
    bundle_path = bundles_dir / f"{receipt.task_id}-g{receipt.attempt_gen}-{head[:12]}.bundle"
    is_anc = run_git(wt, "merge-base", "--is-ancestor", receipt.base_sha, head, check=False)
    if is_anc.returncode == 0:
        run_git(wt, "bundle", "create", str(bundle_path), "HEAD", f"^{receipt.base_sha}")
    elif is_anc.returncode == 1:
        run_git(wt, "bundle", "create", str(bundle_path), "HEAD")
    else:
        raise WorkspaceRefusedError("git_command_failed", f"merge-base failed on {wt}: {is_anc.stderr.strip()}")
    run_git(bare_dir, "bundle", "verify", str(bundle_path))
    run_git(bare_dir, "update-ref", qref, head)
    return qref, str(bundle_path)


def reclaim_slot_files(bare_dir: Path, receipt: LeaseReceipt) -> None:
    """Remove clean dead slot worktree, tmpdir, and branch without chmoding 0o444 hardlinks."""
    wt = Path(receipt.worktree_path)
    run_git(bare_dir, "worktree", "remove", "--force", str(wt))
    if os.path.lexists(str(wt)):
        p_fd = open_dir_nofollow(str(wt.parent))
        try:
            rmtree_dirfd_confined(p_fd, wt.name, expected_dev=os.fstat(p_fd).st_dev, make_writable=False)
        finally:
            os.close(p_fd)
    tmp_p = Path(receipt.slot_tmpdir)
    if os.path.lexists(str(tmp_p)):
        tp_fd = open_dir_nofollow(str(tmp_p.parent))
        try:
            rmtree_dirfd_confined(tp_fd, tmp_p.name, expected_dev=os.fstat(tp_fd).st_dev, make_writable=False)
        finally:
            os.close(tp_fd)
    has_branch = run_git(bare_dir, "show-ref", "--verify", "--quiet", f"refs/heads/{receipt.branch}", check=False)
    if has_branch.returncode == 0:
        run_git(bare_dir, "branch", "-D", receipt.branch)
    elif has_branch.returncode != 1:
        raise WorkspaceRefusedError(
            "cleanup_failed",
            f"cannot inspect branch refs/heads/{receipt.branch}: {has_branch.stderr.strip()}",
        )


def write_slot_env_file(
    exact_slot: str,
    mount_dev: int,
    *,
    task_id: str,
    attempt_gen: int,
    port_base: int,
    pg_db: str,
    slot_tmpdir: Path,
    base_sha: str,
) -> None:
    """Atomically write .fm-slot-env.json via O_NOFOLLOW parent dir_fd on mount_dev."""
    slot_env = {
        "FM_TASK_ID": task_id,
        "FM_ATTEMPT_GEN": attempt_gen,
        "PORT_BASE": port_base,
        "PGDATABASE": pg_db,
        "TMPDIR": str(slot_tmpdir),
        "BASE_SHA": base_sha,
    }
    slot_fd, _ = open_parent_dirfd(exact_slot, expected_dev=mount_dev)
    try:
        write_atomic_dirfd(
            slot_fd, ".fm-slot-env.json", (json.dumps(slot_env, sort_keys=True) + "\n").encode("utf-8"), expected_dev=mount_dev
        )
    finally:
        os.close(slot_fd)


def revalidate_dir_tree(
    resolved_target: str,
    *,
    mount_info: MountSnapshot,
    pre_parent_id: tuple[int, int] | None,
    proc_mounts_text: str | None,
    platform_override: str | None,
    resolve_fn: Any,
    rollback_fn: Callable[[], None],
) -> tuple[int, int]:
    """Post-git revalidation wrapper that triggers rollback_fn on any mismatch."""
    if mount_info.mount_dev is None:
        raise WorkspaceRefusedError("mount_device_changed", f"missing mount device identity for {resolved_target!r}")
    plat = platform_override or sys.platform
    try:
        return revalidate_dir_tree_nofollow(
            resolved_target,
            expected_mount_dev=mount_info.mount_dev,
            expected_parent_identity=pre_parent_id,
            expected_fstype=mount_info.fstype,
            plat=plat,
            resolve_fn=resolve_fn,
            proc_mounts_text=proc_mounts_text,
        )
    except WorkspaceRefusedError:
        rollback_fn()
        raise
