#!/usr/bin/env python3
"""Cross-platform WorkspaceCustody deep module for isolated per-attempt Git worktrees."""

from __future__ import annotations

import argparse
from collections import deque
import dataclasses
import errno
import fcntl
import hashlib
import json
import os
from pathlib import Path
import re
import stat
import sys
import threading
from typing import Any
import uuid

_SELF_DIR = str(Path(__file__).resolve().parent)
if _SELF_DIR not in sys.path:
    sys.path.insert(0, _SELF_DIR)

from fm_workspace_custody_fs import (  # noqa: E402
    PATH_LOOKUP_LIMITS,
    DarwinAPFSAdapter,
    MountSnapshot,
    WSL2Ext4Adapter,
    WorkspaceRefusedError,
    is_pid_alive,
    is_strict_int,
    mkdir_p_dirfd,
    open_dir_nofollow,
    open_parent_dirfd,
    read_regular_nofollow,
    resolve_mount_snapshot,
    rewrite_slot_bin_shebangs,
    rmtree_dirfd_confined,
    run_git,
    strict_json_loads,
    validate_seed_relocatability,
    write_atomic_dirfd,
)
from fm_workspace_custody_ops import (  # noqa: E402
    CustodyConfig,
    LeaseReceipt,
    SeedBuilder,
    advance_origin_default_monotonic,
    allocate_slot_resources,
    build_default_seed,
    create_quarantine_bundle_and_ref,
    is_landed_in_origin_main,
    parse_lease_dict,
    reclaim_slot_files,
    revalidate_dir_tree,
    rollback_bare_cache,
    rollback_worktree_registration,
    write_info_exclude,
    write_slot_env_file,
)

__all__ = [
    "CustodyConfig",
    "DarwinAPFSAdapter",
    "LeaseReceipt",
    "SeedBuilder",
    "WSL2Ext4Adapter",
    "WorkspaceCustody",
    "WorkspaceRefusedError",
    "_resolve_path_for_mount_check",
    "main",
]


def _resolve_path_for_mount_check(
    target_path: str | Path,
    *,
    platform_override: str | None = None,
) -> tuple[str, str]:
    """Resolve '..', '.', and symlinks left-to-right (POSIX path_lookupat order) before mount check."""
    raw = str(target_path)
    if not raw or not raw.strip():
        raise WorkspaceRefusedError("unresolvable_path", "target path is empty")
    slash_norm = raw.replace("\\", "/")
    low_norm = slash_norm.lower()
    if low_norm.startswith(("//wsl$/", "//wsl.localhost/")) or low_norm in ("//wsl$", "//wsl.localhost"):
        return slash_norm, slash_norm

    plat = platform_override or sys.platform
    queue = deque(p for p in slash_norm.split("/") if p and p != ".")
    if slash_norm.startswith("/"):
        stack: list[str] = []
    else:
        cwd_real = os.path.realpath(os.getcwd()).replace("\\", "/")
        stack = [p for p in cwd_real.split("/") if p]

    hops = 0
    while queue:
        comp = queue.popleft()
        if comp == ".":
            continue
        if comp == "..":
            if stack:
                stack.pop()
            continue
        stack.append(comp)
        candidate = "/" + "/".join(stack)
        try:
            st = os.lstat(candidate)
        except FileNotFoundError:
            continue
        except NotADirectoryError as exc:
            raise WorkspaceRefusedError("unresolvable_path", f"non-directory parent resolving {candidate!r}: {exc}") from exc
        except OSError as exc:
            if exc.errno == errno.ELOOP:
                raise WorkspaceRefusedError("symlink_loop", f"symlink loop resolving {raw!r}") from exc
            raise WorkspaceRefusedError("unresolvable_path", f"cannot inspect {candidate!r}: {exc}") from exc
        if stat.S_ISLNK(st.st_mode):
            try:
                link_target = os.readlink(candidate).replace("\\", "/")
            except OSError as exc:
                raise WorkspaceRefusedError("unresolvable_path", f"cannot readlink {candidate!r}: {exc}") from exc
            if sys.platform == "darwin" and plat == "linux" and candidate == "/home" and "System/Volumes/Data" in link_target:
                continue
            hops += 1
            if hops > PATH_LOOKUP_LIMITS["symlink_hops"]:
                raise WorkspaceRefusedError("symlink_loop", f"symlink loop resolving {raw!r}")
            lt_low = link_target.lower()
            if lt_low.startswith(("//wsl$/", "//wsl.localhost/")) or lt_low in ("//wsl$", "//wsl.localhost"):
                return slash_norm, link_target
            target_parts = [p for p in link_target.split("/") if p]
            if link_target.startswith("/"):
                stack.clear()
            else:
                stack.pop()
            for tp in reversed(target_parts):
                queue.appendleft(tp)

    return slash_norm, "/" + "/".join(stack)


class WorkspaceCustody:
    """Deep module owning bare object caching, OS mount checks, seed relocation, and 5-mode crash custody."""

    def __init__(
        self,
        root_dir: Path,
        upstream_url: str,
        repo_id: str = "vernant",
        config: CustodyConfig | None = None,
    ) -> None:
        self.root_dir = Path(root_dir)
        self.upstream_url = upstream_url
        self.repo_id = repo_id
        self.config = config or CustodyConfig()
        self.bare_dir = self.root_dir / "repos" / f"{repo_id}.git"
        self.workspaces_dir = self.root_dir / "workspaces" / repo_id
        self.seeds_dir = self.root_dir / "seeds" / repo_id
        self.leases_dir = self.root_dir / "leases" / repo_id
        self.bundles_dir = self.root_dir / "quarantine-bundles" / repo_id
        self._mu = threading.RLock()
        self._cache_lock = threading.Lock()
        self._origin_lock = threading.Lock()
        self._seed_locks: dict[str, threading.Lock] = {}
        self._task_locks: dict[str, threading.Lock] = {}

    def _seed_thread_lock(self, deps_key: str) -> threading.Lock:
        with self._mu:
            lk = self._seed_locks.get(deps_key)
            if lk is None:
                lk = threading.Lock()
                self._seed_locks[deps_key] = lk
            return lk

    def _task_thread_lock(self, task_id: str) -> threading.Lock:
        with self._mu:
            lk = self._task_locks.get(task_id)
            if lk is None:
                lk = threading.Lock()
                self._task_locks[task_id] = lk
            return lk

    def _verify_filesystem_info(
        self,
        target_path: str | Path,
        *,
        proc_mounts_text: str | None = None,
        platform_override: str | None = None,
    ) -> MountSnapshot:
        return resolve_mount_snapshot(
            target_path,
            resolve_fn=_resolve_path_for_mount_check,
            proc_mounts_text=proc_mounts_text,
            platform_override=platform_override,
        )

    def verify_filesystem(
        self,
        target_path: str | Path,
        *,
        proc_mounts_text: str | None = None,
        platform_override: str | None = None,
    ) -> tuple[str, str]:
        """Validate target workspace filesystem and return (fs_type, seed_strategy)."""
        snap = self._verify_filesystem_info(
            target_path, proc_mounts_text=proc_mounts_text, platform_override=platform_override
        )
        return snap.fstype, snap.seed_strategy

    def _enforce_no_local_main(self, bare_path: Path) -> None:
        for candidate in {f"refs/heads/{self.config.default_branch}", "refs/heads/main"}:
            if run_git(bare_path, "show-ref", "--verify", "--quiet", candidate, check=False).returncode == 0:
                raise WorkspaceRefusedError("bare_local_main_forbidden", f"bare cache {bare_path} holds {candidate}")

    def ensure_bare_cache(
        self,
        *,
        proc_mounts_text: str | None = None,
        platform_override: str | None = None,
    ) -> None:
        """Initialize or verify bare object cache under dir_fd O_NOFOLLOW custody bounds."""
        mount_info = self._verify_filesystem_info(
            self.root_dir, proc_mounts_text=proc_mounts_text, platform_override=platform_override
        )
        assert mount_info.mount_dev is not None
        resolved_root = mount_info.resolved_path
        with self._cache_lock:
            for sub in (
                f"{resolved_root}/repos",
                f"{resolved_root}/workspaces/{self.repo_id}",
                f"{resolved_root}/seeds/{self.repo_id}",
                f"{resolved_root}/leases/{self.repo_id}",
                f"{resolved_root}/quarantine-bundles/{self.repo_id}",
            ):
                mkdir_p_dirfd(sub, expected_dev=mount_info.mount_dev)

            repos_fd, _ = open_parent_dirfd(f"{resolved_root}/repos", expected_dev=mount_info.mount_dev)
            lock_fd = os.open(
                f".{self.repo_id}.init.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o644, dir_fd=repos_fd
            )
            os.close(repos_fd)
            with os.fdopen(lock_fd, "a+", encoding="utf-8") as lkf:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
                try:
                    bare_name = f"{self.repo_id}.git"
                    exact_bare = f"{resolved_root}/repos/{bare_name}"
                    bare_path = Path(exact_bare)
                    repos_fd, pre_repos_id = open_parent_dirfd(f"{resolved_root}/repos", expected_dev=mount_info.mount_dev)
                    try:
                        try:
                            bare_stat = os.lstat(bare_name, dir_fd=repos_fd)
                            exists_ok = True
                        except FileNotFoundError:
                            bare_stat = None
                            exists_ok = False
                        if exists_ok and bare_stat is not None:
                            if stat.S_ISLNK(bare_stat.st_mode) or bare_stat.st_dev != mount_info.mount_dev:
                                raise WorkspaceRefusedError("mount_device_changed", f"bare cache {exact_bare!r} is swapped")
                    finally:
                        os.close(repos_fd)

                    def _bare_rollback() -> None:
                        rollback_bare_cache(
                            resolved_root,
                            bare_name,
                            expected_dev=mount_info.mount_dev or 0,
                            expected_parent_identity=pre_repos_id,
                        )

                    if not exists_ok or not (bare_path / "HEAD").is_file():
                        if exists_ok:
                            _bare_rollback()
                        run_git(Path(resolved_root), "init", "--bare", "--quiet", exact_bare)
                        revalidate_dir_tree(
                            exact_bare,
                            mount_info=mount_info,
                            pre_parent_id=pre_repos_id,
                            proc_mounts_text=proc_mounts_text,
                            platform_override=platform_override,
                            resolve_fn=_resolve_path_for_mount_check,
                            rollback_fn=_bare_rollback,
                        )
                        run_git(bare_path, "remote", "add", "origin", self.upstream_url)
                        run_git(bare_path, "config", "remote.origin.fetch", "+refs/heads/*:refs/remotes/origin/*")
                    else:
                        revalidate_dir_tree(
                            exact_bare,
                            mount_info=mount_info,
                            pre_parent_id=pre_repos_id,
                            proc_mounts_text=proc_mounts_text,
                            platform_override=platform_override,
                            resolve_fn=_resolve_path_for_mount_check,
                            rollback_fn=lambda: None,
                        )
                    self._enforce_no_local_main(bare_path)
                    write_info_exclude(bare_path, mount_info.mount_dev)
                finally:
                    fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

    def _validate_and_seal_seed(self, tmp_seed: Path, deps_key: str) -> None:
        venv_root = tmp_seed / ".venv"
        if not (venv_root / "pyvenv.cfg").is_file():
            raise WorkspaceRefusedError("seed_incomplete", f"seed {tmp_seed} missing .venv/pyvenv.cfg")
        validate_seed_relocatability(venv_root)
        (tmp_seed / ".sealed").write_text(deps_key + "\n", encoding="utf-8")

    def _ensure_seed_for_lock(self, base_sha: str, *, resolved_root: str | None = None) -> tuple[Path, str]:
        bare_path = Path(resolved_root) / "repos" / f"{self.repo_id}.git" if resolved_root else self.bare_dir
        seeds_dir = Path(resolved_root) / "seeds" / self.repo_id if resolved_root else self.seeds_dir
        lock_blob = run_git(bare_path, "cat-file", "blob", f"{base_sha}:uv.lock", check=False)
        if lock_blob.returncode == 0:
            lock_bytes = lock_blob.stdout.encode("utf-8")
        else:
            pyp_blob = run_git(bare_path, "cat-file", "blob", f"{base_sha}:pyproject.toml", check=False)
            lock_bytes = pyp_blob.stdout.encode("utf-8") if pyp_blob.returncode == 0 else b"default-lock"
        deps_key = hashlib.sha256(lock_bytes).hexdigest()[:16]
        seed_dir = seeds_dir / deps_key
        sealed_marker = seed_dir / ".sealed"
        if sealed_marker.is_file() and not sealed_marker.is_symlink():
            return seed_dir, deps_key

        with self._seed_thread_lock(deps_key):
            seeds_dir.mkdir(parents=True, exist_ok=True)
            with open(seeds_dir / f".{deps_key}.build.lock", "a+", encoding="utf-8") as lkf:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
                try:
                    if sealed_marker.is_file() and not sealed_marker.is_symlink():
                        return seed_dir, deps_key
                    seeds_fd = open_dir_nofollow(str(seeds_dir))
                    try:
                        seeds_dev = os.fstat(seeds_fd).st_dev
                        for entry in sorted(os.listdir(seeds_fd)):
                            if entry.startswith(f".building-{deps_key}-"):
                                rmtree_dirfd_confined(seeds_fd, entry, expected_dev=seeds_dev, make_writable=True)
                        if os.path.lexists(str(seed_dir)):
                            rmtree_dirfd_confined(seeds_fd, deps_key, expected_dev=seeds_dev, make_writable=True)
                    finally:
                        os.close(seeds_fd)

                    tmp_seed = seeds_dir / f".building-{deps_key}-{os.getpid()}-{threading.get_ident()}"
                    if self.config.seed_builder is not None:
                        self.config.seed_builder(tmp_seed, bare_path, base_sha, deps_key)
                    else:
                        build_default_seed(tmp_seed, deps_key, self.config.python_executable)
                    self._validate_and_seal_seed(tmp_seed, deps_key)
                    os.replace(str(tmp_seed), str(seed_dir))
                finally:
                    fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)
        return seed_dir, deps_key

    def _attach_seed(self, seed_dir: Path, slot_path: Path, strategy: str) -> str:
        sealed = seed_dir / ".sealed"
        if not sealed.is_file() or sealed.is_symlink():
            raise WorkspaceRefusedError("unsealed_seed", f"seed {seed_dir} lacks .sealed marker")
        dst_venv = slot_path / ".venv"
        adapter = DarwinAPFSAdapter() if strategy == "apfs_clonefile_cow" else WSL2Ext4Adapter()
        actual = adapter.attach(seed_dir / ".venv", dst_venv)
        rewrite_slot_bin_shebangs(dst_venv)
        return actual

    def _lease_path(self, task_id: str, attempt_gen: int = 1) -> Path:
        return self.leases_dir / f"{task_id}--g{attempt_gen}.json"

    def _task_lease_files(self, task_id: str) -> list[Path]:
        files: list[tuple[int, Path]] = []
        for p in self.leases_dir.glob(f"{task_id}--g*.json"):
            m = re.fullmatch(re.escape(task_id) + r"--g(\d+)", p.stem)
            if m:
                files.append((int(m.group(1)), p))
        files.sort(key=lambda pair: pair[0])
        return [p for _, p in files]

    def _read_lease_file(self, path: Path) -> LeaseReceipt:
        p_fd = open_dir_nofollow(str(path.parent))
        try:
            raw = read_regular_nofollow(p_fd, path.name).decode("utf-8")
        except (OSError, UnicodeDecodeError) as exc:
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"cannot read lease {path}: {exc}") from exc
        finally:
            os.close(p_fd)
        try:
            return parse_lease_dict(strict_json_loads(raw))
        except ValueError as exc:
            raise WorkspaceRefusedError("corrupt_lease_receipt", f"invalid JSON in {path}: {exc}") from exc

    def _write_lease(self, receipt: LeaseReceipt) -> None:
        path = self._lease_path(receipt.task_id, receipt.attempt_gen)
        p_fd = open_dir_nofollow(str(path.parent))
        try:
            dev = os.fstat(p_fd).st_dev
            payload = (json.dumps(dataclasses.asdict(receipt), indent=2, sort_keys=True) + "\n").encode("utf-8")
            write_atomic_dirfd(p_fd, path.name, payload, expected_dev=dev)
        finally:
            os.close(p_fd)

    def read_lease(self, task_id: str, attempt_gen: int | None = None) -> LeaseReceipt:
        if attempt_gen is not None:
            return self._read_lease_file(self._lease_path(task_id, attempt_gen))
        candidates = self._task_lease_files(task_id)
        if candidates:
            return self._read_lease_file(candidates[-1])
        return self._read_lease_file(self.leases_dir / f"{task_id}.json")

    def _allocate_slot_resources(self, task_id: str, attempt_gen: int, _slot_tmpdir: Path) -> tuple[int, str]:
        return allocate_slot_resources(
            self.leases_dir, self.repo_id, task_id, attempt_gen, self.config, self._read_lease_file
        )

    def verify_ready(self, receipt: LeaseReceipt, *, resumed: bool = False) -> None:
        """Fail closed unless slot dir, branch, HEAD ancestry, clean tree, runnable .venv, and env JSON hold."""
        wt = Path(receipt.worktree_path)
        if not wt.is_dir() or wt.is_symlink():
            raise WorkspaceRefusedError("worktree_missing", f"{wt} does not exist as a directory")
        head = run_git(wt, "rev-parse", "--verify", "HEAD").stdout.strip()
        cur_branch = run_git(wt, "branch", "--show-current").stdout.strip()
        if cur_branch != receipt.branch:
            raise WorkspaceRefusedError("branch_mismatch", f"expected {receipt.branch}, got {cur_branch}")
        if head != receipt.base_sha:
            anc = run_git(wt, "merge-base", "--is-ancestor", receipt.base_sha, head, check=False)
            if anc.returncode != 0:
                raise WorkspaceRefusedError("base_mismatch", f"HEAD {head} does not descend from {receipt.base_sha}")
        if not resumed:
            status = run_git(wt, "status", "--porcelain=v1", "--untracked-files=all").stdout.strip()
            if status:
                raise WorkspaceRefusedError("dirty_on_admission", f"worktree dirty at fresh admission: {status}")
        venv = wt / ".venv"
        if not venv.is_dir() or venv.is_symlink() or not (venv / "pyvenv.cfg").is_file():
            raise WorkspaceRefusedError("seed_incomplete", ".venv/pyvenv.cfg missing")
        py_ok = any(os.access(venv / "bin" / name, os.X_OK) for name in ("python3", "python"))
        sp_ok = any(
            p.is_dir() and any(p.iterdir())
            for lib_name in ("lib", "lib64")
            for p in (venv / lib_name).glob("python*/site-packages")
        )
        if not py_ok or not sp_ok:
            raise WorkspaceRefusedError("seed_incomplete", ".venv missing runnable interpreter or populated site-packages")
        env_path = wt / ".fm-slot-env.json"
        if not env_path.is_file() or env_path.is_symlink():
            raise WorkspaceRefusedError("env_missing", ".fm-slot-env.json missing")
        try:
            env_obj = strict_json_loads(env_path.read_text(encoding="utf-8"))
        except (OSError, ValueError) as exc:
            raise WorkspaceRefusedError("env_missing", f".fm-slot-env.json invalid: {exc}") from exc
        if not isinstance(env_obj, dict) or "PORT_BASE" not in env_obj or "PGDATABASE" not in env_obj:
            raise WorkspaceRefusedError("env_missing", ".fm-slot-env.json missing PORT_BASE or PGDATABASE")

    def _reconcile_lease_locked(self, receipt: LeaseReceipt, origin_main: str) -> str:
        """Reconcile one lease record while holding per-task lock; returns outcome bucket."""
        if receipt.state == "reclaimed":
            return "reclaimed_merged"
        wt = Path(receipt.worktree_path)
        if receipt.state == "active" and is_pid_alive(receipt.holder_pid):
            return "protected_active"
        if not wt.exists():
            receipt.state = "reclaimed"
            self._write_lease(receipt)
            return "reclaimed_merged"
        if run_git(wt, "status", "--porcelain=v1", "--untracked-files=all").stdout.strip():
            receipt.state = "quarantined_dirty"
            self._write_lease(receipt)
            return "quarantined_dirty"
        if not is_landed_in_origin_main(wt, origin_main, receipt):
            qref, bundle_path = create_quarantine_bundle_and_ref(self.bare_dir, self.bundles_dir, wt, receipt)
            receipt.state = "quarantined_unlanded"
            receipt.quarantine_ref = qref
            receipt.quarantine_bundle = bundle_path
            self._write_lease(receipt)
            return "quarantined_unlanded"
        reclaim_slot_files(self.bare_dir, receipt)
        receipt.state = "reclaimed"
        self._write_lease(receipt)
        return "reclaimed_merged"

    def acquire(
        self,
        task_id: str,
        *,
        branch: str | None = None,
        attempt_gen: int = 1,
        holder_pid: int | None = None,
        proc_mounts_text: str | None = None,
        platform_override: str | None = None,
        target_path_override: Path | None = None,
    ) -> LeaseReceipt:
        """Acquire or resume an isolated per-attempt worktree slot under generation and PID fencing."""
        if not task_id or "/" in task_id or ".." in task_id or task_id.startswith(".") or any(ord(c) < 32 for c in task_id):
            raise WorkspaceRefusedError("invalid_task_id", f"invalid task_id {task_id!r}")
        if not is_strict_int(attempt_gen) or attempt_gen < 1:
            raise WorkspaceRefusedError("stale_attempt_generation", f"invalid attempt_gen={attempt_gen!r}")
        effective_pid = holder_pid if holder_pid is not None else os.getpid()
        if not is_strict_int(effective_pid) or effective_pid <= 0:
            raise WorkspaceRefusedError("invalid_holder_pid", f"invalid holder_pid={effective_pid!r}")

        default_branch = self.config.default_branch
        if branch is not None and branch in (default_branch, f"refs/heads/{default_branch}", "main", "refs/heads/main"):
            raise WorkspaceRefusedError("main_branch_forbidden", f"cannot check out default branch {branch!r}")

        root_info = self._verify_filesystem_info(
            self.root_dir, proc_mounts_text=proc_mounts_text, platform_override=platform_override
        )
        slot_info = (
            self._verify_filesystem_info(
                target_path_override, proc_mounts_text=proc_mounts_text, platform_override=platform_override
            )
            if target_path_override is not None
            else root_info
        )
        self.ensure_bare_cache(proc_mounts_text=proc_mounts_text, platform_override=platform_override)

        resolved_root = root_info.resolved_path
        bare_path = Path(resolved_root) / "repos" / f"{self.repo_id}.git"
        task_lock_path = Path(resolved_root) / "leases" / self.repo_id / f".{task_id}.lock"
        with self._task_thread_lock(task_id):
            with open(task_lock_path, "a+", encoding="utf-8") as lkf:
                fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
                try:
                    existing = [self._read_lease_file(p) for p in self._task_lease_files(task_id)]
                    max_gen = max((r.attempt_gen for r in existing), default=0)
                    if attempt_gen < max_gen:
                        raise WorkspaceRefusedError("stale_attempt_generation", f"{task_id} gen={attempt_gen} < {max_gen}")
                    for other in existing:
                        if other.attempt_gen != attempt_gen and other.state == "active" and is_pid_alive(other.holder_pid):
                            raise WorkspaceRefusedError("active_lease_conflict", f"{task_id} gen={other.attempt_gen} active")
                    exact = next((r for r in existing if r.attempt_gen == attempt_gen), None)
                    if exact is not None:
                        if exact.state == "active" and Path(exact.worktree_path).is_dir():
                            alive = is_pid_alive(exact.holder_pid)
                            if alive and exact.holder_pid != effective_pid:
                                raise WorkspaceRefusedError("active_lease_conflict", f"{task_id} held by pid={exact.holder_pid}")
                            self.verify_ready(exact, resumed=True)
                            if not alive or exact.holder_pid != effective_pid:
                                exact.holder_pid = effective_pid
                                exact.lease_nonce = uuid.uuid4().hex[:16]
                                self._write_lease(exact)
                            return exact
                        raise WorkspaceRefusedError("stale_attempt_generation", f"{task_id} gen={attempt_gen} is {exact.state}")

                    priv_ref = f"refs/fm/spawn-base/{task_id}-{attempt_gen}-{os.getpid()}-{threading.get_ident()}"
                    try:
                        run_git(bare_path, "fetch", "--quiet", "--no-tags", "origin", f"{default_branch}:{priv_ref}")
                        base_sha = run_git(bare_path, "rev-parse", "--verify", f"{priv_ref}^{{commit}}").stdout.strip()
                        origin_main_sha = advance_origin_default_monotonic(
                            bare_path, default_branch, base_sha, self._origin_lock
                        )
                    finally:
                        run_git(bare_path, "update-ref", "-d", priv_ref, check=False)

                    for prior in existing:
                        if prior.attempt_gen < attempt_gen and prior.state != "reclaimed":
                            self._reconcile_lease_locked(prior, origin_main_sha)

                    task_branch = branch or (f"fm/{task_id}" if attempt_gen == 1 else f"fm/{task_id}-g{attempt_gen}")
                    run_git(bare_path, "check-ref-format", "--branch", task_branch)
                    for prior in existing:
                        if prior.attempt_gen < attempt_gen and prior.state != "reclaimed" and prior.branch == task_branch:
                            raise WorkspaceRefusedError("branch_in_use_by_prior_generation", f"branch {task_branch} in use")

                    seed_dir, _ = self._ensure_seed_for_lock(base_sha, resolved_root=resolved_root)
                    exact_slot = (
                        slot_info.resolved_path
                        if target_path_override is not None
                        else f"{resolved_root}/workspaces/{self.repo_id}/{task_id}--g{attempt_gen}"
                    )
                    slot_parent, slot_leaf = str(Path(exact_slot).parent), Path(exact_slot).name
                    assert slot_info.mount_dev is not None
                    mkdir_p_dirfd(slot_parent, expected_dev=slot_info.mount_dev)
                    p_fd, pre_parent_id = open_parent_dirfd(slot_parent, expected_dev=slot_info.mount_dev)
                    try:
                        try:
                            os.lstat(slot_leaf, dir_fd=p_fd)
                            raise WorkspaceRefusedError("mount_device_changed", f"slot {exact_slot!r} exists pre-create")
                        except FileNotFoundError:
                            pass
                    finally:
                        os.close(p_fd)

                    wt_admin_dir = bare_path / "worktrees"
                    admin_before = {p.name for p in wt_admin_dir.iterdir()} if wt_admin_dir.is_dir() else set()
                    branch_existed_before = (
                        run_git(bare_path, "show-ref", "--verify", "--quiet", f"refs/heads/{task_branch}", check=False).returncode
                        == 0
                    )

                    def _do_rollback() -> None:
                        rollback_worktree_registration(
                            str(bare_path),
                            exact_slot,
                            branch=task_branch,
                            branch_existed_before=branch_existed_before,
                            admin_before=admin_before,
                            expected_dev=slot_info.mount_dev or 0,
                            expected_parent_identity=pre_parent_id,
                        )

                    add_res = run_git(
                        bare_path, "-c", "core.hooksPath=/dev/null", "worktree", "add", "--quiet", "-B",
                        task_branch, exact_slot, base_sha, check=False,
                    )
                    if add_res.returncode != 0:
                        _do_rollback()
                        raise WorkspaceRefusedError("git_command_failed", (add_res.stderr or add_res.stdout).strip())

                    revalidate_dir_tree(
                        exact_slot,
                        mount_info=slot_info,
                        pre_parent_id=pre_parent_id,
                        proc_mounts_text=proc_mounts_text,
                        platform_override=platform_override,
                        resolve_fn=_resolve_path_for_mount_check,
                        rollback_fn=_do_rollback,
                    )

                    slot_path = Path(exact_slot)
                    slot_tmpdir = Path(f"{exact_slot}.tmp")
                    mkdir_p_dirfd(str(slot_tmpdir), expected_dev=slot_info.mount_dev)
                    actual_strategy = self._attach_seed(seed_dir, slot_path, slot_info.seed_strategy)

                    git_dir = Path(run_git(slot_path, "rev-parse", "--path-format=absolute", "--git-dir").stdout.strip())
                    assert root_info.mount_dev is not None
                    write_info_exclude(git_dir, root_info.mount_dev)

                    port_base, pg_db = self._allocate_slot_resources(task_id, attempt_gen, slot_tmpdir)
                    write_slot_env_file(
                        exact_slot,
                        slot_info.mount_dev,
                        task_id=task_id,
                        attempt_gen=attempt_gen,
                        port_base=port_base,
                        pg_db=pg_db,
                        slot_tmpdir=slot_tmpdir,
                        base_sha=base_sha,
                    )

                    receipt = LeaseReceipt(
                        task_id=task_id,
                        attempt_gen=attempt_gen,
                        repo_id=self.repo_id,
                        branch=task_branch,
                        base_sha=base_sha,
                        worktree_path=exact_slot,
                        state="active",
                        fs_type=slot_info.fstype,
                        seed_strategy=actual_strategy,
                        port_base=port_base,
                        pg_database=pg_db,
                        slot_tmpdir=str(slot_tmpdir),
                        holder_pid=effective_pid,
                        lease_nonce=uuid.uuid4().hex[:16],
                    )
                    self.verify_ready(receipt)
                    self._write_lease(receipt)
                    return receipt
                finally:
                    fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

    def sweep(
        self,
        *,
        _pre_lock_hook: Any | None = None,
        proc_mounts_text: str | None = None,
        platform_override: str | None = None,
    ) -> dict[str, list[str]]:
        """Reconcile all leases via OS PID liveness under the per-task lock shared with acquire()."""
        self._verify_filesystem_info(self.root_dir, proc_mounts_text=proc_mounts_text, platform_override=platform_override)
        default_branch = self.config.default_branch
        sweep_ref = f"refs/fm/sweep-base/{os.getpid()}-{threading.get_ident()}"
        try:
            run_git(self.bare_dir, "fetch", "--quiet", "--no-tags", "origin", f"{default_branch}:{sweep_ref}")
            fetched_sha = run_git(self.bare_dir, "rev-parse", "--verify", f"{sweep_ref}^{{commit}}").stdout.strip()
            origin_main = advance_origin_default_monotonic(self.bare_dir, default_branch, fetched_sha, self._origin_lock)
        finally:
            run_git(self.bare_dir, "update-ref", "-d", sweep_ref, check=False)

        outcomes: dict[str, list[str]] = {
            "protected_active": [],
            "quarantined_dirty": [],
            "quarantined_unlanded": [],
            "reclaimed_merged": [],
            "leaked_merged": [],
        }

        for lease_file in sorted(self.leases_dir.glob("*.json")):
            task_key = re.sub(r"--g\d+$", "", lease_file.stem)
            if _pre_lock_hook is not None:
                _pre_lock_hook(task_key)
            task_lock_path = self.leases_dir / f".{task_key}.lock"
            with self._task_thread_lock(task_key):
                with open(task_lock_path, "a+", encoding="utf-8") as lkf:
                    fcntl.flock(lkf.fileno(), fcntl.LOCK_EX)
                    try:
                        if not os.path.lexists(str(lease_file)):
                            continue
                        receipt = self._read_lease_file(lease_file)
                        if receipt.state == "reclaimed":
                            continue
                        bucket = self._reconcile_lease_locked(receipt, origin_main)
                        outcomes[bucket].append(receipt.task_id)
                    finally:
                        fcntl.flock(lkf.fileno(), fcntl.LOCK_UN)

        run_git(self.bare_dir, "worktree", "prune")
        return outcomes


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description="Verify host filesystem eligibility for Firstmate WorkspaceCustody.")
    parser.add_argument("--verify-mount", required=True, metavar="PATH", help="Target workspace path to verify")
    args = parser.parse_args(argv)
    custody = WorkspaceCustody(Path(args.verify_mount), upstream_url="")
    try:
        fs_type, strategy = custody.verify_filesystem(args.verify_mount)
    except WorkspaceRefusedError as exc:
        print(f"workspace-custody refused ({exc.code}): {exc.detail}", file=sys.stderr)
        return 1
    print(f"ok: fs={fs_type} strategy={strategy}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
