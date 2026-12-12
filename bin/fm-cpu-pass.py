#!/usr/bin/env python3
"""
fm-cpu-pass.py - host-wide CPU pass pool for CPU-heavy test bursts.

Usage:
  fm-cpu-pass.sh run [--passes K] [--label TEXT] [--log-fd N] [--wait-file PATH] -- COMMAND [ARGS...]
  fm-cpu-pass.sh status [--json]
  fm-cpu-pass.sh size

`run` waits for K passes from the pool, runs COMMAND while holding them, and
exits with COMMAND's status (128+n when a signal n ended it).
`status` reports how many passes are held and by whom; `size` prints the pool
size so a caller can size its own worker count (for example pytest -n).

The pool bounds CPU-heavy bursts (test suites, their workers and lint roots), not agents
or sessions: interactive work never asks for a pass and is never queued.
docs/cpu-pass-pool.md owns the cross-repository protocol this command
implements: pool directory and size, slot and turnstile locks, the
FM_CPU_PASS_HELD nested marker, and degrading without a pass.
This header owns the command's own behavior below.

Waiting:
  - A waiter polls with backoff (50 ms growing to 500 ms) and never times out:
    a pass request queues, it does not fail. Time spent waiting is outside
    COMMAND, so a bound the caller places inside COMMAND (for example a
    per-script timeout) does not start until the passes are held.
  - After 2 s of waiting it writes one notice, then one every 60 s, to the log
    fd, naming the pool size and the current holders; on acquisition after a
    notice it writes the wait time.
  - --wait-file PATH writes the milliseconds spent queued (0 when no wait, nested
    or degraded) before COMMAND starts, so a caller can leave the wait out of its
    own timing; a path that cannot be written never changes COMMAND's status.
  - K must be a positive integer no larger than size; otherwise exit 125.
  - SIGTERM or SIGHUP while waiting ends the waiter with 128+n; SIGINT with 130.

Running:
  - COMMAND runs as a child in the caller's process group, so a group signal
    reaches it directly. The holder ignores SIGTERM, SIGINT and SIGHUP while
    the child runs and keeps the passes until the child exits: passes stay with
    running work and are never forwarded or doubled.
  - The child's environment gains FM_CPU_PASS_HELD=<K> (0 when degraded) and
    FM_CPU_PASS_TOKENS, a private directory that is the mini pool of K tokens of
    this reservation, removed when COMMAND ends.
  - Nested work takes no new passes and may request at most the inherited count.
    FM_CPU_PASS_HELD must be a nonnegative decimal integer or run exits 125,
    including without Python; 0 denotes degraded work and imposes no budget.
    When FM_CPU_PASS_TOKENS names a live directory, a nested run LEASES its
    --passes (default 1) tokens from it, waiting while sibling work holds them,
    so every descendant draws on the one reservation and workers alive together
    never exceed the passes held. COMMAND then sees FM_CPU_PASS_HELD=<leased
    count> and a token directory of its own with exactly that many tokens. With
    no token directory (a holder that only exports the marker, or a hand-set
    marker) a nested run executes COMMAND unchanged and the marker is trusted.
  - Only this owner retains slot descriptors; close-on-exec/close_fds prevents
    COMMAND and its descendants retaining passes after COMMAND exits. The passes
    (and leased tokens) stay held until COMMAND itself ends: a guard process
    started before COMMAND keeps the descriptors open, ignores TERM, INT and
    HUP, polls COMMAND's pid at the waiters' own poll cap, and exits when it is
    gone, so killing only this owner does not free a pass for a second worker.
    COMMAND's other descendants hold nothing; a reused pid keeps the pass a
    little longer. ordinary TERM/INT/HUP still keep the owner until COMMAND ends.
    The guard is started before COMMAND and has said it is ready before COMMAND
    starts, never after: no moment exists in which COMMAND runs and nothing but its
    starter holds the passes. COMMAND writes its own pid into the pipe the guard
    reads, between fork and exec, so the guard knows it whatever happens to the
    starter or to COMMAND's descriptors. When the guard cannot be started or dies
    before it is ready, or the token directory cannot be created, the passes are
    returned and COMMAND runs without one with FM_CPU_PASS_HELD=0, said once. A nested
    request that cannot lease (no file locks) runs under the inherited marker and says so once.
    The log fd is closed; stdout and stderr carry only COMMAND's own output.
  - A degraded run (the protocol's rule 7) writes one notice to the log fd.

Exit status of `run`: COMMAND's own status; 126 when COMMAND cannot be
executed, 127 when it is not found, 125 for a usage error.
"""

import argparse
import errno
import json
import os
from pathlib import Path
import random
import shutil
import signal
import stat
import tempfile
import subprocess
import sys
import time
from typing import List, Optional, Tuple

try:
    import fcntl  # type: ignore
except ImportError:  # pragma: no cover - platform without POSIX locks
    fcntl = None  # type: ignore

HELD_ENV = "FM_CPU_PASS_HELD"
TOKENS_ENV = "FM_CPU_PASS_TOKENS"
FIRST_NOTICE_SECS = 2.0
NOTICE_EVERY_SECS = 60.0
POLL_MIN_SECS = 0.05
POLL_MAX_SECS = 0.5


class PoolUnavailable(Exception):
    """The pool cannot be used on this host; callers run without a pass."""


def log(fd: int, message: str) -> None:
    try:
        os.write(fd, ("fm-cpu-pass: " + message + "\n").encode("utf-8", "replace"))
    except OSError:
        pass


def pool_size() -> int:
    return max(1, os.cpu_count() or 1)


def pool_dir() -> str:
    explicit = os.environ.get("FM_CPU_POOL_DIR", "").strip()
    if explicit:
        return explicit
    home = os.environ.get("HOME", "").strip()
    if not home:
        raise PoolUnavailable("HOME and FM_CPU_POOL_DIR are both unset")
    return os.path.join(home, ".cache", "fm-cpu-pool")


def ensure_pool_dir(path: str) -> None:
    if fcntl is None:
        raise PoolUnavailable("this platform has no fcntl file locks")
    try:
        os.makedirs(path, mode=0o700, exist_ok=True)
        info = os.lstat(path)
    except OSError as exc:
        raise PoolUnavailable("pool directory %s is unusable: %s" % (path, exc))
    if not stat.S_ISDIR(info.st_mode):
        raise PoolUnavailable("pool path %s is not a directory" % path)
    if hasattr(os, "getuid") and info.st_uid != os.getuid():
        raise PoolUnavailable("pool directory %s is owned by another user" % path)


def open_lock(path: str) -> int:
    fd = os.open(path, os.O_RDWR | os.O_CREAT | getattr(os, "O_CLOEXEC", 0), 0o600)
    return fd


def try_lock(fd: int) -> bool:
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except OSError as exc:
        if exc.errno in (errno.EWOULDBLOCK, errno.EAGAIN, errno.EACCES):
            return False
        raise


def slot_path(directory: str, index: int) -> str:
    return os.path.join(directory, "slot-%d.lock" % index)


def read_holder(path: str) -> str:
    try:
        with open(path, "r", encoding="utf-8", errors="replace") as handle:
            return handle.read().strip()
    except OSError:
        return ""


def probe_slots(directory: str, size: int) -> List[Tuple[int, bool, str]]:
    """Returns (index, held, holder text) for every slot without keeping any."""
    result = []
    for index in range(size):
        path = slot_path(directory, index)
        fd = open_lock(path)
        try:
            free = try_lock(fd)
        finally:
            os.close(fd)
        result.append((index, not free, "" if free else read_holder(path)))
    return result


def holders_summary(directory: str, size: int) -> str:
    labels = [text for _, held, text in probe_slots(directory, size) if held and text]
    if not labels:
        return "holders unknown"
    shown = labels[:5]
    more = len(labels) - len(shown)
    summary = "; ".join(shown)
    if more > 0:
        summary += "; and %d more" % more
    return "holders: " + summary


def acquire(directory: str, size: int, passes: int, label: str, log_fd: int) -> List[int]:
    started = time.monotonic()
    next_notice = started + FIRST_NOTICE_SECS
    noticed = False
    delay = POLL_MIN_SECS

    def maybe_notice(what: str) -> None:
        nonlocal next_notice, noticed
        now = time.monotonic()
        if now < next_notice:
            return
        log(log_fd, "waiting %ds for %d CPU pass(es) for %s: %s; pool size %d; %s" % (
            int(now - started), passes, label, what, size, holders_summary(directory, size)))
        noticed = True
        next_notice = now + NOTICE_EVERY_SECS

    turnstile = open_lock(os.path.join(directory, "turnstile.lock"))
    try:
        while not try_lock(turnstile):
            maybe_notice("another request is collecting passes")
            time.sleep(delay)
            delay = min(POLL_MAX_SECS, delay * 2)
        held: List[int] = []
        held_slots = set()
        delay = POLL_MIN_SECS
        order = list(range(size))
        record = ("pid=%d passes=%d since=%d label=%s\n" % (
            os.getpid(), passes, int(time.time()), label.replace("\n", " "))).encode("utf-8", "replace")
        while True:
            random.shuffle(order)
            for index in order:
                if len(held) >= passes:
                    break
                if index in held_slots:
                    continue
                fd = open_lock(slot_path(directory, index))
                if try_lock(fd):
                    held.append(fd)
                    held_slots.add(index)
                    try:
                        os.ftruncate(fd, 0)
                        os.pwrite(fd, record, 0)
                    except OSError:
                        pass
                else:
                    os.close(fd)
            if len(held) >= passes:
                break
            # Keep the slots already collected: only the turnstile holder
            # collects, so partial slots cannot deadlock against another
            # collector, and a multi-pass request is not starved.
            maybe_notice("all passes in use")
            time.sleep(delay)
            delay = min(POLL_MAX_SECS, delay * 2)
    finally:
        os.close(turnstile)
    if noticed:
        log(log_fd, "got %d CPU pass(es) for %s after %ds" % (
            passes, label, int(time.monotonic() - started)))
    return held


def make_tokens() -> str:
    """A private directory that is the mini pool of one holder's reservation (docs/cpu-pass-pool.md rule 6)."""
    return tempfile.mkdtemp(prefix="fm-cpu-tokens-")


def drop_tokens(path: str) -> None:
    if path:
        shutil.rmtree(path, ignore_errors=True)


class Guard:
    """The guard process that keeps a command's passes (and its token directory) until that command ends.

    It is started BEFORE the command and has said it is ready before the command is started, so no moment
    exists in which a command runs and nothing but its starter holds the passes. The command inherits the
    write end of a pipe the guard reads and writes its OWN pid into it (announce, run in the command's
    process between fork and exec), so the guard knows the command no matter what happens to the starter
    or to the command's descriptors afterwards. The guard then polls that pid. A command that was never
    heard from leaves the guard reading a pipe only the command still holds, so the guard keeps the passes
    until the command, and any process that inherited the pipe, ends: never shorter than the command lives.
    """

    def __init__(self, child: "subprocess.Popen", write_fd: int) -> None:
        self.child = child
        self.write_fd = write_fd

    def inherit(self) -> Tuple[int, ...]:
        return (self.write_fd,) if self.write_fd >= 0 else ()

    def announce(self) -> None:
        """Runs in the command's own process before its exec: tell the guard which pid it keeps the passes for."""
        try:
            os.write(self.write_fd, ("%d\n" % os.getpid()).encode())
        except OSError:
            pass  # the guard then waits for the pipe to close, which is when the command and its inheritors end

    def close_write(self) -> None:
        if self.write_fd >= 0:
            try:
                os.close(self.write_fd)
            except OSError:
                pass
            self.write_fd = -1

    def stop(self) -> None:
        self.close_write()
        try:
            self.child.kill()
        except OSError:
            pass
        try:
            self.child.wait()
        except OSError:
            pass


def _ignore_signals() -> None:
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, signal.SIG_IGN)


def start_guard(fds: List[int], tokens: str = "") -> Optional[Guard]:
    """Start the guard of the passes FDS before their command exists and wait until it is ready; None when there is nothing to hold.

    The guard is `fm-cpu-pass.py guard`: a fresh interpreter that inherits only FDS and its two pipes, ignores
    TERM, INT and HUP, tells the starter it is ready, and removes TOKENS (the reservation's token directory)
    once the command is gone. It raises OSError when the guard cannot be started or exits before it is ready;
    the caller then does not run the command under the passes (the protocol's degrade rule) and never leaves
    the command running with nothing keeping them.
    """
    if not fds:
        return None
    read_fd, write_fd = os.pipe()
    ready_read, ready_write = os.pipe()
    try:
        child = subprocess.Popen(
            [sys.executable or "python3", os.path.abspath(__file__), "guard", "--fd", str(read_fd), "--ready-fd", str(ready_write), "--tokens", tokens],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            close_fds=True, pass_fds=tuple(fds) + (read_fd, ready_write), preexec_fn=_ignore_signals)
    except BaseException:
        for fd in (read_fd, write_fd, ready_read, ready_write):
            os.close(fd)
        raise
    os.close(read_fd)
    os.close(ready_write)
    try:
        ready = os.read(ready_read, 1) == b"R"  # the guard's word, or the end of the pipe when it died first
    finally:
        os.close(ready_read)
    if not ready:
        os.close(write_fd)
        child.wait()
        raise OSError(errno.EIO, "the pass guard exited before it was ready")
    return Guard(child, write_fd)


def stop_guard(guard: Optional[Guard]) -> None:
    if guard is not None:
        guard.stop()


def cmd_guard(args: argparse.Namespace) -> int:
    """Internal: say ready, then hold the inherited pass descriptors until the command named on the pipe ends."""
    try:
        os.write(args.ready_fd, b"R")
        os.close(args.ready_fd)
    except OSError:
        return 1
    pid_text = b""
    while not pid_text.endswith(b"\n"):
        chunk = os.read(args.fd, 64)
        if not chunk:
            break
        pid_text += chunk
    os.close(args.fd)
    if pid_text.endswith(b"\n"):
        pid = int(pid_text)
        while True:
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                break
            except PermissionError:
                pass
            time.sleep(POLL_MAX_SECS)  # no faster than the waiters it releases the pass to poll for it
    drop_tokens(args.tokens)
    return 0


def exit_code_for(returncode: int) -> int:
    if returncode < 0:
        return 128 + (-returncode)
    return returncode


def run_child(command: List[str], env: dict, log_fd: int, guard: Optional[Guard] = None) -> int:
    """Run COMMAND as a child, keep it in the caller's group, and return its exit status.

    While the child runs, SIGTERM, SIGINT and SIGHUP are ignored here, so running
    work is never cut short.
    """
    previous = {}
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        previous[signum] = signal.signal(signum, signal.SIG_IGN)
    try:
        try:
            def start_command() -> None:
                if guard is not None:
                    guard.announce()
                _restore_default_signals()
            child = subprocess.Popen(
                command, env=env, close_fds=True,
                pass_fds=guard.inherit() if guard is not None else (),
                preexec_fn=start_command)
        except FileNotFoundError:
            log(log_fd, "command not found: %s" % command[0])
            return 127
        except PermissionError:
            log(log_fd, "command not executable: %s" % command[0])
            return 126
        if guard is not None:
            guard.close_write()  # the command has told the guard its pid; only the command holds the pipe now
        while True:
            try:
                return exit_code_for(child.wait())
            except InterruptedError:  # pragma: no cover - PEP 475 retries
                continue
    finally:
        stop_guard(guard)
        for signum, handler in previous.items():
            signal.signal(signum, handler)


def _restore_default_signals() -> None:
    for signum in (signal.SIGTERM, signal.SIGINT, signal.SIGHUP):
        signal.signal(signum, signal.SIG_DFL)


def exec_direct(command: List[str], env: dict, log_fd: int) -> int:
    if log_fd > 2:
        try:
            os.close(log_fd)
        except OSError:
            pass
    try:
        os.execvpe(command[0], command, env)
    except FileNotFoundError:
        log(2, "command not found: %s" % command[0])
        return 127
    except PermissionError:
        log(2, "command not executable: %s" % command[0])
        return 126
    return 126  # pragma: no cover - execvpe does not return


def write_wait(path: str, started: float) -> None:
    """Record the milliseconds queued since STARTED for a caller that times COMMAND itself."""
    if not path:
        return
    try:
        Path(path).write_text("%d\n" % round((time.monotonic() - started) * 1000), encoding="utf-8")
    except OSError:
        pass


def release_fds(fds: List[int]) -> None:
    for fd in fds:
        try:
            os.close(fd)
        except OSError:
            pass


def cmd_run(args: argparse.Namespace) -> int:
    command = list(args.command)
    if command and command[0] == "--":
        command = command[1:]
    if not command:
        log(2, "run needs a command after --")
        return 125
    log_fd = args.log_fd
    env = dict(os.environ)
    size = pool_size()
    passes = args.passes
    if not 1 <= passes <= size:
        log(log_fd, "--passes must be between 1 and the pool size (%d)" % size)
        return 125
    if HELD_ENV in env:
        inherited = env[HELD_ENV]
        if not inherited or not inherited.isascii() or not inherited.isdecimal():
            log(log_fd, "%s must be a nonnegative decimal integer" % HELD_ENV)
            return 125
        held_count = int(inherited)
        if held_count and passes > held_count:
            log(log_fd, "--passes must not exceed %s (%d)" % (HELD_ENV, held_count))
            return 125
        tokens = env.get(TOKENS_ENV, "")
        if held_count and tokens and os.path.isdir(tokens):
            return lease_tokens(command, env, log_fd, tokens, held_count, passes, args.label or os.path.basename(command[0]), args.wait_file)
        write_wait(args.wait_file, time.monotonic())
        return exec_direct(command, env, log_fd)
    label = args.label or os.path.basename(command[0])
    try:
        directory = pool_dir()
        ensure_pool_dir(directory)
    except PoolUnavailable as exc:
        log(log_fd, "running %s without a CPU pass: %s" % (label, exc))
        env[HELD_ENV] = "0"
        write_wait(args.wait_file, time.monotonic())
        return exec_direct(command, env, log_fd)
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, signal.SIG_DFL)
    queued_at = time.monotonic()
    try:
        held = acquire(directory, size, passes, label, log_fd)
    except KeyboardInterrupt:
        return 130
    except OSError as exc:
        log(log_fd, "running %s without a CPU pass: %s" % (label, exc))
        env[HELD_ENV] = "0"
        write_wait(args.wait_file, queued_at)
        return exec_direct(command, env, log_fd)
    write_wait(args.wait_file, queued_at)
    tokens = ""
    guard = None
    try:
        tokens = make_tokens()
        guard = start_guard(held, tokens)
    except OSError as exc:
        # The pass is returned and the command runs without one, said once: never stop the work, and never run it
        # under a pass nothing keeps (rule 7).
        release_fds(held)
        drop_tokens(tokens)
        log(log_fd, "running %s without a CPU pass: cannot set up what keeps it: %s" % (label, exc))
        env[HELD_ENV] = "0"
        env.pop(TOKENS_ENV, None)
        return exec_direct(command, env, log_fd)
    env[HELD_ENV] = str(passes)
    env[TOKENS_ENV] = tokens
    try:
        return run_child(command, env, log_fd, guard=guard)
    finally:
        drop_tokens(tokens)
        release_fds(held)


def lease_tokens(command: List[str], env: dict, log_fd: int, tokens: str, held_count: int, passes: int, label: str, wait_file: str) -> int:
    """Nested work under a holder's reservation: lease PASSES of its tokens for COMMAND, waiting for them if siblings hold them.

    The holder's passes are one reservation; every descendant that starts a CPU-bound worker leases from the same
    tokens, so sibling runners cannot each spend all of it. COMMAND gets the leased count as its own reservation.
    """
    for signum in (signal.SIGTERM, signal.SIGHUP):
        signal.signal(signum, signal.SIG_DFL)
    queued_at = time.monotonic()
    if fcntl is None:
        # Rule 7 for a nested request too: no file locks, so no lease; the work runs and the one notice is said.
        log(log_fd, "running %s without leasing from its reservation: this platform has no fcntl file locks" % label)
        write_wait(wait_file, queued_at)
        return exec_direct(command, env, log_fd)
    try:
        leased = acquire(tokens, held_count, passes, label, log_fd)
    except KeyboardInterrupt:
        return 130
    except Exception as exc:  # OSError, or any failure of the token directory: the work still runs, said once
        log(log_fd, "running %s without leasing from its reservation: %s" % (label, exc))
        write_wait(wait_file, queued_at)
        return exec_direct(command, env, log_fd)
    write_wait(wait_file, queued_at)
    sub = ""
    guard = None
    try:
        sub = make_tokens()
        guard = start_guard(leased, sub)
    except OSError as exc:
        release_fds(leased)
        drop_tokens(sub)
        log(log_fd, "running %s without leasing from its reservation: cannot set up what keeps the lease: %s" % (label, exc))
        return exec_direct(command, env, log_fd)
    env[HELD_ENV] = str(passes)
    env[TOKENS_ENV] = sub
    try:
        return run_child(command, env, log_fd, guard=guard)
    finally:
        drop_tokens(sub)
        release_fds(leased)


def cmd_status(args: argparse.Namespace) -> int:
    try:
        size = pool_size()
        directory = pool_dir()
        ensure_pool_dir(directory)
    except PoolUnavailable as exc:
        if args.json:
            print(json.dumps({"available": False, "reason": str(exc)}, sort_keys=True))
        else:
            print("pool unavailable: %s" % exc)
        return 0
    slots = probe_slots(directory, size)
    held = [(index, text) for index, is_held, text in slots if is_held]
    if args.json:
        print(json.dumps({
            "available": True,
            "dir": directory,
            "size": size,
            "held": len(held),
            "free": size - len(held),
            "holders": [{"slot": index, "holder": text} for index, text in held],
        }, sort_keys=True))
    else:
        print("pool=%d held=%d free=%d dir=%s" % (size, len(held), size - len(held), directory))
        for index, text in held:
            print("slot-%d %s" % (index, text or "(holder unknown)"))
    return 0


def cmd_size(_args: argparse.Namespace) -> int:
    print(pool_size())
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="fm-cpu-pass.sh",
        description="Host-wide CPU pass pool for CPU-heavy test bursts; see the engine header.",
    )
    sub = parser.add_subparsers(dest="action")
    run = sub.add_parser("run", help="hold passes while running a command")
    run.add_argument("--passes", type=int, default=1, help="exact passes to hold (default 1; must be between 1 and the pool size)")
    run.add_argument("--label", default="", help="holder label shown in status and notices")
    run.add_argument("--log-fd", type=int, default=2, help="fd for wait notices (default 2)")
    run.add_argument("--wait-file", default="", help="file receiving the milliseconds spent queued before COMMAND starts")
    run.add_argument("command", nargs=argparse.REMAINDER, help="-- COMMAND [ARGS...]")
    status = sub.add_parser("status", help="report held and free passes")
    status.add_argument("--json", action="store_true", help="print one JSON object")
    sub.add_parser("size", help="print the pool size")
    guard = sub.add_parser("guard", help=argparse.SUPPRESS)  # internal: the process that keeps a command's passes
    guard.add_argument("--fd", type=int, required=True)
    guard.add_argument("--ready-fd", type=int, required=True)
    guard.add_argument("--tokens", default="")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return 0 if exc.code == 0 else 125
    if args.action == "run":
        return cmd_run(args)
    if args.action == "status":
        return cmd_status(args)
    if args.action == "size":
        return cmd_size(args)
    if args.action == "guard":
        return cmd_guard(args)
    parser.print_help(sys.stderr)
    return 125


if __name__ == "__main__":
    sys.exit(main())
