#!/usr/bin/env python3
"""Low-level OS mount verification, dir_fd O_NOFOLLOW custody primitives, and venv seed adapters."""

from __future__ import annotations

import ctypes
import ctypes.util
from dataclasses import dataclass
import errno
import json
import os
from pathlib import Path
import re
import shlex
import shutil
import stat
import subprocess
import sys
from typing import Any

PATH_LOOKUP_LIMITS = {"symlink_hops": 40}
APPROVED_LINUX_FS = frozenset({"ext4", "btrfs", "xfs"})
APPROVED_DARWIN_FS = frozenset({"apfs"})
FORBIDDEN_CROSS_OS_FS = frozenset({"drvfs", "9p", "ntfs", "vfat", "exfat", "cifs", "smbfs"})
WSL_DRV_PREFIX_RE = re.compile(r"^/mnt/[A-Za-z](?:/|$)")
_GIT_ENV_STRIP = ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")


class WorkspaceRefusedError(RuntimeError):
    """Fail-closed custody refusal carrying a machine-readable reason code."""

    def __init__(self, code: str, detail: str) -> None:
        super().__init__(f"{code}: {detail}")
        self.code = code
        self.detail = detail


@dataclass(frozen=True)
class MountSnapshot:
    fstype: str
    seed_strategy: str
    mount_dev: int | None
    resolved_path: str
    parent_identity: tuple[int, int] | None


def is_strict_int(value: object) -> bool:
    """Return True only for genuine integers, rejecting bool values."""
    return isinstance(value, int) and not isinstance(value, bool)


def _reject_json_constant(token: str) -> None:
    raise ValueError(f"non-standard JSON constant {token!r} is not allowed")


def _reject_duplicate_keys(pairs: list[tuple[str, Any]]) -> dict[str, Any]:
    out: dict[str, Any] = {}
    for key, val in pairs:
        if key in out:
            raise ValueError(f"duplicate JSON object key {key!r}")
        out[key] = val
    return out


def strict_json_loads(text: str) -> Any:
    """Parse strict RFC 8259 JSON without duplicate keys or NaN/Infinity."""
    return json.loads(
        text,
        object_pairs_hook=_reject_duplicate_keys,
        parse_constant=_reject_json_constant,
    )


def clean_git_env() -> dict[str, str]:
    env = {k: v for k, v in os.environ.items() if k not in _GIT_ENV_STRIP}
    env["GIT_NO_REPLACE_OBJECTS"] = "1"
    env["GIT_GRAFT_FILE"] = os.devnull
    return env


def run_git(cwd: Path, *args: str, check: bool = True) -> subprocess.CompletedProcess[str]:
    proc = subprocess.run(
        ["git", "-C", str(cwd), *args],
        capture_output=True,
        text=True,
        check=False,
        env=clean_git_env(),
    )
    if check and proc.returncode != 0:
        detail = (proc.stderr or proc.stdout).strip() or f"exit {proc.returncode}"
        raise WorkspaceRefusedError("git_command_failed", f"git {' '.join(args)} failed in {cwd}: {detail}")
    return proc


def unescape_proc_mount_field(raw: str) -> str:
    """Decode Linux /proc/mounts octal escapes (\\040, \\011, \\012, \\134, UTF-8)."""
    return re.sub(
        rb"\\([0-7]{3})",
        lambda m: bytes([int(m.group(1), 8)]),
        raw.encode("utf-8", errors="surrogateescape"),
    ).decode("utf-8", errors="replace")


def is_pid_alive(pid: int | None) -> bool:
    """Probe real OS PID liveness, reaping zombie children first."""
    if not is_strict_int(pid) or pid is None or pid <= 0:
        return False
    try:
        waited_pid, _status = os.waitpid(pid, os.WNOHANG)
        if waited_pid == pid:
            return False
    except OSError:
        pass
    try:
        os.kill(pid, 0)
        return True
    except ProcessLookupError:
        return False
    except PermissionError:
        return True


class _DarwinStatfs64(ctypes.Structure):
    _fields_ = [
        ("f_bsize", ctypes.c_uint32),
        ("f_iosize", ctypes.c_int32),
        ("f_blocks", ctypes.c_uint64),
        ("f_bfree", ctypes.c_uint64),
        ("f_bavail", ctypes.c_uint64),
        ("f_files", ctypes.c_uint64),
        ("f_ffree", ctypes.c_uint64),
        ("f_fsid", ctypes.c_int32 * 2),
        ("f_owner", ctypes.c_uint32),
        ("f_type", ctypes.c_uint32),
        ("f_flags", ctypes.c_uint32),
        ("f_fssubtype", ctypes.c_uint32),
        ("f_fstypename", ctypes.c_char * 16),
        ("f_mntonname", ctypes.c_char * 1024),
        ("f_mntfromname", ctypes.c_char * 1024),
        ("f_flags_ext", ctypes.c_uint32),
        ("f_reserved", ctypes.c_uint32 * 7),
    ]


_DARWIN_LIBC: ctypes.CDLL | None = None


def darwin_fstatfs_fstype(fd: int) -> str:
    """Read kernel filesystem type name from an open directory descriptor on macOS."""
    global _DARWIN_LIBC
    if _DARWIN_LIBC is None:
        lib_path = ctypes.util.find_library("c")
        if not lib_path:
            raise WorkspaceRefusedError("unsupported_filesystem", "cannot load Darwin libc for fstatfs64")
        _DARWIN_LIBC = ctypes.CDLL(lib_path, use_errno=True)
    buf = _DarwinStatfs64()
    fn = getattr(_DARWIN_LIBC, "fstatfs64", None) or getattr(_DARWIN_LIBC, "fstatfs", None)
    if fn is None or fn(fd, ctypes.byref(buf)) != 0:
        err = ctypes.get_errno()
        raise WorkspaceRefusedError("unsupported_filesystem", f"fstatfs failed on fd {fd}: errno={err}")
    return buf.f_fstypename.decode("utf-8", errors="replace").lower()


def open_dir_nofollow(name: str, *, dir_fd: int | None = None) -> int:
    """Open an existing directory without following symlinks."""
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    try:
        if dir_fd is None:
            return os.open(name, flags)
        return os.open(name, flags, dir_fd=dir_fd)
    except FileNotFoundError:
        raise
    except OSError as exc:
        if exc.errno in (errno.ELOOP, errno.ENOTDIR):
            raise WorkspaceRefusedError("mount_device_changed", f"symlink or non-directory encountered at {name!r}: {exc}") from exc
        raise WorkspaceRefusedError("unresolvable_path", f"cannot open directory {name!r}: {exc}") from exc


def walk_existing_dirfd(
    resolved_path: str,
    *,
    allow_darwin_home_firmlink: bool = False,
) -> tuple[int | None, tuple[int, int] | None, str]:
    """Walk existing resolved directory components using O_NOFOLLOW, returning (mount_dev, deepest_id, darwin_fstype)."""
    if not resolved_path.startswith("/"):
        return None, None, ""
    parts = [p for p in resolved_path.split("/") if p]
    cur_fd = open_dir_nofollow("/")
    darwin_fstype = ""
    try:
        cur_stat = os.fstat(cur_fd)
        cur_dev = cur_stat.st_dev
        cur_id = (cur_stat.st_dev, cur_stat.st_ino)
        for idx, comp in enumerate(parts):
            try:
                next_fd = open_dir_nofollow(comp, dir_fd=cur_fd)
            except FileNotFoundError:
                break
            except WorkspaceRefusedError:
                if allow_darwin_home_firmlink and idx == 0 and comp == "home":
                    break
                raise
            os.close(cur_fd)
            cur_fd = next_fd
            cur_stat = os.fstat(cur_fd)
            cur_dev = cur_stat.st_dev
            cur_id = (cur_stat.st_dev, cur_stat.st_ino)
        if os.uname().sysname == "Darwin" and not allow_darwin_home_firmlink:
            darwin_fstype = darwin_fstatfs_fstype(cur_fd)
        return cur_dev, cur_id, darwin_fstype
    finally:
        if cur_fd >= 0:
            os.close(cur_fd)


def mkdir_p_dirfd(resolved_path: str, *, expected_dev: int) -> tuple[int, int]:
    """Create missing directories from / via dir_fd O_NOFOLLOW, verifying st_dev == expected_dev."""
    parts = [p for p in resolved_path.split("/") if p]
    cur_fd = open_dir_nofollow("/")
    try:
        cur_stat = os.fstat(cur_fd)
        for comp in parts:
            try:
                next_fd = open_dir_nofollow(comp, dir_fd=cur_fd)
            except FileNotFoundError:
                try:
                    os.mkdir(comp, 0o755, dir_fd=cur_fd)
                except FileExistsError:
                    pass
                except OSError as exc:
                    raise WorkspaceRefusedError("unresolvable_path", f"cannot create directory {comp!r}: {exc}") from exc
                next_fd = open_dir_nofollow(comp, dir_fd=cur_fd)
            os.close(cur_fd)
            cur_fd = next_fd
            cur_stat = os.fstat(cur_fd)
        if cur_stat.st_dev != expected_dev:
            raise WorkspaceRefusedError(
                "mount_device_changed",
                f"directory {resolved_path!r} crossed mount device {cur_stat.st_dev} != expected {expected_dev}",
            )
        return cur_stat.st_dev, cur_stat.st_ino
    finally:
        if cur_fd >= 0:
            os.close(cur_fd)


def open_parent_dirfd(resolved_dir: str, *, expected_dev: int | None = None) -> tuple[int, tuple[int, int]]:
    """Freshly open every component from / to resolved_dir via O_NOFOLLOW, returning (fd, (dev, ino))."""
    parts = [p for p in resolved_dir.split("/") if p]
    cur_fd = open_dir_nofollow("/")
    try:
        for comp in parts:
            next_fd = open_dir_nofollow(comp, dir_fd=cur_fd)
            os.close(cur_fd)
            cur_fd = next_fd
        st = os.fstat(cur_fd)
        if expected_dev is not None and st.st_dev != expected_dev:
            raise WorkspaceRefusedError(
                "mount_device_changed",
                f"parent {resolved_dir!r} moved to mount device {st.st_dev} != expected {expected_dev}",
            )
        fd = cur_fd
        cur_fd = -1
        return fd, (st.st_dev, st.st_ino)
    except FileNotFoundError as exc:
        raise WorkspaceRefusedError("mount_device_changed", f"expected directory vanished: {resolved_dir!r}") from exc
    finally:
        if cur_fd >= 0:
            os.close(cur_fd)


def match_proc_mounts(
    resolved_path: str,
    proc_mounts_text: str,
    resolve_fn: Any,
    plat: str,
) -> tuple[str, str, str]:
    """Longest-prefix match resolved_path against /proc/mounts text."""
    best_mount = ""
    best_fstype = ""
    best_opts = ""
    candidates = [resolved_path]
    if resolved_path.startswith("/private/"):
        candidates.append(resolved_path[len("/private"):])
    for line in proc_mounts_text.splitlines():
        parts = line.split()
        if len(parts) < 4:
            continue
        mnt = unescape_proc_mount_field(parts[1])
        fstype, opts = parts[2].lower(), parts[3].lower()
        _, resolved_mnt = resolve_fn(mnt, platform_override=plat)
        for cand in candidates:
            for mv in {mnt, resolved_mnt}:
                norm_mv = "/" if mv == "/" else mv.rstrip("/")
                if cand == norm_mv or (norm_mv == "/" and cand.startswith("/")) or cand.startswith(norm_mv + "/"):
                    if len(norm_mv) >= len(best_mount):
                        best_mount = norm_mv
                        best_fstype = fstype
                        best_opts = opts
    return best_mount, best_fstype, best_opts


def resolve_mount_snapshot(
    target_path: str | Path,
    *,
    resolve_fn: Any,
    proc_mounts_text: str | None = None,
    platform_override: str | None = None,
) -> MountSnapshot:
    """Validate path against DrvFs/9P/UNC and host filesystem allowlists, returning MountSnapshot."""
    plat = platform_override or sys.platform
    slash_norm, resolved = resolve_fn(target_path, platform_override=plat)
    if not resolved:
        raise WorkspaceRefusedError("unsupported_filesystem", f"cannot resolve target path {target_path!r}")
    low_slash, low_res = slash_norm.lower(), resolved.lower()
    if (
        low_slash.startswith(("//wsl$/", "//wsl.localhost/"))
        or low_res.startswith(("//wsl$/", "//wsl.localhost/"))
        or low_slash in ("//wsl$", "//wsl.localhost")
        or low_res in ("//wsl$", "//wsl.localhost")
    ):
        raise WorkspaceRefusedError("drvfs_9p_mount_forbidden", f"UNC 9P path {str(target_path)!r} is forbidden")

    allow_firmlink = plat == "linux" and sys.platform == "darwin"
    mount_dev, parent_id, darwin_fs = walk_existing_dirfd(resolved, allow_darwin_home_firmlink=allow_firmlink)

    if proc_mounts_text is None and plat == "linux" and os.path.exists("/proc/mounts"):
        try:
            proc_mounts_text = Path("/proc/mounts").read_text(encoding="utf-8", errors="replace")
        except OSError as exc:
            raise WorkspaceRefusedError("unreadable_proc_mounts", f"cannot read /proc/mounts: {exc}") from exc

    if proc_mounts_text is not None:
        best_mount, best_fstype, best_opts = match_proc_mounts(resolved, proc_mounts_text, resolve_fn, plat)
        if best_fstype in FORBIDDEN_CROSS_OS_FS or "aname=drvfs" in best_opts or WSL_DRV_PREFIX_RE.match(resolved):
            raise WorkspaceRefusedError(
                "drvfs_9p_mount_forbidden",
                f"path {str(target_path)!r} (resolved={resolved!r}) maps to mount {best_mount!r} ({best_fstype})",
            )
        if not best_fstype:
            raise WorkspaceRefusedError("unsupported_filesystem", f"no matching mount entry for {resolved!r}")
        if best_fstype in APPROVED_LINUX_FS:
            strat = "reflink_cow" if best_fstype in {"btrfs", "xfs"} else "posix_ro_hardlink_seed"
            return MountSnapshot(best_fstype, strat, mount_dev, resolved, parent_id)
        if plat == "darwin" and best_fstype in APPROVED_DARWIN_FS:
            return MountSnapshot(best_fstype, "apfs_clonefile_cow", mount_dev, resolved, parent_id)
        raise WorkspaceRefusedError("unsupported_filesystem", f"filesystem {best_fstype!r} at {best_mount!r} is unapproved")

    if WSL_DRV_PREFIX_RE.match(resolved):
        raise WorkspaceRefusedError("drvfs_9p_mount_forbidden", f"WSL2 drive mount {str(target_path)!r} is forbidden")
    if plat == "darwin":
        actual_fs = darwin_fs or "apfs"
        if actual_fs in FORBIDDEN_CROSS_OS_FS:
            raise WorkspaceRefusedError("drvfs_9p_mount_forbidden", f"mount filesystem {actual_fs!r} is forbidden")
        if actual_fs not in APPROVED_DARWIN_FS:
            raise WorkspaceRefusedError("unsupported_filesystem", f"filesystem {actual_fs!r} is unapproved on Darwin")
        return MountSnapshot(actual_fs, "apfs_clonefile_cow", mount_dev, resolved, parent_id)
    if plat == "linux":
        raise WorkspaceRefusedError("unreadable_proc_mounts", "/proc/mounts required on Linux to verify filesystem")
    raise WorkspaceRefusedError("unsupported_platform", f"unsupported workspace platform {plat!r}")


def revalidate_dir_tree_nofollow(
    resolved_path: str,
    *,
    expected_mount_dev: int,
    expected_parent_identity: tuple[int, int] | None,
    expected_fstype: str,
    plat: str,
    resolve_fn: Any,
    proc_mounts_text: str | None = None,
) -> tuple[int, int]:
    """Freshly walk every component from / to target via O_NOFOLLOW and verify mount/parent/dotdot binding."""
    parts = [p for p in resolved_path.split("/") if p]
    if not parts:
        raise WorkspaceRefusedError("mount_device_changed", f"cannot revalidate root target {resolved_path!r}")
    parent_parts, leaf_name = parts[:-1], parts[-1]
    parent_path = "/" + "/".join(parent_parts)
    parent_fd, fresh_parent_id = open_parent_dirfd(parent_path, expected_dev=expected_mount_dev)
    target_fd = -1
    dotdot_fd = -1
    try:
        if expected_parent_identity is not None and fresh_parent_id != expected_parent_identity:
            raise WorkspaceRefusedError(
                "mount_device_changed",
                f"parent directory {parent_path!r} identity changed {fresh_parent_id} != {expected_parent_identity}",
            )
        try:
            target_fd = open_dir_nofollow(leaf_name, dir_fd=parent_fd)
        except FileNotFoundError as exc:
            raise WorkspaceRefusedError("mount_device_changed", f"created target {resolved_path!r} vanished") from exc
        t_stat = os.fstat(target_fd)
        if not stat.S_ISDIR(t_stat.st_mode) or t_stat.st_dev != expected_mount_dev:
            raise WorkspaceRefusedError(
                "mount_device_changed",
                f"target {resolved_path!r} crossed mount device {t_stat.st_dev} != {expected_mount_dev}",
            )
        try:
            dotdot_fd = open_dir_nofollow("..", dir_fd=target_fd)
        except FileNotFoundError as exc:
            raise WorkspaceRefusedError("mount_device_changed", f"cannot open '..' from {resolved_path!r}") from exc
        dd_stat = os.fstat(dotdot_fd)
        if (dd_stat.st_dev, dd_stat.st_ino) != fresh_parent_id:
            raise WorkspaceRefusedError(
                "mount_device_changed",
                f"target {resolved_path!r} '..' identity {(dd_stat.st_dev, dd_stat.st_ino)} != parent {fresh_parent_id}",
            )
        effective_mounts = proc_mounts_text
        if effective_mounts is None and plat == "linux" and os.path.exists("/proc/mounts"):
            try:
                effective_mounts = Path("/proc/mounts").read_text(encoding="utf-8", errors="replace")
            except OSError as exc:
                raise WorkspaceRefusedError("unreadable_proc_mounts", f"cannot read /proc/mounts: {exc}") from exc
        if effective_mounts is not None:
            _, actual_fs, opts = match_proc_mounts(resolved_path, effective_mounts, resolve_fn, plat)
            if actual_fs in FORBIDDEN_CROSS_OS_FS or "aname=drvfs" in opts or WSL_DRV_PREFIX_RE.match(resolved_path):
                raise WorkspaceRefusedError("drvfs_9p_mount_forbidden", f"target {resolved_path!r} moved onto {actual_fs}")
            if actual_fs != expected_fstype:
                raise WorkspaceRefusedError("mount_device_changed", f"target fstype changed {actual_fs!r} != {expected_fstype!r}")
        elif plat == "darwin" and os.uname().sysname == "Darwin":
            actual_fs = darwin_fstatfs_fstype(target_fd)
            if actual_fs != expected_fstype:
                raise WorkspaceRefusedError("mount_device_changed", f"target fstype changed {actual_fs!r} != {expected_fstype!r}")
        return t_stat.st_dev, t_stat.st_ino
    finally:
        for fd in (dotdot_fd, target_fd, parent_fd):
            if fd >= 0:
                os.close(fd)


def rmtree_dirfd_confined(parent_fd: int, name: str, *, expected_dev: int, make_writable: bool = False) -> None:
    """Remove a directory tree using dir_fd + O_NOFOLLOW without traversing symlinks or foreign mounts."""
    st = os.lstat(name, dir_fd=parent_fd)
    if st.st_dev != expected_dev:
        raise WorkspaceRefusedError("mount_device_changed", f"refusing cleanup across foreign mount at {name!r}")
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        os.unlink(name, dir_fd=parent_fd)
        return
    if make_writable and (st.st_mode & 0o700) != 0o700:
        dir_fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
        try:
            os.fchmod(dir_fd, 0o755)
        finally:
            os.close(dir_fd)
    child_fd = os.open(name, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent_fd)
    try:
        cst = os.fstat(child_fd)
        if cst.st_dev != expected_dev:
            raise WorkspaceRefusedError("mount_device_changed", f"refusing cleanup across submount at {name!r}")
        for entry in os.listdir(child_fd):
            est = os.lstat(entry, dir_fd=child_fd)
            if est.st_dev != expected_dev:
                raise WorkspaceRefusedError("mount_device_changed", f"refusing cleanup across foreign entry {entry!r}")
            if stat.S_ISDIR(est.st_mode) and not stat.S_ISLNK(est.st_mode):
                rmtree_dirfd_confined(child_fd, entry, expected_dev=expected_dev, make_writable=make_writable)
            else:
                if make_writable and not stat.S_ISLNK(est.st_mode) and (est.st_mode & 0o200) == 0:
                    ffd = os.open(entry, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=child_fd)
                    try:
                        os.fchmod(ffd, 0o644)
                    finally:
                        os.close(ffd)
                os.unlink(entry, dir_fd=child_fd)
    finally:
        os.close(child_fd)
    os.rmdir(name, dir_fd=parent_fd)


def read_regular_nofollow(parent_fd: int, name: str) -> bytes:
    """Open a regular non-symlink file inside parent_fd with O_NOFOLLOW and read bytes."""
    fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=parent_fd)
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            raise WorkspaceRefusedError("unresolvable_path", f"{name!r} is not a regular file")
        with os.fdopen(fd, "rb") as fh:
            fd = -1
            return fh.read()
    finally:
        if fd >= 0:
            os.close(fd)


def write_atomic_dirfd(parent_fd: int, name: str, payload: bytes, *, expected_dev: int, mode: int = 0o644) -> None:
    """Write a file atomically via dir_fd O_NOFOLLOW temp file + os.replace."""
    pst = os.fstat(parent_fd)
    if pst.st_dev != expected_dev:
        raise WorkspaceRefusedError("mount_device_changed", f"parent device {pst.st_dev} != expected {expected_dev}")
    tmp_name = f".{name}.{os.getpid()}.tmp"
    fd = os.open(tmp_name, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, mode, dir_fd=parent_fd)
    try:
        fst = os.fstat(fd)
        if not stat.S_ISREG(fst.st_mode) or fst.st_dev != expected_dev:
            raise WorkspaceRefusedError("mount_device_changed", f"temp file {tmp_name!r} left expected device")
        view = memoryview(payload)
        written = 0
        while written < len(view):
            written += os.write(fd, view[written:])
    except Exception:
        os.close(fd)
        try:
            os.unlink(tmp_name, dir_fd=parent_fd)
        except OSError:
            pass
        raise
    os.close(fd)
    os.replace(tmp_name, name, src_dir_fd=parent_fd, dst_dir_fd=parent_fd)


class DarwinAPFSAdapter:
    """Clone .venv directories via APFS copy-on-write (cp -Rc)."""

    strategy_name = "apfs_clonefile_cow"

    def attach(self, src_venv: Path, dst_venv: Path) -> str:
        proc = subprocess.run(["cp", "-Rc", str(src_venv), str(dst_venv)], capture_output=True, text=True, check=False)
        if proc.returncode != 0:
            return WSL2Ext4Adapter().attach(src_venv, dst_venv)
        return self.strategy_name


class WSL2Ext4Adapter:
    """Attach .venv via immutable 0444 site-packages hardlinks and writable bin/cfg."""

    strategy_name = "posix_ro_hardlink_seed"

    def attach(self, src_venv: Path, dst_venv: Path) -> str:
        dst_venv.mkdir(parents=True, exist_ok=True)
        cfg = src_venv / "pyvenv.cfg"
        if cfg.is_file():
            shutil.copy2(cfg, dst_venv / "pyvenv.cfg")
        src_bin = src_venv / "bin"
        dst_bin = dst_venv / "bin"
        if src_bin.is_dir():
            dst_bin.mkdir(parents=True, exist_ok=True)
            for item in src_bin.iterdir():
                dst_item = dst_bin / item.name
                if item.is_symlink():
                    os.symlink(os.readlink(item), dst_item)
                elif item.is_dir():
                    shutil.copytree(item, dst_item, symlinks=True)
                else:
                    shutil.copy2(item, dst_item)
        for entry in src_venv.iterdir():
            if entry.name in ("pyvenv.cfg", "bin"):
                continue
            dst_entry = dst_venv / entry.name
            if entry.is_symlink():
                os.symlink(os.readlink(entry), dst_entry)
            elif entry.is_dir():
                self._link_dir_tree(entry, dst_entry, enforce_ro=(entry.name == "lib"))
        return self.strategy_name

    def _link_dir_tree(self, src_dir: Path, dst_dir: Path, *, enforce_ro: bool) -> None:
        dst_dir.mkdir(parents=True, exist_ok=True)
        for cur_root, dirnames, filenames in os.walk(src_dir, followlinks=False):
            rel = Path(cur_root).relative_to(src_dir)
            out_dir = dst_dir / rel
            out_dir.mkdir(parents=True, exist_ok=True)
            for dname in dirnames:
                s_sub = Path(cur_root) / dname
                d_sub = out_dir / dname
                if s_sub.is_symlink():
                    os.symlink(os.readlink(s_sub), d_sub)
                else:
                    d_sub.mkdir(exist_ok=True)
            for fname in filenames:
                s_file = Path(cur_root) / fname
                d_file = out_dir / fname
                if s_file.is_symlink():
                    os.symlink(os.readlink(s_file), d_file)
                else:
                    if enforce_ro and (stat.S_IMODE(os.lstat(s_file).st_mode) & 0o777) != 0o444:
                        os.chmod(s_file, 0o444)
                    os.link(s_file, d_file)


def validate_seed_relocatability(venv_root: Path) -> None:
    """Verify pyvenv.cfg and site-packages contain no unresolved .building-* or editable .pth links."""
    cfg_path = venv_root / "pyvenv.cfg"
    if cfg_path.is_file() and not cfg_path.is_symlink():
        cfg_lines = cfg_path.read_text(encoding="utf-8", errors="replace").splitlines()
        cleaned = [ln for ln in cfg_lines if ".building-" not in ln]
        if cleaned != cfg_lines:
            cfg_path.write_text("\n".join(cleaned) + ("\n" if cleaned else ""), encoding="utf-8")
    lib_dir = venv_root / "lib"
    if not lib_dir.is_dir():
        return
    for pth in lib_dir.rglob("*.pth"):
        if pth.is_symlink():
            raise WorkspaceRefusedError("unrelocatable_editable_pth", f"symlinked .pth file {pth} is unsupported in shared seeds")
        for raw_line in pth.read_text(encoding="utf-8", errors="replace").splitlines():
            line = raw_line.strip()
            if not line or line.startswith("#") or line.startswith("import "):
                continue
            if ".building-" in line or (os.path.isabs(line) and not Path(line).exists()):
                raise WorkspaceRefusedError("unrelocatable_editable_pth", f"unresolved .pth entry {line!r} in {pth}")
    for du in lib_dir.rglob("direct_url.json"):
        if du.is_file():
            try:
                parsed = strict_json_loads(du.read_text(encoding="utf-8"))
            except (OSError, ValueError):
                continue
            dir_info = parsed.get("dir_info") if isinstance(parsed, dict) else None
            if isinstance(dir_info, dict) and dir_info.get("editable") is True:
                raise WorkspaceRefusedError("unrelocatable_editable_pth", f"editable install recorded in {du}")


def rewrite_slot_bin_shebangs(slot_venv: Path) -> None:
    """Bind every #! Python console script in slot .venv/bin/* directly to slot_venv/bin/python3."""
    bin_dir = slot_venv / "bin"
    if not bin_dir.is_dir():
        return
    py_candidate = bin_dir / "python3"
    if not py_candidate.exists():
        py_candidate = bin_dir / "python"
    slot_py = os.path.abspath(str(py_candidate))
    if len(slot_py.encode("utf-8")) <= 125 and not any(ch.isspace() for ch in slot_py):
        header = f"#!{slot_py}\n".encode("utf-8")
    else:
        header = f"#!/bin/sh\n'''exec' {shlex.quote(slot_py)} \"$0\" \"$@\"\n' '''\n".encode("utf-8")
    for entry in sorted(bin_dir.iterdir()):
        if entry.is_symlink() or not entry.is_file():
            continue
        raw = entry.read_bytes()
        if not raw.startswith(b"#!"):
            continue
        nl = raw.find(b"\n")
        if nl < 0:
            continue
        first_line = raw[:nl]
        body: bytes | None = None
        if b"python" in first_line.lower():
            body = raw[nl + 1:]
        elif first_line.startswith(b"#!/bin/sh") and b"'''exec'" in raw[:512]:
            marker = b"\n' '''\n"
            end_idx = raw.find(marker)
            if end_idx >= 0 and b"python" in raw[:end_idx].lower():
                body = raw[end_idx + len(marker):]
        if body is None:
            continue
        mode = stat.S_IMODE(os.lstat(entry).st_mode)
        tmp_entry = entry.with_name(f".{entry.name}.{os.getpid()}.tmp")
        tmp_entry.write_bytes(header + body)
        os.chmod(tmp_entry, mode | 0o755)
        os.replace(tmp_entry, entry)
