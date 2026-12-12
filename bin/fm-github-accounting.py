#!/usr/bin/env python3
"""Standing GitHub quota and caller observer (no caller control or attribution verdict).

Usage: fm-github-accounting.py {start,run,status,stop,prune,records}
       fm-github-accounting.py run [--duration SECONDS]
       fm-github-accounting.py records [--kind KIND]

A running owner records its code_sha256 in owner.lock and exits cleanly on a
periodic tick if the script or watched sibling helpers change on disk; start
likewise replaces a live owner whose recorded code_sha256 differs from disk.
State: FM_STATE_OVERRIDE, else ~/.local/state/firstmate/github-accounting (or
$XDG_STATE_HOME) when FM_GITHUB_ACCOUNTING_HOST_SCOPE=1, else <FM_HOME or
FM_ROOT_OVERRIDE or code root>/state, under github-accounting/. Private observations.sqlite holds timestamped JSON
records. Only this database's records strictly older than 48 hours expire,
on startup, every quota tick and prune. Existing unrelated state is untouched.
A zero-size observations.sqlite, as an interrupted start leaves, holds no data and is
treated as new; any other file without this owner's application id is refused unchanged.
start detaches one owner, run stays foreground, status reports its lock ownership,
and stop requests that owner's shutdown and awaits release. No launchd agent or
shared service is installed. Repeating start is idempotent. run refuses a second
owner. --duration is an optional observation window, not a request timeout.
A primary home's watcher runs start on each cycle in which the process this owner
published in owner.lock is not alive, and at the first cycle a minute or more
after its last ask whatever that probe says
(github_accounting_tick in bin/fm-watch.sh), so a reboot, a crash or a plain stop
recovers at its next cycle.
A detached owner's stderr appends to owner.log, which start and periodic quota ticks
trim to its newest bytes once it passes LOG_LIMIT, refusing symlinks and
non-regular files.
Only run holds owner.lock exclusively, so an exclusive holder is a live owner;
records and prune hold it shared. start, run, records and prune exit BUSY (75)
when the lock they need is unavailable; a busy start started nothing and may
retry, and any other failed start exits 1. A stop during startup exits 1. A second
concurrent reader can exit 1 after the SQLite wait.
records needs the observer stopped; a records call held open during start makes
start report busy (75), not a running owner.

Quota source: gh-axi api rate_limit --full, unchanged inherited authentication,
every 15 seconds. Records identify REST resources.graphql, not GraphQL response
headers. This observer intentionally uses the REST counter rather than spending
points on a GraphQL accounting query. REST shard agreement is not established.
A slow request is not overlapped or retried in a burst; pending ticks are recorded.
A request is stopped only on bin/fm-duration.py's no-progress verdict (no process-tree
CPU growth and no runnable member for FM_DURATION_NO_PROGRESS_SECS, default 15 minutes),
never by wall clock, and without CPU telemetry it is not stopped. Its private process
group is then killed and it is recorded unavailable with reason=timeout; the next
normal tick sends a new one.
Limit: a SIGKILL of the owner while a gh-axi quota child hangs can leave that child alive, and a new owner can overlap it until it exits; a normal stop kills the group.
The owner inherits PATH: a gh-axi it cannot launch records unavailable with
reason=command_unavailable on each tick, which fails neither start nor the owner.

Process source: on Darwin (when system ps is first on PATH and
FM_GITHUB_ACCOUNTING_FORCE_PS is unset, empty, or "0"), an in-process read via
bin/fm-proc-info.py (falling back to the kernel short name per unreadable
process, and to ps on custom ps or any helper or table-read failure); otherwise
one LC_ALL=C ps table every second in the root home's
watcher context, not a confined worker. Each scan runs off the owner's loop and scans
never overlap, so a slow or hung ps delays neither the quota stream nor stop. A ps
with no output or CPU progress for the same interval is killed and counts as a
sampling failure. Where that CPU sample itself needs ps (Darwin) and ps hangs, no
verdict exists: only stop ends the scan, and sampling summaries show the gap as
missing scans. A quota request starts its verdict only once the earlier verdict has
returned, so a hung ps leaves at most one scan and one quota verdict waiting, and a
later request has no verdict until ps recovers. An owner that exits normally ends its
remaining child processes, including a hung ps; a SIGKILL of the owner does not.
run's process_source callable is a test
seam returning {pid: (ppid, start_identity, argv_words)}; the default is ps.
Injected rows prove output behavior, not actual host observations. A new observed
gh/gh-axi epoch retains sanitized argv and the ancestor chain in a first-sighting
process row. Each sighting after a successful scan ended the prior epoch gets a
new integer epoch within its owner run, even for the same PID/start identity.
While successful scans still list that caller, its saved sanitized projection is
repeated in one fresh process row once the latest row is 24 hours old, keeping it
joinable within the unchanged 48-hour retention. Every process row keeps
first_observed_at, the first time that epoch was seen as gh/gh-axi, unchanged next
to its own observed_at. Use first_observed_at <= interval_end, not a later row's
observed_at, for interval overlap. No argv or ancestor projection is recomputed
for a renewal. One process_end row with the same pid, start identity, run_id and
epoch follows when the first successful scan no longer lists that caller.
Join only on (pid, start, run_id, epoch); separate epochs must never share an end
or projection. Prune keeps each epoch's latest process row while its matching
process_end row is retained, and every other row expires at 48 hours. So an ended
caller's last process row can outlive 48 hours by up to its 24-hour renewal interval,
or by the failed-scan gap that delayed its end row, at most another 48 hours. At a
normal stop the owner writes one fresh process row for each caller it has not seen
end, with the saved projection and first_observed_at and no process_end row, because
a stop does not show that a caller departed. That row's observed_at is the stop time,
not a new sighting: the same run's owner row with action=stop marks that time, and the
caller may have ended unseen before it. With no end row, every successful scan the
owner read after first_observed_at in that run listed the caller. A sampling row counts
scans when they start and failures when they finish, so successful completions in its
interval equal scans minus failures, plus or minus one scan in flight at an interval
edge. A surplus of 2 or more proves a successful completion in that interval; a surplus
of 1 or less does not: 0 or 1 neither proves nor excludes one, and -1 excludes one.
These rows give the latest proven successful scan, not an exact last-success time. A
hung scan counts as started and not as failed, and a failed scan in flight at the stop
is never counted as failed. A SIGKILL or a power loss writes no such
row, so that caller's latest process row can expire at 48 hours while a quota row it
overlapped is retained. A failed scan
ends nothing and no row is written per scan. A caller still alive when the observer
stops has no process_end row, nor has one that ends while no owner runs, and a new
owner records a caller it finds alive as a new process row. Payloads and
arbitrary argument values are withheld, as in the process census's safe logging
convention. Executable/script basenames, an interpreter's known no-value flags,
command words and recognized option names are retained. A flag not known to take no
value ends the script search, so -c, -e and -m payloads stay withheld. No
environment, headers, prompts or free text is logged.
ps does not preserve argv boundaries, so ps scans record argv_source as
ps-command-line-projection while Darwin in-process scans record
darwin-kern-procargs2; both record sanitized projections, not lossless
diagnostics. Missing, unreadable,
short-lived, non-gh and off-host callers remain unknown. Temporal correlation
with a quota interval is not causal proof. Sampling summaries report actual scan
counts/gaps and failures, not an assurance that every requested tick ran on time.
"""
import argparse
from contextlib import contextmanager, nullcontext, redirect_stderr
import ctypes
import errno
import fcntl
from functools import lru_cache
import hashlib
import json
import os
from pathlib import Path
import re
import signal
import sqlite3
import stat
import struct
import subprocess
import sys
import tempfile
import threading
import time
import uuid
from types import SimpleNamespace

QUOTA_INTERVAL = 15.0
# Pace of the process-table scan; it stops no work. One scan of a 1148-process
# table cost 0.066 s of CPU (user 0.022, sys 0.044; mean of 10), so five a second
# held a third of a core for each owner on the host. One a second holds about 7%.
# The price is capture: a gh or gh-axi caller that lives for less than the pace
# and falls between two scans leaves no process row, and a caller is first seen,
# and its end is seen, by the first scan that starts after it happened. Scans
# start a pace apart, or when the earlier one ends if that is later.
# measured: value=1.0 date=2026-12-01 host=Mac-Studio.local margin=15
PROCESS_INTERVAL = 1.0
RETENTION = 48 * 60 * 60
APPLICATION_ID = 0x464D4748
LOG_LIMIT = 64 * 1024
KERN_ARGMAX = 8
BUSY = 75
WATCHED_CODE_FILES = ("fm-duration.py", "fm-proc-budget-tree.py", "fm-proc-info.py")
# Bytes outside these are the only ones vis(3) escaping or whitespace translation changes.
_PLAIN_ARG_BLOCK = re.compile(rb"[^\x00\x20-\x7e]")
_PLAIN_COMM = re.compile(rb"[^\x20-\x7e]")
_WS_TO_SPACE = bytes.maketrans(b"\t\n\r\x0b\x0c", b"     ")
SAMPLE_ERRORS = (OSError, subprocess.SubprocessError, RuntimeError)
CALLER_FIELDS = ("pid", "start", "run_id", "epoch")
SAME_CALLER = " AND ".join(f"json_extract(other.payload,'$.{field}')=json_extract(observations.payload,'$.{field}')"
                           for field in CALLER_FIELDS)
QUOTA_JQ = '.resources.graphql | "used=\\(.used) reset=\\(.reset) limit=\\(.limit) remaining=\\(.remaining)"'
QUOTA_BODY = re.compile(r'''^  body: ["']?used=(\d+) reset=(\d+) limit=(\d+|null) remaining=(\d+|null)["']?$''', re.MULTILINE)
ROW = re.compile(r"\s*(\d+)\s+(\d+)\s+(\w{3}\s+\w{3}\s+\d+\s+\d\d:\d\d:\d\d\s+\d{4})\s+(.*)")
COMMANDS = frozenset("api graphql rate_limit pr issue run workflow repo release gist auth view list checks status create edit comment merge close reopen ready checkout diff watch download upload delete search get POST GET PATCH PUT HEAD DELETE".split())
OPTIONS = frozenset("--repo -R --hostname --json --jq --template --field -f -F --header -H --input --body --body-file --title --message -m -c --eval --paginate --include -i --full --state --limit -L --head --base --author --label --help -h --version".split())
SHELL_FLAGS = re.compile(r"-[BEelux]+|--login|--noprofile|--norc|--posix")
NO_VALUE_FLAGS = {
    "bash": SHELL_FLAGS, "sh": SHELL_FLAGS, "zsh": SHELL_FLAGS, "dash": SHELL_FLAGS,
    "python": re.compile(r"-[BEIOPSqsuv]+"),
    "node": re.compile(r"--no-warnings|--no-deprecation|--trace-warnings|--trace-uncaught|--enable-source-maps"),
    "ruby": re.compile(r"-w"), "perl": re.compile(r"-w"),
}


def state_root():
    override = os.environ.get("FM_STATE_OVERRIDE")
    if override:
        return Path(override) / "github-accounting"
    if os.environ.get("FM_GITHUB_ACCOUNTING_HOST_SCOPE") == "1":
        xdg_state = os.environ.get("XDG_STATE_HOME")
        base = Path(xdg_state) if xdg_state else (Path.home() / ".local" / "state")
        return base / "firstmate" / "github-accounting"
    home = Path(os.environ.get("FM_HOME", os.environ.get("FM_ROOT_OVERRIDE", Path(__file__).resolve().parent.parent)))
    return home / "state" / "github-accounting"


def private_root():
    root = state_root()
    if root.is_symlink():
        raise RuntimeError("unsafe observer state directory")
    root.mkdir(mode=0o700, parents=True, exist_ok=True)
    os.chmod(root, 0o700)
    for name in ("owner.lock", "owner-log.lock", "observations.sqlite", "stop", "observations.sqlite-journal"):
        if (root / name).is_symlink():
            raise RuntimeError("unsafe observer state file")
    try:
        st = os.lstat(root / "owner.log")
    except FileNotFoundError:
        pass
    else:
        if not stat.S_ISREG(st.st_mode):
            raise RuntimeError("unsafe observer state file")
    return root


def open_private(path):
    descriptor = os.open(path, os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    os.fchmod(descriptor, 0o600)
    return os.fdopen(descriptor, "r+")


def same_open_file(fd, target_stat):
    try:
        fd_stat = os.fstat(fd)
    except OSError:
        return False
    return (fd_stat.st_dev, fd_stat.st_ino) == (target_stat.st_dev, target_stat.st_ino)


def write_all(descriptor, data):
    written = 0
    while written < len(data):
        written += os.write(descriptor, data[written:])


_STDERR_LOCK = threading.RLock()


class LockedStderr:
    def __init__(self, stream):
        self.stream = stream

    def write(self, text):
        with _STDERR_LOCK:
            return self.stream.write(text)

    def writelines(self, lines):
        with _STDERR_LOCK:
            self.stream.writelines(lines)

    def flush(self):
        with _STDERR_LOCK:
            self.stream.flush()

    def __getattr__(self, name):
        return getattr(self.stream, name)


def owner_log(root):
    log_path = root / "owner.log"
    with open_private(root / "owner-log.lock") as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        with open_private(root / "owner.lock") as owner_lock:
            try:
                fcntl.flock(owner_lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
            except BlockingIOError:
                raise OwnerLockHeld from None
            _trim_owner_log_locked(root)
            descriptor = os.open(log_path, os.O_RDWR | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
            try:
                os.fchmod(descriptor, 0o600)
                if not stat.S_ISREG(os.fstat(descriptor).st_mode):
                    raise RuntimeError("unsafe observer state file")
            except Exception:
                os.close(descriptor)
                raise
            return descriptor


def bound_owner_log(root):
    with open_private(root / "owner-log.lock") as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        _trim_owner_log_locked(root)


def _trim_owner_log_locked(root):
    log_path = root / "owner.log"
    try:
        st = os.lstat(log_path)
    except FileNotFoundError:
        return
    if not stat.S_ISREG(st.st_mode):
        raise RuntimeError("unsafe observer state file")
    old = os.open(log_path, os.O_RDWR | os.O_APPEND | os.O_NOFOLLOW | os.O_NONBLOCK)
    try:
        opened = os.fstat(old)
        if not stat.S_ISREG(opened.st_mode):
            raise RuntimeError("unsafe observer state file")
        cut = opened.st_size
        if cut <= LOG_LIMIT:
            return
        with _STDERR_LOCK if same_open_file(2, opened) else nullcontext():
            stderr_linked = same_open_file(2, opened)
            if stderr_linked:
                try:
                    sys.stderr.flush()
                except (OSError, ValueError, AttributeError):
                    pass
            temporary = root / f".owner.log.{uuid.uuid4().hex}"
            new = os.open(temporary, os.O_RDWR | os.O_CREAT | os.O_EXCL | os.O_APPEND | os.O_NOFOLLOW, 0o600)
            try:
                write_all(new, os.pread(old, LOG_LIMIT // 2, cut - LOG_LIMIT // 2))
                current = os.lstat(log_path)
                if not stat.S_ISREG(current.st_mode) or (current.st_dev, current.st_ino) != (opened.st_dev, opened.st_ino):
                    raise RuntimeError("unsafe observer state file")
                with open_private(root / "owner-log.rotated") as rotated:
                    entries = rotated.read().split()[-31:] + [file_identity(opened)]
                    rotated.seek(0)
                    rotated.truncate()
                    rotated.write("\n".join(entries) + "\n")
                    rotated.flush()
                    os.fsync(rotated.fileno())
                os.replace(temporary, log_path)
                if stderr_linked:
                    os.dup2(new, 2)
                while late := os.pread(old, LOG_LIMIT, cut):
                    write_all(new, late)
                    cut += len(late)
            finally:
                os.close(new)
                temporary.unlink(missing_ok=True)
    finally:
        os.close(old)


def file_identity(st):
    born = getattr(st, "st_birthtime_ns", None)
    if born is None:
        born = int(getattr(st, "st_birthtime", 0) * 1e9)
    return f"{st.st_dev}:{st.st_ino}:{born}"


def _stderr_is_owner_log(root):
    try:
        fd2 = os.fstat(2)
        if not stat.S_ISREG(fd2.st_mode):
            return False
        current = os.lstat(root / "owner.log")
        if (current.st_dev, current.st_ino) == (fd2.st_dev, fd2.st_ino):
            return True
        if fd2.st_nlink:
            return False
        with open_private(root / "owner-log.rotated") as rotated:
            return file_identity(fd2) in rotated.read().split()
    except OSError:
        return False


def _reattach_owner_log_if_replaced(root):
    log_path = root / "owner.log"
    with open_private(root / "owner-log.lock") as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        try:
            fd2 = os.fstat(2)
        except OSError:
            return
        if not stat.S_ISREG(fd2.st_mode):
            return
        try:
            current = os.lstat(log_path)
        except FileNotFoundError:
            current = None
        if current is not None and not stat.S_ISREG(current.st_mode):
            raise RuntimeError("unsafe observer state file")
        if current is not None and (current.st_dev, current.st_ino) == (fd2.st_dev, fd2.st_ino):
            return
        descriptor = os.open(log_path, os.O_RDWR | os.O_CREAT | os.O_APPEND | os.O_NOFOLLOW, 0o600)
        try:
            os.fchmod(descriptor, 0o600)
            if not stat.S_ISREG(os.fstat(descriptor).st_mode):
                raise RuntimeError("unsafe observer state file")
            with _STDERR_LOCK:
                os.dup2(descriptor, 2)
        finally:
            os.close(descriptor)


def file_sha256(path):
    try:
        return hashlib.sha256(path.read_bytes()).hexdigest()
    except OSError:
        return ""


_LOADED_SHA256 = {Path(__file__).resolve().name:
                  globals().get("_EXECUTED_MAIN_SHA256") or file_sha256(Path(__file__).resolve())}
RUN_BOOTSTRAP = (
    "import sys\n"
    "sys.path[:]=[e for e in sys.path if e]\n"
    "import fcntl,hashlib,os,stat,traceback\n"
    "r=os.environ.pop('_FM_OWNER_LOG_ROOT','') or (os.path.join(os.environ['FM_STATE_OVERRIDE'],'github-accounting') if os.environ.get('FM_STATE_OVERRIDE') else '')\n"
    "def _re():\n"
    " if not r: return\n"
    " lf=os.path.join(r,'owner-log.lock');lp=os.path.join(r,'owner.log')\n"
    " g=os.open(lf,os.O_RDWR|os.O_CREAT|os.O_NOFOLLOW,0o600)\n"
    " try:\n"
    "  os.fchmod(g,0o600)\n"
    "  if not stat.S_ISREG(os.fstat(g).st_mode): raise RuntimeError('unsafe observer state file')\n"
    "  fcntl.flock(g,fcntl.LOCK_EX);f2=os.fstat(2)\n"
    "  if not stat.S_ISREG(f2.st_mode): return\n"
    "  try: cur=os.lstat(lp)\n"
    "  except FileNotFoundError: cur=None\n"
    "  if cur is not None and not stat.S_ISREG(cur.st_mode): raise RuntimeError('unsafe observer state file')\n"
    "  if cur is not None and (cur.st_dev,cur.st_ino)==(f2.st_dev,f2.st_ino): return\n"
    "  fd=os.open(lp,os.O_RDWR|os.O_CREAT|os.O_APPEND|os.O_NOFOLLOW,0o600)\n"
    "  try:\n"
    "   os.fchmod(fd,0o600)\n"
    "   if not stat.S_ISREG(os.fstat(fd).st_mode): raise RuntimeError('unsafe observer state file')\n"
    "   os.dup2(fd,2)\n"
    "  finally: os.close(fd)\n"
    " finally: os.close(g)\n"
    "try:\n"
    " _re();p=sys.argv[1];s=os.path.dirname(os.path.abspath(p))\n"
    " try: c=(os.getcwd(),s)\n"
    " except OSError: c=(s,)\n"
    " sys.path[:]=[s]+[e for e in sys.path if e not in c]\n"
    " d=open(p,'rb').read()\n"
    " g={'__name__':'__main__','__file__':p,'_EXECUTED_MAIN_SHA256':hashlib.sha256(d).hexdigest()}\n"
    " sys.argv=sys.argv[1:];exec(compile(d,p,'exec'),g)\n"
    "except SystemExit: raise\n"
    "except BaseException:\n"
    " try: _re()\n"
    " except BaseException: pass\n"
    " traceback.print_exc();sys.exit(1)\n"
)


def loaded_code_is_stale():
    here = Path(__file__).resolve()
    return any(file_sha256(here.with_name(name)) not in ("", loaded)
               for name, loaded in list(_LOADED_SHA256.items()))


def code_digest(loaded=None):
    here = Path(__file__).resolve()
    disk_sha256 = file_sha256(here)
    if not disk_sha256:
        return ""
    hasher = hashlib.sha256()
    for name in (here.name, *WATCHED_CODE_FILES):
        found = (loaded or {}).get(name) or (disk_sha256 if name == here.name else file_sha256(here.with_name(name)))
        if found:
            hasher.update(f"{name}\0{found}\0".encode("utf-8"))
    return hasher.hexdigest()


class OwnerLockHeld(RuntimeError):
    pass


@contextmanager
def ownership(root, mode):
    with open_private(root / "owner.lock") as lock:
        try:
            fcntl.flock(lock, mode | fcntl.LOCK_NB)
        except BlockingIOError:
            raise OwnerLockHeld from None
        yield lock


def database(root):
    path = root / "observations.sqlite"
    populated = path.exists() and path.stat().st_size > 0
    if not populated:
        with open_private(path):
            pass
    db = sqlite3.connect(path)
    if populated and db.execute("PRAGMA application_id").fetchone()[0] != APPLICATION_ID:
        db.close()
        raise RuntimeError("refusing database not owned by the observer")
    db.execute("PRAGMA auto_vacuum=FULL")
    db.execute("PRAGMA secure_delete=ON")
    db.execute(f"PRAGMA application_id={APPLICATION_ID}")
    db.execute("CREATE TABLE IF NOT EXISTS observations (observed REAL NOT NULL, kind TEXT NOT NULL, payload TEXT NOT NULL)")
    db.execute("CREATE INDEX IF NOT EXISTS observations_time ON observations(observed)")
    caller = ",".join(f"json_extract(payload,'$.{field}')" for field in CALLER_FIELDS)
    db.execute(f"CREATE INDEX IF NOT EXISTS observations_caller ON observations(kind,{caller})")
    db.commit()
    return db


def record(db, kind, payload, observed=None):
    stamp = time.time() if observed is None else observed
    payload = dict(payload, observed_at=stamp, kind=kind)
    db.execute("INSERT INTO observations VALUES (?,?,?)", (stamp, kind, json.dumps(payload, sort_keys=True)))


def prune(db, now):
    changed = db.execute(f"""DELETE FROM observations WHERE observed < :cutoff AND NOT (kind='process'
        AND EXISTS (SELECT 1 FROM observations other WHERE other.kind='process_end' AND {SAME_CALLER}
                    AND other.observed >= :cutoff)
        AND NOT EXISTS (SELECT 1 FROM observations other WHERE other.kind='process' AND {SAME_CALLER}
                        AND other.rowid > observations.rowid))""", {"cutoff": now - RETENTION}).rowcount
    db.commit()
    # auto_vacuum reclaims expired payload pages at commit, without a full
    # database rewrite on the sampler's critical path.
    return changed


def words(command):
    # ps renders a command line, not an argv protocol. Do not interpret shell
    # syntax or treat a quote as proof that a payload can safely be disclosed.
    return command.split()


def split_label(value):
    parts = words(value)
    return (Path(parts[0]).name if parts else ""), max(len(parts) - 1, 0)


class NativeArgv(list):
    """Escaped native argv tokens paired with unescaped caller basenames."""

    __slots__ = ("basenames",)

    def __init__(self, items, basenames=()):
        super().__init__(items)
        self.basenames = basenames


def label(argv, index, split_whitespace):
    value = argv[index]
    if split_whitespace:
        return split_label(value)[0]
    if isinstance(argv, NativeArgv) and index < len(argv.basenames):
        return argv.basenames[index]
    return Path(value).name


def executable(argv, *, split_whitespace=True):
    if not argv:
        return "", [], None
    name = label(argv, 0, split_whitespace)
    flags, script = [], None
    allowed = NO_VALUE_FLAGS.get(re.sub(r"[\d.]+$", "", name.lower()))
    if allowed is not None:
        for index, word in enumerate(argv[1:], 1):
            if allowed.fullmatch(word):
                flags.append(word)
                continue
            if not word.startswith("-"):
                script = label(argv, index, split_whitespace)
            break
    return name, flags, script


def safe_argv(argv):
    """Withhold arbitrary values, including unknown options and shell fragments."""
    native = isinstance(argv, NativeArgv)
    name, flags, script = executable(argv, split_whitespace=not native)
    if not name:
        return []
    name_extra = 0 if native else split_label(argv[0])[1]
    if name_extra or not native and argv[0] != argv[0].strip():
        return [name, *["[REDACTED]"] * (name_extra + len(argv) - 1)]
    result = [name, *flags]
    start = 1 + len(flags)
    script_extra = 0
    script_padded = False
    if script:
        script_padded = not native and argv[start] != argv[start].strip()
        script_extra = 0 if native else split_label(argv[start])[1]
        result += [script, *["[REDACTED]"] * script_extra]
        start += 1
    command_prefix = not (script_extra or script_padded) and (script or name) in ("gh", "gh-axi")
    for word in argv[start:]:
        if command_prefix and word in COMMANDS:
            result.append(word)
            continue
        command_prefix = False
        option = word.split("=", 1)[0]
        if option in OPTIONS:
            result.append(option + ("=[REDACTED]" if "=" in word else ""))
        else:
            result.append("[REDACTED]")
    return result


_SIBLING_CACHE = {}


def sibling(name):
    entry = _SIBLING_CACHE.get(name)
    if entry is None:
        path = Path(__file__).resolve().with_name(name)
        try:
            data = path.read_bytes()
        except OSError as error:
            _LOADED_SHA256[name] = ""
            entry = (False, f"{name}: {type(error).__name__}")
        else:
            _LOADED_SHA256[name] = hashlib.sha256(data).hexdigest()
            namespace = {"__name__": "<run_path>", "__file__": str(path)}
            try:
                exec(compile(data, str(path), "exec", dont_inherit=True), namespace)
                entry = (True, namespace)
            except Exception as error:
                entry = (False, f"{name}: {type(error).__name__}")
        _SIBLING_CACHE[name] = entry
    ok, payload = entry
    if not ok:
        raise RuntimeError(payload) from None
    return payload


def progress_api():
    # bin/fm-duration.py owns the no-progress verdict, its interval and the blind-telemetry rule.
    return sibling("fm-duration.py")


_SPAWNED_LOCK = threading.Lock()
_SPAWNED = set()


def track(child):
    if child is not None:
        with _SPAWNED_LOCK:
            _SPAWNED.difference_update([ended for ended in _SPAWNED if ended.returncode is not None])
            _SPAWNED.add(child)


def wait_for_progress(child):
    """Wait for a private child; TimeoutExpired only on the shared no-progress verdict."""
    api = progress_api()
    return api["communicate_progress"](child, api["positive_override"]("FM_DURATION_NO_PROGRESS_SECS",
                                                                       api["NO_PROGRESS_LIMIT"]), on_proc=track)


# measured: value=0.05 date=2026-12-03 host=Mac-Studio.local margin=37 (10 SIGKILL + wait trials on sleep children took 1.291 to 1.335 ms)
SHUTDOWN_REAP_WAIT = 0.05


def end_child(child):
    # The unreaped child owns a fresh session/group, so its numeric group cannot
    # be reused by an unrelated caller. Holding the wait lock keeps any thread
    # from reaping an exited leader between the check and the kill, so a
    # descendant that still holds the leader's pipe dies with its group.
    with getattr(child, "_waitpid_lock", None) or _SPAWNED_LOCK:
        if child.returncode is None:
            try:
                os.killpg(child.pid, signal.SIGKILL)
            except (ProcessLookupError, PermissionError):
                pass
    try:
        child.wait(timeout=SHUTDOWN_REAP_WAIT)
    except subprocess.TimeoutExpired:
        pass


def end_owned_children(table, threads, sample_error):
    # bin/fm-proc-budget-tree.py reads the table natively, so a hung ps cannot block this.
    for _ in range(10):
        with _SPAWNED_LOCK:
            children = list(_SPAWNED)
        for child in children:
            end_child(child)
        if table is not None:
            try:
                rows = table.read()
            except sample_error:
                rows = {}
            for pid, row in rows.items():
                if row[0] == os.getpid() and not row[3]:
                    try:
                        os.kill(pid, signal.SIGKILL)
                    except ProcessLookupError:
                        pass
        alive = [thread for thread in threads if thread is not None and thread.is_alive()]
        if not alive:
            return
        alive[0].join(0.1)


def ps_process_table():
    child = subprocess.Popen(["ps", "-axo", "pid=,ppid=,lstart=,command="],
                             env=dict(os.environ, LC_ALL="C", COLUMNS="100000"),
                             stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                             stderr=subprocess.DEVNULL, text=True, start_new_session=True)
    track(child)
    try:
        stdout, _ = wait_for_progress(child)
    except subprocess.TimeoutExpired:
        end_child(child)
        raise
    if child.returncode:
        raise RuntimeError("process table unavailable")
    rows = {}
    for line in stdout.splitlines():
        match = ROW.fullmatch(line)
        if match:
            pid, ppid, start, command = match.groups()
            rows[int(pid)] = (int(ppid), " ".join(start.split()), words(command))
    if not rows:
        raise RuntimeError("process table unavailable")
    return rows


def system_ps_on_path():
    try:
        checker = progress_api().get("_is_system_ps_cached")
        return callable(checker) and bool(checker(os.environ.get("PATH")))
    except (OSError, RuntimeError):
        return False


@lru_cache(maxsize=None)
def argument_limit(libc, ctl_kern):
    mib = (ctypes.c_int * 2)(ctl_kern, KERN_ARGMAX)
    value = ctypes.c_int(0)
    size = ctypes.c_size_t(ctypes.sizeof(value))
    if libc.sysctl(mib, 2, ctypes.byref(value), ctypes.byref(size), None, 0) or value.value <= 0:
        return 1048576
    return value.value


def darwin_process_table():
    info = sibling("fm-proc-info.py")
    records = info["kinfo_table"]()
    if not records:
        raise RuntimeError("process table unavailable")
    rows = {}
    p_pid = info["P_PID"]
    e_ppid = info["E_PPID"]
    e_uid = info["E_UID"]
    p_comm = info["P_COMM"]
    p_stat = info["P_STAT"]
    szomb = info["SZOMB"]
    lstart = info["lstart"]
    shown = info["shown"]
    libc = info["libc"]
    arg_max = argument_limit(libc, info["CTL_KERN"])
    my_uid = os.geteuid()
    buf = ctypes.create_string_buffer(65536)
    mib = (ctypes.c_int * 3)(info["CTL_KERN"], info["KERN_PROCARGS2"], 0)
    size = ctypes.c_size_t(0)
    p_start, kinfo_size = info["P_START"], info["KINFO_SIZE"]
    live = ctypes.create_string_buffer(kinfo_size)
    live_mib = (ctypes.c_int * 4)(info["CTL_KERN"], info["KERN_PROC"], info["KERN_PROC_PID"], 0)
    unpack_i = struct.Struct("i").unpack_from
    unpack_I = struct.Struct("I").unpack_from

    def same_user_live(raw):
        return unpack_I(raw, e_uid)[0] == my_uid and raw[p_stat] != szomb

    for record_bytes in records:
        pid = unpack_i(record_bytes, p_pid)[0]
        ppid = unpack_i(record_bytes, e_ppid)[0]
        start = " ".join(lstart(record_bytes).split())
        args = None
        if same_user_live(record_bytes):
            try:
                mib[2] = pid
                full = buf
                while True:
                    size.value = len(full)
                    rc = libc.sysctl(mib, 3, full, ctypes.byref(size), None, 0)
                    if rc == 0 and size.value < len(full):
                        break
                    if (rc and ctypes.get_errno() != errno.ENOMEM) or len(full) >= arg_max:
                        raise LookupError(pid)
                    full = ctypes.create_string_buffer(min(len(full) * 2, arg_max))
                data = ctypes.string_at(full, size.value)
                argc = unpack_i(data, 0)[0]
                exec_end = data.find(b"\0", 4)
                argv_start = 4 + ((exec_end - 4 + 1 + 7) & ~7)
                if exec_end < 4 or argv_start > len(data) or any(data[exec_end:argv_start]):
                    raise LookupError(pid)
                # maxsplit leaves the environment block as one unsplit remainder.
                split = data[argv_start:].split(b"\0", argc)
                if argc < 1 or len(split) <= argc:
                    raise LookupError(pid)
                words_raw = split[:argc]
                argv_end = max(argv_start, len(data) - len(split[argc]) - 1)
                if _PLAIN_ARG_BLOCK.search(data, argv_start, argv_end) is None:
                    args = [word.decode("ascii") for word in words_raw]
                else:
                    args = NativeArgv(
                        (shown(word.translate(_WS_TO_SPACE)) for word in words_raw),
                        tuple(shown(word.translate(_WS_TO_SPACE).rstrip(b"/").rsplit(b"/", 1)[-1]) if word else ""
                              for word in words_raw),
                    )
            except (OSError, LookupError, struct.error, IndexError):
                pass
        if args is not None:
            live_mib[3] = pid
            size.value = kinfo_size
            if (libc.sysctl(live_mib, 4, live, ctypes.byref(size), None, 0)
                    or size.value != kinfo_size
                    or unpack_i(live, p_pid)[0] != pid
                    or live.raw[p_start:p_start + 16] != record_bytes[p_start:p_start + 16]
                    or not same_user_live(live.raw)):
                args = None
        if args is None:
            comm_bytes = record_bytes[p_comm:p_comm + 17].split(b"\0", 1)[0]
            comm = comm_bytes.decode("ascii") if _PLAIN_COMM.search(comm_bytes) is None else shown(comm_bytes)
            args = ["(" + comm + ")"]
        rows[pid] = (ppid, start, args)
    return rows


def process_table_with_source():
    if (sys.platform == "darwin"
            and os.environ.get("FM_GITHUB_ACCOUNTING_FORCE_PS") in (None, "", "0")
            and system_ps_on_path()):
        try:
            return darwin_process_table(), "darwin-kern-procargs2"
        except Exception:
            pass
    return ps_process_table(), "ps-command-line-projection"


def process_table():
    rows, _argv_source = process_table_with_source()
    return rows


def process_records(rows, seen, *, argv_source="ps-command-line-projection"):
    current = set()
    found = []
    for pid, (ppid, start, argv) in rows.items():
        name, _flags, script = executable(argv, split_whitespace=False)
        if (script or name) not in ("gh", "gh-axi"):
            continue
        identity = (pid, start)
        current.add(identity)
        if identity in seen:
            continue
        chain, visited, parent = [], {pid}, ppid
        while parent in rows and parent not in visited:
            visited.add(parent)
            ancestor, born, args = rows[parent]
            chain.append({"pid": parent, "ppid": ancestor, "start": born, "argv": safe_argv(args)})
            parent = ancestor
        found.append({"pid": pid, "ppid": ppid, "start": start, "argv": safe_argv(argv),
                      "argv_source": argv_source, "ancestors": chain,
                      "ancestor_end": "root" if parent == 0 else "cycle" if parent in visited else "unobserved"})
    return found, current


def owner_status(root):
    with open_private(root / "owner.lock") as lock:
        try:
            fcntl.flock(lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
        except BlockingIOError:
            try:
                lock.seek(0)
                return json.load(lock)
            except (ValueError, OSError):
                return {"state": "starting"}
    return {"state": "stopped"}


class Scan(threading.Thread):
    """One process-table read off the owner's loop; the loop judges its result."""

    def __init__(self, source):
        super().__init__(daemon=True)
        self.source = source
        self.rows = self.error = None
        self.argv_source = "ps-command-line-projection"
        self.read_at = None

    def run(self):
        rows = error = None
        argv_source = "ps-command-line-projection"
        try:
            result = self.source()
            if self.source is process_table_with_source:
                rows, argv_source = result
            else:
                rows = result
        except Exception as caught:
            error = caught
        # Stamped here, not when the loop next wakes and folds the result, so a
        # record's time is the time of the read whatever the scan pace is. The
        # stamp is published before the result, so whoever sees rows sees it.
        self.read_at = time.time()
        self.argv_source = argv_source
        self.error = error
        self.rows = rows


def stop_without_progress(child, expired):
    try:
        wait_for_progress(child)
    except subprocess.TimeoutExpired:
        expired.set()
        end_child(child)


def quota_result(db, child, stream, began, run_id, timed_out):
    stream.seek(0)
    try:
        projection = stream.read(1024 * 1024).decode("utf-8", "replace")
        match = QUOTA_BODY.search(projection)
        if timed_out or child.returncode or match is None:
            raise ValueError("unavailable")
        fields = {key: int(value) for key, value in zip(("used", "reset", "limit", "remaining"), match.groups())
                  if value != "null"}
        status = "observed"
    except (ValueError, KeyError, TypeError):
        fields, status = {}, "unavailable"
    record(db, "quota", {"run_id": run_id, "status": status, "source": "REST rate_limit resources.graphql",
                         "endpoint": "rate_limit", "host": os.environ.get("GH_HOST", "github.com"),
                         "request_started_at": began, "request_pid": child.pid,
                         "exit_code": child.returncode, "graphql": fields,
                         **({"reason": "timeout"} if timed_out else {})})
    stream.close()


def run(root, duration=None, ready=None, *, process_source=None, expected_digest=None):
    # Root-home execution uses ps; deterministic callers inject the same table
    # shape without changing filtering, ancestry, identity or storage behavior.
    reattach_log = ready is not None
    if reattach_log:
        _reattach_owner_log_if_replaced(root)
    else:
        with open_private(root / "owner-log.lock") as guard:
            fcntl.flock(guard, fcntl.LOCK_EX)
            reattach_log = _stderr_is_owner_log(root)
    source = process_table_with_source if process_source is None else process_source
    progress = progress_api()
    tree = sibling("fm-proc-budget-tree.py")
    table = None
    if sys.platform == "darwin":
        try:
            info = SimpleNamespace(**sibling("fm-proc-info.py"))
        except Exception:
            info = None
        native = progress["NATIVE_ROWS"]
        usable = info is not None and callable(getattr(info, "tree_rows", None))
        native["module"], native["unusable"] = (info, False) if usable else (None, True)
        if info is not None and all(hasattr(info, name) for name in (
                "kinfos", "P_PID", "E_PPID", "E_PGID", "process_identity", "P_STAT", "SZOMB")):
            table = tree["Table"].__new__(tree["Table"])
            table.proc = info
    else:
        _LOADED_SHA256["fm-proc-info.py"] = file_sha256(Path(__file__).resolve().with_name("fm-proc-info.py"))
        try:
            table = tree["Table"]()
        except Exception:
            table = None
    startup_digest = code_digest(_LOADED_SHA256)
    stale = loaded_code_is_stale() or expected_digest not in (None, startup_digest)
    if stale:
        startup_digest = ""
    with redirect_stderr(LockedStderr(sys.stderr)), ownership(root, fcntl.LOCK_EX) as lock:
        if reattach_log:
            _reattach_owner_log_if_replaced(root)
        lock.truncate(0)
        db = database(root)
        run_id = uuid.uuid4().hex
        metadata = {"state": "running", "pid": os.getpid(), "run_id": run_id, "started_at": time.time()}
        if startup_digest:
            metadata["code_sha256"] = startup_digest
        json.dump(metadata, lock)
        lock.flush()
        stopped = False
        rollover = stale

        def stop_requested(_number, _frame):
            nonlocal stopped
            stopped = True

        for number in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(number, stop_requested)
        child = stream = expired = scan = verdict = None
        seen = {}
        epoch = 0
        scans = failures = 0
        max_gap = 0.0
        previous = None
        started = next_process = next_quota = time.monotonic()

        def finish_scan():
            nonlocal scan, failures, epoch
            finished, scan = scan, None
            if isinstance(finished.error, SAMPLE_ERRORS):
                failures += 1
            elif finished.error is not None:
                raise finished.error
            else:
                found, current = process_records(finished.rows, seen, argv_source=finished.argv_source)
                observed = finished.read_at
                for pid, start in sorted(seen.keys() - current):
                    _stamp, item = seen.pop((pid, start))
                    record(db, "process_end", {field: item[field] for field in CALLER_FIELDS}, observed)
                for item in found:
                    epoch += 1
                    seen[(item["pid"], item["start"])] = (None, dict(item, run_id=run_id, epoch=epoch,
                                                                  first_observed_at=observed))
                for identity, (stamp, item) in seen.items():
                    if stamp is None or observed - stamp >= RETENTION / 2:
                        record(db, "process", item, observed)
                        seen[identity] = (observed, item)

        try:
            prune(db, time.time())
            record(db, "owner", dict(metadata, action="start", process_interval=PROCESS_INTERVAL, quota_interval=QUOTA_INTERVAL))
            db.commit()
            if not rollover:
                latest = code_digest()
                rollover = loaded_code_is_stale() or bool(latest) and latest != startup_digest
            if ready is not None:
                os.write(ready, b"rollover\n" if rollover else b"ready\n")
                os.close(ready)
                ready = None
            while not stopped and not rollover:
                now = time.monotonic()
                if duration is not None and now - started >= duration:
                    break
                try:
                    if (root / "stop").read_text() == run_id:
                        break
                except FileNotFoundError:
                    pass
                if child is not None and child.poll() is not None:
                    quota_result(db, child, stream, began, run_id, expired.is_set())
                    child = stream = None
                    db.commit()
                if scan is not None and not scan.is_alive():
                    finish_scan()
                    db.commit()
                # A tick that finds the earlier scan still in flight stays due, so the
                # next scan starts when that one ends and not a whole pace later.
                if now >= next_process and scan is None:
                    next_process = now + PROCESS_INTERVAL
                    if previous is not None:
                        max_gap = max(max_gap, now - previous)
                    previous = now
                    scans += 1
                    scan = Scan(source)
                    scan.start()
                if now >= next_quota:
                    record(db, "sampling", {"run_id": run_id, "scans": scans, "failures": failures,
                                             "max_gap_seconds": max_gap, "process_interval": PROCESS_INTERVAL})
                    scans = failures = 0
                    max_gap = 0.0
                    prune(db, time.time())
                    bound_owner_log(root)
                    current_digest = code_digest()
                    if loaded_code_is_stale() or current_digest and current_digest != startup_digest:
                        rollover = True
                        break
                    if child is None:
                        began = time.time()
                        stream = tempfile.TemporaryFile(dir=root)
                        try:
                            child = subprocess.Popen(["gh-axi", "api", "rate_limit", "--jq", QUOTA_JQ, "--full"],
                                                     stdout=stream, stderr=subprocess.DEVNULL,
                                                     stdin=subprocess.DEVNULL, start_new_session=True)
                        except OSError:
                            stream.close()
                            stream = None
                            record(db, "quota", {"run_id": run_id, "status": "unavailable", "endpoint": "rate_limit",
                                                 "source": "REST rate_limit resources.graphql", "reason": "command_unavailable"})
                        else:
                            track(child)
                            expired = threading.Event()
                    else:
                        record(db, "quota", {"run_id": run_id, "status": "pending", "endpoint": "rate_limit",
                                             "source": "REST rate_limit resources.graphql", "request_pid": child.pid})
                    if child is not None and (verdict is None or not verdict.is_alive()):
                        verdict = threading.Thread(target=stop_without_progress, args=(child, expired), daemon=True)
                        verdict.start()
                    db.commit()
                    next_quota = time.monotonic() + QUOTA_INTERVAL
                pause = max(0, min(next_process, next_quota) - time.monotonic())
                if scan is not None and pause == 0:
                    pause = PROCESS_INTERVAL / 10  # a due tick waits for the scan in flight
                time.sleep(pause)
        finally:
            if ready is not None:
                os.close(ready)
            if child is not None:
                end_child(child)
                stream.close()
            end_owned_children(table, (verdict, scan), tree["SampleError"])
            if scan is not None and scan.rows is not None:
                finish_scan()
            observed = time.time()
            for _stamp, item in seen.values():
                record(db, "process", item, observed)
            record(db, "sampling", {"run_id": run_id, "scans": scans, "failures": failures,
                                     "max_gap_seconds": max_gap, "process_interval": PROCESS_INTERVAL})
            record(db, "owner", {"run_id": run_id, "action": "code-rollover" if rollover else "stop"})
            db.commit()
            db.close()


def stop_owner(root, status):
    if status.get("run_id"):
        with open_private(root / "stop") as marker:
            marker.seek(0)
            marker.truncate()
            marker.write(status["run_id"])
        while owner_status(root).get("run_id") == status["run_id"]:
            time.sleep(min(0.05, PROCESS_INTERVAL))
    elif status["state"] != "stopped":
        raise RuntimeError("owner is starting; retry stop after readiness")


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("command", choices=("start", "run", "status", "stop", "prune", "records"))
    parser.add_argument("--duration", type=float)
    parser.add_argument("--kind")
    parser.add_argument("--ready-fd", type=int, help=argparse.SUPPRESS)
    parser.add_argument("--expected-digest", help=argparse.SUPPRESS)
    args = parser.parse_args()
    if args.duration is not None and (args.command != "run" or not 0 < args.duration < float("inf")):
        parser.error("--duration must be finite, positive and used with run")
    if args.kind is not None and args.command != "records":
        parser.error("--kind is for records")
    os.umask(0o077)
    root = private_root()
    if args.command == "status":
        print(json.dumps(owner_status(root)))
    elif args.command == "run":
        run(root, args.duration, args.ready_fd, expected_digest=args.expected_digest)
    elif args.command == "start":
        with open_private(root / "start.lock") as starting:
            try:
                fcntl.flock(starting, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                raise OwnerLockHeld from None
            status = owner_status(root)
            if status["state"] == "starting":
                raise OwnerLockHeld
            if status["state"] != "stopped":
                current_digest = code_digest()
                running_digest = status.get("code_sha256")
                if (status.get("run_id") and isinstance(running_digest, str) and running_digest
                        and current_digest and running_digest != current_digest):
                    stop_owner(root, status)
                    status = owner_status(root)
                if status["state"] == "starting":
                    raise OwnerLockHeld
                if status["state"] != "stopped":
                    print(json.dumps(status))
                    return
            for _attempt in range(5):
                expected = code_digest()
                log = owner_log(root)
                read_fd, write_fd = os.pipe()
                try:
                    child = subprocess.Popen([sys.executable, *(["-P"] if sys.version_info >= (3, 11) else []),
                                              "-c", RUN_BOOTSTRAP, str(Path(__file__).resolve()),
                                              "run", "--ready-fd", str(write_fd),
                                              *(["--expected-digest", expected] if expected else [])],
                                             env=dict(os.environ, _FM_OWNER_LOG_ROOT=str(root)),
                                             pass_fds=(write_fd,), start_new_session=True, stdin=subprocess.DEVNULL,
                                             stdout=subprocess.DEVNULL, stderr=log)
                    os.close(write_fd)
                    write_fd = None
                    reply = os.read(read_fd, 32)
                    if reply == b"ready\n":
                        break
                    if child.wait() == BUSY:
                        raise OwnerLockHeld
                    if reply != b"rollover\n":
                        raise RuntimeError("observer failed to start")
                finally:
                    os.close(log)
                    os.close(read_fd)
                    if write_fd is not None:
                        os.close(write_fd)
            else:
                raise RuntimeError("observer failed to start")
            print(json.dumps(owner_status(root)))
    elif args.command == "stop":
        status = owner_status(root)
        stop_owner(root, status)
        print(json.dumps({"state": "stopped"}))
    else:
        with ownership(root, fcntl.LOCK_SH):
            db = database(root)
            try:
                if args.command == "prune":
                    print(json.dumps({"removed": prune(db, time.time())}))
                else:
                    query = "SELECT payload FROM observations"
                    parameters = ()
                    if args.kind is not None:
                        query += " WHERE kind=?"
                        parameters = (args.kind,)
                    for row in db.execute(query + " ORDER BY observed,rowid", parameters):
                        print(row[0])
            finally:
                db.close()


if __name__ == "__main__":
    if "_EXECUTED_MAIN_SHA256" not in globals() and "run" in sys.argv[1:]:
        here = Path(__file__).resolve()
        try:
            raw = here.read_bytes()
        except OSError:
            _LOADED_SHA256[here.name] = ""
        else:
            exec(compile(raw, str(here), "exec", dont_inherit=True),
                 {"__name__": "__main__", "__file__": str(here),
                  "_EXECUTED_MAIN_SHA256": hashlib.sha256(raw).hexdigest()})
            sys.exit(0)
    try:
        main()
    except OwnerLockHeld:
        print("fm-github-accounting: busy (owner lock held); retry", file=sys.stderr)
        sys.exit(BUSY)
    except (OSError, RuntimeError, sqlite3.Error):
        # No exception text: command output/path arguments can contain secrets.
        print("fm-github-accounting: operation unavailable (check owner status/state permissions)", file=sys.stderr)
        sys.exit(1)
