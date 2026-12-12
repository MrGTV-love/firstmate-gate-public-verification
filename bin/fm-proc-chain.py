#!/usr/bin/env python3
"""Read a bounded 16-hop OS process ancestry chain without invoking setuid ps.

Usage:
  fm-proc-chain.py [--proc-root <dir>] chain <start-pid>
  fm-proc-chain.py [--proc-root <dir>] one <pid>

Emits FM_PROC_CHAIN_V1 as line 1 of stdout followed by zero or more encoded
tab-delimited rows:
  <pid>\t<ppid>\t<comm_ok>\t<enc(comm)>\t<args_ok>\t<enc(args)>

An absent target PID stops cleanly and exits 0 with FM_PROC_CHAIN_V1 and the
collected rows so far (zero rows if the start PID is absent). Pre-read errors
and invalid CLI arguments exit non-zero before printing FM_PROC_CHAIN_V1.
"""
import ctypes
import os
import struct
import sys

CTL_KERN, KERN_PROC, KERN_PROCARGS2 = 1, 14, 49
KERN_PROC_PID = 1
# struct kinfo_proc on 64-bit Darwin: kp_proc.p_pid, kp_proc.p_comm, kp_eproc.e_ppid.
KINFO_SIZE, P_PID, P_COMM, E_PPID = 648, 40, 243, 560
# VIS_NOSLASH | VIS_NL | VIS_TAB matching macOS ps(1) and bin/fm-proc-info.py.
VIS_FLAGS = 0x08 | 0x10 | 0x40
MAX_HOPS = 16

_DARWIN_LIBC = None


def _init_darwin():
    global _DARWIN_LIBC
    if _DARWIN_LIBC is None:
        libc = ctypes.CDLL(None, use_errno=True)
        libc.setlocale(0, b"C")
        _DARWIN_LIBC = libc
    return _DARWIN_LIBC


def _darwin_sysctl(libc, *mib):
    names = (ctypes.c_int * len(mib))(*mib)
    size = ctypes.c_size_t(0)
    if libc.sysctl(names, len(mib), None, ctypes.byref(size), None, 0):
        raise OSError(ctypes.get_errno(), "sysctl")
    size.value = size.value * 2 + KINFO_SIZE
    buf = ctypes.create_string_buffer(size.value)
    if libc.sysctl(names, len(mib), buf, ctypes.byref(size), None, 0):
        raise OSError(ctypes.get_errno(), "sysctl")
    return buf.raw[:size.value]


def _darwin_shown(libc, word):
    out = ctypes.create_string_buffer(len(word) * 4 + 1)
    libc.strvis(out, word, VIS_FLAGS)
    return out.value.decode("ascii")


def _darwin_argv(libc, pid):
    data = _darwin_sysctl(libc, CTL_KERN, KERN_PROCARGS2, pid)
    argc = struct.unpack_from("i", data, 0)[0]
    rest = data[4:].split(b"\0", 1)[1].lstrip(b"\0")
    words = rest.split(b"\0")[:argc]
    if argc < 1 or len(words) < argc:
        raise LookupError(pid)
    return [_darwin_shown(libc, word) for word in words]


def _read_darwin_row(pid):
    libc = _init_darwin()
    data = _darwin_sysctl(libc, CTL_KERN, KERN_PROC, KERN_PROC_PID, pid)
    if not data:
        return None
    if len(data) != KINFO_SIZE:
        raise OSError("unexpected kinfo size")
    p_pid = struct.unpack_from("i", data, P_PID)[0]
    if p_pid != pid:
        raise OSError("mismatched kinfo pid")
    ppid = struct.unpack_from("i", data, E_PPID)[0]
    try:
        argv_words = _darwin_argv(libc, pid)
    except (OSError, LookupError, struct.error, IndexError):
        comm = _darwin_shown(libc, data[P_COMM:P_COMM + 17].split(b"\0", 1)[0])
        comm_ok = 1 if comm != "" else 0
        args = ""
        args_ok = 0
    else:
        if argv_words[0] != "":
            comm = argv_words[0]
            comm_ok = 1
            args = " ".join(argv_words)
            args_ok = 1 if args != "" else 0
        else:
            comm = ""
            comm_ok = 0
            args = ""
            args_ok = 0
    return (pid, ppid, comm_ok, comm, args_ok, args)


def _read_proc_row(proc_root, pid):
    stat_path = os.path.join(proc_root, str(pid), "stat")
    try:
        with open(stat_path, "rb") as handle:
            stat_text = handle.read().decode("utf-8", errors="replace")
    except (FileNotFoundError, ProcessLookupError):
        return None
    lparen = stat_text.find("(")
    rparen = stat_text.rfind(")")
    if lparen == -1 or rparen == -1 or rparen < lparen:
        raise OSError("malformed stat")
    stat_comm = stat_text[lparen + 1:rparen]
    rest = stat_text[rparen + 1:].split()
    if len(rest) < 2:
        raise OSError("malformed stat fields")
    try:
        ppid = int(rest[1])
    except ValueError as err:
        raise OSError("malformed ppid") from err
    comm_path = os.path.join(proc_root, str(pid), "comm")
    try:
        with open(comm_path, "rb") as handle:
            comm = handle.read().decode("utf-8", errors="replace")
        if comm.endswith("\n"):
            comm = comm[:-1]
    except FileNotFoundError:
        comm = stat_comm
    except ProcessLookupError:
        return None
    comm_ok = 1 if comm != "" else 0
    cmdline_path = os.path.join(proc_root, str(pid), "cmdline")
    try:
        with open(cmdline_path, "rb") as handle:
            raw_cmd = handle.read()
    except OSError:
        args = ""
        args_ok = 0
    else:
        if not raw_cmd:
            args = ""
            args_ok = 0
        else:
            parts = raw_cmd.split(b"\0")
            if raw_cmd.endswith(b"\0"):
                parts = parts[:-1]
            args = " ".join(part.decode("utf-8", errors="replace") for part in parts)
            args_ok = 1 if args != "" else 0
    return (pid, ppid, comm_ok, comm, args_ok, args)


def _read_row(pid, proc_root=None):
    if proc_root is None and sys.platform == "darwin":
        return _read_darwin_row(pid)
    return _read_proc_row(proc_root if proc_root is not None else "/proc", pid)


def chain_walk(start_pid, proc_root=None):
    """Collect up to MAX_HOPS process rows starting at start_pid."""
    pid = start_pid
    rows = []
    for _ in range(MAX_HOPS):
        row = _read_row(pid, proc_root)
        if row is None or row[2] == 0:
            break
        rows.append(row)
        ppid = row[1]
        if ppid < 1 or ppid == pid:
            break
        pid = ppid
    return rows


def _enc(value):
    return (
        value.replace("%", "%25")
        .replace("\t", "%09")
        .replace("\n", "%0A")
        .replace("\r", "%0D")
    )


def _parse_pid(pid_s):
    if not pid_s or not all("0" <= ch <= "9" for ch in pid_s):
        return None
    value = int(pid_s)
    return value if value >= 1 else None


def main(argv):
    args = list(argv[1:])
    proc_root = None
    if args and args[0] == "--proc-root":
        if len(args) < 2 or not args[1]:
            return 2
        proc_root = args[1]
        args = args[2:]
    if len(args) != 2 or args[0] not in ("chain", "one"):
        return 2
    pid = _parse_pid(args[1])
    if pid is None:
        return 2
    subcmd = args[0]
    try:
        if subcmd == "chain":
            rows = chain_walk(pid, proc_root=proc_root)
        else:
            row = _read_row(pid, proc_root=proc_root)
            rows = [] if (row is None or row[2] == 0) else [row]
    except (OSError, struct.error):
        return 1
    out = ["FM_PROC_CHAIN_V1"]
    for row_pid, ppid, comm_ok, comm, args_ok, row_args in rows:
        out.append(f"{row_pid}\t{ppid}\t{comm_ok}\t{_enc(comm)}\t{args_ok}\t{_enc(row_args)}")
    sys.stdout.write("\n".join(out) + "\n")
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
