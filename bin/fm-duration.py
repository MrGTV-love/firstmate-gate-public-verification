#!/usr/bin/env python3
"""Host-local command timing and timeout ownership.

Usage: fm-duration.py record KEY MILLISECONDS EXIT [--sample-id ID] [--uncalibrated] [--timed-out] [--load-start LOAD]
       fm-duration.py record-batch < KEY<TAB>MS<TAB>EXIT<TAB>CALIBRATION<TAB>LOAD_START<TAB>LOAD_END<TAB>TIMED_OUT lines
       fm-duration.py limit KEY [--percentile 95|99] [--margin N] [--fallback SECONDS]
       fm-duration.py run [--max-silent-seconds SECONDS] KEY -- COMMAND [ARGS...]
       fm-duration.py gate [--log-fd N] [--wait-file PATH] [--pass-wait-file PATH] [--cpu-file PATH] [--cpu-pass LABEL] [--passes N] KEY -- COMMAND [ARGS...]
       fm-duration.py timeout KEY MILLISECONDS [--event-id ID]
       fm-duration.py path
       fm-duration.py keep-going INACTIVITY_SECONDS -- COMMAND [ARGS...]
       fm-duration.py progress-check RECORD PID INACTIVITY_SECONDS|default [PATH...] [--while-alive]
       fm-duration.py check-literals [--base REF | --report]

run accepts and ignores --pipeline-priority CLASS and --pipeline-admitted, which
briefs and starts from before no-mistakes run admission was removed still pass.
run and keep-going export NM_AUTHOR_MODELS to the command as a JSON array: any
inherited value merged with the FM_TASK_ID task's ship models (current meta,
launch-models history and relaunch prior, read from FM_STATE_OVERRIDE, else the
directory of an absolute FM_TASK_INBOX naming <task>.inbox, else the home's
state), so no-mistakes selects a reviewer
family independent of the ship author; with neither, it is left unchanged.

keep-going is the record-free operational command runner: its only automatic
stop is INACTIVITY_SECONDS without output or cumulative process-tree CPU growth.
It has no absolute wall-clock bound and writes no timing or backlog records.
For run, opt-in --max-silent-seconds N (or FM_DURATION_MAX_SILENT_SECS > 0;
default 0, off) initiates SIGTERM (begin_stop) when COMMAND emits no stdout
or stderr bytes for N seconds (unless paused on downstream output backpressure),
even if CPU ticks or telemetry is blind; once stopping begins, run's existing
cleanup contract (no_progress or FM_DURATION_CLEANUP_SECS / 6h) governs SIGKILL.
Each nested runner keeps its own bound, so a hung inner read is stopped by its
own owner and an outer owner sees an inner sampler's CPU only until then.
Process-tree CPU comes from a readable FM_PROC_ROOT_OVERRIDE or /proc
(/proc/<pid>/stat, as Git Bash/MSYS exposes it), otherwise on Darwin from an
in-process read of the tree (bin/fm-proc-info.py tree_rows) when the system ps is the
ps on PATH and every tree member is live and readable, otherwise ps (with libproc CPU
on Darwin, whose ps omits waited-child time). A failed native root read makes
the sample blind; only non-root members may fall back to ps CPU. Where a
confined worker's sandbox refuses to execute setuid ps, the process table, the
process-group check behind a Darwin EPERM group signal and a slot holder's
start time come from bin/fm-proc-info.py instead. Without a complete sample,
including unavailable native imports, one cpu_telemetry_unavailable line names
the platform and nothing is stopped for inactivity: a missing sample is neither
progress nor a stall.
Samples include waited-child CPU so reaping cannot erase work between polls.
Runnable descendants also prevent an idle verdict: a rounded CPU counter is
not proof that a process awaiting or using a CPU made no progress.
communicate_progress provides the same inactivity rule for captured Python
sources whose caller owns descendant cleanup. progress-check keeps an atomic,
identity-bound observation record for an existing PID plus optional file
signatures; it returns 124 only after consecutive valid observations show no
progress for the inactivity interval. First, failed, corrupt or reused-PID
observations never authorize a stop. Missing telemetry does not prove a stall.
PID 0 selects file-only observation and requires at least one watched path; the
observer's own CPU never becomes publisher progress. --while-alive on a positive
PID additionally returns 3 for a dead/zombie peer or an observed PID reuse once
no descendant it was last observed with remains; it never signals anything. In that mode the PID is a liveness fence only: activity
(CPU, runnable work, forks) is not progress toward an outcome, so only watched
files reset inactivity. Tests use it to distinguish a missing outcome after
peer exit from a productive publisher that is merely slow. An inactivity of
"default" selects the operational no-progress policy below.
These inactivity bounds exist to recover genuinely hung work, not to cap the
duration of productive work. The default operational policy is 15 quiet minutes;
callers' historical timeout overrides now select inactivity intervals instead.

The JSONL table is FM_DURATION_FILE, otherwise FM_DURATION_HOME/data/command-durations.jsonl
(the owning home fm-spawn exports to ship and scout workers), otherwise
FM_DATA_OVERRIDE/command-durations.jsonl, otherwise FM_HOME/data/command-durations.jsonl.
With no home supplied the code root is the home; a write there reports once that
the record is checkout-local and not durable. path prints the resolved table.
FM_DURATION_FILE=off disables recording (fixture copies should use off or their
own isolated file). Writers hold an exclusive flock on the sibling .lock file
and readers a shared one.

A variable that is set but empty names nothing and counts as unset. A location
variable must be an absolute path, so the table never resolves against the
caller's directory. The table, its .lock and .compact siblings, and the
calibration scratch file are never written inside a git work tree unless the
table sits under the home's data directory and that work tree is a firstmate
checkout (it holds bin/fm-duration.py): a firstmate tool must not
change a project copy. A refused location prints one stderr line, records
nothing and exits 0 (path prints off, limit keeps the caller's fallback);
gitignore is never relied on to hide a misplaced write. Recording and
process-group execution require POSIX Python; pure literal lint works on native
Windows Python, while limit explicitly preserves the existing fallback when
POSIX locks are absent.

Every row, limit and filing is scoped to host and repository: the helper derives
the repository from the origin remote of the working directory (owner/name), else
the top-level directory name, so one repository's samples never set another's
ceiling; rows without a repository are not used for limits. Keys stay short.
Rows carry host, repository, command key, wall milliseconds, exit, timestamp, the 1-minute
load at start and at end (data only, never a selection rule) and CPU count;
optional sample ids deduplicate repeated recordings. Only successful completed calibration-eligible samples enter
nearest-rank percentiles. Cache hits, partial lint selections and memory-fallback
successes remain recorded with calibration=false and cannot shrink a
cold-analysis deadline. --uncalibrated records other successful work that is not
evidence for that command's ceiling. Timeout rows are censored lower bounds, not
completed latency.

A limit is max(caller's explicit or fallback bound, percentile x the stated
margin), rounded up to whole seconds, so measurement can raise an operator bound
but never lower it. Sample-count policy: a host/key needs MIN_SAMPLES eligible
samples before its measured value applies; below that, limit reports the missing
calibration and returns the caller's fallback, or zero (no destructive deadline
while gathering calibration). A shell caller whose fallback is 0 had no deadline
before this table existed, so fm_duration_limit keeps it record-only and never
applies a measured kill. Retention policy: compaction keeps the newest
KEEP_SAMPLES samples per host, repository and key once any of them exceeds
COMPACT_AT sample rows; timeout and filed rows are always kept.

The default margin is 3, and run reports p99 x 3 as a "slower than usual"
advisory line rather than using it to stop healthy slow work. run stops a
command only at a true extreme: no output, no runnable descendant and no
process-tree CPU progress for 15 minutes (FM_DURATION_NO_PROGRESS_SECS). No
wall-clock bound stops work that is still progressing. For run, CPU is progress
only above an idle floor: more than IDLE_CPU_FLOOR_SECS of tree CPU gained
within the trailing IDLE_CPU_WINDOW_SECS, because sleeping processes keep
accruing housekeeping CPU (the constants' comment holds the measured creep), so
a tree blocked on a peer is stopped even while its counters tick. Work that
uses less CPU than the floor and writes nothing, such as a slow silent network
read, reads as a stall; it should print progress. The floor can hold the clock
for up to one window after the last real CPU burst. keep-going keeps any CPU
growth as progress. On a no-progress stop, run first writes one
read-only process snapshot of the command's group and descendants (pid, ppid,
state, CPU, elapsed and executable name; never argv or the environment, at
most SNAPSHOT_ROWS rows) to command-duration-trips/ beside the table, keeping
the newest SNAPSHOT_KEEP, and names it as snapshot= in the trip line; with
recording off or refused the rows go to stderr instead. The stop signals the
command's process group only. Resources a command owns outside that group,
such as Docker containers, networks and volumes that the Docker daemon holds,
survive the stop, so such a command must stop and remove its own resources in
its TERM handling or its owner's cleanup; run neither finds nor removes them.
For run, a blind stretch is neither idle time nor progress, from the start of
the run onward until a stop begins: each sample that cannot read complete
tree CPU pauses the no-progress clock for the interval it ends, and the CPU window restarts once
samples return, so CPU gained across the gap is not credited as progress. A
no-progress stop therefore needs the bound in sighted time; a run that stays
blind is not stopped, because a blind sample is not demonstrated lack of progress. keep-going keeps its base rule:
it stops nothing while its latest sample is blind. The floor's owner is fm-repair, then Main once the
repair session hands back: reassess it from the trip snapshots after the first
5 real run trips, or at once after any reported false trip.
Claim and tier: run's stops are containment of the command's own process group
for a cooperative caller (Standard tier). Outside resources the command creates
(Docker containers, networks and volumes, anything another daemon holds) are
excluded from that claim by the policy owner's decision; their containment
belongs to the command's owner, such as the C5 corpus driver, which must clean
them up on its own stop.
Outside a cleanup, run stops no key while no complete
process-tree CPU sample exists (a failed
native root read, ps and fm-proc-info.py both unavailable, or native imports
that cannot load): run then makes no no-progress decision and prints one
cpu_telemetry_unavailable line, because a missing sample is neither progress
nor a stall. Once a forwarded signal or a no-progress stop begins a cleanup,
the cleanup SIGKILL rule below still applies. Polling cadence is observation,
not a failure deadline, and neither an idle or failed sample nor an elapsed
read wait kills work. Completion of the command's leader, a forwarded signal,
or the no-progress stop ends the run; descendants that outlive the
leader and still hold its output streams are neither awaited nor counted as
live work.
An expiry or the first forwarded signal sends SIGTERM to the process group and
then waits for the leader to exit, with no guessed grace number, so a leader's
own TERM cleanup runs for as long as it keeps making progress. SIGKILL goes to
the group only when the leader has exited and group members remain, on a second
forwarded signal, when the cleanup shows no output and no process-tree CPU
progress (for run, CPU above the same idle floor) for the same no-progress
interval (counted from the stop, or from the cleanup's last progress), or when
the cleanup itself has run for CLEANUP_LIMIT (6 hours, FM_DURATION_CLEANUP_SECS). During a cleanup a blind
sample is not progress and does not pause that interval, so a cleanup that
stays blind is still killed after it. A TERM cleanup that
waits quietly on another owner, such as a Docker teardown blocked on the
daemon, should therefore print progress while it waits. A true no-progress stop still records a timed-out
sample, so repeated stops file the same repair work as any other real limit.
run exports FM_DURATION_MANAGED_KEY so a self-instrumented command with the same
key leaves its one complete wall-time sample to the outer runner.
It also exports a task-local FM_DURATION_CALIBRATION_FILE: self-instrumented
commands write 0 there to exclude a warm/partial run, or 1 for eligible work.
The runner propagates the classification to its own sample and removes the file.

Per-key slot gate. A test.* key admits at most FM_TEST_KEY_SLOTS concurrent
copies (default 2; 0 turns the gate off; whole numbers up to 16) host-wide, so
the same heavy suite started in several worktrees takes turns instead of
multiplying its process churn. run takes a slot before it starts its clock, so
the wait is in neither the recorded sample nor run's stop and report clocks; gate is for
a caller that times COMMAND itself (bin/fm-test-run.sh wraps each script in it):
it runs COMMAND with this process's stdio and the --log-fd descriptor, and
writes the milliseconds it queued behind busy slots to --wait-file before COMMAND
starts (0 when a slot was free at once), so that caller can leave the wait out of
its sample. --cpu-file receives the command tree's CPU milliseconds after
COMMAND exits; gate's docstring owns what that sample counts. Slots are exclusive
non-blocking flock files in a per-key directory under FM_TEST_SLOT_DIR, else
$HOME/.cache/fm-test-slots, created mode 0700 and owned by the caller. The
kernel releases a flock on every exit, SIGKILL included, so no lock directory
needs repair and a killed run frees its slot at once; the lock is held by this
process alone and never inherited by COMMAND, so a test's own leftover daemon
can never hold a slot for good. Each holder writes a record of its pid and
the epoch at which it took the slot; taking a free slot runs no ps. A waiter's
notice names the key it waits on and each holder, with one ps call (or
fm-proc-info.py call under confinement) per holder,
and flags a record whose pid is gone or whose process started more than 2
seconds after the recorded epoch (the pid was reused; ps start times have
one-second resolution, hence the slack), so a reused pid is never taken for the
holder. Only a held lock reads as a busy slot: a flock that fails any other way
runs the command without a slot, like any unusable slot file. A waiter prints
its first notice after 2 seconds and another every 60, and waits until a holder
ends: no elapsed time admits it, so a further copy never runs beside the limit
because a holder is slow (the retired FM_TEST_SLOT_WAIT_SECONDS is no longer
read). A holder that never ends is bounded only by its own stop rules, as it is
for the CPU passes it holds. The gate shapes throughput and is not a safety
boundary, so it never blocks a test for good and never stops one when the slot
directory or a slot file is unusable or this Python has no POSIX file locks: it
runs without a slot and says so. A malformed FM_TEST_KEY_SLOTS or
FM_CPU_PASS_HELD refuses the command by name (exit 125 from gate).
docs/configuration.md "Test slots per key" owns the sizing rationale.

Nesting and wait cycles. A command run under a slot exports FM_TEST_SLOT_HELD (the
keys the processes above it hold, tab separated) and FM_TEST_SLOT_PIDS (their gate
pids). The same key nested inside it takes no second slot: that is the only
exemption, and it is the holder's own ancestry (it still takes its CPU tokens, below).
Every other key counts all holders
of that key at any nesting depth, so a gate test.K under another key waits for an
unnested test.K holder as it does when nothing is nested. A nested waiter publishes
a locked record naming its key and its chain of gate pids in FM_TEST_SLOT_DIR/waiters
(the lock is its liveness; a dead waiter's record is removed by the next reader) and the
(pid, key) of each gate above it. A gate takes a slot, starts its command and writes the
command's pid into its own slot record (kind and command). The one exception to "a waiter
starts only when a holder ends" is a PROVEN wait cycle, and the proof is constructive: a
gate does nothing but wait for its one command (no timer, no other job), so it cannot end
until that command ends. A waiter's chain is proven when every gate in it is a gate (not a
run, whose progress rule can stop its command) whose slot record names, as its command, the
next gate in the chain, and for the last gate the waiter itself (the same process when the
command exec'd into the nested gate). A set of proven waiters is a closed wait cycle when
every holder of every member's key is a gate in some member's chain, so none of them can end,
and every member's chain holds a key some member waits for, so a waiter that only waits on
the cycle is a tail, not a member. With several slots per key every holder counts: two keys
whose holders all wait on each other are one cycle, and one holder that runs free leaves
nobody in it. A waiter that sees,
on two polls in a row, that it belongs to the largest such set has closed a proven wait
cycle; the earliest queued member runs beside the limit, says so and takes no slot,
so gates that each hold a key and reach each other's key through gates alone (directly or
through exec) both finish. That is the one admission that is not a holder ending, and it
is at most one extra copy of a key per cycle.
Anything else gets NO exception, because nothing available shows what another kind of
process waits on (macOS reports no wait channel for any process): a user shell between
two gates, a pass wrapper, a runner, a shell that waits on a builtin timer beside its
background gate. Such a waiter starts only when a holder ends. The residual is stated
plainly: a real cycle with a user shell between the gates waits until a holder ends,
which in a true cycle nobody does; there is no timeout, reaper or other mechanism for it
(amendment A-4 decided this rule: the one constructive exception above, and no other
exception, timeout or reaper). Only gates that export FM_TEST_SLOT_PIDS and
FM_TEST_SLOT_HELD can be seen. FM_CPU_PASS_HELD, which a caller can claim without holding
any pass, never lets a command skip a slot.

CPU pass for test.* keys. run, and gate (which takes the pass by default; --cpu-pass
LABEL names the holder in the pool's holder list), take one pass of the host-wide CPU
pass pool (bin/fm-cpu-pass.py; docs/cpu-pass-pool.md owns the protocol) together with
the slot, before the command starts its clock, so a queued command counts toward
neither the clock nor the stop rules, and export FM_CPU_PASS_HELD=1 to COMMAND (0 when
the pool cannot be used) with FM_CPU_PASS_TOKENS, the tokens of that reservation that
nested bin/fm-cpu-pass.sh runs lease. The slot and the pass are one acquisition: a
waiter holds neither while it waits. It watches for a free slot holding nothing, takes
the pass (queueing in the pool as any request does), tries the slot, and when another
waiter has taken that slot meanwhile it returns the pass and waits again. A process that
took its slot through gate or run therefore holds a pass in the same moment, unless the
pool cannot be used, and never waits for a pass while it holds a slot. Inside a pass whose
holder exported tokens, gate (--passes N, default 1) and run lease N of those tokens in the
same acquisition with their slot, again waiting holding neither, unless an ancestor gate
holds this very key (that gate's slot is its own, but the CPU work still takes its
tokens; run, which is the same worker as the gate above it, leases that gate's whole
count); the command then gets the leased count as its own reservation. A fresh gate
takes the N passes it asks for. A count below one, above the pool size or above a
positive inherited count is a usage error (exit 125) that runs nothing, fresh, nested
or degraded alike. A command nested under a
holder takes no pass of the pool. The pass stays held until COMMAND itself ends: a guard
process, started BEFORE COMMAND and ready before COMMAND starts, so no moment exists in
which COMMAND runs and nothing but this process holds the pass, keeps the pass descriptors
open and exits when COMMAND's pid is gone (COMMAND writes its own pid into the pipe the
guard reads between fork and exec, so the guard knows it whatever happens to this process
or to COMMAND's descriptors afterwards; a command never heard from keeps the guard until
the pipe closes, which is when it and its inheritors end), so killing only this process
does not free the pass for a second worker (COMMAND's own
descendants do not hold it; a reused pid keeps it a little longer, which is the safe
direction). --wait-file receives the milliseconds spent waiting for the slot and
--pass-wait-file the milliseconds spent waiting for a pass or a token lease, so a caller can
leave each out of its sample. A pool that cannot be used (no bin/fm-cpu-pass.py beside this
helper is silent; no flock, no pool directory or a foreign-owned one, a token directory
that cannot be created, or a guard that cannot be started is reported once) runs COMMAND
without a pass, and COMMAND sees FM_CPU_PASS_HELD=0.

A timeout is a real limit that stopped a command, reported by the owner of that
limit (run's no-progress stop, fm_run_timed, the lint root bound, the
per-script bound, or record --timed-out); an exit code of 124 or 137 alone never counts. The second timeout for a
host/key files a deterministic ship item through the owning home's
fm-tasks-axi.sh (FM_HOME set to FM_DURATION_HOME when present) with the observed
lower bounds, for the project registered in that home's data/projects.md under the
repository's name, else for firstmate; later events update the ledger without duplicating an open item.
When that item is done or gone and a timeout recurs, a new item naming the old
one is filed. A self-imposed read wait that ended while its command continued is
not a timeout and is never recorded as one. Filing failure
remains retryable and is reported, never silently marked filed. Manual-backlog
homes use compatible tasks-axi for this automated addition as well.

check-literals compares bin/ against the merge-base with origin/main (main if
no remote ref exists). Existing literals are grandfathered by path and exact
statement, not line number; existing limits that were only moved are listed in
bin/fm-duration-existing-limits.tsv (path, value, exact statement). Added or
changed bounds need an adjacent measured: note with value, ISO date, host and
margin. --report lists all current literals without enforcing or changing them.
It recognizes shell bound calls including fm_duration_limit/fm_duration_timed
fallbacks, timeout flags with optional unit suffixes, timeout/deadline/budget
assignments and Python/JS timeout keyword values.
"""
import argparse
import collections
import contextlib
import datetime
import errno
import functools
try:
    import fcntl
except ImportError:
    fcntl = None  # Native Windows Python cannot use the POSIX timing runner.
import hashlib
import io
import importlib.util
import json
import math
import os
from pathlib import Path
import platform
import re
import select
import signal
import shlex
import shutil
import selectors
import stat
import struct
import subprocess
import sys
import threading
import time
import tempfile
import uuid
import warnings

ROOT = Path(__file__).resolve().parent.parent
PROC_INFO = ROOT / 'bin' / 'fm-proc-info.py'
HOST = platform.node()
MIN_SAMPLES = 5  # sample-count policy: eligible samples before a measured limit applies
KEEP_SAMPLES = 100  # sample-count policy: newest samples kept per host and key
COMPACT_AT = 200  # sample-count policy: host/key sample rows that trigger compaction
# run's lifetime is a progress rule, not a duration target: silence for this
# long with no runnable descendant and no process-tree CPU progress (for run,
# CPU above the idle floor below; for keep-going, any growth) is the only
# extreme that stops a command. No wall-clock bound stops a command that is
# still making progress.
NO_PROGRESS_LIMIT = 900
# Once a stop has begun, a cleanup that ignores SIGTERM is killed after this
# long, and a detached writer that delivers output or a record after its
# command ended gives up on a sink blocked this long. Neither stops work that
# has not already been stopped. Both limits have environment overrides for tests.
CLEANUP_LIMIT = 6 * 3600
# run's idle CPU floor: sleeping processes keep accruing housekeeping CPU, so
# only a tree that gains more than IDLE_CPU_FLOOR_SECS of CPU within the
# trailing IDLE_CPU_WINDOW_SECS shows CPU progress. A stalled corpus run
# (bash, Python and Docker clients blocked on the daemon) crept 0.029-0.084 s
# per minute over 332 one-minute intervals (median 0.045, at most 0.74 s in any
# 900 s); a bash -> python3 -> docker events tree crept 0.01 s in 300 s here.
# measured: value=0.5 date=2026-11-23 host=Mac-Studio.local margin=5.9
IDLE_CPU_FLOOR_SECS = 0.5
# The floor's averaging window; one minute matches the idle samples above.
# measured: value=60 date=2026-11-23 host=Mac-Studio.local margin=1
IDLE_CPU_WINDOW_SECS = 60
SNAPSHOT_ROWS = 200  # most process rows one trip snapshot keeps
SNAPSHOT_KEEP = 100  # newest trip snapshots kept beside the duration table
PROGRESS_REPORT_AFTER = 60  # seconds between progress heartbeat lines, not a deadline
EVENTS = ('timeout', 'filed', 'filing', 'filing_done')
LOCAL_NOTED = []
REFUSED = []
_STDERR_WRITE_BUDGET = None
_ACTIVE_STDERR_PUMP = None


def is_regular_fd(fd):
    try:
        return stat.S_ISREG(os.fstat(fd).st_mode)
    except OSError:
        return False


def poll_fd_writable(fd, wait_secs):
    """Wait up to wait_secs for fd writability or hangup without epoll.

    Returns 'ready', 'closed', or 'wait'. Descriptors that reject poll/select
    with EPERM or EINVAL (such as regular or special files) retry immediately.
    """
    if wait_secs < 0:
        return 'wait'
    if hasattr(select, 'poll'):
        try:
            poller = select.poll()
            poller.register(fd, select.POLLOUT | select.POLLERR | select.POLLHUP)
            events = poller.poll(0 if wait_secs == 0 else max(1, math.ceil(wait_secs * 1000)))
        except PermissionError:
            return 'ready'
        except OSError as error:
            if error.errno in (errno.EPERM, errno.EINVAL, errno.EINTR):
                return 'ready'
            return 'closed'
        if not events:
            return 'wait'
        revents = events[0][1]
        if revents & select.POLLNVAL:
            try:
                os.fstat(fd)
                return 'ready'
            except OSError:
                return 'closed'
        if revents & select.POLLOUT:
            return 'ready'
        if revents & (select.POLLERR | select.POLLHUP):
            return 'closed'
        return 'wait'
    try:
        with selectors.SelectSelector() as sel:
            sel.register(fd, selectors.EVENT_WRITE)
            return 'ready' if sel.select(wait_secs) else 'wait'
    except PermissionError:
        return 'ready'
    except OSError as error:
        if error.errno in (errno.EPERM, errno.EINVAL, errno.EINTR):
            return 'ready'
        return 'closed'


def poll_fd_readable(fd, wait_secs):
    """Wait up to wait_secs for fd readability or hangup without allocating fds."""
    if wait_secs < 0:
        return False
    if hasattr(select, 'poll'):
        poller = select.poll()
        mask = select.POLLIN | getattr(select, 'POLLPRI', 0) | select.POLLERR | select.POLLHUP
        poller.register(fd, mask)
        try:
            events = poller.poll(0 if wait_secs == 0 else max(1, math.ceil(wait_secs * 1000)))
        except OSError as error:
            if error.errno == errno.EINTR:
                return False
            raise
        if not events:
            return False
        revents = events[0][1]
        if revents & select.POLLNVAL:
            raise OSError(errno.EBADF, 'invalid stream descriptor')
        return bool(revents & mask)
    try:
        with selectors.SelectSelector() as sel:
            sel.register(fd, selectors.EVENT_READ)
            return bool(sel.select(wait_secs))
    except OSError as error:
        if error.errno == errno.EINTR:
            return False
        raise


def _close_unrelated_fds(keep_fds):
    closed_via_proc = False
    for fd_dir in ('/dev/fd', '/proc/self/fd'):
        try:
            entries = os.listdir(fd_dir)
        except OSError:
            continue
        closed_via_proc = True
        for name in entries:
            if name.isdigit():
                fd_num = int(name)
                if fd_num not in keep_fds:
                    with contextlib.suppress(OSError):
                        os.close(fd_num)
        break
    if not closed_via_proc:
        try:
            upper = min(int(os.sysconf('SC_OPEN_MAX')), 65536)
        except (OSError, ValueError):
            upper = 4096
        low = 0
        for kept in sorted(fd for fd in keep_fds if 0 <= fd < upper):
            if low < kept:
                os.closerange(low, kept)
            low = kept + 1
        if low < upper:
            os.closerange(low, upper)
    with contextlib.suppress(OSError):
        devnull = os.open(os.devnull, os.O_RDWR)
        for std_fd in (0, 1, 2):
            if std_fd not in keep_fds and std_fd != devnull:
                os.dup2(devnull, std_fd)
        if devnull not in keep_fds and devnull not in (0, 1, 2):
            os.close(devnull)


_THREAD_SPAWN_LOCK = threading.Lock()
_GUARDED_SIGNALS = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP) if os.name == 'posix' else ()


def _unblock_guarded_signals():
    if _GUARDED_SIGNALS and hasattr(signal, 'pthread_sigmask'):
        signal.pthread_sigmask(signal.SIG_UNBLOCK, _GUARDED_SIGNALS)


def _start_masked_daemon_thread(target, args=()):
    t = threading.Thread(target=target, args=args, daemon=True)
    if not _GUARDED_SIGNALS or not hasattr(signal, 'pthread_sigmask'):
        t.start()
        return t
    with _THREAD_SPAWN_LOCK:
        prev = signal.pthread_sigmask(signal.SIG_BLOCK, _GUARDED_SIGNALS)
        try:
            t.start()
        finally:
            signal.pthread_sigmask(signal.SIG_SETMASK, prev)
    return t


def _run_sink_pump_process(sink_fd, sink_direct, data_r, stat_w, limit_bound):
    try:
        for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
            signal.signal(sig, signal.SIG_IGN)
        _close_unrelated_fds({sink_fd, data_r, stat_w})
        direct = bool(sink_direct)
        poll_slice = PROGRESS_REPORT_AFTER / 1200
        q_lock = threading.Lock()
        q_cond = threading.Condition(q_lock)
        pump_q = collections.deque()
        eof_seen = [False]
        detached_end = [None]
        sink_failed = [False]
        stat_closed = [False]
        in_nonreg_write = [False]
        unreported_relay = [0]
        unreported_diag = [0]

        def flush_stat_written(wait_for_pipe=False):
            wait_end = (time.monotonic() + PROGRESS_REPORT_AFTER / 60) if wait_for_pipe else 0.0
            for tag_byte, box in ((ord('R'), unreported_relay), (ord('D'), unreported_diag)):
                while box[0] > 0 and not stat_closed[0]:
                    batch = min(box[0], 0x7FFFFFFF)
                    try:
                        os.write(stat_w, struct.pack('!Bi', tag_byte, batch))
                        box[0] -= batch
                    except BlockingIOError:
                        if not wait_for_pipe:
                            return
                        rem_w = wait_end - time.monotonic()
                        if rem_w <= 0:
                            return
                        st = poll_fd_writable(stat_w, min(poll_slice, rem_w))
                        if st == 'closed':
                            stat_closed[0] = True
                            unreported_relay[0] = 0
                            unreported_diag[0] = 0
                            return
                    except (BrokenPipeError, OSError):
                        stat_closed[0] = True
                        unreported_relay[0] = 0
                        unreported_diag[0] = 0
                        return

        last_hb = [0.0]

        def send_stat_pkt(tag_byte, val_int, retries=5):
            if stat_closed[0]:
                return
            pkt = struct.pack('!Bi', tag_byte, int(val_int))
            for attempt in range(max(1, retries)):
                try:
                    os.write(stat_w, pkt)
                    return
                except BlockingIOError:
                    if attempt + 1 >= max(1, retries):
                        return
                    if poll_fd_writable(stat_w, poll_slice) == 'closed':
                        stat_closed[0] = True
                        return
                except (BrokenPipeError, OSError):
                    stat_closed[0] = True
                    return

        def maybe_send_main_hb():
            if eof_seen[0] and not stat_closed[0]:
                now_hb = time.monotonic()
                if now_hb - last_hb[0] >= poll_slice / 2:
                    last_hb[0] = now_hb
                    send_stat_pkt(ord('H'), 1, retries=1)

        def send_stat_error(err_no):
            send_stat_pkt(ord('E'), int(err_no or errno.EIO))

        def read_exact_pipe(n_bytes):
            buf = bytearray()
            while len(buf) < n_bytes:
                try:
                    part = os.read(data_r, n_bytes - len(buf))
                except OSError as exc:
                    if exc.errno == errno.EINTR:
                        continue
                    return b''
                if not part:
                    return b''
                buf.extend(part)
            return bytes(buf)

        def pump_reader():
            clean_eof = False
            last_ack = time.monotonic()
            try:
                while True:
                    with q_lock:
                        if sink_failed[0]:
                            break
                    hdr = read_exact_pipe(5)
                    if not hdr:
                        clean_eof = True
                        break
                    is_rel, seg_len = struct.unpack('!BI', hdr)
                    if seg_len == 0:
                        continue
                    chunk = read_exact_pipe(seg_len)
                    if not chunk:
                        clean_eof = True
                        break
                    with q_lock:
                        if sink_failed[0]:
                            break
                        pump_q.append((bool(is_rel), chunk))
                        q_cond.notify_all()
                    now_r = time.monotonic()
                    if now_r - last_ack >= poll_slice:
                        last_ack = now_r
                        send_stat_pkt(ord('A'), 0, retries=1)
            finally:
                with contextlib.suppress(OSError):
                    os.close(data_r)
                if clean_eof:
                    with q_lock:
                        eof_seen[0] = True
                        detached_end[0] = time.monotonic() + limit_bound
                        q_cond.notify_all()
                    while time.monotonic() < detached_end[0]:
                        if in_nonreg_write[0] and not stat_closed[0] and not sink_failed[0]:
                            send_stat_pkt(ord('H'), 1, retries=1)
                        time.sleep(poll_slice / 2)
                    os._exit(0)

        reader_thread = threading.Thread(target=pump_reader, daemon=True)
        reader_thread.start()
        os.write(stat_w, struct.pack('!Bi', ord('P'), os.getpid()))
        os.set_blocking(stat_w, False)

        while True:
            flush_stat_written(wait_for_pipe=False)
            maybe_send_main_hb()
            with q_lock:
                while not pump_q and not eof_seen[0] and not sink_failed[0]:
                    if (unreported_relay[0] > 0 or unreported_diag[0] > 0) and not stat_closed[0]:
                        break
                    q_cond.wait(poll_slice)
                flush_only = False
                if sink_failed[0]:
                    break
                elif not pump_q and eof_seen[0]:
                    flush_stat_written(wait_for_pipe=True)
                    break
                elif not pump_q:
                    flush_only = True
                else:
                    end_at = detached_end[0]
                    is_rel_head, head = pump_q[0]
            if flush_only:
                flush_stat_written(wait_for_pipe=True)
                continue
            if end_at is not None:
                rem = end_at - time.monotonic()
                if rem <= 0:
                    break
                wait_slice = min(rem, poll_slice)
            else:
                wait_slice = poll_slice
            if not direct:
                state = poll_fd_writable(sink_fd, wait_slice)
                if state == 'closed':
                    with q_lock:
                        sink_failed[0] = True
                    with contextlib.suppress(OSError):
                        os.close(data_r)
                    send_stat_error(errno.EPIPE)
                    break
                if state == 'wait':
                    maybe_send_main_hb()
                    continue
                piece = memoryview(head)[:512]
            else:
                piece = memoryview(head)[:65536]
            try:
                if not direct:
                    in_nonreg_write[0] = True
                try:
                    written = os.write(sink_fd, piece)
                finally:
                    in_nonreg_write[0] = False
            except BlockingIOError:
                if end_at is not None:
                    rem2 = end_at - time.monotonic()
                    if rem2 <= 0:
                        break
                    wait_slice = min(rem2, poll_slice)
                state = poll_fd_writable(sink_fd, wait_slice)
                if state == 'closed':
                    with q_lock:
                        sink_failed[0] = True
                    with contextlib.suppress(OSError):
                        os.close(data_r)
                    send_stat_error(errno.EPIPE)
                    break
                if state == 'ready' and direct:
                    time.sleep(PROGRESS_REPORT_AFTER / 60000)
                maybe_send_main_hb()
                continue
            except (BrokenPipeError, OSError, ValueError) as exc:
                err_no = getattr(exc, 'errno', None) or errno.EIO
                with q_lock:
                    sink_failed[0] = True
                with contextlib.suppress(OSError):
                    os.close(data_r)
                send_stat_error(err_no)
                break
            if written <= 0:
                with q_lock:
                    sink_failed[0] = True
                with contextlib.suppress(OSError):
                    os.close(data_r)
                send_stat_error(errno.EPIPE)
                break
            with q_lock:
                if written >= len(head):
                    pump_q.popleft()
                else:
                    pump_q[0] = (is_rel_head, head[written:])
            if is_rel_head:
                unreported_relay[0] += written
            else:
                unreported_diag[0] += written
    except BaseException:
        pass
    finally:
        for c_fd in (data_r, sink_fd, stat_w):
            with contextlib.suppress(OSError):
                os.close(c_fd)
        os._exit(0)


def _wait_stat_pipe(fd, wait_secs):
    if hasattr(select, 'poll'):
        poller = select.poll()
        poller.register(fd, select.POLLIN | select.POLLPRI | select.POLLERR | select.POLLHUP)
        with contextlib.suppress(OSError):
            poller.poll(max(0, round(wait_secs * 1000)))
        return
    with contextlib.suppress(OSError, ValueError):
        with selectors.SelectSelector() as sel:
            sel.register(fd, selectors.EVENT_READ)
            sel.select(max(0.0, wait_secs))


def _is_pid_stopped(pid):
    if pid is None or pid <= 0:
        return False
    proc_stat = Path(f'/proc/{pid}/stat')
    if proc_stat.is_file():
        try:
            raw_st = proc_stat.read_text(encoding='utf-8', errors='replace')
            rparen = raw_st.rfind(')')
            if rparen != -1:
                fields = raw_st[rparen + 1:].split()
                if fields:
                    return fields[0] in ('T', 't')
        except OSError:
            return False
    if sys.platform == 'darwin':
        try:
            import ctypes
            if ctypes.sizeof(ctypes.c_void_p) == 8:
                libc = ctypes.CDLL(None, use_errno=True)
                mib = (ctypes.c_int * 4)(1, 14, 1, int(pid))  # CTL_KERN, KERN_PROC, KERN_PROC_PID, pid
                sz = ctypes.c_size_t(648)
                buf = ctypes.create_string_buffer(648)
                if not libc.sysctl(mib, 4, buf, ctypes.byref(sz), None, 0) and sz.value >= 648:
                    return buf.raw[36] == 4  # kp_proc.p_stat == SSTOP (4)
        except Exception:
            pass
    try:
        res, _ = proc_read(
            ['ps', '-o', 'state=', '-p', str(pid)],
            ['table', 'pid,stat'],
            env=dict(os.environ, LC_ALL='C'),
            timeout=PROGRESS_REPORT_AFTER / 300,
        )
        if res.returncode == 0:
            for ln in res.stdout.splitlines():
                parts = ln.split()
                if len(parts) == 1:
                    return parts[0].startswith(('T', 't'))
                if len(parts) >= 2 and parts[0] == str(pid):
                    return parts[1].startswith(('T', 't'))
    except Exception:
        pass
    return False


class SinkPump:
    """Parent handle for a single-owner forked SinkPump writing to sink_fd."""

    def __init__(self, sink_fd, pump_pid, data_w, stat_r, on_activity, on_error):
        self.sink_fd = sink_fd
        self.pid = pump_pid
        self.data_w = data_w
        self.stat_r = stat_r
        self._on_activity = on_activity
        self._on_error = on_error
        self._stat_fd_lock = threading.Lock()
        self.lock = threading.Lock()
        self.cond = threading.Condition(self.lock)
        self.in_q = collections.deque()
        self.relay_pending_bytes = 0
        self.total_pending_bytes = 0
        self.live_cap = 65536
        self.closing = False
        self.feeder_done = False
        self.feeder_closed = False
        self.feeder_writing = False
        self.abandon_feeder = False
        self.parent_closing_stat = False
        self.error = None
        self.stat_eof = False
        self.post_close_eof_ack = False
        self.last_progress_at = time.monotonic()
        self._feeder_thread = None
        self._stat_thread = None

    def start_parent_threads(self):
        if self._stat_thread is None:
            self._stat_thread = _start_masked_daemon_thread(self._stat_worker)
        if self._feeder_thread is None:
            self._feeder_thread = _start_masked_daemon_thread(self._feeder_worker)

    def _write_framed(self, fd, is_relay, raw_bytes):
        poll_slice = PROGRESS_REPORT_AFTER / 1200
        mv_all = memoryview(raw_bytes)
        off = 0
        while off < len(mv_all):
            seg = mv_all[off:off + 507]
            pkt = struct.pack('!BI', 1 if is_relay else 0, len(seg)) + bytes(seg)
            mv = memoryview(pkt)
            started_frame = False
            while mv:
                if not started_frame and (self.abandon_feeder or self.error is not None):
                    return False
                try:
                    n = os.write(fd, mv)
                except InterruptedError:
                    continue
                except BlockingIOError:
                    if not started_frame and (self.abandon_feeder or self.error is not None):
                        return False
                    st = poll_fd_writable(fd, poll_slice)
                    if st == 'closed':
                        raise BrokenPipeError(errno.EPIPE, 'sink pump input pipe closed')
                    continue
                if n <= 0:
                    return False
                self.last_progress_at = time.monotonic()
                started_frame = True
                mv = mv[n:]
            off += len(seg)
        return True

    def _feeder_worker(self):
        poll_slice = PROGRESS_REPORT_AFTER / 1200
        feed_err = None
        try:
            while True:
                with self.lock:
                    while not self.in_q and not self.feeder_done and not self.abandon_feeder and self.error is None:
                        self.cond.wait(poll_slice)
                    if self.error is not None or self.abandon_feeder:
                        self.in_q.clear()
                        break
                    if not self.in_q and self.feeder_done:
                        break
                    is_rel, chunk = self.in_q.popleft()
                    self.feeder_writing = True
                try:
                    fd = self.data_w
                    if fd is None:
                        if not self.abandon_feeder and not self.parent_closing_stat:
                            feed_err = BrokenPipeError(errno.EPIPE, 'sink pump input pipe closed')
                        break
                    if not self._write_framed(fd, is_rel, chunk):
                        if not self.abandon_feeder and not self.parent_closing_stat and self.error is None:
                            feed_err = BrokenPipeError(errno.EPIPE, 'short write to sink pump input pipe')
                        break
                except (BrokenPipeError, OSError) as exc:
                    if not self.abandon_feeder and not self.parent_closing_stat:
                        feed_err = exc
                    break
                finally:
                    with self.lock:
                        self.feeder_writing = False
                        self.cond.notify_all()
            if feed_err is not None:
                notify_err = None
                with self.lock:
                    if self.error is None and not self.parent_closing_stat:
                        self.error = feed_err
                        notify_err = feed_err
                    self.in_q.clear()
                    self.relay_pending_bytes = 0
                    self.total_pending_bytes = 0
                    self.cond.notify_all()
                if notify_err is not None and self._on_error is not None:
                    self._on_error(self.sink_fd, notify_err)
        finally:
            if self.abandon_feeder:
                self._close_data_w()
            with self.lock:
                self.feeder_closed = True
                self.cond.notify_all()
            if self._on_activity is not None:
                self._on_activity(None, True)

    def _drain_stat_nonblocking(self):
        while True:
            with self._stat_fd_lock:
                s_r = self.stat_r
                if s_r is None:
                    return
                try:
                    pkt = os.read(s_r, 5)
                except InterruptedError:
                    continue
                except BlockingIOError:
                    return
                except OSError:
                    pkt = b''
            if not pkt:
                unexpected_err = None
                notify_eof = False
                with self.lock:
                    if not self.stat_eof:
                        self.stat_eof = True
                        notify_eof = True
                        if (
                            not self.parent_closing_stat
                            and self.error is None
                            and (self.total_pending_bytes > 0 or bool(self.in_q) or not self.feeder_done)
                        ):
                            unexpected_err = BrokenPipeError(errno.EPIPE, 'sink pump exited before flushing output')
                            self.error = unexpected_err
                            self.in_q.clear()
                            self.relay_pending_bytes = 0
                            self.total_pending_bytes = 0
                        self.cond.notify_all()
                if unexpected_err is not None and self._on_error is not None:
                    self._on_error(self.sink_fd, unexpected_err)
                if notify_eof and self._on_activity is not None:
                    self._on_activity(None, True)
                return
            if len(pkt) < 5:
                continue
            tag, val = struct.unpack('!Bi', pkt)
            if tag in (ord('R'), ord('D')) and val > 0:
                now_prog = time.monotonic()
                is_rel = tag == ord('R')
                if is_rel and self._on_activity is not None:
                    self._on_activity(now_prog, False)
                with self.lock:
                    self.last_progress_at = max(self.last_progress_at, now_prog)
                    if is_rel:
                        self.relay_pending_bytes = max(0, self.relay_pending_bytes - val)
                    self.total_pending_bytes = max(0, self.total_pending_bytes - val)
                    drained_zero = self.total_pending_bytes == 0 or (is_rel and self.relay_pending_bytes == 0)
                    self.cond.notify_all()
                if drained_zero and self._on_activity is not None:
                    self._on_activity(None, True)
            elif tag == ord('A'):
                now_ack = time.monotonic()
                with self.lock:
                    self.last_progress_at = max(self.last_progress_at, now_ack)
                    self.cond.notify_all()
            elif tag == ord('H'):
                with self.lock:
                    self.post_close_eof_ack = True
                    self.cond.notify_all()
            elif tag == ord('E'):
                err_no = val or errno.EIO
                exc = (
                    BrokenPipeError(err_no, os.strerror(err_no))
                    if err_no == errno.EPIPE
                    else OSError(err_no, os.strerror(err_no))
                )
                with self.lock:
                    self.error = exc
                    self.in_q.clear()
                    self.relay_pending_bytes = 0
                    self.total_pending_bytes = 0
                    self.cond.notify_all()
                if self._on_error is not None:
                    self._on_error(self.sink_fd, exc)

    def _stat_worker(self):
        poll_slice = PROGRESS_REPORT_AFTER / 1200
        while True:
            s_r = self.stat_r
            if s_r is None or self.stat_eof or self.parent_closing_stat:
                break
            _wait_stat_pipe(s_r, poll_slice)
            if self.parent_closing_stat:
                break
            self._drain_stat_nonblocking()
            if self.stat_eof:
                break

    def enqueue_relay(self, raw_chunk, allow_raise_pred):
        if not raw_chunk:
            return
        poll_slice = PROGRESS_REPORT_AFTER / 1200
        with self.lock:
            if self.error is not None:
                if allow_raise_pred():
                    raise self.error
                return
            if self.feeder_done:
                return
            self.in_q.append((True, raw_chunk))
            self.relay_pending_bytes += len(raw_chunk)
            self.total_pending_bytes += len(raw_chunk)
            self.cond.notify_all()
            while (
                self.relay_pending_bytes >= self.live_cap
                and not self.closing
                and not self.feeder_done
                and self.error is None
            ):
                self.cond.wait(poll_slice)
            if self.error is not None and allow_raise_pred():
                raise self.error

    def enqueue_diagnostic(self, raw_bytes):
        if not raw_bytes:
            return
        with self.lock:
            if self.error is not None or self.feeder_done:
                return
            self.in_q.append((False, raw_bytes))
            self.total_pending_bytes += len(raw_bytes)
            self.cond.notify_all()

    def raise_cap_for_stopping(self):
        self.live_cap = max(self.live_cap, 262144)
        with self.lock:
            self.cond.notify_all()

    def set_closing(self):
        with self.lock:
            self.closing = True
            self.cond.notify_all()

    def flush_feeder(self, wait_budget):
        poll_slice = PROGRESS_REPORT_AFTER / 3000
        end_at = time.monotonic() + wait_budget
        with self.lock:
            self.cond.notify_all()
            while (self.in_q or self.feeder_writing) and self.error is None and not self.stat_eof and time.monotonic() < end_at:
                self.cond.wait(min(poll_slice, max(0.0, end_at - time.monotonic())))

    def _close_data_w(self):
        with self.lock:
            fd = self.data_w
            self.data_w = None
        if fd is not None:
            with contextlib.suppress(OSError):
                os.close(fd)

    def finish_input(self, wait_budget=None):
        with self.lock:
            self.closing = True
            self.feeder_done = True
            no_thread = self._feeder_thread is None
            drained_chunks = list(self.in_q) if no_thread else []
            if no_thread:
                self.in_q.clear()
            self.cond.notify_all()
        if no_thread:
            feed_err = None
            if self.data_w is not None and self.error is None:
                for is_rel, chunk in drained_chunks:
                    try:
                        if not self._write_framed(self.data_w, is_rel, chunk):
                            feed_err = BrokenPipeError(errno.EPIPE, 'short write to sink pump input pipe')
                            break
                    except (BrokenPipeError, OSError) as exc:
                        feed_err = exc
                        break
            if feed_err is not None:
                with self.lock:
                    if self.error is None and not self.parent_closing_stat:
                        self.error = feed_err
                    self.relay_pending_bytes = 0
                    self.total_pending_bytes = 0
                    self.cond.notify_all()
            with self.lock:
                self.feeder_closed = True
                self.cond.notify_all()
        elif wait_budget is not None:
            self.flush_feeder(wait_budget)

    def is_relay_busy(self):
        with self.lock:
            return self.relay_pending_bytes > 0 and self.error is None and not self.stat_eof

    def has_unflushed_bytes(self):
        with self.lock:
            return (
                (self.total_pending_bytes > 0 or bool(self.in_q) or self.feeder_writing)
                and self.error is None
                and not self.stat_eof
            )

    def is_feeder_active(self):
        with self.lock:
            return self._feeder_thread is not None and not self.feeder_closed and self.error is None and not self.stat_eof

    def has_queued_feeder_bytes(self):
        with self.lock:
            return (bool(self.in_q) or self.feeder_writing) and self.error is None and not self.stat_eof

    def close_parent_handles(self, stall_timeout=None, drain_started=None):
        if drain_started is None:
            drain_started = time.monotonic()
        poll_step = PROGRESS_REPORT_AFTER / 1200
        with self.lock:
            self.parent_closing_stat = True
            self.feeder_done = True
            self.cond.notify_all()
        self._drain_stat_nonblocking()
        if self._feeder_thread is not None:
            if stall_timeout is None:
                self._feeder_thread.join()
            else:
                while self._feeder_thread.is_alive():
                    self._drain_stat_nonblocking()
                    idle_for = time.monotonic() - max(drain_started, self.last_progress_at)
                    rem = stall_timeout - idle_for
                    if rem <= 0:
                        self._drain_stat_nonblocking()
                        if self._feeder_thread.is_alive() and (time.monotonic() - max(drain_started, self.last_progress_at)) >= stall_timeout:
                            break
                        continue
                    self._feeder_thread.join(timeout=min(poll_step, rem))
                if self._feeder_thread.is_alive():
                    self.kill()
                    return
        self._close_data_w()
        self._drain_stat_nonblocking()
        if stall_timeout is not None:
            for confirm_round in (0, 1):
                if confirm_round == 1:
                    self._drain_stat_nonblocking()
                    with self.lock:
                        if self.stat_eof or self.error is not None:
                            break
                        self.post_close_eof_ack = False
                eof_anchor = time.monotonic()
                while True:
                    self._drain_stat_nonblocking()
                    with self.lock:
                        done_ok = self.stat_eof or self.error is not None or self.post_close_eof_ack
                        last_prog = self.last_progress_at
                    if done_ok:
                        break
                    idle_eof = time.monotonic() - max(eof_anchor, last_prog)
                    rem_eof = stall_timeout - idle_eof
                    if rem_eof <= 0:
                        self._drain_stat_nonblocking()
                        with self.lock:
                            done_ok = self.stat_eof or self.error is not None or self.post_close_eof_ack
                        if not done_ok:
                            self.kill()
                            return
                        break
                    s_r_wait = self.stat_r
                    if s_r_wait is not None:
                        _wait_stat_pipe(s_r_wait, min(poll_step, rem_eof))
                    else:
                        break
            self._drain_stat_nonblocking()
            with self.lock:
                still_live = not self.stat_eof and self.error is None
            if still_live and _is_pid_stopped(self.pid):
                self._drain_stat_nonblocking()
                with self.lock:
                    still_live = not self.stat_eof and self.error is None
                if still_live and _is_pid_stopped(self.pid):
                    self.kill()
                    return
        with self._stat_fd_lock:
            with self.lock:
                s_r = self.stat_r
                self.stat_r = None
                self.cond.notify_all()
            if s_r is not None:
                with contextlib.suppress(OSError):
                    os.close(s_r)
        if self._stat_thread is not None:
            self._stat_thread.join(timeout=PROGRESS_REPORT_AFTER / 1200)

    def kill(self):
        self._drain_stat_nonblocking()
        with self.lock:
            self.parent_closing_stat = True
            self.abandon_feeder = True
            self.feeder_done = True
            alive_now = not self.stat_eof
            target_pid = self.pid
            self.cond.notify_all()
        if alive_now and target_pid > 0:
            with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
                os.kill(target_pid, signal.SIGKILL)
        self._close_data_w()
        if self._feeder_thread is not None:
            self._feeder_thread.join(timeout=PROGRESS_REPORT_AFTER / 240)
        with self._stat_fd_lock:
            with self.lock:
                s_r = self.stat_r
                self.stat_r = None
                self.cond.notify_all()
            if s_r is not None:
                with contextlib.suppress(OSError):
                    os.close(s_r)
        if self._stat_thread is not None:
            self._stat_thread.join(timeout=PROGRESS_REPORT_AFTER / 1200)


def start_sink_pump(sink_fd, sink_direct, limit_bound, on_activity, on_error):
    data_r = data_w = stat_r = stat_w = None
    try:
        data_r, data_w = os.pipe()
        stat_r, stat_w = os.pipe()
        os.set_blocking(data_w, False)
        os.set_inheritable(data_w, False)
        os.set_inheritable(stat_r, False)
        with warnings.catch_warnings():
            warnings.simplefilter('ignore', DeprecationWarning)
            pid1 = os.fork()
    except BaseException:
        for c_fd in (data_r, data_w, stat_r, stat_w):
            if c_fd is not None:
                with contextlib.suppress(OSError):
                    os.close(c_fd)
        raise
    if pid1 == 0:
        try:
            with contextlib.suppress(OSError):
                os.close(data_w)
            with contextlib.suppress(OSError):
                os.close(stat_r)
            os.setsid()
            pid2 = os.fork()
            if pid2 > 0:
                for c_fd in (data_r, stat_w, sink_fd):
                    with contextlib.suppress(OSError):
                        os.close(c_fd)
                os._exit(0)
            _run_sink_pump_process(sink_fd, sink_direct, data_r, stat_w, limit_bound)
        except BaseException:
            os._exit(1)
    with contextlib.suppress(OSError):
        os.close(data_r)
    with contextlib.suppress(OSError):
        os.close(stat_w)
    while True:
        try:
            os.waitpid(pid1, 0)
            break
        except InterruptedError:
            continue
    hdr = bytearray()
    try:
        while len(hdr) < 5:
            try:
                piece = os.read(stat_r, 5 - len(hdr))
            except InterruptedError:
                continue
            if not piece:
                break
            hdr.extend(piece)
    except OSError:
        hdr.clear()
    pump_pid = struct.unpack('!Bi', bytes(hdr))[1] if len(hdr) == 5 and hdr[0] == ord('P') else -1
    if pump_pid <= 0:
        for c_fd in (data_w, stat_r):
            with contextlib.suppress(OSError):
                os.close(c_fd)
        raise OSError(errno.EIO, 'sink pump handshake failed')
    with contextlib.suppress(OSError):
        os.set_blocking(stat_r, False)
    return SinkPump(sink_fd, pump_pid, data_w, stat_r, on_activity, on_error)


_BG_WRITER_ABANDONED = False


class _BoundedWriteExpired(Exception):
    pass


def _run_with_sigalrm_deadline(end_at, fn):
    rem_alrm = end_at - time.monotonic()
    if rem_alrm <= 0:
        return False
    if not (hasattr(signal, 'setitimer') and hasattr(signal, 'ITIMER_REAL') and threading.current_thread() is threading.main_thread()):
        return fn()
    prev_mask = signal.pthread_sigmask(signal.SIG_BLOCK, ()) if hasattr(signal, 'pthread_sigmask') else None
    prev_alrm = signal.getsignal(signal.SIGALRM)
    prev_timer = signal.getitimer(signal.ITIMER_REAL)
    try:
        if hasattr(signal, 'pthread_sigmask'):
            signal.pthread_sigmask(signal.SIG_BLOCK, (signal.SIGALRM,))

        def _raise_write_expired(_s, _f):
            rem_now = end_at - time.monotonic()
            if rem_now > PROGRESS_REPORT_AFTER / 60000:
                signal.setitimer(signal.ITIMER_REAL, rem_now)
                return
            raise _BoundedWriteExpired()

        signal.signal(signal.SIGALRM, _raise_write_expired)
        if hasattr(signal, 'siginterrupt'):
            signal.siginterrupt(signal.SIGALRM, True)
        signal.setitimer(signal.ITIMER_REAL, max(PROGRESS_REPORT_AFTER / 60000, rem_alrm))
        if hasattr(signal, 'pthread_sigmask'):
            signal.pthread_sigmask(signal.SIG_UNBLOCK, (signal.SIGALRM,))
        return fn()
    except _BoundedWriteExpired:
        return False
    finally:
        with contextlib.suppress(OSError, ValueError):
            signal.setitimer(signal.ITIMER_REAL, 0, 0)
        with contextlib.suppress(OSError, ValueError, TypeError):
            signal.signal(signal.SIGALRM, signal.SIG_IGN)
        if hasattr(signal, 'pthread_sigmask'):
            with contextlib.suppress(OSError, ValueError):
                signal.pthread_sigmask(signal.SIG_BLOCK, (signal.SIGALRM,))
        with contextlib.suppress(OSError, ValueError, TypeError):
            signal.signal(signal.SIGALRM, prev_alrm)
        with contextlib.suppress(OSError, ValueError):
            signal.setitimer(signal.ITIMER_REAL, *prev_timer)
        if prev_mask is not None:
            with contextlib.suppress(OSError, ValueError):
                signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)


def _try_nowait_reg_write(fd, data_mv):
    if hasattr(os, 'pwritev') and hasattr(os, 'RWF_NOWAIT'):
        try:
            return os.pwritev(fd, [data_mv], -1, os.RWF_NOWAIT)
        except (TypeError, ValueError):
            return None
        except OSError as exc:
            if exc.errno in (errno.EOPNOTSUPP, getattr(errno, 'ENOSYS', 38), errno.EINVAL):
                return None
            raise
    if sys.platform.startswith('linux'):
        try:
            import ctypes
            if ctypes.sizeof(ctypes.c_void_p) != 8:
                return None

            class _Iovec(ctypes.Structure):
                _fields_ = [('iov_base', ctypes.c_void_p), ('iov_len', ctypes.c_size_t)]

            libc = ctypes.CDLL('libc.so.6', use_errno=True)
            pwritev2 = libc.pwritev2
            pwritev2.argtypes = [ctypes.c_int, ctypes.POINTER(_Iovec), ctypes.c_int, ctypes.c_longlong, ctypes.c_int]
            pwritev2.restype = ctypes.c_ssize_t
            raw_bytes = bytes(data_mv)
            buf = ctypes.create_string_buffer(raw_bytes, len(raw_bytes))
            iov = _Iovec(ctypes.cast(buf, ctypes.c_void_p), len(raw_bytes))
            rc = pwritev2(int(fd), ctypes.byref(iov), 1, -1, int(getattr(os, 'RWF_NOWAIT', 0x8)))
            if rc >= 0:
                return int(rc)
            err = ctypes.get_errno()
            if err in (errno.EOPNOTSUPP, getattr(errno, 'ENOSYS', 38), errno.EINVAL):
                return None
            if err in (errno.EAGAIN, errno.EWOULDBLOCK):
                raise BlockingIOError(err, os.strerror(err))
            if err == errno.EINTR:
                raise InterruptedError(err, os.strerror(err))
            raise OSError(err, os.strerror(err))
        except (AttributeError, OSError) as exc:
            if isinstance(exc, (BlockingIOError, InterruptedError)):
                raise
            if isinstance(exc, OSError) and getattr(exc, 'errno', None) not in (None, errno.ENOENT):
                raise
            return None
    return None


def write_cli_error_bounded(stream, text, budget):
    """Write text to stream within budget without mutating shared O_NONBLOCK flags."""
    global _BG_WRITER_ABANDONED
    try:
        raw = text.encode('utf-8', 'replace')
        if not raw:
            return True
        try:
            fd = stream.fileno()
        except (AttributeError, OSError, ValueError, io.UnsupportedOperation):
            with contextlib.suppress(Exception):
                stream.write(text)
                stream.flush()
                return True
            return False
        try:
            st_mode = os.fstat(fd).st_mode
        except OSError:
            return False
        regular = stat.S_ISREG(st_mode)
        if not regular:
            end_at = time.monotonic() + budget
            if poll_fd_writable(fd, budget) != 'ready':
                return False

            def write_nonreg_loop(use_poll):
                mv_nr = memoryview(raw)
                while mv_nr:
                    rem = end_at - time.monotonic()
                    if rem <= 0:
                        return False
                    if use_poll and poll_fd_writable(fd, rem) != 'ready':
                        return False
                    try:
                        n = os.write(fd, mv_nr[:512])
                    except InterruptedError:
                        continue
                    except BlockingIOError:
                        rem2 = end_at - time.monotonic()
                        if rem2 <= 0:
                            return False
                        st = poll_fd_writable(fd, rem2)
                        if st == 'closed':
                            return False
                        if st == 'ready':
                            time.sleep(min(PROGRESS_REPORT_AFTER / 60000, rem2))
                        continue
                    except (BrokenPipeError, OSError, ValueError):
                        return False
                    if n <= 0:
                        return False
                    mv_nr = mv_nr[n:]
                return True

            done_box = [False]
            try:
                worker = _start_masked_daemon_thread(lambda: done_box.__setitem__(0, write_nonreg_loop(False)))
            except RuntimeError:
                already_nb = False
                with contextlib.suppress(OSError):
                    already_nb = not os.get_blocking(fd)
                if already_nb:
                    return write_nonreg_loop(False)
                if stat.S_ISSOCK(st_mode):
                    import socket as _socket
                    if hasattr(_socket, 'MSG_DONTWAIT'):
                        dup_fd = None
                        sock = None
                        try:
                            dup_fd = os.dup(fd)
                            sock = _socket.socket(fileno=dup_fd)
                            dup_fd = None
                            mv_s = memoryview(raw)
                            while mv_s:
                                rem_s = end_at - time.monotonic()
                                if rem_s <= 0:
                                    return False
                                try:
                                    n = sock.send(mv_s[:512], _socket.MSG_DONTWAIT)
                                except InterruptedError:
                                    continue
                                except BlockingIOError:
                                    if poll_fd_writable(fd, rem_s) == 'closed':
                                        return False
                                    continue
                                except OSError:
                                    return False
                                if n <= 0:
                                    return False
                                mv_s = mv_s[n:]
                            return True
                        except OSError:
                            return False
                        finally:
                            if sock is not None:
                                with contextlib.suppress(OSError):
                                    sock.close()
                            if dup_fd is not None:
                                with contextlib.suppress(OSError):
                                    os.close(dup_fd)
                return _run_with_sigalrm_deadline(end_at, lambda: write_nonreg_loop(True))
            worker.join(timeout=max(0.0, end_at - time.monotonic()))
            if worker.is_alive():
                _BG_WRITER_ABANDONED = True
            return bool(done_box[0])

        def write_regular_direct():
            mv_fb = memoryview(raw)
            while mv_fb:
                try:
                    n = os.write(fd, mv_fb[:65536])
                except InterruptedError:
                    continue
                except OSError:
                    return False
                if n <= 0:
                    return False
                mv_fb = mv_fb[n:]
            return True

        def write_regular_exhausted_bounded():
            end_reg_fb = time.monotonic() + budget
            nowait_cap = time.monotonic() + min(PROGRESS_REPORT_AFTER / 3000, budget / 5)

            def write_reg_under_alarm():
                mv_fb = memoryview(raw)
                use_nowait = True
                while mv_fb and use_nowait:
                    if time.monotonic() >= end_reg_fb:
                        return False
                    try:
                        nw = _try_nowait_reg_write(fd, mv_fb[:65536])
                    except InterruptedError:
                        continue
                    except BlockingIOError:
                        rem_nw = nowait_cap - time.monotonic()
                        if rem_nw <= 0:
                            use_nowait = False
                            break
                        time.sleep(min(PROGRESS_REPORT_AFTER / 120000, rem_nw))
                        continue
                    except OSError:
                        return False
                    if nw is None:
                        use_nowait = False
                        break
                    if nw <= 0:
                        return False
                    mv_fb = mv_fb[nw:]
                while mv_fb:
                    if time.monotonic() >= end_reg_fb:
                        return False
                    try:
                        n = os.write(fd, mv_fb[:4096])
                    except InterruptedError:
                        continue
                    except (BlockingIOError, OSError):
                        return False
                    if n <= 0:
                        return False
                    mv_fb = mv_fb[n:]
                return True

            return _run_with_sigalrm_deadline(end_reg_fb, write_reg_under_alarm)

        def write_regular_fallback():
            global _BG_WRITER_ABANDONED
            reg_done = [False]
            try:
                reg_worker = _start_masked_daemon_thread(lambda: reg_done.__setitem__(0, write_regular_direct()))
            except RuntimeError:
                return write_regular_exhausted_bounded()
            reg_worker.join(timeout=budget)
            if reg_worker.is_alive():
                _BG_WRITER_ABANDONED = True
            return bool(reg_done[0])

        def write_regular_nopipe_fork():
            global _BG_WRITER_ABANDONED
            try:
                with warnings.catch_warnings():
                    warnings.simplefilter('ignore', DeprecationWarning)
                    pid_np = os.fork()
            except OSError:
                return write_regular_fallback()
            if pid_np == 0:
                ok_np = False
                try:
                    os.setsid()
                    for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                        signal.signal(sig, signal.SIG_IGN)
                    _close_unrelated_fds({fd})
                    end_reg = time.monotonic() + CLEANUP_LIMIT
                    mv_np = memoryview(raw)
                    ok_np = True
                    while mv_np:
                        if time.monotonic() >= end_reg:
                            ok_np = False
                            break
                        try:
                            n_np = os.write(fd, mv_np[:65536])
                        except InterruptedError:
                            continue
                        except (BlockingIOError, BrokenPipeError, OSError):
                            ok_np = False
                            break
                        if n_np <= 0:
                            ok_np = False
                            break
                        mv_np = mv_np[n_np:]
                except BaseException:
                    ok_np = False
                finally:
                    with contextlib.suppress(OSError):
                        os.close(fd)
                    os._exit(0 if ok_np else 1)
            end_np = time.monotonic() + budget
            poll_np = min(PROGRESS_REPORT_AFTER / 12000, max(0.0, budget / 10))
            while True:
                try:
                    got_pid, st_np = os.waitpid(pid_np, os.WNOHANG)
                except InterruptedError:
                    continue
                except ChildProcessError:
                    return False
                if got_pid == pid_np:
                    return os.WIFEXITED(st_np) and os.WEXITSTATUS(st_np) == 0
                rem_np = end_np - time.monotonic()
                if rem_np <= 0:
                    break
                time.sleep(min(poll_np, rem_np))
            with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
                os.kill(pid_np, signal.SIGKILL)
            reaped_np = False
            with contextlib.suppress(OSError, ChildProcessError):
                reaped_np = os.waitpid(pid_np, os.WNOHANG)[0] == pid_np
            if not reaped_np:
                _BG_WRITER_ABANDONED = True
                with contextlib.suppress(Exception):
                    _start_masked_daemon_thread(lambda: os.waitpid(pid_np, 0))
            return False

        ack_r = ack_w = None
        try:
            ack_r, ack_w = os.pipe()
            os.set_inheritable(ack_r, False)
        except OSError:
            return write_regular_nopipe_fork()
        try:
            with warnings.catch_warnings():
                warnings.simplefilter('ignore', DeprecationWarning)
                pid1 = os.fork()
        except OSError:
            for c_fd in (ack_r, ack_w):
                if c_fd is not None:
                    with contextlib.suppress(OSError):
                        os.close(c_fd)
            return write_regular_fallback()
        if pid1 == 0:
            try:
                with contextlib.suppress(OSError):
                    os.close(ack_r)
                os.setsid()
                try:
                    pid2 = os.fork()
                except OSError:
                    os._exit(2)
                if pid2 > 0:
                    for c_fd in (ack_w, fd):
                        with contextlib.suppress(OSError):
                            os.close(c_fd)
                    os._exit(0)
                for sig in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):
                    signal.signal(sig, signal.SIG_IGN)
                _close_unrelated_fds({fd, ack_w})
                end_reg = time.monotonic() + CLEANUP_LIMIT
                mv = memoryview(raw)
                ok = True
                while mv:
                    if time.monotonic() >= end_reg:
                        ok = False
                        break
                    try:
                        n = os.write(fd, mv[:65536])
                    except InterruptedError:
                        continue
                    except (BlockingIOError, BrokenPipeError, OSError):
                        ok = False
                        break
                    if n <= 0:
                        ok = False
                        break
                    mv = mv[n:]
                if ok:
                    with contextlib.suppress(OSError):
                        os.write(ack_w, b'1')
            except BaseException:
                os._exit(1)
            finally:
                for c_fd in (ack_w, fd):
                    with contextlib.suppress(OSError):
                        os.close(c_fd)
                os._exit(0)
        with contextlib.suppress(OSError):
            os.close(ack_w)
        try:
            while True:
                try:
                    _, st_code = os.waitpid(pid1, 0)
                    break
                except InterruptedError:
                    continue
            if os.WIFEXITED(st_code) and os.WEXITSTATUS(st_code) == 2:
                return write_regular_fallback()
            if not (os.WIFEXITED(st_code) and os.WEXITSTATUS(st_code) == 0):
                return False
            if not poll_fd_readable(ack_r, budget):
                return False
            while True:
                try:
                    return os.read(ack_r, 1) == b'1'
                except InterruptedError:
                    continue
        finally:
            with contextlib.suppress(OSError):
                os.close(ack_r)
    except BaseException:
        return False


def write_stderr_text(text, budget=None):
    if budget is None:
        sys.stderr.write(text)
        sys.stderr.flush()
        return

    pump = _ACTIVE_STDERR_PUMP
    if pump is not None:
        pump.enqueue_diagnostic(text.encode('utf-8', 'replace'))
        return

    write_cli_error_bounded(sys.stderr, text, budget)


def scalar(key, value, stream=sys.stdout):
    line = f'{key}: {json.dumps(value, ensure_ascii=False)}\n'
    if stream is sys.stderr and _STDERR_WRITE_BUDGET is not None:
        write_stderr_text(line, _STDERR_WRITE_BUDGET)
    else:
        print(line, end='', file=stream)


def absolute(name, value):
    if not os.path.isabs(value):
        raise ValueError(f'{name}={value!r} is not an absolute path')
    return Path(os.path.realpath(value))


def data_dir():
    """The owning home's data directory; an empty variable is unset."""
    for name in ('FM_DURATION_HOME', 'FM_DATA_OVERRIDE'):
        value = os.environ.get(name)
        if value:
            path = absolute(name, value)
            return path / 'data' if name == 'FM_DURATION_HOME' else path
    value = os.environ.get('FM_HOME')
    return (absolute('FM_HOME', value) if value else ROOT) / 'data'


def work_tree_root(directory):
    """The nearest enclosing git work tree top level, or None outside any."""
    return next((parent for parent in (directory, *directory.parents) if (parent / '.git').exists()), None)


def contained(path, directory):
    try:
        path.relative_to(directory)
    except ValueError:
        return False
    return True


def may_write(path, home):
    """A table may sit outside every work tree, or under the home's data
    directory when the work tree holding it is a firstmate checkout; any other
    work tree is a project copy."""
    root = work_tree_root(path.parent)
    return root is None or (contained(path, home) and (root / 'bin' / 'fm-duration.py').exists())


TASK_ID_RE = re.compile(r'^(?!\.)[A-Za-z0-9._-]+$')


def parse_author_models_env(raw):
    """Parse an existing NM_AUTHOR_MODELS JSON string array into non-empty model strings."""
    text = (raw or '').strip()
    if not text:
        return []
    try:
        parsed = json.loads(text)
    except ValueError:
        return []
    if not isinstance(parsed, list):
        return []
    return [item.strip() for item in parsed if isinstance(item, str) and item.strip()]


def _read_regular_text(path):
    """Read UTF-8 text from a regular non-symlink file, or return None if absent or unreadable."""
    try:
        fd = os.open(path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
    except OSError:
        return None
    try:
        info = os.fstat(fd)
        if not stat.S_ISREG(info.st_mode):
            os.close(fd)
            return None
        stream = os.fdopen(fd, 'r', encoding='utf-8', errors='replace')
    except BaseException:
        os.close(fd)
        raise
    try:
        with stream:
            return stream.read()
    except (OSError, UnicodeError):
        return None


def _parse_kv_text(text):
    return dict(line.rstrip('\r\n').split('=', 1) for line in text.splitlines() if '=' in line)


def resolve_ship_author_models(home=None, state_dir=None, task_id=None, environ=None):
    """Collect all non-empty ship models from task meta, launch-models history, and relaunch prior."""
    env = environ if environ is not None else os.environ
    tid = (task_id if task_id is not None else (env.get('FM_TASK_ID') or '')).strip()
    if not tid or not TASK_ID_RE.fullmatch(tid):
        return []
    state_raw = str(state_dir) if state_dir is not None else (env.get('FM_STATE_OVERRIDE') or '').strip()
    inbox = (env.get('FM_TASK_INBOX') or '').strip()
    if not state_raw and os.path.isabs(inbox) and os.path.basename(inbox) == f'{tid}.inbox':
        state_raw = os.path.dirname(inbox)
    if not state_raw:
        home_raw = str(home) if home is not None else ((env.get('FM_HOME') or '').strip() or (env.get('FM_DURATION_HOME') or '').strip())
        if home_raw:
            state_raw = os.path.join(home_raw, 'state')
    if not state_raw or not os.path.isabs(state_raw):
        return []
    try:
        st = os.lstat(state_raw)
    except OSError:
        return []
    if stat.S_ISLNK(st.st_mode) or not stat.S_ISDIR(st.st_mode):
        return []
    state = Path(state_raw)
    text = _read_regular_text(state / f'{tid}.meta')
    if text is None:
        return []
    meta = _parse_kv_text(text)
    models = []
    current = (meta.get('model') or '').strip()
    if current:
        models.append(current)
    history_text = _read_regular_text(state / f'{tid}.launch-models')
    if history_text is not None:
        entries = [line.split('\t') for line in history_text.splitlines()]
        pending, seen = [(meta.get('spawn_gen') or '').strip()], set()
        while pending:
            gen = pending.pop()
            if not gen or gen in seen:
                continue
            seen.add(gen)
            for fields in entries:
                if len(fields) == 3 and fields[0].strip() == gen:
                    m_val = fields[2].strip()
                    if m_val:
                        models.append(m_val)
                    pending.append(fields[1].strip())
    prior_text = _read_regular_text(state / f'{tid}.control-relaunch.meta-prior')
    if prior_text is not None:
        p_val = (_parse_kv_text(prior_text).get('model') or '').strip()
        if p_val:
            models.append(p_val)
    return list(dict.fromkeys(models))


def merged_author_models_value(home=None, state_dir=None, task_id=None, environ=None):
    """Return a JSON-array string merging existing NM_AUTHOR_MODELS with resolved ship models, or None when empty."""
    env = environ if environ is not None else os.environ
    existing = parse_author_models_env(env.get('NM_AUTHOR_MODELS', ''))
    resolved = resolve_ship_author_models(home=home, state_dir=state_dir, task_id=task_id, environ=env)
    merged = list(dict.fromkeys([*existing, *resolved]))
    if not merged:
        return None
    return json.dumps(merged, separators=(',', ':'))


def refuse(reason):
    if not REFUSED:
        REFUSED.append(reason)
        scalar('ledger', f'refused, nothing recorded: {reason}', sys.stderr)
    return None


def ledger_path():
    value = os.environ.get('FM_DURATION_FILE')
    if value == 'off':
        return None
    try:
        home = data_dir()
        if value:
            # Resolve the directory only: the table itself is opened with O_NOFOLLOW.
            path = absolute('FM_DURATION_FILE', str(Path(value).parent)) / Path(value).name
        else:
            path = home / 'command-durations.jsonl'
    except ValueError as error:
        return refuse(str(error))
    if not may_write(path, home):
        return refuse(f'{path} is inside a git work tree that is not a firstmate checkout data directory')
    return path


def checkout_local():
    return not any(os.environ.get(name) for name in ('FM_DURATION_FILE', 'FM_DURATION_HOME', 'FM_HOME', 'FM_DATA_OVERRIDE'))


def note_local(path):
    if checkout_local() and not LOCAL_NOTED:
        LOCAL_NOTED.append(path)
        scalar('ledger', f'{path} is checkout-local and not durable: FM_DURATION_HOME is unset', sys.stderr)


def load_now():
    try:
        return os.getloadavg()[0]
    except (AttributeError, OSError):
        return None


@functools.lru_cache(maxsize=None)
def repo():
    def query(*args):
        try:
            done = subprocess.run(['git', *args], capture_output=True, text=True)
        except OSError:
            return ''
        return done.stdout.strip() if done.returncode == 0 else ''
    parts = [part for part in re.split(r'[/:]', query('remote', 'get-url', 'origin')) if part]
    if len(parts) >= 2:
        return re.sub(r'\.git$', '', '/'.join(parts[-2:]))
    return Path(query('rev-parse', '--show-toplevel') or os.getcwd()).name


def mine(row, key=None):
    return row.get('host') == HOST and row.get('repo') == repo() and (key is None or row.get('key') == key)


def sample_rows(rows):
    return [r for r in rows if r.get('event') not in EVENTS]


def compact(path, rows):
    counts = collections.Counter((r.get('host'), r.get('repo'), r.get('key')) for r in sample_rows(rows))
    if not counts or max(counts.values()) <= COMPACT_AT:
        return
    kept, seen = [], collections.Counter()
    for row in reversed(rows):
        identity = row.get('host'), row.get('repo'), row.get('key')
        if row.get('event') not in EVENTS:
            seen[identity] += 1
            if seen[identity] > KEEP_SAMPLES:
                continue
        kept.append(row)
    scratch = path.with_name(path.name + '.compact')
    fd = os.open(scratch, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | os.O_NOFOLLOW, 0o600)
    with os.fdopen(fd, 'w', encoding='utf-8') as output:
        output.writelines(json.dumps(row, separators=(',', ':')) + '\n' for row in reversed(kept))
        output.flush()
        os.fsync(output.fileno())
    os.replace(scratch, path)


@contextlib.contextmanager
def ledger(write=True):
    path = ledger_path()
    if path is None or (not write and not path.exists()):
        yield None, []
        return
    if fcntl is None:
        raise RuntimeError('duration recording requires POSIX Python file locks; use Python from the Firstmate POSIX shell')
    if write:
        path.parent.mkdir(parents=True, exist_ok=True)
    wrote_rows = False
    lock = os.open(str(path) + '.lock', os.O_RDWR | os.O_CREAT | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(lock, fcntl.LOCK_EX if write else fcntl.LOCK_SH)
        flags = os.O_RDWR | os.O_CREAT | os.O_APPEND if write else os.O_RDONLY
        fd = os.open(path, flags | os.O_NOFOLLOW, 0o600)
        with os.fdopen(fd, 'r+' if write else 'r', encoding='utf-8') as handle:
            rows = [json.loads(line) for line in handle if line.strip()]
            existing = len(rows)
            yield (handle if write else None), rows
        wrote_rows = write and len(rows) > existing
        if wrote_rows:
            compact(path, rows)
    finally:
        os.close(lock)
    if wrote_rows:
        note_local(path)


def append(handle, rows, row):
    if handle is not None:
        handle.write(json.dumps(row, separators=(',', ':')) + '\n')
        handle.flush()
        os.fsync(handle.fileno())
        rows.append(row)


def now_iso():
    return datetime.datetime.now(datetime.timezone.utc).isoformat()


def observation(key, milliseconds, code, sample_id=None, calibration=True, load_start=None, load_end=None, timed_out=False):
    return dict(host=HOST, repo=repo(), key=key, duration_ms=milliseconds, exit=code, recorded_at=now_iso(),
                load_start=load_start, load_end=load_end,
                cpus=os.cpu_count() or 1, sample_id=sample_id, calibration=calibration, timed_out=timed_out)


def record_many(entries, resolve_outcome=None, before_timeout_bookkeeping=None):
    entries = [e for e in entries if os.environ.get('FM_DURATION_MANAGED_KEY') != e['key']]
    if entries:
        repo()
    with ledger() as (handle, rows):
        if resolve_outcome is not None:
            resolved_code, resolved_timed_out = resolve_outcome()
            for entry in entries:
                entry['code'] = resolved_code
                entry['timed_out'] = resolved_timed_out
        for entry in entries:
            sample_id = entry.get('sample_id')
            if not sample_id or not any(r.get('host') == HOST and r.get('sample_id') == sample_id for r in rows):
                append(handle, rows, observation(**entry))
    if any(entry.get('timed_out') for entry in entries):
        if before_timeout_bookkeeping is not None:
            before_timeout_bookkeeping()
        for entry in entries:
            if entry.get('timed_out'):
                own_timeout(entry['key'], entry['milliseconds'], entry.get('sample_id'))


def record(
    key, milliseconds, code, sample_id=None, calibration=True, load_start=None, timed_out=False,
    resolve_outcome=None, before_timeout_bookkeeping=None,
):
    record_many(
        [dict(key=key, milliseconds=milliseconds, code=code, sample_id=sample_id,
              calibration=calibration, load_start=load_start, load_end=load_now(), timed_out=timed_out)],
        resolve_outcome=resolve_outcome,
        before_timeout_bookkeeping=before_timeout_bookkeeping,
    )


def optional_load(value):
    return float(value) if value else None


def positive_override(name, default):
    """An environment override that must be a positive integer, else <default>."""
    try:
        value = int(os.environ.get(name, ''))
    except (TypeError, ValueError):
        return default
    return value if value > 0 else default


def positive_float_override(name, default):
    """An environment override that must be a finite positive number, else <default>."""
    raw = os.environ.get(name, '')
    if not raw:
        return default
    try:
        value = float(raw)
    except (TypeError, ValueError):
        return default
    return value if math.isfinite(value) and value > 0 else default


def record_batch(lines):
    entries = []
    for line in lines:
        if not line.strip():
            continue
        key, milliseconds, code, calibration, load_start, load_end, timed_out = line.rstrip('\n').split('\t')
        if int(milliseconds) < 0 or int(code) < 0:
            raise ValueError(f'negative duration or exit for {key}')
        entries.append(dict(key=key, milliseconds=int(milliseconds), code=int(code),
                            calibration=calibration == '1', load_start=optional_load(load_start),
                            load_end=optional_load(load_end), timed_out=timed_out == '1'))
    record_many(entries)


def limit(key, percentile, margin, fallback, verbose=True):
    if fcntl is None:
        scalar('calibration', 'POSIX Python file locks unavailable', sys.stderr)
        scalar('fallback', f'{fallback}s existing caller limit' if fallback else 'no destructive deadline; use the Firstmate POSIX shell to collect samples', sys.stderr)
        return fallback
    with ledger(write=False) as (_, rows):
        samples = sorted(r['duration_ms'] for r in sample_rows(rows) if mine(r, key)
                         and r.get('exit') == 0 and r.get('calibration', True))
    if len(samples) < MIN_SAMPLES:
        if verbose:
            scalar('calibration', f'{len(samples)} of {MIN_SAMPLES} samples for {key} on {HOST}', sys.stderr)
            scalar('fallback', f'{fallback}s existing caller limit' if fallback else 'no destructive deadline; collect samples', sys.stderr)
        return fallback
    rank = samples[math.ceil(len(samples) * percentile / 100) - 1]
    measured = max(1, math.ceil(rank * margin / 1000))
    seconds = max(fallback, measured)
    if verbose:
        scalar('measured', f'{key} host={HOST} p{percentile}={rank}ms margin={margin} samples={len(samples)} measured={measured}s bound={fallback}s', sys.stderr)
    return seconds


def backlog():
    owner = os.environ.get('FM_DURATION_HOME')
    if not owner:
        return [str(ROOT / 'bin/fm-tasks-axi.sh')], None
    env = {name: value for name, value in os.environ.items() if name != 'FM_DATA_OVERRIDE'}
    env['FM_HOME'] = owner
    return [str(Path(owner) / 'bin/fm-tasks-axi.sh')], env


def filing_project():
    try:
        lines = (data_dir() / 'projects.md').read_text().splitlines()
    except (OSError, ValueError):
        return 'firstmate'
    registered = {re.split(r' \[| - ', line[2:], maxsplit=1)[0].strip() for line in lines if line.startswith('- ')}
    name = repo().rsplit('/', 1)[-1]
    return name if name in registered else 'firstmate'


class _BookkeepingCancelled(BaseException):
    def __init__(self, sig):
        super().__init__(sig)
        self.sig = sig


_BK_WATCH_SRC = (
    'import contextlib, errno, os, selectors, signal, subprocess, sys, threading\n'
    'own_r = int(sys.argv[1])\n'
    'for _s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):\n'
    '    signal.signal(_s, signal.SIG_IGN)\n'
    'def _read_cmd():\n'
    '    while True:\n'
    '        try:\n'
    '            return os.read(own_r, 1)\n'
    '        except InterruptedError:\n'
    '            continue\n'
    '        except OSError as _e:\n'
    '            if _e.errno == errno.EINTR:\n'
    '                continue\n'
    '            return b""\n'
    'def _kill_group():\n'
    '    with contextlib.suppress(OSError):\n'
    '        os.killpg(os.getpid(), signal.SIGKILL)\n'
    '    os._exit(137)\n'
    'done_ev = threading.Event()\n'
    'def _watch():\n'
    '    if _read_cmd() != b"D":\n'
    '        _kill_group()\n'
    '    done_ev.set()\n'
    'def _rst():\n'
    '    for _s in (signal.SIGINT, signal.SIGTERM, signal.SIGHUP):\n'
    '        signal.signal(_s, signal.SIG_DFL)\n'
    'sub = subprocess.Popen(sys.argv[2:], close_fds=True, preexec_fn=_rst)\n'
    'started_thread = False\n'
    'try:\n'
    '    threading.Thread(target=_watch, daemon=True).start()\n'
    '    started_thread = True\n'
    'except RuntimeError:\n'
    '    pass\n'
    'if started_thread:\n'
    '    rc = sub.wait()\n'
    '    for _fd in (1, 2):\n'
    '        with contextlib.suppress(OSError):\n'
    '            os.close(_fd)\n'
    '    done_ev.wait()\n'
    'else:\n'
    '    sel_cls = (\n'
    '        getattr(selectors, "KqueueSelector", None)\n'
    '        or getattr(selectors, "EpollSelector", None)\n'
    '        or getattr(selectors, "PollSelector", None)\n'
    '        or selectors.DefaultSelector\n'
    '    )\n'
    '    sel = sel_cls()\n'
    '    sel.register(own_r, selectors.EVENT_READ)\n'
    '    got_done = False\n'
    '    while sub.poll() is None:\n'
    '        if sel.select(1 / 50):\n'
    '            if _read_cmd() != b"D":\n'
    '                _kill_group()\n'
    '            got_done = True\n'
    '            break\n'
    '    rc = sub.wait()\n'
    '    sel.close()\n'
    '    for _fd in (1, 2):\n'
    '        with contextlib.suppress(OSError):\n'
    '            os.close(_fd)\n'
    '    if not got_done and _read_cmd() != b"D":\n'
    '        _kill_group()\n'
    'sys.exit(rc if rc >= 0 else 128 - rc)\n'
)


def _pipe_above_stdio():
    r_fd, w_fd = os.pipe()
    spares = []
    try:
        if fcntl is not None:
            if r_fd < 3:
                new_r = fcntl.fcntl(r_fd, fcntl.F_DUPFD, 3)
                os.close(r_fd)
                r_fd = new_r
            if w_fd < 3:
                new_w = fcntl.fcntl(w_fd, fcntl.F_DUPFD, 3)
                os.close(w_fd)
                w_fd = new_w
        else:
            while r_fd < 3:
                spares.append(r_fd)
                r_fd = os.dup(r_fd)
            while w_fd < 3:
                spares.append(w_fd)
                w_fd = os.dup(w_fd)
        os.set_inheritable(r_fd, False)
        os.set_inheritable(w_fd, False)
        return r_fd, w_fd
    except BaseException:
        for fd_c in (r_fd, w_fd):
            if fd_c not in spares:
                with contextlib.suppress(OSError):
                    os.close(fd_c)
        raise
    finally:
        for fd_s in spares:
            with contextlib.suppress(OSError):
                os.close(fd_s)


def _run_bookkeeping_subproc(command, env):
    if (
        os.name != 'posix'
        or not hasattr(signal, 'pthread_sigmask')
        or threading.current_thread() is not threading.main_thread()
    ):
        return subprocess.run(command, capture_output=True, text=True, env=env)
    guarded = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    prev_mask = signal.pthread_sigmask(signal.SIG_BLOCK, ())
    prev_handlers = {sig: signal.getsignal(sig) for sig in guarded}

    def raise_cancel(sig, _frame):
        raise _BookkeepingCancelled(sig)

    def child_group_preexec():
        os.setpgid(0, 0)
        signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)

    proc = None
    sel = None
    own_r = own_w = None
    out_chunks = []
    err_chunks = []
    signal.pthread_sigmask(signal.SIG_BLOCK, guarded)
    try:
        try:
            own_r, own_w = _pipe_above_stdio()
        except OSError:
            own_r = own_w = None
        launch_cmd = (
            [sys.executable, '-Es', '-c', _BK_WATCH_SRC, str(own_r), *command]
            if own_r is not None
            else command
        )
        proc = subprocess.Popen(
            launch_cmd,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            env=env,
            pass_fds=(own_r,) if own_r is not None else (),
            preexec_fn=child_group_preexec,
        )
        if own_r is not None:
            with contextlib.suppress(OSError):
                os.close(own_r)
            own_r = None
        for sig, prev_h in prev_handlers.items():
            if prev_h != signal.SIG_IGN:
                signal.signal(sig, raise_cancel)
        signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
        time.sleep(0)
        sel = selectors.DefaultSelector()
        for pipe_obj, sink_list in ((proc.stdout, out_chunks), (proc.stderr, err_chunks)):
            if pipe_obj is not None:
                sel.register(pipe_obj, selectors.EVENT_READ, sink_list)
        while sel.get_map():
            for key_sel, _ in sel.select():
                try:
                    data = os.read(key_sel.fileobj.fileno(), 65536)
                except InterruptedError:
                    continue
                if data:
                    key_sel.data.append(data)
                else:
                    sel.unregister(key_sel.fileobj)
        signal.pthread_sigmask(signal.SIG_BLOCK, guarded)
        for sig, prev_h in prev_handlers.items():
            signal.signal(sig, prev_h)
        if own_w is not None:
            with contextlib.suppress(OSError):
                os.write(own_w, b'D')
            with contextlib.suppress(OSError):
                os.close(own_w)
            own_w = None
        rc = proc.wait()
        if sel is not None:
            sel.close()
            sel = None
        for pipe_obj in (proc.stdout, proc.stderr):
            if pipe_obj is not None:
                with contextlib.suppress(OSError):
                    pipe_obj.close()
        signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
        return subprocess.CompletedProcess(
            command,
            rc,
            b''.join(out_chunks).decode('utf-8', 'replace'),
            b''.join(err_chunks).decode('utf-8', 'replace'),
        )
    except BaseException as exc:
        signal.pthread_sigmask(signal.SIG_BLOCK, guarded)
        for sig, prev_h in prev_handlers.items():
            signal.signal(sig, prev_h)
        if own_r is not None:
            with contextlib.suppress(OSError):
                os.close(own_r)
            own_r = None
        if sel is not None:
            with contextlib.suppress(OSError):
                sel.close()
        if proc is not None:
            if proc.returncode is None:
                cancel_sig = exc.sig if isinstance(exc, _BookkeepingCancelled) else (
                    signal.SIGINT if isinstance(exc, KeyboardInterrupt) else signal.SIGTERM
                )
                if own_w is not None:
                    signal_group(proc, cancel_sig)
                    time.sleep(PROGRESS_REPORT_AFTER / 600)
                    signal_group(proc, signal.SIGKILL)
                    with contextlib.suppress(OSError):
                        os.close(own_w)
                    own_w = None
                    with contextlib.suppress(OSError):
                        proc.wait()
                elif _has_unreaped_waitid():
                    signal_group(proc, cancel_sig)
                    term_end = time.monotonic() + (PROGRESS_REPORT_AFTER / 600)
                    while not _child_exited_unreaped(proc) and time.monotonic() < term_end:
                        time.sleep(PROGRESS_REPORT_AFTER / 6000)
                    signal_group(proc, signal.SIGKILL)
                    with contextlib.suppress(OSError):
                        proc.wait()
                else:
                    signal_group(proc, signal.SIGKILL)
                    with contextlib.suppress(OSError):
                        proc.wait()
            for pipe_obj in (proc.stdout, proc.stderr):
                if pipe_obj is not None:
                    with contextlib.suppress(OSError):
                        pipe_obj.close()
        if own_w is not None:
            with contextlib.suppress(OSError):
                os.close(own_w)
            own_w = None
        if isinstance(exc, _BookkeepingCancelled):
            sig = exc.sig
            prev_h = prev_handlers[sig]
            if prev_h == signal.SIG_DFL:
                signal.signal(sig, signal.SIG_DFL)
                signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
                os.kill(os.getpid(), sig)
            if prev_h == signal.default_int_handler:
                signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
                raise KeyboardInterrupt() from None
            if callable(prev_h):
                signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
                prev_h(sig, None)
                raise KeyboardInterrupt() from None
        signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
        raise


@contextlib.contextmanager
def _interruptible_filing_lock(lock_path):
    if fcntl is None or lock_path is None:
        yield
        return
    lock_path.parent.mkdir(parents=True, exist_ok=True)
    fd = os.open(lock_path, os.O_RDWR | os.O_CREAT, 0o600)
    if (
        os.name != 'posix'
        or not hasattr(signal, 'pthread_sigmask')
        or threading.current_thread() is not threading.main_thread()
    ):
        try:
            fcntl.flock(fd, fcntl.LOCK_EX)
            yield
        finally:
            with contextlib.suppress(OSError):
                fcntl.flock(fd, fcntl.LOCK_UN)
            os.close(fd)
        return
    guarded = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    prev_mask = signal.pthread_sigmask(signal.SIG_BLOCK, ())
    prev_handlers = {sig: signal.getsignal(sig) for sig in guarded}

    def raise_cancel(sig, _frame):
        raise _BookkeepingCancelled(sig)

    acquired = False
    signal.pthread_sigmask(signal.SIG_BLOCK, guarded)
    try:
        for sig, prev_h in prev_handlers.items():
            if prev_h != signal.SIG_IGN:
                signal.signal(sig, raise_cancel)
        signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
        time.sleep(0)
        fcntl.flock(fd, fcntl.LOCK_EX)
        acquired = True
        signal.pthread_sigmask(signal.SIG_BLOCK, guarded)
        for sig, prev_h in prev_handlers.items():
            signal.signal(sig, prev_h)
        signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
        yield
    except _BookkeepingCancelled as exc:
        signal.pthread_sigmask(signal.SIG_BLOCK, guarded)
        for sig, prev_h in prev_handlers.items():
            signal.signal(sig, prev_h)
        if acquired:
            with contextlib.suppress(OSError):
                fcntl.flock(fd, fcntl.LOCK_UN)
            acquired = False
        with contextlib.suppress(OSError):
            os.close(fd)
        fd = -1
        sig = exc.sig
        prev_h = prev_handlers[sig]
        if prev_h == signal.SIG_DFL:
            signal.signal(sig, signal.SIG_DFL)
            signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
            os.kill(os.getpid(), sig)
        if prev_h == signal.default_int_handler:
            signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
            raise KeyboardInterrupt() from None
        if callable(prev_h):
            signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
            prev_h(sig, None)
            raise KeyboardInterrupt() from None
        signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
        raise
    finally:
        if fd >= 0:
            if acquired:
                with contextlib.suppress(OSError):
                    fcntl.flock(fd, fcntl.LOCK_UN)
            with contextlib.suppress(OSError):
                os.close(fd)


def _resolve_fleet_ledger_paths(env):
    eff_env = env if env is not None else os.environ
    fm_home = Path(eff_env.get('FM_HOME') or eff_env.get('FM_ROOT_OVERRIDE') or ROOT)
    if not fm_home.is_absolute():
        fm_home = Path.cwd() / fm_home
    cfg_raw = eff_env.get('FM_CONFIG_OVERRIDE')
    cfg_dir = Path(cfg_raw) if cfg_raw else (fm_home / 'config')
    if not cfg_dir.is_absolute():
        cfg_dir = Path.cwd() / cfg_dir
    st_raw = eff_env.get('FM_STATE_OVERRIDE')
    state_dir = Path(st_raw) if st_raw else (fm_home / 'state')
    if not state_dir.is_absolute():
        state_dir = Path.cwd() / state_dir
    return eff_env, fm_home, cfg_dir, state_dir


def _note_fleet_ledger_failure(task, raw_stderr=''):
    line = next((ln for ln in raw_stderr.splitlines() if ln.startswith('fm-fleet-ledger:')), '')
    if not line:
        line = f'fm-fleet-ledger: could not record filed for {task}; the ledger may be missing records'
    msg = line + '\n'
    if _STDERR_WRITE_BUDGET is not None:
        write_stderr_text(msg, _STDERR_WRITE_BUDGET)
    else:
        with contextlib.suppress(OSError):
            sys.stderr.write(msg)
            sys.stderr.flush()


def _reconcile_pending_fleet_ledger_filed(cmd, env, task, pending_marker, shown_stdout='', force_check=False, anchor=None):
    has_marker = False
    if pending_marker is not None:
        with contextlib.suppress(OSError):
            has_marker = pending_marker.is_file()
    if not has_marker and not force_check:
        return True
    eff_env, fm_home, cfg_dir, state_dir = _resolve_fleet_ledger_paths(env)
    try:
        ledger_enabled = (cfg_dir / 'fleet-ledger').exists()
    except OSError:
        ledger_enabled = False
    if not ledger_enabled:
        if pending_marker is not None:
            with contextlib.suppress(OSError):
                pending_marker.unlink(missing_ok=True)
        return True
    start_offset = 0
    anchor_len = 0
    anchor_sha256 = ''
    meta = anchor
    if has_marker and pending_marker is not None:
        meta = None
        with contextlib.suppress(OSError, ValueError, TypeError):
            meta = json.loads(pending_marker.read_text(encoding='utf-8', errors='replace'))
    if isinstance(meta, dict):
        if isinstance(meta.get('offset'), int) and meta['offset'] >= 0:
            start_offset = meta['offset']
        if isinstance(meta.get('anchor_len'), int) and meta['anchor_len'] >= 0:
            anchor_len = meta['anchor_len']
        if isinstance(meta.get('anchor_sha256'), str):
            anchor_sha256 = meta['anchor_sha256']
    ledger_path = state_dir / 'fleet-ledger.jsonl'
    try:
        with ledger_path.open('rb') as lf:
            lf.seek(0, os.SEEK_END)
            file_sz = lf.tell()
            seek_pos = 0
            if (
                start_offset > 0
                and 0 < anchor_len <= start_offset <= file_sz
                and anchor_sha256
            ):
                lf.seek(start_offset - anchor_len)
                check_bytes = lf.read(anchor_len)
                if len(check_bytes) == anchor_len and hashlib.sha256(check_bytes).hexdigest() == anchor_sha256:
                    seek_pos = start_offset
            lf.seek(seek_pos)
            tail_text = lf.read().decode('utf-8', errors='replace')
        for raw_line in tail_text.splitlines():
            if not raw_line.strip():
                continue
            with contextlib.suppress(ValueError):
                obj = json.loads(raw_line)
                if isinstance(obj, dict) and obj.get('event') == 'task.filed' and obj.get('task') == task:
                    if pending_marker is not None:
                        with contextlib.suppress(OSError):
                            pending_marker.unlink(missing_ok=True)
                    return True
    except FileNotFoundError:
        pass
    except OSError:
        _note_fleet_ledger_failure(task)
        return False
    try:
        if state_dir.is_symlink():
            _note_fleet_ledger_failure(task)
            return False
        if not state_dir.exists():
            state_dir.mkdir(parents=True, exist_ok=True)
        if not state_dir.is_dir() or not os.access(state_dir, os.W_OK | os.X_OK):
            _note_fleet_ledger_failure(task)
            return False
        lock_entry = state_dir / '.fleet-ledger.lock'
        if lock_entry.is_symlink() or (lock_entry.exists() and not lock_entry.is_dir()):
            _note_fleet_ledger_failure(task)
            return False
    except OSError:
        _note_fleet_ledger_failure(task)
        return False
    ledger_script = Path(cmd[0]).resolve().parent / 'fm-fleet-ledger.sh'
    if not ledger_script.is_file():
        ledger_script = ROOT / 'bin/fm-fleet-ledger.sh'
    if not ledger_script.is_file():
        _note_fleet_ledger_failure(task)
        return False
    repo_val, kind_val, prio_val = filing_project(), 'ship', ''
    if shown_stdout:
        with contextlib.suppress(ValueError):
            parsed = json.loads(shown_stdout)
            if isinstance(parsed, dict) and isinstance(parsed.get('task'), dict):
                t_obj = parsed['task']
                repo_val = t_obj.get('repo') or repo_val
                kind_val = t_obj.get('kind') or kind_val
                prio_val = '' if t_obj.get('priority') is None else str(t_obj.get('priority'))
                shown_stdout = ''
        for raw_ln in shown_stdout.splitlines():
            m_f = re.match(r'^\s*(repo|kind|priority):\s*(.*?)\s*$', raw_ln)
            if m_f:
                k_f, v_f = m_f.group(1), m_f.group(2).strip('"')
                if v_f == '-':
                    v_f = ''
                if k_f == 'repo' and v_f:
                    repo_val = v_f
                elif k_f == 'kind' and v_f:
                    kind_val = v_f
                elif k_f == 'priority':
                    prio_val = v_f
    ledger_env = dict(eff_env, FM_HOME=str(fm_home), FM_STATE_OVERRIDE=str(state_dir), FM_CONFIG_OVERRIDE=str(cfg_dir))
    rep = _run_bookkeeping_subproc([str(ledger_script), 'filed', task, repo_val, kind_val, prio_val], ledger_env)
    if rep.returncode != 0:
        _note_fleet_ledger_failure(task, rep.stderr)
        return False
    if pending_marker is not None:
        with contextlib.suppress(OSError):
            pending_marker.unlink(missing_ok=True)
    return True


def task_closed(cmd, env, task):
    shown = _run_bookkeeping_subproc(cmd + ['show', task], env)
    if shown.returncode == 0:
        return any(line.strip() == 'state: done' for line in shown.stdout.splitlines())
    if 'NOT_FOUND' in shown.stdout + shown.stderr:
        return True
    raise RuntimeError(f'timeout work {task} could not be inspected: ' + shown.stderr.strip() + shown.stdout.strip())


def note_timeout(key, milliseconds, event_id):
    with ledger() as (handle, rows):
        if handle is None:
            return None
        if not event_id or not any(mine(r, key) and r.get('event') == 'timeout'
                                   and r.get('event_id') == event_id for r in rows):
            append(handle, rows, dict(host=HOST, repo=repo(), key=key, event='timeout', duration_ms=milliseconds,
                                      event_id=event_id, recorded_at=now_iso()))
        return [r for r in rows if mine(r, key) and r.get('event') in EVENTS]


def _fleet_ledger_anchor(state_dir):
    cur_offset = 0
    anchor_len = 0
    anchor_sha256 = ''
    fl_file = state_dir / 'fleet-ledger.jsonl'
    with contextlib.suppress(OSError):
        with fl_file.open('rb') as fl_in:
            fl_in.seek(0, os.SEEK_END)
            cur_offset = fl_in.tell()
            if cur_offset > 0:
                anchor_len = min(cur_offset, 256)
                fl_in.seek(cur_offset - anchor_len)
                anchor_bytes = fl_in.read(anchor_len)
                anchor_len = len(anchor_bytes)
                anchor_sha256 = hashlib.sha256(anchor_bytes).hexdigest()
    return {'offset': cur_offset, 'anchor_len': anchor_len, 'anchor_sha256': anchor_sha256}


def _write_pending_filing_marker(pending_marker, anchor, task):
    if pending_marker is None:
        return False
    try:
        pending_marker.parent.mkdir(parents=True, exist_ok=True)
        tmp_marker = pending_marker.with_name(f'{pending_marker.name}.{os.getpid()}.tmp')
        tmp_marker.write_text(json.dumps(dict(anchor, task=task)) + '\n', encoding='utf-8')
        os.replace(tmp_marker, pending_marker)
        return True
    except OSError:
        return False


def own_timeout(key, milliseconds, event_id=None):
    history = note_timeout(key, milliseconds, event_id)
    if history is None:
        return
    timeouts = [i for i, r in enumerate(history) if r['event'] == 'timeout']
    filed = [i for i, r in enumerate(history) if r['event'] == 'filed']
    open_filing = {}
    for r in history:
        if r['event'] == 'filing' and r.get('task'):
            open_filing[r['task']] = r
        elif r['event'] == 'filed' and r.get('ledger_pending') is True and r.get('task'):
            open_filing.setdefault(r['task'], r)
        elif r['event'] == 'filing_done':
            open_filing.pop(r.get('task'), None)
    home_data = data_dir()
    l_path = ledger_path()

    def writable_dir(d, make=False):
        try:
            if make:
                d.mkdir(parents=True, exist_ok=True)
            return d.is_dir() and not d.is_symlink() and os.access(d, os.W_OK | os.X_OK)
        except OSError:
            return False

    if may_write(home_data / '.timeout-filing.lock', home_data) and writable_dir(home_data, make=True):
        marker_dir, filing_lock_path = home_data, home_data / '.timeout-filing.lock'
    elif l_path is not None and writable_dir(l_path.parent):
        marker_dir, filing_lock_path = l_path.parent, l_path.with_name(l_path.name + '.filing.lock')
    else:
        marker_dir = filing_lock_path = None
    marker_dirs = [d for d in dict.fromkeys((home_data, l_path.parent if l_path is not None else None)) if d is not None]

    def existing_marker(t_name):
        for d in marker_dirs:
            m_cand = d / f'.timeout-filing-{t_name}.json'
            with contextlib.suppress(OSError):
                if m_cand.is_file():
                    return m_cand
        return None

    def close_filing(t_name):
        open_filing.pop(t_name, None)
        with ledger() as (handle, rows):
            append(handle, rows, dict(host=HOST, repo=repo(), key=key, event='filing_done', task=t_name, recorded_at=now_iso()))

    cmd, env = backlog()
    pending_existing = {}
    for idx_f in filed:
        t_prev = history[idx_f].get('task')
        if t_prev and existing_marker(t_prev) is not None:
            pending_existing[t_prev] = True
    for t_prev in open_filing:
        pending_existing.setdefault(t_prev, False)
    if pending_existing:
        with _interruptible_filing_lock(filing_lock_path):
            for t_prev in pending_existing:
                m_prev = existing_marker(t_prev)
                shown_p = _run_bookkeeping_subproc(cmd + ['show', t_prev], env)
                if m_prev is None and shown_p.returncode:
                    continue
                if _reconcile_pending_fleet_ledger_filed(
                    cmd, env, t_prev, m_prev,
                    shown_p.stdout if shown_p.returncode == 0 else '',
                    force_check=m_prev is None, anchor=open_filing.get(t_prev),
                ) and t_prev in open_filing:
                    close_filing(t_prev)
    if len(timeouts) < 2 or (filed and timeouts[-1] < filed[-1]):
        return
    base = 'fm-timeout-' + hashlib.sha256((HOST + '\0' + repo() + '\0' + key).encode()).hexdigest()[:16]
    previous = history[filed[-1]]['task'] if filed else None
    if previous and not task_closed(cmd, env, previous):
        return
    task = base if not filed else f'{base}-{len(filed) + 1}'
    body = f'Repeated timeout for command key {key} in repository {repo()} on host {HOST}. Observed lower bounds (ms): ' + ', '.join(str(history[i]['duration_ms']) for i in timeouts)
    if previous:
        body += f'. The timeout recurred after {previous} was closed'
    body += '. Measure completion latency across host load, then repair the limit with an explicit margin. A read wait ending is not command failure.'
    _, _, cfg_dir, state_dir = _resolve_fleet_ledger_paths(env)
    with _interruptible_filing_lock(filing_lock_path):
        pending_marker = existing_marker(task) or ((marker_dir / f'.timeout-filing-{task}.json') if marker_dir is not None else None)
        # Inspect before retrying an interrupted publication, using the deterministic id.
        shown_initial = _run_bookkeeping_subproc(cmd + ['show', task], env)
        shown_text = shown_initial.stdout if shown_initial.returncode == 0 else ''
        if shown_initial.returncode:
            if 'NOT_FOUND' not in shown_initial.stdout + shown_initial.stderr:
                raise RuntimeError(
                    f'timeout work {task} could not be inspected: '
                    + shown_initial.stderr.strip() + shown_initial.stdout.strip()
                )
            try:
                ledger_on = (cfg_dir / 'fleet-ledger').exists()
            except OSError:
                ledger_on = False
            if ledger_on:
                anchor = _fleet_ledger_anchor(state_dir)
                if not _write_pending_filing_marker(pending_marker, anchor, task):
                    filing_row = dict(anchor, host=HOST, repo=repo(), key=key, event='filing', task=task, recorded_at=now_iso())
                    with ledger() as (handle, rows):
                        append(handle, rows, filing_row)
                    open_filing[task] = filing_row
            elif pending_marker is not None:
                with contextlib.suppress(OSError):
                    pending_marker.unlink(missing_ok=True)
            result = _run_bookkeeping_subproc(cmd + ['add', task, f'Measure and repair repeated timeout: {repo()} {key}', '--kind', 'ship', '--repo', filing_project(), '--body', body], env)
            if result.returncode:
                shown_retry = _run_bookkeeping_subproc(cmd + ['show', task], env)
                if shown_retry.returncode:
                    if 'NOT_FOUND' in shown_retry.stdout + shown_retry.stderr:
                        if pending_marker is not None:
                            with contextlib.suppress(OSError):
                                pending_marker.unlink(missing_ok=True)
                        if task in open_filing:
                            close_filing(task)
                    raise RuntimeError('timeout work could not be filed: ' + result.stderr.strip() + result.stdout.strip())
                shown_text = shown_retry.stdout
        marker_now = False
        if pending_marker is not None:
            with contextlib.suppress(OSError):
                marker_now = pending_marker.is_file()
        if _reconcile_pending_fleet_ledger_filed(
            cmd, env, task, pending_marker, shown_text,
            force_check=task in open_filing and not marker_now, anchor=open_filing.get(task),
        ) and task in open_filing:
            close_filing(task)
        with ledger() as (handle, rows):
            if not any(mine(r, key) and r.get('event') == 'filed' and r.get('task') == task for r in rows):
                append(handle, rows, dict(host=HOST, repo=repo(), key=key, event='filed', task=task, previous=previous, recorded_at=now_iso()))
    scalar('timeout_work', task, sys.stderr)


def proc_table_from_root(root, pid):
    if not os.access(root / str(pid) / 'stat', os.R_OK):
        return None
    try:
        ticks = os.sysconf('SC_CLK_TCK')
    except (AttributeError, OSError, ValueError):
        ticks = 100
    table = {}
    try:
        names = os.listdir(root)
    except OSError:
        return None
    for name in names:
        if not name.isdigit():
            continue
        try:
            line = (root / name / 'stat').read_text()
            # Include waited-for children (cutime+cstime): a child can do work
            # and be reaped entirely between snapshots, including its last burst.
            fields = line[line.rindex(')') + 1:].split()
            seconds = sum(int(fields[index]) for index in (11, 12, 13, 14)) / ticks
            table[int(name)] = (int(fields[1]), seconds, ('proc', fields[19]), fields[0] == 'R')
        except (OSError, ValueError, IndexError):
            continue  # The process exited between the listing and the read.
    return table


def proc_table(pid):
    """{pid: (ppid, cpu_seconds, identity, runnable)} from /proc, or None.

    Git Bash/MSYS exposes /proc/<pid>/stat but its Cygwin ps rejects the -o
    fields below, so the source is chosen by capability, never by platform name
    (the same rule as fm_pid_identity in fm-wake-lib.sh).
    """
    return proc_table_from_root(Path(os.environ.get('FM_PROC_ROOT_OVERRIDE') or '/proc'), pid)


def run_bounded_pgid(command, timeout, env=None, on_proc=None):
    """Run COMMAND in its own session, killing its entire process group on timeout."""
    proc = subprocess.Popen(
        command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        text=True, close_fds=True, start_new_session=True, env=env,
        preexec_fn=(_unblock_guarded_signals if os.name == 'posix' else None),
    )
    if on_proc is not None:
        on_proc(proc)
    try:
        while True:
            try:
                # Wait slice; it stops no work. One expired slice cost 0.000059 s of CPU (mean of 100).
                # measured: value=0.1 date=2026-12-02 host=Mac-Studio.local margin=1600
                out, err = proc.communicate(timeout=0.1 if timeout is None else timeout)
                break
            except subprocess.TimeoutExpired:
                if timeout is not None:
                    raise
    except subprocess.TimeoutExpired:
        with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
            os.killpg(proc.pid, signal.SIGKILL)
        for pipe in (proc.stdout, proc.stderr):
            if pipe is not None:
                with contextlib.suppress(OSError):
                    pipe.close()
        with contextlib.suppress(OSError, subprocess.TimeoutExpired):
            proc.wait(timeout=PROGRESS_REPORT_AFTER / 120)
        raise
    finally:
        if on_proc is not None:
            on_proc(None)
    return subprocess.CompletedProcess(command, proc.returncode, out, err)


def proc_read(command, info, **kwargs):
    """Run the ps COMMAND, or bin/fm-proc-info.py INFO where a confined worker's
    sandbox refuses to execute setuid ps; the flag is True when ps ran."""
    timeout = kwargs.get('timeout')
    env = kwargs.get('env')
    on_proc = kwargs.pop('on_proc', None)
    try:
        if timeout is not None or on_proc is not None:
            return run_bounded_pgid(command, timeout, env=env, on_proc=on_proc), True
        return subprocess.run(command, capture_output=True, text=True, **kwargs), True
    except PermissionError:
        fallback = [sys.executable, str(PROC_INFO), *info]
        if timeout is not None or on_proc is not None:
            return run_bounded_pgid(fallback, timeout, env=env, on_proc=on_proc), False
        return subprocess.run(fallback, capture_output=True, text=True, **kwargs), False


def parse_ps_table(stdout_text, timed):
    table = {}
    for line in stdout_text.splitlines():
        fields = line.split()
        if not timed:
            fields[2:2] = ['0']
        if len(fields) < 5:
            continue
        child, parent = map(int, fields[:2])
        days, separator, clock = fields[2].rpartition('-')
        seconds = float(days) * 86400 if separator else 0.0
        parts = (clock if separator else fields[2]).split(':')
        clock_seconds = 0.0
        for part in parts:
            clock_seconds = clock_seconds * 60 + float(part)
        table[child] = (parent, seconds + clock_seconds, tuple(fields[4:]), fields[3].startswith('R'))
    return table


def ps_table(timeout=None, on_proc=None):
    # The helper prints no CPU column; Darwin's libproc reader supplies the CPU
    # (tree_cpu), and a zero here never exceeds a retained high-water value.
    try:
        extra_kw = {k: v for k, v in (('timeout', timeout), ('on_proc', on_proc)) if v is not None}
        result, timed = proc_read(['ps', '-S', '-axo', 'pid=,ppid=,time=,stat=,lstart='], ['table', 'pid,ppid,stat,lstart'],
                                  env=dict(os.environ, LC_ALL='C'), **extra_kw)
        if result.returncode:
            return None
        return parse_ps_table(result.stdout, timed)
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return None


@functools.lru_cache(maxsize=1)
def darwin_cpu_reader():
    """Native CPU including waited children; macOS ps -S can omit that CPU.

    Each process total is truncated to ps's 0.01 s step, the resolution /proc
    clock ticks also report, so idle timer wakeups are judged as on other hosts.
    """
    import ctypes

    class Usage(ctypes.Structure):
        # sys/resource.h rusage_info_v1: UUID followed by sixteen uint64 fields.
        _fields_ = [('uuid', ctypes.c_ubyte * 16), ('counters', ctypes.c_uint64 * 16)]

    class Timebase(ctypes.Structure):
        _fields_ = [('numer', ctypes.c_uint32), ('denom', ctypes.c_uint32)]

    libc = ctypes.CDLL(None, use_errno=True)
    libc.proc_pid_rusage.argtypes = [ctypes.c_int, ctypes.c_int, ctypes.c_void_p]
    libc.proc_pid_rusage.restype = ctypes.c_int
    libc.mach_timebase_info.argtypes = [ctypes.POINTER(Timebase)]
    libc.mach_timebase_info.restype = ctypes.c_int
    timebase = Timebase()
    if ctypes.sizeof(Usage) != 144 or libc.mach_timebase_info(ctypes.byref(timebase)) or not timebase.denom:
        raise ValueError('cannot read Darwin CPU accounting ABI/timebase')

    def read_cpu(pid):
        usage = Usage()
        if libc.proc_pid_rusage(pid, 1, ctypes.byref(usage)):
            return None
        # ri_user_time, ri_system_time, ri_child_user_time, ri_child_system_time.
        nanoseconds = sum(usage.counters[index] for index in (0, 1, 10, 11)) * timebase.numer // timebase.denom
        return nanoseconds // 10_000_000 / 100

    return read_cpu


def tree_cpu_from_table(pid, table, observed, native_cpu):
    children = collections.defaultdict(list)
    for child, (parent, _, _, _) in table.items():
        children[parent].append(child)
    todo = [pid]
    runnable = False
    while todo:
        child = todo.pop()
        if child in table:
            _, seconds, identity, running = table[child]
            native = None if native_cpu is None else native_cpu(child)
            if child == pid and native_cpu is not None and native is None:
                return None, False  # ps omits the root's waited-child CPU on Darwin.
            if native is not None:
                seconds = native
            runnable = runnable or running
            observed[(child, identity)] = max(observed.get((child, identity), 0), seconds)
        todo.extend(children[child])
    return sum(observed.values()), runnable


def kernel_tree_cpu(pid, observed):
    """Direct kernel (CPU high-water sum, runnable) bypassing PATH ps, or (None, False)."""
    table = proc_table(pid)
    if table is None and sys.platform != 'darwin':
        table = proc_table_from_root(Path('/proc'), pid)
    if table is not None:
        if pid not in table:
            return None, False
        return tree_cpu_from_table(pid, table, observed, None)
    if sys.platform == 'darwin' and PROC_INFO.is_file():
        try:
            native_cpu = darwin_cpu_reader()
            result = run_bounded_pgid(
                [sys.executable, str(PROC_INFO), 'table', 'pid,ppid,stat,lstart'],
                PROGRESS_REPORT_AFTER / 60,
                env=dict(os.environ, LC_ALL='C'),
            )
            if result.returncode:
                return None, False
            table = parse_ps_table(result.stdout, False)
        except (AttributeError, ImportError, OSError, ValueError, subprocess.TimeoutExpired):
            return None, False
        if table is not None and pid in table:
            return tree_cpu_from_table(pid, table, observed, native_cpu)
    return None, False


NATIVE_ROWS = {'module': None, 'unusable': False}


def native_tree_rows(pid):
    """PID's process-tree rows read in this process on macOS, or None when ps must give them.

    A ps sample costs a process start: about 31 ms of CPU against under 1 ms for this read
    (2026-12-01, Mac-Studio, 1190 processes), and every keep-going read and every run takes one a
    cadence. bin/fm-proc-info.py's tree_rows owns when the read can stand in for ps (a whole table that
    holds PID, every member live and readable by this user). A ps on PATH that is not the system's
    (the rule native_snapshot_rows uses, cached for each PATH) or a set FM_PROC_ROOT_OVERRIDE is the
    caller's own choice of source and is asked as before. A read that cannot be used leaves the sample
    to ps, so no sample is lost and no stop moves.
    """
    if sys.platform != 'darwin' or NATIVE_ROWS['unusable'] or os.environ.get('FM_PROC_ROOT_OVERRIDE'):
        return None
    if not _is_system_ps_cached(os.environ.get('PATH')):
        return None
    if NATIVE_ROWS['module'] is None:
        try:
            spec = importlib.util.spec_from_file_location('fm_proc_info', PROC_INFO)
            module = importlib.util.module_from_spec(spec)
            # No bytecode file in the checkout's bin/ (the same rule as the pool module's load).
            previous, sys.dont_write_bytecode = sys.dont_write_bytecode, True
            try:
                spec.loader.exec_module(module)
            finally:
                sys.dont_write_bytecode = previous
            module.tree_rows  # An older helper without the reader is unusable, not an error.
            NATIVE_ROWS['module'] = module
        except KeyboardInterrupt:
            raise
        except Exception:  # Any load failure means ps, as before this reader existed.
            NATIVE_ROWS['unusable'] = True
            return None
    try:
        return NATIVE_ROWS['module'].tree_rows(pid)
    except (OSError, ValueError, LookupError, struct.error, IndexError):
        return None


def tree_cpu(pid, observed, on_proc=None):
    """(CPU high-water sum, runnable), or (None, False) without telemetry.

    Waited-child CPU preserves work missed between snapshots. Retained child
    maxima may overlap that CPU; this sum proves growth, not resource usage.
    A runnable tree is not proven idle even when counters round away its CPU.
    """
    table = proc_table(pid)
    native_cpu = None
    if table is None:
        rows = native_tree_rows(pid)
        if rows is not None:
            return tree_cpu_from_table(pid, rows, observed, None)  # The rows already carry the libproc CPU.
        table = ps_table() if on_proc is None else ps_table(on_proc=on_proc)
        if sys.platform == 'darwin':
            try:
                native_cpu = darwin_cpu_reader()
            except (AttributeError, ImportError, OSError, ValueError):
                return None, False
    if table is None:
        return None, False  # Missing evidence never proves a stall.
    return tree_cpu_from_table(pid, table, observed, native_cpu)


def warn_blind_telemetry():
    scalar('cpu_telemetry_unavailable', f'cannot sample complete process-tree CPU on '
           f'{sys.platform}; hung work cannot be recovered here, so nothing is stopped '
           'for inactivity while CPU cannot be sampled', sys.stderr)


def fast_tree_member_pids(pid):
    """Return PID's live descendants and group members via /proc or Darwin sysctl, or None."""
    proc_root = Path(os.environ.get('FM_PROC_ROOT_OVERRIDE') or '/proc')
    if os.access(proc_root / str(pid) / 'stat', os.R_OK):
        try:
            children = collections.defaultdict(list)
            pg_members = []
            seen = set()
            for name in os.listdir(proc_root):
                if not name.isdigit():
                    continue
                try:
                    line = (proc_root / name / 'stat').read_text()
                    fields = line[line.rindex(')') + 1:].split()
                    cpid, ppid, pgid = int(name), int(fields[1]), int(fields[2])
                except (OSError, ValueError, IndexError):
                    continue
                seen.add(cpid)
                children[ppid].append(cpid)
                if pgid == pid:
                    pg_members.append(cpid)
            if pid in seen or pg_members:
                members, todo = [], [pid] if pid in seen else []
                while todo:
                    cur = todo.pop()
                    if cur not in members:
                        members.append(cur)
                        todo.extend(children.get(cur, ()))
                for cur in sorted(pg_members):
                    if cur not in members:
                        members.append(cur)
                if members:
                    return members
        except OSError:
            pass
    if sys.platform == 'darwin':
        try:
            import ctypes
            import struct as _struct
            if ctypes.sizeof(ctypes.c_void_p) == 8:
                libc = ctypes.CDLL(None, use_errno=True)
                mib = (ctypes.c_int * 3)(1, 14, 0)  # CTL_KERN, KERN_PROC, KERN_PROC_ALL
                size = ctypes.c_size_t(0)
                if not libc.sysctl(mib, 3, None, ctypes.byref(size), None, 0) and size.value > 0:
                    size.value = size.value * 2 + 648
                    buf = ctypes.create_string_buffer(size.value)
                    if not libc.sysctl(mib, 3, buf, ctypes.byref(size), None, 0) and size.value >= 648:
                        raw = buf.raw[:size.value]
                        children = collections.defaultdict(list)
                        pg_members = []
                        seen = set()
                        for off in range(0, len(raw) - 648 + 1, 648):
                            cpid = _struct.unpack_from('i', raw, off + 40)[0]
                            ppid, pgid = _struct.unpack_from('ii', raw, off + 560)
                            if cpid <= 0:
                                continue
                            seen.add(cpid)
                            children[ppid].append(cpid)
                            if pgid == pid:
                                pg_members.append(cpid)
                        if pid in seen or pg_members:
                            members, todo = [], [pid] if pid in seen else []
                            while todo:
                                cur = todo.pop()
                                if cur not in members:
                                    members.append(cur)
                                    todo.extend(children.get(cur, ()))
                            for cur in sorted(pg_members):
                                if cur not in members:
                                    members.append(cur)
                            if members:
                                return members
        except Exception:
            pass
    return None


def format_clock_secs(total_secs, hundredths=False):
    total_secs = max(0.0, float(total_secs))
    whole = int(total_secs)
    days, rem = divmod(whole, 86400)
    hours, rem = divmod(rem, 3600)
    minutes, secs = divmod(rem, 60)
    if hundredths:
        frac = int(round((total_secs - whole) * 100)) % 100
        tail = f'{hours}:{minutes:02d}:{secs:02d}.{frac:02d}' if hours or days else f'{minutes}:{secs:02d}.{frac:02d}'
    else:
        tail = f'{hours:02d}:{minutes:02d}:{secs:02d}' if hours or days else f'{minutes:02d}:{secs:02d}'
    return f'{days}-{tail}' if days else tail


_SYSTEM_PS_CACHE = {}


def _ps_search_stamp(entry):
    try:
        directory = entry or os.path.realpath('.')
    except OSError:
        return None, None
    candidate = os.path.join(directory, 'ps')
    try:
        st = os.stat(directory)
        found = (st.st_dev, st.st_ino, st.st_mtime_ns)
    except OSError:
        found = None
    try:
        st = os.stat(candidate)
        executable = not stat.S_ISDIR(st.st_mode) and os.access(candidate, os.X_OK)
        ps = (st.st_dev, st.st_ino, st.st_mode, st.st_ctime_ns, st.st_mtime_ns, executable)
    except OSError:
        ps = None
    return found, ps


def _ps_prefix_stamps(path_env):
    search = os.defpath if path_env is None else path_env
    stamps = []
    for entry in search.split(os.pathsep):
        dir_stamp, ps_stamp = _ps_search_stamp(entry)
        stamps.append((dir_stamp, ps_stamp))
        if ps_stamp is not None and ps_stamp[5]:
            break
    return tuple(stamps)


def _is_system_ps_cached(path_env):
    stamps = _ps_prefix_stamps(path_env)
    cached = _SYSTEM_PS_CACHE.get(path_env)
    if cached is not None and cached[0] == stamps:
        return cached[1]
    ps_bin = shutil.which('ps', path=path_env)
    default_bins = {os.path.realpath(p) for p in ('/bin/ps', '/usr/bin/ps') if os.path.exists(p)}
    res = bool(ps_bin and default_bins and os.path.realpath(ps_bin) in default_bins)
    if len(_SYSTEM_PS_CACHE) >= 16:
        _SYSTEM_PS_CACHE.clear()
    _SYSTEM_PS_CACHE[path_env] = (stamps, res)
    return res


def native_snapshot_rows(pid):
    """In-process kernel snapshot rows when system ps is not overridden, or None."""
    if os.environ.get('FM_PROC_ROOT_OVERRIDE'):
        return None
    if not _is_system_ps_cached(os.environ.get('PATH')):
        return None
    proc_root = Path('/proc')
    if os.access(proc_root / str(pid) / 'stat', os.R_OK) and os.access(proc_root / 'uptime', os.R_OK):
        try:
            ticks = os.sysconf('SC_CLK_TCK')
            uptime = float((proc_root / 'uptime').read_text().split()[0])
            table = {}
            children = collections.defaultdict(list)
            for name in os.listdir(proc_root):
                if not name.isdigit():
                    continue
                try:
                    line = (proc_root / name / 'stat').read_text()
                    lpar, rpar = line.index('('), line.rindex(')')
                    comm = line[lpar + 1:rpar] or '-'
                    fields = line[rpar + 1:].split()
                    cpid, ppid, pgid = int(name), int(fields[1]), int(fields[2])
                    cpu_s = (int(fields[11]) + int(fields[12])) / ticks
                    elap_s = max(0.0, uptime - int(fields[19]) / ticks)
                    table[cpid] = (ppid, str(pgid), fields[0], format_clock_secs(cpu_s, True), format_clock_secs(elap_s), comm)
                    children[ppid].append(cpid)
                except (OSError, ValueError, IndexError):
                    continue
            if pid in table:
                members, todo = [], [pid]
                while todo:
                    cur = todo.pop()
                    if cur in table and cur not in members:
                        members.append(cur)
                        todo.extend(children[cur])
                members += sorted(c for c, row in table.items() if row[1] == str(pid) and c not in members)
                return [(c, table[c][0], *table[c][2:]) for c in members]
        except Exception:
            pass
    if sys.platform == 'darwin':
        try:
            import ctypes
            import struct as _struct
            if ctypes.sizeof(ctypes.c_void_p) == 8:
                libc = ctypes.CDLL(None, use_errno=True)
                mib = (ctypes.c_int * 3)(1, 14, 0)
                size = ctypes.c_size_t(0)
                if not libc.sysctl(mib, 3, None, ctypes.byref(size), None, 0) and size.value > 0:
                    size.value = size.value * 2 + 648
                    buf = ctypes.create_string_buffer(size.value)
                    if not libc.sysctl(mib, 3, buf, ctypes.byref(size), None, 0) and size.value >= 648:
                        raw = buf.raw[:size.value]
                        records = {}
                        children = collections.defaultdict(list)
                        pg_members = []
                        for off in range(0, len(raw) - 648 + 1, 648):
                            rec = raw[off:off + 648]
                            cpid = _struct.unpack_from('i', rec, 40)[0]
                            ppid, pgid = _struct.unpack_from('ii', rec, 560)
                            if cpid <= 0:
                                continue
                            records[cpid] = (ppid, pgid, rec)
                            children[ppid].append(cpid)
                            if pgid == pid:
                                pg_members.append(cpid)
                        if pid in records or pg_members:
                            members, todo = [], [pid] if pid in records else []
                            while todo:
                                cur = todo.pop()
                                if cur in records and cur not in members:
                                    members.append(cur)
                                    todo.extend(children[cur])
                            for cur in sorted(pg_members):
                                if cur in records and cur not in members:
                                    members.append(cur)
                            if members:
                                now_wall = time.time()
                                cpu_fn = None
                                with contextlib.suppress(Exception):
                                    cpu_fn = darwin_cpu_reader()
                                info_buf = ctypes.create_string_buffer(96)
                                out_rows = []
                                for cur in members:
                                    ppid, _pgid, rec = records[cur]
                                    p_stat = rec[36]
                                    if p_stat == 5:
                                        st = 'Z'
                                    else:
                                        running = (
                                            libc.proc_pidinfo(cur, 4, ctypes.c_uint64(0), info_buf, 96) == 96
                                            and _struct.unpack_from('i', info_buf.raw, 88)[0] > 0
                                        )
                                        st = 'T' if p_stat == 4 else ('R' if running else 'S')
                                        if _struct.unpack_from('i', rec, 32)[0] & 0x2000:
                                            st += 'E'
                                    start_s = _struct.unpack_from('q', rec, 0)[0]
                                    elap = format_clock_secs(max(0.0, now_wall - start_s)) if start_s > 0 else '-'
                                    cpu_v = None if cpu_fn is None else cpu_fn(cur)
                                    cpu_str = '-' if cpu_v is None else format_clock_secs(cpu_v, True)
                                    comm = rec[243:260].split(b'\0', 1)[0].decode('utf-8', 'replace') or '-'
                                    out_rows.append((cur, ppid, st, cpu_str, elap, comm))
                                return out_rows
        except Exception:
            pass
    return None


def snapshot_rows(pid, timeout=None, on_proc=None):
    """Rows (pid, ppid, stat, cpu, elapsed, comm) for PID's group and descendants.

    comm is the kernel's executable name (ps ucomm; macOS ps comm would be
    argv[0]), never argv or the environment, so a snapshot cannot copy a secret
    a caller passed on its command line. Under
    a confinement that refuses ps, fm-proc-info.py supplies pid, ppid and state
    only (its command field is argv, so it is not read).
    """
    native = native_snapshot_rows(pid)
    if native is not None:
        return native
    # ucomm is the kernel name on Darwin and procps; a ps that rejects it (busybox) falls back to
    # comm off Darwin, where comm is that same kernel name, and to no name column on Darwin,
    # where comm would be argv[0].
    stop_by = None if timeout is None else time.monotonic() + timeout
    names = ['ucomm', 'comm'] if sys.platform != 'darwin' else ['ucomm', None]
    member_pids = fast_tree_member_pids(pid)
    ps_prefixes = ([['ps', '-p', ','.join(map(str, member_pids)), '-o']] if member_pids else []) + [['ps', '-axo']]
    result = None
    timed = False
    done_attempts = False
    for prefix in ps_prefixes:
        for name in names:
            call_timeout = None
            if stop_by is not None:
                call_timeout = stop_by - time.monotonic()
                if call_timeout <= 0:
                    return None
            columns = 'pid=,ppid=,pgid=,stat=,time=,etime=' + (f',{name}=' if name else '')
            try:
                extra_kw = {k: v for k, v in (('timeout', call_timeout), ('on_proc', on_proc)) if v is not None}
                result, timed = proc_read([*prefix, columns], ['table', 'pid,ppid,pgid,stat'],
                                          env=dict(os.environ, LC_ALL='C'), **extra_kw)
            except (OSError, ValueError, subprocess.TimeoutExpired):
                return None
            if not result.returncode or not timed:
                done_attempts = True
                break
        if done_attempts:
            break
    if result is None or result.returncode:
        return None
    table = {}
    for line in result.stdout.splitlines():
        fields = line.split(None, 6) if timed else line.split()
        if len(fields) < (6 if timed else 4) or not fields[0].isdigit() or not fields[1].isdigit():
            continue
        if timed:
            table[int(fields[0])] = (int(fields[1]), fields[2], fields[3], fields[4], fields[5], fields[6] if len(fields) > 6 else '-')
        else:
            table[int(fields[0])] = (int(fields[1]), fields[2], fields[3], '-', '-', '-')
    children = collections.defaultdict(list)
    for child, row in table.items():
        children[row[0]].append(child)
    members, todo = [], [pid]
    while todo:
        child = todo.pop()
        if child in table and child not in members:
            members.append(child)
            todo.extend(children[child])
    members += sorted(child for child, row in table.items() if row[1] == str(pid) and child not in members)
    return [(child, *table[child][:1], *table[child][2:]) for child in members]


def format_trip_snapshot_text(key, rule, pid, facts, rows):
    lines = [f'key: {key}', f'rule: {rule}', *(f'{name}: {value}' for name, value in facts),
             f'leader_pid: {pid}', 'columns: pid ppid stat cpu elapsed comm']
    if rows is None:
        lines.append('process table unavailable')
    else:
        lines += [' '.join(str(field) for field in row) for row in rows[:SNAPSHOT_ROWS]]
        if len(rows) > SNAPSHOT_ROWS:
            lines.append(f'truncated: {len(rows) - SNAPSHOT_ROWS} more rows')
    return '\n'.join(lines) + '\n'


def persist_trip_snapshot_text(key, pid, text):
    table = ledger_path()
    reason = ('recording refused' if REFUSED else 'recording is off') if table is None else ''
    if table is not None:
        directory = table.parent / 'command-duration-trips'
        name = re.sub(r'[^A-Za-z0-9._-]', '_', key)[:80] + '.' + time.strftime('%Y%m%dT%H%M%S') + f'.{pid}.txt'
        path = directory / name
        try:
            if not may_write(path, data_dir()):
                raise OSError(f'{directory} is inside a git work tree that is not a firstmate checkout data directory')
            directory.mkdir(parents=True, exist_ok=True)
            descriptor = os.open(path, os.O_WRONLY | os.O_CREAT | os.O_EXCL | getattr(os, 'O_NOFOLLOW', 0), 0o600)
            with os.fdopen(descriptor, 'w') as handle:
                handle.write(text)
        except (OSError, ValueError) as error:
            reason = str(error)
        else:
            with contextlib.suppress(OSError):  # retention only; the snapshot is already written
                for old in sorted(directory.glob('*.txt'), key=lambda entry: entry.stat().st_mtime)[:-SNAPSHOT_KEEP]:
                    old.unlink()
            return str(path)
    write_stderr_text(text, _STDERR_WRITE_BUDGET)
    return f'unavailable ({reason}; rows on stderr)'


def write_trip_snapshot(key, rule, pid, facts, ps_timeout=None, on_proc=None):
    """One bounded, read-only process snapshot beside the duration table.

    Returns the path, or a short reason when no file can be written; then the
    rows go to stderr so the evidence still reaches the caller's log.
    """
    snap_kw = {k: v for k, v in (('timeout', ps_timeout), ('on_proc', on_proc)) if v is not None}
    rows = snapshot_rows(pid, **snap_kw)
    text = format_trip_snapshot_text(key, rule, pid, facts, rows)
    return persist_trip_snapshot_text(key, pid, text)


_DEFAULT_WRITE_TRIP_SNAPSHOT = write_trip_snapshot


def capture_pre_signal_rows(pid, budget):
    """Capture live process rows in memory inside budget (no disk I/O before SIGTERM)."""
    if budget is not None and budget <= 0:
        return None, True
    rows_box = []
    error_box = []
    snap_proc_lock = threading.Lock()
    snap_proc = [None]
    snap_aborted = threading.Event()

    def on_snap_proc(proc):
        with snap_proc_lock:
            snap_proc[0] = proc
        if proc is not None and snap_aborted.is_set():
            with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
                os.killpg(proc.pid, signal.SIGKILL)

    def row_worker():
        try:
            rows_box.append(snapshot_rows(pid, timeout=budget, on_proc=on_snap_proc))
        except Exception as exc:
            error_box.append(exc)

    worker = _start_masked_daemon_thread(row_worker)
    worker.join(timeout=budget)
    if worker.is_alive():
        snap_aborted.set()
        with snap_proc_lock:
            proc = snap_proc[0]
        if proc is not None:
            with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
                os.killpg(proc.pid, signal.SIGKILL)
        return None, True
    if error_box:
        raise error_box[0]
    return (rows_box[0] if rows_box else None), False


def persist_captured_snapshot(key, pid, text, budget):
    """Persist formatted snapshot text after SIGTERM inside a bounded daemon thread."""
    if budget is None:
        return persist_trip_snapshot_text(key, pid, text)
    if budget <= 0:
        return 'unavailable (snapshot timed out before stop signal)'
    result_box = []
    error_box = []

    def persist_worker():
        try:
            result_box.append(persist_trip_snapshot_text(key, pid, text))
        except Exception as exc:
            error_box.append(exc)

    p_worker = _start_masked_daemon_thread(persist_worker)
    p_worker.join(timeout=budget)
    if p_worker.is_alive():
        return 'unavailable (snapshot timed out before stop signal)'
    if error_box:
        raise error_box[0]
    return result_box[0] if result_box else 'unavailable (snapshot failed)'


def run_bounded_trip_snapshot(key, rule, pid, facts, budget):
    """Run write_trip_snapshot inside a strict wall-clock budget."""
    if budget is None:
        return write_trip_snapshot(key, rule, pid, facts)
    if budget <= 0:
        return 'unavailable (snapshot timed out before stop signal)'
    result_box = []
    error_box = []
    snap_proc_lock = threading.Lock()
    snap_proc = [None]
    snap_aborted = threading.Event()

    def on_snap_proc(proc):
        with snap_proc_lock:
            snap_proc[0] = proc
        if proc is not None and snap_aborted.is_set():
            with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
                os.killpg(proc.pid, signal.SIGKILL)

    def snap_worker():
        try:
            try:
                val = write_trip_snapshot(key, rule, pid, facts, ps_timeout=budget, on_proc=on_snap_proc)
            except TypeError:
                val = write_trip_snapshot(key, rule, pid, facts, ps_timeout=budget)
            result_box.append(val)
        except Exception as exc:
            error_box.append(exc)

    worker = _start_masked_daemon_thread(snap_worker)
    worker.join(timeout=budget)
    if worker.is_alive():
        snap_aborted.set()
        with snap_proc_lock:
            proc = snap_proc[0]
        if proc is not None:
            with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
                os.killpg(proc.pid, signal.SIGKILL)
        return 'unavailable (snapshot timed out before stop signal)'
    if error_box:
        raise error_box[0]
    return result_box[0] if result_box else 'unavailable (snapshot failed)'


def communicate_progress(child, inactivity, on_proc=None):
    """Wait for a captured source, raising TimeoutExpired only on proven inactivity.

    The caller owns cleanup so its existing descendant/identity discipline is
    retained. TimeoutExpired carries accumulated output on each observation;
    the raised one names the inactivity interval, not the short poll slice,
    because callers publish str(error) as operator evidence. on_proc receives
    each ps child the CPU sample starts, so the caller can end it too.
    """
    observed = {}
    previous_cpu, previous_bytes = -1, -1
    last_progress = time.monotonic()
    warned = False
    while True:
        try:
            return child.communicate(timeout=min(1, inactivity / 4))
        except subprocess.TimeoutExpired as error:
            cpu, runnable = (tree_cpu(child.pid, observed) if on_proc is None
                             else tree_cpu(child.pid, observed, on_proc=on_proc))
            size = len(error.output or b'') + len(error.stderr or b'')
            now = time.monotonic()
            if runnable or (cpu is not None and cpu > previous_cpu) or size > previous_bytes:
                last_progress = now
            previous_bytes = size
            if cpu is None:
                if not warned:
                    warned = True
                    warn_blind_telemetry()
                continue
            previous_cpu = max(previous_cpu, cpu)
            if now - last_progress >= inactivity:
                error.timeout = inactivity
                raise


def descendants_alive(pid, old):
    """Whether a process recorded beside PID, other than PID, still runs."""
    members = [(child, start) for child, start in old if child != pid]
    if not members:
        return False
    table = proc_table(os.getpid())
    if table is None:
        table = ps_table()
    if table is None:
        return True  # An unreadable table is unknown, not a death verdict.
    return any(child in table and table[child][2] == start for child, start in members)


def observer_clock():
    # Records cross interpreter processes. On macOS Python < 3.10 monotonic()
    # has a process-local epoch; CLOCK_UPTIME_RAW shares the kernel's clock and,
    # like monotonic() elsewhere, does not count system sleep as inactivity.
    if sys.platform == 'darwin':
        return 'uptime_raw', time.clock_gettime(time.CLOCK_UPTIME_RAW)
    return 'monotonic', time.monotonic()


def progress_check(path, pid, inactivity, paths, while_alive=False):
    """124 only after repeated valid samples prove no CPU or file progress.

    The saved process start identity fences PID reuse. A first/failed sample,
    corrupt record, missing process, or clock reset never authorizes a signal.
    Callers own their lock and must recheck its identity before acting.
    Persisted times use a cross-process kernel clock that excludes system
    sleep; records from another clock domain start a fresh window.
    PID 0 observes files only. The opt-in while_alive mode returns 3 for a
    proven dead/zombie/reused peer once the descendants recorded with it are
    gone too, independently of the inactivity verdict, and counts only
    watched-file changes as progress.
    """
    observed = {}
    identity = ()
    runnable = False
    previous, old = None, {}
    with contextlib.suppress(OSError, ValueError, KeyError, TypeError):
        candidate = json.loads(path.read_text())
        if (candidate['pid'] == pid and 0 <= candidate['since'] <= candidate['sampled']
                and isinstance(candidate['identity'], list) and isinstance(candidate['files'], list)):
            old = {(child, tuple(start)): value for child, start, value in candidate['cpu']}
            previous = candidate
    gone = False
    if while_alive:
        try:
            os.kill(pid, 0)
        except ProcessLookupError:
            gone = True
        except PermissionError:
            pass  # An unreadable peer is unknown, not dead.
    if while_alive and not gone:
        # kill(0) alone accepts zombies. Prefer the native stat where available;
        # confined Darwin workers use the existing process-info fallback.
        try:
            stat_line = (Path(os.environ.get('FM_PROC_ROOT_OVERRIDE') or '/proc') / str(pid) / 'stat').read_text()
            state = stat_line[stat_line.rindex(')') + 1:].split()[0]
        except (OSError, ValueError, IndexError):
            try:
                result, native = proc_read(['ps', '-o', 'stat=', '-p', str(pid)], ['table', 'pid,stat'])
                state = result.stdout.strip() if native else next(
                    (line.split()[1] for line in result.stdout.splitlines()
                     if len(line.split()) == 2 and line.split()[0] == str(pid)), '')
            except OSError:
                state = ''  # Unavailable state is unknown, not a death verdict.
        gone = state.startswith(('Z', 'X'))
    if pid and not gone:
        cpu, runnable = tree_cpu(pid, observed)
        if cpu is None:
            # A root reaped after the process table was read fails its native
            # CPU read too. Like a root absent from the table, that is no
            # verdict, not blind telemetry.
            table = ps_table()
            if table is None or pid in table:
                warn_blind_telemetry()
            return 0
        if not any(child == pid for child, _ in observed):
            return 0
        identity = next(identity for (child, identity) in observed if child == pid)
        gone = (while_alive and previous is not None and previous['identity'] != list(identity)
                and (pid, tuple(previous['identity'])) in old)  # A reused PID is not the peer's successor.
    if gone:
        if previous is None or not descendants_alive(pid, old):
            return 3
        identity, observed = tuple(previous['identity']), dict(old)
    files = []
    for name in paths:
        try:
            info = os.stat(name)
            files.append([name, info.st_ino, info.st_size, info.st_mtime_ns])
        except FileNotFoundError:
            files.append([name, None])
        except OSError:
            return 0
    clock, now = observer_clock()
    record = dict(pid=pid, identity=list(identity), files=files,
                  cpu=[[child, list(start), value] for (child, start), value in observed.items()],
                  clock=clock, since=now, sampled=now)
    if (previous is not None and previous.get('clock') == clock
            and previous['sampled'] <= now and previous['identity'] == list(identity)):
        advancing = files != previous['files'] or not while_alive and (
            runnable or any(value > old.get(key, -1) for key, value in observed.items()))
        if not advancing:
            record['since'] = previous['since']
    temporary = path.with_name(path.name + '.' + str(os.getpid()))
    try:
        temporary.write_text(json.dumps(record))
        os.replace(temporary, path)
    except OSError:
        return 0  # Unpublishable evidence is not permission to stop work.
    finally:
        with contextlib.suppress(OSError):
            temporary.unlink()
    if now - record['since'] >= inactivity:
        scalar('no_progress', f'pid={pid} no CPU or watched-file progress for {now - record["since"]:.1f}s', sys.stderr)
        return 124
    return 0


@functools.lru_cache(maxsize=1)
def _darwin_waitid_binding():
    try:
        import ctypes

        class _DarwinSiginfo(ctypes.Structure):
            _fields_ = [
                ('si_signo', ctypes.c_int),
                ('si_errno', ctypes.c_int),
                ('si_code', ctypes.c_int),
                ('si_pid', ctypes.c_int),
                ('si_uid', ctypes.c_uint),
                ('si_status', ctypes.c_int),
                ('_pad', ctypes.c_byte * 128),
            ]

        libc = ctypes.CDLL('/usr/lib/libSystem.B.dylib', use_errno=True)
        libc.waitid.argtypes = [ctypes.c_int, ctypes.c_uint, ctypes.POINTER(_DarwinSiginfo), ctypes.c_int]
        libc.waitid.restype = ctypes.c_int
        return ctypes, libc, _DarwinSiginfo
    except (ImportError, OSError, AttributeError):
        return None


def _darwin_libc_waitid_unreaped(pid, nohang=True):
    binding = _darwin_waitid_binding()
    if binding is None:
        return None
    ctypes, libc, siginfo_cls = binding
    opts = 0x04 | 0x20 | (0x01 if nohang else 0)  # WEXITED | WNOWAIT | WNOHANG
    while True:
        info = siginfo_cls()
        rc = libc.waitid(1, int(pid), ctypes.byref(info), opts)  # P_PID = 1
        if rc == 0:
            if info.si_pid == pid and info.si_signo != 0:
                return info.si_code == 1, int(info.si_status)  # CLD_EXITED = 1
            return None
        err = ctypes.get_errno()
        if err == errno.EINTR:
            continue
        if err == errno.ECHILD:
            raise ChildProcessError(err, os.strerror(err))
        raise OSError(err, os.strerror(err))


def _has_unreaped_waitid():
    if hasattr(os, 'waitid') and hasattr(os, 'WNOWAIT'):
        return True
    return sys.platform == 'darwin' and _darwin_waitid_binding() is not None


def _waitid_unreaped_status(pid, nohang=True):
    if hasattr(os, 'waitid') and hasattr(os, 'WNOWAIT'):
        flags = os.WEXITED | os.WNOWAIT | (os.WNOHANG if nohang else 0)
        while True:
            try:
                info = os.waitid(os.P_PID, pid, flags)
                break
            except InterruptedError:
                continue
        if info is None:
            return None
        return info.si_code == os.CLD_EXITED, int(info.si_status)
    if sys.platform == 'darwin':
        return _darwin_libc_waitid_unreaped(pid, nohang=nohang)
    return None


def _waitid_exited_info(pid, nohang=True):
    return _waitid_unreaped_status(pid, nohang=nohang)


def _child_exited_unreaped(child):
    if child.returncode is not None:
        return True
    if _has_unreaped_waitid():
        try:
            return _waitid_unreaped_status(child.pid, nohang=True) is not None
        except (ChildProcessError, OSError):
            return child.poll() is not None
    return child.poll() is not None


def child_exit_code_unreaped(child):
    if child.returncode is not None:
        return 128 - child.returncode if child.returncode < 0 else child.returncode
    if _has_unreaped_waitid():
        try:
            res = _waitid_unreaped_status(child.pid, nohang=False)
        except (ChildProcessError, OSError):
            res = None
        if res is not None:
            exited_normally, status_val = res
            return status_val if exited_normally else 128 + status_val
    rc = child.wait()
    return 128 - rc if rc < 0 else rc


def _darwin_pgid_all_exited(pgid):
    if sys.platform != 'darwin':
        return None
    try:
        import ctypes
        if ctypes.sizeof(ctypes.c_void_p) != 8:
            return None
        libc = ctypes.CDLL(None, use_errno=True)
        mib = (ctypes.c_int * 4)(1, 14, 2, int(pgid))  # CTL_KERN, KERN_PROC, KERN_PROC_PGRP, pgid
        size = ctypes.c_size_t(0)
        if libc.sysctl(mib, 4, None, ctypes.byref(size), None, 0):
            return None
        size.value = size.value * 2 + 648
        buf = ctypes.create_string_buffer(size.value)
        if libc.sysctl(mib, 4, buf, ctypes.byref(size), None, 0):
            return None
        raw = buf.raw[:size.value]
        if len(raw) % 648 != 0:
            return None
        for off in range(0, len(raw), 648):
            cpid = struct.unpack_from('i', raw, off + 40)[0]
            if cpid <= 0:
                continue
            p_flag = struct.unpack_from('i', raw, off + 32)[0]
            p_stat = raw[off + 36]
            if p_stat != 5 and not (p_flag & 0x2000):  # SZOMB=5, P_WEXIT=0x2000
                return False
        return True
    except Exception:
        return None


def signal_group(child, sig):
    # Never reap child here: keeping an exited leader as an unreaped zombie via
    # WNOWAIT until finally:'s child.wait() reserves child.pid against OS PID/PGID reuse.
    # If the leader was already reaped (for example via fallback child.poll() when
    # waitid is unavailable), its numeric PID/PGID is no longer reserved; never signal it.
    if child.returncode is not None:
        return
    try:
        os.killpg(child.pid, sig)
    except ProcessLookupError:
        pass  # The owned group has already gone.
    except PermissionError:
        # Darwin answers a signal to a group whose members are all exiting
        # with EPERM. Accept completion only after the leader has exited AND
        # the kernel inventory proves that every remaining group member is a
        # zombie or is exiting (flag E); neither can run again.
        if not _child_exited_unreaped(child):
            raise
        if getattr(subprocess.run, '__module__', None) == 'subprocess':
            kernel_done = _darwin_pgid_all_exited(child.pid)
            if kernel_done is True:
                return
            if kernel_done is False:
                raise
        inventory, _ = proc_read(['ps', '-axo', 'pgid=,stat='], ['table', 'pgid,stat'])
        if inventory.returncode:
            raise
        for line in inventory.stdout.splitlines():
            fields = line.split()
            if len(fields) != 2:
                raise ValueError('cannot verify completed process group')
            if fields[0] == str(child.pid) and not (fields[1].startswith(('Z', 'X')) or 'E' in fields[1]):
                raise


@contextlib.contextmanager
def calibration_scratch():
    """A task-local calibration file path, never inside a git work tree."""
    for base in dict.fromkeys((tempfile.gettempdir(), '/tmp', '/var/tmp')):
        if os.path.isdir(base) and work_tree_root(Path(os.path.realpath(base))) is None:
            with tempfile.TemporaryDirectory(prefix='fm-duration-', dir=base) as scratch:
                yield Path(scratch) / 'calibration'
            return
    scalar('calibration', 'no scratch directory outside a git work tree; running without a calibration file', sys.stderr)
    yield None


SLOT_PREFIX = 'test.'
SLOT_DEFAULT = 2  # sizing: docs/configuration.md "Test slots per key"
SLOT_MAX = 16
SLOT_FIRST_NOTICE = 2.0
SLOT_NOTICE_EVERY = 60.0
SLOT_START_SLACK = 2  # ps start times have one-second resolution
SLOT_HELD_ENV = 'FM_TEST_SLOT_HELD'
SLOT_PIDS_ENV = 'FM_TEST_SLOT_PIDS'
CYCLE_CONFIRMATIONS = 2  # a record read torn by a concurrent write cannot show the same cycle on two polls in a row
CPU_HELD_ENV = 'FM_CPU_PASS_HELD'
TOKENS_ENV = 'FM_CPU_PASS_TOKENS'


def slot_limit():
    value = os.environ.get('FM_TEST_KEY_SLOTS', '')
    if not value:
        return SLOT_DEFAULT
    if not (value.isascii() and value.isdecimal()) or int(value) > SLOT_MAX:
        raise ValueError(f'FM_TEST_KEY_SLOTS={value!r} must be a whole number from 0 (off) to {SLOT_MAX}')
    return int(value)


def cpu_passes_held():
    """The CPU passes this process inherited (docs/cpu-pass-pool.md rule 6), or None when it holds none.

    0 marks degraded work that holds no pass. A malformed marker is refused by name.
    """
    value = os.environ.get(CPU_HELD_ENV)
    if value is None:
        return None
    if not (value.isascii() and value.isdecimal()):
        raise ValueError(f'{CPU_HELD_ENV}={value!r} must be a nonnegative decimal integer')
    return int(value)


def slot_root():
    explicit = os.environ.get('FM_TEST_SLOT_DIR')
    if explicit:
        return absolute('FM_TEST_SLOT_DIR', explicit)
    if os.environ.get('HOME'):
        return Path(os.environ['HOME']) / '.cache' / 'fm-test-slots'
    raise OSError('HOME and FM_TEST_SLOT_DIR are both unset')


def slot_directory(key):
    """The per-key slot directory; created private and checked owned by the caller."""
    root = slot_root()
    name = re.sub(r'[^A-Za-z0-9._-]', '_', key)[:80] + '-' + hashlib.sha1(key.encode()).hexdigest()[:10]
    directory = root / name
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = directory.lstat()
    if not stat.S_ISDIR(info.st_mode):
        raise OSError(f'{directory} is not a directory')
    if hasattr(os, 'getuid') and info.st_uid != os.getuid():
        raise OSError(f'{directory} is owned by another user')
    return directory


def slot_holders(directory, limit):
    """(index, record text) for each slot whose lock is held, probed without keeping any."""
    held = []
    for index in range(limit):
        path = directory / f'slot-{index}.lock'
        try:
            fd = os.open(path, os.O_RDWR | os.O_CREAT, 0o600)
        except OSError:
            continue
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                try:
                    record = json.loads(path.read_text() or '{}')
                except (OSError, ValueError):
                    record = {}
                held.append((index, describe_holder(record)))
        finally:
            os.close(fd)
    return held


def holder_is_stale(pid, since):
    """True when PID is gone, or started after the epoch SINCE and so cannot be the process that took the slot."""
    try:
        result, _ = proc_read(['ps', '-o', 'lstart=', '-p', str(pid)], ['lstart', str(pid)], env=dict(os.environ, LC_ALL='C'))
    except OSError:
        return False
    if result.returncode != 0 or not result.stdout.strip():
        return True
    try:
        started = time.mktime(time.strptime(' '.join(result.stdout.split()), '%a %b %d %H:%M:%S %Y'))
    except ValueError:
        return False
    return started > since + SLOT_START_SLACK


def describe_holder(record):
    pid, since = record.get('pid'), record.get('since')
    if not isinstance(pid, int) or not isinstance(since, int):
        return 'holder unknown'
    state = 'record does not match a live process (pid gone or reused)' if holder_is_stale(pid, since) else 'alive'
    return f'pid={pid} {state} held {max(0, int(time.time() - since))}s'


def slot_log(log_fd, message):
    try:
        os.write(log_fd, ('fm-duration: ' + message + '\n').encode('utf-8', 'replace'))
    except OSError:
        pass


def acquire_slot(key, log_fd=2, queued=None):
    """An open fd holding one of the key's slots, or None when this key takes none.

    A list passed as QUEUED receives the seconds spent queued behind busy slots, and stays empty when a slot was free at once.
    """
    return admit(key, log_fd, queued).slot


class Admission:
    """What a command holds once it may start: its slot fd, CPU pass fds and the token directory of its pass."""

    def __init__(self, slot=None, passes=None, tokens=''):
        self.slot, self.passes, self.tokens = slot, passes or [], tokens
        self.guard = None
        self.pool = None
        self.pass_wait = 0.0  # seconds spent waiting in the pool or for a lease, which no sample counts
        self.fallback = {}  # environment the command gets when its pass is given up: name -> value, None to unset

    def start_guard(self, log_fd, key):
        """Start the pass guard BEFORE the command exists; returns the descriptors the command must inherit.

        When the guard cannot be started the pass is returned and the command runs without one, said once
        (docs/cpu-pass-pool.md rule 7): a command is never left running under a pass that nothing keeps.
        """
        if not (self.passes and self.pool is not None):
            return ()
        try:
            self.guard = self.pool.start_guard(self.passes, self.tokens)
        except OSError as error:
            slot_log(log_fd, f'running {key} without a CPU pass: cannot start the guard that keeps it: {error}')
            self.give_up_pass()
            return ()
        return self.guard.inherit() if self.guard is not None else ()

    def register_command(self, pid):
        """Register the command's pid in the holder's slot record, for the wait-cycle proof."""
        record_command(self.slot, pid)

    def announce_guard(self):
        """Runs in the command's own process before its exec: the guard learns the command's pid from the command itself."""
        if self.guard is not None:
            self.guard.announce()

    def close_guard_write(self):
        """The command holds the guard's pipe now; the starter drops its copy."""
        if self.guard is not None:
            self.guard.close_write()

    def give_up_pass(self):
        """Return the pass and its tokens and give the command the environment of work that holds none."""
        for fd in self.passes:
            os.close(fd)
        self.passes = []
        if self.pool is not None:
            self.pool.drop_tokens(self.tokens)
        self.tokens = ''
        for name, value in self.fallback.items():
            if value is None:
                os.environ.pop(name, None)
            else:
                os.environ[name] = value

    def release(self):
        if self.pool is not None:
            if self.guard is not None:
                self.pool.stop_guard(self.guard)
                self.guard = None
            if self.tokens:
                self.pool.drop_tokens(self.tokens)
                self.tokens = ''
        for fd in self.passes:
            os.close(fd)
        self.passes = []
        release_slot(self.slot)
        self.slot = None


def admit(key, log_fd=2, queued=None, pass_label=None, passes=1, share=False, kind='gate'):
    """(slot fd, CPU pass fds, token directory) as an Admission for KEY; each is empty when this key takes none.

    With PASS_LABEL a test.* key also takes one pass of the host-wide pool, as one acquisition with the
    slot: the caller waits holding neither. FM_CPU_PASS_HELD is set for the command when a pass was
    taken (1) or the pool cannot be used (0). A command that already runs inside a pass whose holder
    exported tokens (FM_CPU_PASS_TOKENS) instead leases PASSES of those tokens in the same acquisition
    with its slot, and its command gets that many as its own reservation. That includes a key held by an
    ancestor gate: the slot is the ancestor's, but the CPU work is not free, so it still takes its
    tokens (with SHARE, the whole inherited count, for a wrapper that is the same worker as the gate above
    it). A request for more than a positive inherited count is a usage error (ValueError). A list passed as
    QUEUED receives the seconds spent queued behind busy slots, leaving out the time spent waiting in the
    pool or for tokens (the Admission's pass_wait).
    """
    admission = Admission()
    if not key.startswith(SLOT_PREFIX):
        return admission
    if passes < 1:
        raise ValueError(f'--passes must be a positive integer, got {passes} (docs/cpu-pass-pool.md rule 5)')
    limit = slot_limit()
    inherited = cpu_passes_held()
    state = dict(degraded=False, module=None, pass_wait=0.0)

    tokens = os.environ.get(TOKENS_ENV, '')
    held_key = key in os.environ.get(SLOT_HELD_ENV, '').split('\t')
    tool = pass_label is not None and (ROOT / 'bin' / 'fm-cpu-pass.py').is_file()
    if pass_label is not None:
        # The count is a usage error before any work runs, fresh, nested or degraded alike (rule 5), so
        # it does not depend on the pool helper: a missing or unloadable helper still refuses an invalid
        # count, and only then is said once and runs the valid work without a pass.
        if inherited and passes > inherited:
            raise ValueError(f'--passes {passes} must not exceed {CPU_HELD_ENV} ({inherited})')
        pool = load_pool(state, key, log_fd) if tool else None
        size = pool.pool_size() if pool is not None else max(1, os.cpu_count() or 1)
        if passes > size:
            raise ValueError(f'--passes {passes} must not exceed the pool size ({size})')
    wanted = tool and inherited is None
    count = inherited if (share and held_key and inherited) else passes
    leasing = tool and inherited is not None and 0 < count <= inherited and bool(tokens) and os.path.isdir(tokens)

    def take():
        return take_cpu_pass(key, pass_label, log_fd, state, (tokens, inherited, count) if leasing else None, count)

    if limit == 0 or held_key:
        pass
    elif fcntl is None or os.name != 'posix':
        slot_log(log_fd, f'running {key} without a slot: this Python has no POSIX file locks')
    else:
        try:
            admission.slot, admission.passes = queue_for_slot(key, slot_directory(key), limit, log_fd, queued, take if wanted or leasing else None, kind)
        except (OSError, ValueError) as error:
            slot_log(log_fd, f'running {key} without a slot: {error}')
    if (wanted or leasing) and admission.slot is None and not admission.passes:
        admission.passes = take()
    admission.pass_wait = state['pass_wait']
    if wanted or leasing:
        admission.pool = state['module']
        if wanted:
            admission.fallback = {CPU_HELD_ENV: '0', TOKENS_ENV: None}
            os.environ[CPU_HELD_ENV] = str(count) if admission.passes else '0'
        elif admission.passes:
            admission.fallback = {CPU_HELD_ENV: str(inherited), TOKENS_ENV: tokens}
            os.environ[CPU_HELD_ENV] = str(count)
        if admission.passes and admission.pool is not None:
            try:
                admission.tokens = admission.pool.make_tokens()
            except OSError as error:
                slot_log(log_fd, f'running {key} without a CPU pass: cannot create the token directory of its reservation: {error}')
                admission.give_up_pass()
            else:
                os.environ[TOKENS_ENV] = admission.tokens
    return admission


def slot_free(directory, limit):
    """True when some slot of the directory looks free; probed without keeping any."""
    for index in range(limit):
        fd = os.open(directory / f'slot-{index}.lock', os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            return True
        except BlockingIOError:
            continue
        finally:
            os.close(fd)
    return False


def try_slot(directory, limit, kind='gate'):
    """An open fd holding one of the directory's slots, or None when every slot is held; never waits.

    The holder's record names its pid, when it took the slot and KIND (gate or run); the gate adds its command's pid once the command
    exists (record_command), which is the registration a wait-cycle proof reads.
    """
    for index in range(limit):
        fd = os.open(directory / f'slot-{index}.lock', os.O_RDWR | os.O_CREAT, 0o600)
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except OSError as error:
            os.close(fd)
            if not isinstance(error, BlockingIOError):
                raise
            continue
        try:
            os.ftruncate(fd, 0)
            os.pwrite(fd, json.dumps(dict(pid=os.getpid(), since=int(time.time()), kind=kind)).encode(), 0)
        except OSError:
            pass  # The record is for display only; the lock is the slot.
        return fd
    return None


def record_command(fd, pid):
    """Register the pid of the command a slot holder just started, in the holder's own slot record (the record grows, so no truncation)."""
    if fd is None:
        return
    try:
        current = json.loads(os.pread(fd, 4096, 0) or b'{}')
        current['command'] = pid
        os.pwrite(fd, json.dumps(current).encode(), 0)
    except (OSError, ValueError):
        pass  # an unregistered command only means no proof, and no proof means no exception


def slot_record(key, pid):
    """The record of the live holder PID of one of KEY's slots, or None; a record is read only while its lock is held."""
    try:
        directory = slot_directory(key)
    except (OSError, ValueError):
        return None
    for path in directory.glob('slot-*.lock'):
        try:
            fd = os.open(path, os.O_RDWR)
        except OSError:
            continue
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                fcntl.flock(fd, fcntl.LOCK_UN)
                continue  # nobody holds this slot
            except BlockingIOError:
                pass
            try:
                record = json.loads(os.pread(fd, 4096, 0) or b'{}')
            except ValueError:
                continue
            if record.get('pid') == pid:
                return record
        finally:
            os.close(fd)
    return None


def proven_chain(record):
    """True only when every link from the outermost slot holder down to the waiter is a gate that is blocked by construction.

    A gate does nothing but wait for its one command, so it cannot end until that command ends. The proof comes from the
    gates' own registrations: each holder in the waiter's chain is a gate whose slot record names its command pid, and that
    pid is the next holder in the chain (or, for the last one, the waiter itself, the same process when the command exec'd
    into the nested gate). A process of anything else between two gates (a shell, a runner, a pass wrapper) breaks the proof,
    whatever the process table shows of it, because nothing available shows what such a process waits on.
    """
    links = record.get('links') or []
    if not links or [pid for pid, _ in links] != record['chain']:
        return False
    expected = [pid for pid, _ in links[1:]] + [record['pid']]
    for (pid, key), command in zip(links, expected):
        holder = slot_record(key, pid)
        if not holder or holder.get('kind') != 'gate' or holder.get('command') != command:
            return False
    return True


def slot_chain():
    """The pids of the gates above this process that hold slots (FM_TEST_SLOT_PIDS), unknown ones left out."""
    return [int(item) for item in os.environ.get(SLOT_PIDS_ENV, '').split('\t') if item.isdigit()]


def slot_links():
    """[(gate pid, key), ...] of the gates above this process that hold slots, outermost first; empty when the two lists disagree."""
    pids = [int(item) for item in os.environ.get(SLOT_PIDS_ENV, '').split('\t') if item.isdigit()]
    keys = [item for item in os.environ.get(SLOT_HELD_ENV, '').split('\t') if item]
    return [[pid, key] for pid, key in zip(pids, keys)] if len(pids) == len(keys) else []


def register_waiter(key, limit, chain):
    """Publish a locked record of this nested waiter so that a wait cycle through it can be seen; returns (fd, path)."""
    directory = slot_root() / 'waiters'
    directory.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix='.w-', dir=directory)
    fcntl.flock(fd, fcntl.LOCK_EX)
    record = dict(key=key, limit=limit, chain=chain, links=slot_links(), pid=os.getpid(), queued_ns=time.time_ns())
    os.write(fd, json.dumps(record).encode())
    path = directory / f'w-{os.getpid()}-{record["queued_ns"]}.lock'
    os.rename(temporary, path)
    return fd, path, record


def live_waiters():
    """Records of the nested waiters that are still waiting; the record of a dead waiter is removed."""
    found = []
    for path in (slot_root() / 'waiters').glob('w-*.lock'):
        try:
            fd = os.open(path, os.O_RDWR)
        except OSError:
            continue
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                try:
                    found.append(json.loads(os.pread(fd, 65536, 0)))
                except ValueError:
                    pass
                continue
            path.unlink(missing_ok=True)
        finally:
            os.close(fd)
    return found


def key_holders(key, limit):
    """The pids that hold all of the key's slots, or None when a slot is free or a holder is unknown."""
    directory = slot_directory(key)
    pids = set()
    for index in range(limit):
        try:
            fd = os.open(directory / f'slot-{index}.lock', os.O_RDWR)
        except OSError:
            return None
        try:
            try:
                fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return None
            except BlockingIOError:
                pass
            try:
                pid = json.loads(os.pread(fd, 4096, 0) or b'{}').get('pid')
            except ValueError:
                return None
        finally:
            os.close(fd)
        if not isinstance(pid, int):
            return None
        pids.add(pid)
    return pids


def cycle_victim(waiters, me):
    """True when this waiter is in a wait cycle and is the one the cycle admits.

    Callers pass only the waiters whose chains are proven (proven_chain): every gate of such a chain is blocked by construction
    on the next gate or on the waiter itself, so none of them can end while the waiter waits. The cycle is the largest set of
    such waiters in which every holder of each member's key is a gate in some member's chain: start from all of them and drop,
    until nothing changes, every waiter with a holder outside the chains of those left (that holder can still end, so its
    waiter can still start) and every waiter none of whose chain's gates holds a key a waiter left waits for (a tail that
    waits on the cycle without being part of it, whose admission would not break it). That covers several holders per key (FM_TEST_KEY_SLOTS above 1): two keys whose holders all wait
    on each other are one cycle, while one holder of the key running free leaves nobody in it. Of the members, the earliest
    queued is the victim, and only it starts beside the limit; once it has, the rest are no longer a cycle and wait for a
    holder to end. Any other shape is not a proven cycle and its waiter starts only when a holder ends.
    """
    members = list(waiters)
    holders = {}

    def held(record):
        ident = (record['key'], record['limit'])
        if ident not in holders:
            holders[ident] = key_holders(*ident)
        return holders[ident]

    changed = True
    while changed:
        stuck = set()
        needed = set()
        for record in members:
            stuck |= set(record['chain'])
            needed |= held(record) or set()
        # Keep a waiter only while every holder of its key is stuck in the set (it cannot start) AND one of its own
        # chain's gates holds a key some member waits for (it is on the cycle, not a tail that merely waits on it).
        kept = [record for record in members if held(record) and held(record) <= stuck and set(record['chain']) & needed]
        changed = len(kept) != len(members)
        members = kept
    if not any(record['pid'] == me['pid'] and record['queued_ns'] == me['queued_ns'] for record in members):
        return False
    first = min(members, key=lambda record: (record['queued_ns'], record['pid']))
    return first['pid'] == me['pid'] and first['queued_ns'] == me['queued_ns']


def queue_for_slot(key, directory, limit, log_fd, queued=None, take=None, kind='gate'):
    """(slot fd, pass fds) once a slot is free; only a holder that ends admits the waiter, never elapsed time.

    With TAKE, a function returning the fds of one CPU pass, the waiter holds nothing while it waits: it
    takes the pass only when a slot looks free, then tries the slot, and returns the pass when another
    waiter took the slot first. The one other way out is a wait cycle (cycle_victim): the waiter that
    closes it, and only that one, runs beside the limit and says so.
    """
    started = time.monotonic()
    next_notice = started + SLOT_FIRST_NOTICE
    delay = 0.05
    passing = 0.0  # seconds spent waiting in the pool, which are not time queued behind busy slots
    chain = slot_chain()
    registered = None
    cycle_hits = 0
    try:
        while True:
            if take is None or slot_free(directory, limit):
                began = time.monotonic()
                passes = take() if take is not None else []
                passing += time.monotonic() - began
                try:
                    fd = try_slot(directory, limit, kind)
                except BaseException:
                    for pass_fd in passes:
                        os.close(pass_fd)
                    raise
                if fd is not None:
                    held = [item for item in os.environ.get(SLOT_HELD_ENV, '').split('\t') if item]
                    os.environ[SLOT_HELD_ENV] = '\t'.join(held + [key])
                    os.environ[SLOT_PIDS_ENV] = '\t'.join(str(pid) for pid in chain + [os.getpid()])
                    waited = time.monotonic() - started - passing
                    if queued:
                        queued[:] = [waited]
                    if waited >= SLOT_FIRST_NOTICE:
                        slot_log(log_fd, f'got a slot of {key} after {int(waited)}s')
                    return fd, passes
                for pass_fd in passes:
                    os.close(pass_fd)
            now = time.monotonic()
            if queued is not None:
                queued[:] = [now - started - passing]
            if chain:
                if registered is None:
                    registered = register_waiter(key, limit, chain)
                waiting = live_waiters()
                closed = len(waiting) >= 2 and cycle_victim([record for record in waiting if proven_chain(record)], registered[2])
                cycle_hits = cycle_hits + 1 if closed else 0
                if cycle_hits >= CYCLE_CONFIRMATIONS:
                    slot_log(log_fd, f'running {key} beside its limit: every holder of its slots waits on a slot held above this command (a wait cycle), and this is the waiter it admits')
                    return None, []
            if now >= next_notice:
                holders = '; '.join(text for _, text in slot_holders(directory, limit)) or 'holders unknown'
                slot_log(log_fd, f'waiting {int(now - started - passing)}s for a free slot of {key} (limit {limit}, FM_TEST_KEY_SLOTS); holders: {holders}')
                next_notice = now + SLOT_NOTICE_EVERY
            time.sleep(delay)
            delay = min(2.0, delay * 2)
    finally:
        if registered is not None:
            registered[1].unlink(missing_ok=True)
            os.close(registered[0])


def release_slot(fd):
    if fd is not None:
        os.close(fd)


def load_pool(state, key, log_fd):
    """The pool module (bin/fm-cpu-pass.py), loaded once into STATE; None, said once, when it cannot be used."""
    if state['degraded']:
        return None
    if state['module'] is None:
        try:
            spec = importlib.util.spec_from_file_location('fm_cpu_pass', ROOT / 'bin' / 'fm-cpu-pass.py')
            state['module'] = importlib.util.module_from_spec(spec)
            # Load it without leaving a bytecode file in the checkout's bin/ (a stray file there is a source path no test maps).
            previous, sys.dont_write_bytecode = sys.dont_write_bytecode, True
            try:
                spec.loader.exec_module(state['module'])
            finally:
                sys.dont_write_bytecode = previous
        except KeyboardInterrupt:
            raise
        except Exception as error:  # a helper that cannot load
            state['module'] = None
            slot_log(log_fd, f'running {key} without a CPU pass: {error}')
            state['degraded'] = True
            return None
    return state['module']


def take_cpu_pass(key, label, log_fd, state, lease=None, passes=1):
    """The descriptors holding PASSES CPU passes of the host-wide pool, waiting for them holding nothing else; empty when the work runs without one.

    docs/cpu-pass-pool.md rule 7: whatever the pool does, the command runs. An unusable pool, or a pool
    helper that cannot load, says so once (STATE remembers it) and returns no pass. With LEASE, a tuple
    (token directory, passes held, passes wanted), it leases tokens of the reservation it runs inside instead.
    """
    if state['degraded']:
        return []
    began = time.monotonic()
    try:
        pool = load_pool(state, key, log_fd)
        if pool is None:
            return []
        if lease is not None:
            return pool.acquire(lease[0], lease[1], lease[2], label, log_fd)
        directory = pool.pool_dir()
        pool.ensure_pool_dir(directory)
        return pool.acquire(directory, pool.pool_size(), passes, label, log_fd)
    except KeyboardInterrupt:
        raise
    except Exception as error:  # pool unusable: PoolUnavailable, OSError, or a helper that cannot load
        slot_log(log_fd, f'running {key} without {"leasing from its reservation" if lease is not None else "a CPU pass"}: {error}')
        state['degraded'] = True
        return []
    finally:
        state['pass_wait'] += time.monotonic() - began


def gate(key, command, log_fd, wait_file=None, cpu_file=None, pass_label=None, passes=1, pass_wait_file=None):
    """Run COMMAND while holding one of KEY's slots (and one CPU pass with PASS_LABEL); exit with its status.

    With cpu_file, write the command tree's CPU milliseconds there after it
    exits. The sample is the same process-tree accounting the progress runner
    uses, taken once from this wrapper, so it includes descendants that were
    already reaped into this process's waited-child time. A killed or orphaned
    subtree is not counted, because nothing waits for it back up to this
    wrapper, and work COMMAND leaves running past the sample is not counted
    either. It is measurement
    evidence, not a busy-versus-idle verdict: a wrapper waiting on a lock while
    its command waits on I/O occupies no CPU either way. A cpu_file that cannot
    be written never changes COMMAND's exit status.
    """
    kept = ()
    if log_fd > 2:
        try:
            os.fstat(log_fd)
            kept = (log_fd,)
        except OSError:
            log_fd = 2
    queued = []
    try:
        admission = admit(key, log_fd, queued, pass_label, passes)
    except ValueError as error:
        slot_log(log_fd, str(error))
        return 125
    except KeyboardInterrupt:
        return 130
    if wait_file:
        try:
            Path(wait_file).write_text(f'{round(queued[0] * 1000) if queued else 0}\n')
        except OSError as error:
            slot_log(log_fd, f'cannot report the slot wait to {wait_file}: {error}')
    if pass_wait_file:
        try:
            Path(pass_wait_file).write_text(f'{round(admission.pass_wait * 1000)}\n')
        except OSError as error:
            slot_log(log_fd, f'cannot report the pass wait to {pass_wait_file}: {error}')
    posix = os.name == 'posix'
    guarded = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP) if posix else ()
    ignored = {}
    def restore_defaults():
        for sig in guarded:
            signal.signal(sig, signal.SIG_DFL)
    try:
        # A group signal reaches COMMAND directly; this process keeps the slot until it exits.
        for sig in guarded:
            ignored[sig] = signal.signal(sig, signal.SIG_IGN)
        # The guard of the pass exists before the command does; the command inherits only the pipe it reads.
        def start_command():
            admission.announce_guard()
            restore_defaults()
        options = dict(pass_fds=kept + admission.start_guard(log_fd, key), preexec_fn=start_command) if posix else {}
        try:
            child = subprocess.Popen(command, close_fds=True, **options)
        except FileNotFoundError:
            slot_log(log_fd, f'command not found: {command[0]}')
            return 127
        except PermissionError:
            slot_log(log_fd, f'command not executable: {command[0]}')
            return 126
        admission.close_guard_write()
        admission.register_command(child.pid)
        code = child.wait()
        if cpu_file:
            try:
                cpu, _ = tree_cpu(os.getpid(), {})
                Path(cpu_file).write_text(('' if cpu is None else f'{round(cpu * 1000)}') + '\n',
                                          encoding='utf-8')
            except OSError as error:
                slot_log(log_fd, f'cannot report the command CPU to {cpu_file}: {error}')
        return 128 - code if code < 0 else code
    finally:
        for sig, handler in ignored.items():
            signal.signal(sig, handler)
        admission.release()


def run(key, command, calibration_file, *, inactivity=None, admission=None, max_silent=0, cli_exit=False):
    global _STDERR_WRITE_BUDGET, _ACTIVE_STDERR_PUMP
    if os.name != 'posix':
        raise RuntimeError('progress runner requires the Firstmate POSIX shell and POSIX Python process groups')
    import termios
    exit_stderr_flush_budget = PROGRESS_REPORT_AFTER / 240
    saved_stderr_budget = _STDERR_WRITE_BUDGET
    saved_active_stderr_pump = _ACTIVE_STDERR_PUMP
    no_progress = positive_override('FM_DURATION_NO_PROGRESS_SECS', NO_PROGRESS_LIMIT) if inactivity is None else inactivity
    # Operational reads have no cleanup cutoff: this mode owns only a
    # no-output/no-CPU bound, to recover a genuinely stalled command.
    cleanup_limit = positive_override('FM_DURATION_CLEANUP_SECS', CLEANUP_LIMIT) if inactivity is None else math.inf
    pump_limit_bound = max(CLEANUP_LIMIT, cleanup_limit) if math.isfinite(cleanup_limit) else CLEANUP_LIMIT
    relay_lock = threading.Lock()
    stream_errors = []
    relay_drained = set()
    sink_fd_by_id = {}
    pumps_by_fd = {}
    sink_streams_by_fd = collections.defaultdict(list)
    stream_close_lock = threading.Lock()
    closed_child_streams = set()
    wake_r = wake_w = None
    last_output_at = time.monotonic()
    last_progress_paused_until = last_output_at

    def close_child_stream(stream):
        with stream_close_lock:
            if id(stream) not in closed_child_streams:
                closed_child_streams.add(id(stream))
                with contextlib.suppress(OSError):
                    stream.close()

    def notify_wake():
        if wake_w is not None:
            with contextlib.suppress(BlockingIOError, OSError):
                os.write(wake_w, b'\x00')

    def on_pump_activity(finished_at, became_idle=False):
        nonlocal last_output_at, last_progress_paused_until
        if finished_at is not None:
            with relay_lock:
                last_output_at = max(last_output_at, finished_at)
                last_progress_paused_until = max(last_progress_paused_until, finished_at)
        if became_idle:
            notify_wake()

    def on_pump_error(failed_fd, _exc):
        for st in list(sink_streams_by_fd.get(failed_fd, ())):
            close_child_stream(st)
        notify_wake()

    if max_silent > 0:
        try:
            for sink_obj in (sys.stdout.buffer, sys.stderr.buffer):
                try:
                    s_fd = sink_obj.fileno()
                except (AttributeError, ValueError, io.UnsupportedOperation):
                    sink_fd_by_id[id(sink_obj)] = None
                    continue
                try:
                    st_info = os.fstat(s_fd)
                except OSError as exc:
                    if exc.errno == errno.EBADF:
                        sink_fd_by_id[id(sink_obj)] = None
                        continue
                    raise
                sink_is_reg = stat.S_ISREG(st_info.st_mode)
                sink_nonblock = False
                if not sink_is_reg:
                    with contextlib.suppress(OSError):
                        sink_nonblock = not os.get_blocking(s_fd)
                sink_obj.flush()
                sink_fd_by_id[id(sink_obj)] = s_fd
                if s_fd not in pumps_by_fd:
                    pumps_by_fd[s_fd] = start_sink_pump(
                        s_fd, sink_is_reg or sink_nonblock, pump_limit_bound, on_pump_activity, on_pump_error,
                    )
            err_sink_fd = sink_fd_by_id.get(id(sys.stderr.buffer))
            _STDERR_WRITE_BUDGET = exit_stderr_flush_budget
            _ACTIVE_STDERR_PUMP = pumps_by_fd.get(err_sink_fd) if err_sink_fd is not None else None
        except BaseException:
            _STDERR_WRITE_BUDGET = saved_stderr_budget
            _ACTIVE_STDERR_PUMP = saved_active_stderr_pump
            for p in pumps_by_fd.values():
                p.kill()
            pumps_by_fd.clear()
            raise
        if sys.platform == 'darwin':
            with contextlib.suppress(Exception):
                darwin_cpu_reader()

    clean_pump_handoff = False
    pumps_retired = False
    run_completed = False
    child_reaped = False
    group_swept_after_exit = False
    handlers_restored = False
    outcome_resolved = False
    signals_masked_for_exit = False
    expired = False
    killed = False
    child = None
    stream_sinks = ()
    streams = None
    relay_threads = []
    watchdog_thread = None
    sampler_thread = None
    cleanup_probe_thread = None
    done_event = threading.Event()
    sampler_req_event = threading.Event()
    probe_wake_event = threading.Event()
    active_ps_lock = threading.Lock()
    active_ps_proc = [None]
    ps_call_started_at = [0.0]
    ps_last_duration = [0.0]
    ps_aborted = threading.Event()
    interrupted = []
    interrupted_since = []
    stopping_since = []
    stop_state_lock = threading.Lock()
    child_reap_lock = threading.Lock()
    guarded_signals = (signal.SIGINT, signal.SIGTERM, signal.SIGHUP)
    saved_handlers = {}
    orig_sigmask = signal.pthread_sigmask(signal.SIG_BLOCK, ()) if hasattr(signal, 'pthread_sigmask') else None

    def child_running():
        nonlocal child_reaped
        with child_reap_lock:
            if child is None or child_reaped or child.returncode is not None:
                return False
            if not _has_unreaped_waitid():
                if threading.current_thread() is not threading.main_thread():
                    # Never reap child from a background thread: forward() runs on
                    # the main thread without child_reap_lock, so keeping fallback
                    # child.poll() reaps on the main thread (with guarded signals
                    # masked across poll) serializes reaping with forward().
                    return True
                prev_mask = None
                if (
                    saved_handlers
                    and not handlers_restored
                    and not signals_masked_for_exit
                    and hasattr(signal, 'pthread_sigmask')
                ):
                    prev_mask = signal.pthread_sigmask(signal.SIG_BLOCK, guarded_signals)
                try:
                    exited = _child_exited_unreaped(child)
                    if child.returncode is not None:
                        child_reaped = True
                finally:
                    if prev_mask is not None:
                        signal.pthread_sigmask(signal.SIG_SETMASK, prev_mask)
                return not exited
            return not _child_exited_unreaped(child)

    def signal_child_group(sig):
        with child_reap_lock:
            if child is not None and not child_reaped and child.returncode is None:
                signal_group(child, sig)

    def block_guarded_signals_and_drain():
        nonlocal signals_masked_for_exit
        if not saved_handlers or handlers_restored:
            return
        if not signals_masked_for_exit and hasattr(signal, 'pthread_sigmask'):
            signal.pthread_sigmask(signal.SIG_BLOCK, guarded_signals)
            signals_masked_for_exit = True
            time.sleep(0)

    def restore_signal_handlers(force_prev=False):
        nonlocal handlers_restored
        if not handlers_restored:
            use_ign = cli_exit and outcome_resolved and not force_prev
            for sig, prev_handler in saved_handlers.items():
                signal.signal(sig, signal.SIG_IGN if use_ign else prev_handler)
            handlers_restored = True

    def kill_active_ps():
        ps_aborted.set()
        with active_ps_lock:
            proc = active_ps_proc[0]
        if proc is not None:
            with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
                os.killpg(proc.pid, signal.SIGKILL)

    def retire_child(for_bookkeeping=False):
        nonlocal child_reaped, group_swept_after_exit
        with child_reap_lock:
            if child is not None and not child_reaped:
                if child.returncode is None and ((not run_completed and not for_bookkeeping) or not _child_exited_unreaped(child) or ((stopping_since or interrupted_since) and not group_swept_after_exit)):
                    signal_group(child, signal.SIGKILL)
                    group_swept_after_exit = True
                child_reaped = True
                restore_signal_handlers(force_prev=for_bookkeeping)
                child.wait()
            else:
                child_reaped = True
                restore_signal_handlers(force_prev=for_bookkeeping)

    def retire_pumps_and_child(for_bookkeeping=False):
        nonlocal pumps_retired
        global _ACTIVE_STDERR_PUMP
        if not pumps_retired:
            _ACTIVE_STDERR_PUMP = saved_active_stderr_pump
            stall_drain_cap = max(PROGRESS_REPORT_AFTER / 60, exit_stderr_flush_budget)
            cleanup_entered_at = time.monotonic()
            for p in pumps_by_fd.values():
                if clean_pump_handoff and len(interrupted) <= 1:
                    p.close_parent_handles(stall_timeout=stall_drain_cap, drain_started=cleanup_entered_at)
                else:
                    p.kill()
            pumps_retired = True
        retire_child(for_bookkeeping=for_bookkeeping)

    try:
        advisory = 0
        if inactivity is None:
            try:
                advisory = limit(key, 99, 3, 0)
            except (OSError, ValueError) as error:
                scalar('calibration_error', f'{error}; running {key} with no measured advisory', sys.stderr)
        pre_signal_cap = (
            min(PROGRESS_REPORT_AFTER / 40, max(PROGRESS_REPORT_AFTER / 500, min(max_silent, no_progress) / 11))
            if max_silent > 0
            else None
        )
        snapshot_persist_budget = PROGRESS_REPORT_AFTER / 120
        if max_silent > 0:
            wake_r, wake_w = os.pipe()
            os.set_blocking(wake_r, False)
            os.set_blocking(wake_w, False)
            os.set_inheritable(wake_r, False)
            os.set_inheritable(wake_w, False)

        def set_active_ps(proc):
            now_ps = time.monotonic()
            with active_ps_lock:
                if proc is None and ps_call_started_at[0] > 0.0:
                    ps_last_duration[0] = now_ps - ps_call_started_at[0]
                active_ps_proc[0] = proc
                ps_call_started_at[0] = now_ps if proc is not None else 0.0
            if proc is not None and (done_event.is_set() or ps_aborted.is_set()):
                with contextlib.suppress(ProcessLookupError, PermissionError, OSError):
                    os.killpg(proc.pid, signal.SIGKILL)

        def begin_stop():
            if max_silent <= 0:
                if not stopping_since and not interrupted_since and child is not None:
                    stopping_since.append(time.monotonic())
                    signal_child_group(signal.SIGTERM)
                return
            raised_now = False
            with stop_state_lock:
                if not stopping_since and not interrupted_since and child is not None:
                    stopping_since.append(time.monotonic())
                    signal_child_group(signal.SIGTERM)
                    raised_now = True
            if raised_now:
                for p in pumps_by_fd.values():
                    p.raise_cap_for_stopping()

        def forward(sig, _frame):
            if outcome_resolved or child_reaped:
                return
            interrupted.append(sig)
            if child is None:
                notify_wake()
                return
            if len(interrupted) > 1:
                signal_group(child, signal.SIGKILL)
            elif max_silent <= 0:
                if not stopping_since and not interrupted_since and child is not None:
                    stopping_since.append(time.monotonic())
                    signal_group(child, signal.SIGTERM)
            else:
                if not stopping_since and not interrupted_since:
                    interrupted_since.append(time.monotonic())
                    signal_group(child, signal.SIGTERM)
                notify_wake()

        for sig in guarded_signals:
            saved_handlers[sig] = signal.signal(sig, forward)

        def child_preexec():
            for sig in guarded_signals:
                signal.signal(sig, signal.SIG_DFL)
            if admission is not None:
                admission.announce_guard()

        pass_fds = admission.start_guard(2, key) if admission is not None else ()
        started = time.monotonic()
        last_progress_paused_until = started
        load_start = load_now()
        child_env = dict(os.environ, FM_DURATION_MANAGED_KEY=key)
        author_models = merged_author_models_value(environ=child_env)
        if author_models is not None:
            child_env['NM_AUTHOR_MODELS'] = author_models
        owner = os.getppid()
        if calibration_file is not None:
            child_env['FM_DURATION_CALIBRATION_FILE'] = str(calibration_file)
        child = subprocess.Popen(
            command, env=child_env, start_new_session=True,
            stdout=subprocess.PIPE, stderr=subprocess.PIPE,
            pass_fds=pass_fds, preexec_fn=child_preexec,
        )
        with relay_lock:
            last_output_at = time.monotonic()
        stream_sinks = ((child.stdout, sys.stdout.buffer), (child.stderr, sys.stderr.buffer))
        if admission is not None:
            admission.close_guard_write()
        if interrupted:
            if len(interrupted) > 1:
                if not stopping_since and not interrupted_since:
                    interrupted_since.append(time.monotonic())
                signal_child_group(signal.SIGKILL)
            elif not stopping_since and not interrupted_since:
                interrupted_since.append(time.monotonic())
                signal_child_group(signal.SIGTERM)
                for p in pumps_by_fd.values():
                    p.raise_cap_for_stopping()
        if max_silent <= 0:
            streams = selectors.DefaultSelector()
            for stream, sink in stream_sinks:
                streams.register(stream, selectors.EVENT_READ, sink)
        else:
            for child_stream, sink in stream_sinks:
                s_fd = sink_fd_by_id.get(id(sink))
                if s_fd is not None:
                    sink_streams_by_fd[s_fd].append(child_stream)

        output_bytes = 0
        bytes_seen = 0
        last_progress_snap = started
        active_sink_writes = 0
        stopping_pending = False
        stopping_pending_since = 0.0
        stop_rule = None
        stop_facts = None
        stop_reported = False
        sampler_lock = threading.Lock()
        sampler_in_flight = False
        sampler_started_at = 0.0
        sampler_ready = []
        previous_cpu, previous_bytes = -1, -1
        next_cpu_sample = started
        observed_cpu = {}
        cpu_window = collections.deque()  # (time, tree CPU) samples inside the idle-floor window
        window_gain = 0.0
        # A blind sample is neither idle time nor progress (run only, before a stop): the interval it ends does not
        # advance the no-progress clock, and the CPU window restarts after the gap, so CPU gained
        # across the gap is never read as progress either.
        last_sampled = started
        occurrence_id = str(uuid.uuid4())
        last_progress = started
        next_progress_report = started
        slower_reported = False
        blind = warned_blind = False
        cadence = min(1, no_progress / 4)

        def first_sink_error():
            with relay_lock:
                if stream_errors:
                    return stream_errors[0]
            for p in pumps_by_fd.values():
                if p.error is not None:
                    return p.error
            return None

        def current_pumps_busy():
            return sum(1 for p in pumps_by_fd.values() if p.is_relay_busy())

        def current_sink_busy():
            pumps_busy = current_pumps_busy()
            with relay_lock:
                return active_sink_writes + pumps_busy

        def allow_raise_sink_error():
            return not expired and not interrupted

        def write_relay_sink(sink, chunk):
            s_fd = sink_fd_by_id.get(id(sink))
            pump = pumps_by_fd.get(s_fd) if s_fd is not None else None
            if pump is None:
                sink.write(chunk)
                sink.flush()
                return
            pump.enqueue_relay(bytes(chunk), allow_raise_sink_error)

        def relay(stream, sink, size):
            nonlocal output_bytes
            chunk = os.read(stream.fileno(), size)
            if chunk:
                if max_silent > 0:
                    write_relay_sink(sink, chunk)
                else:
                    sink.write(chunk)
                    sink.flush()
                output_bytes += len(chunk)
            return len(chunk)

        def build_trip_facts(now_at, idle, silent, bytes_val, cpu_val, window_gain_val):
            facts = [
                ('elapsed_secs', f'{now_at - started:.1f}'), ('idle_secs', f'{idle:.1f}'),
            ]
            if max_silent > 0:
                facts.append(('silent_secs', f'{silent:.1f}'))
            facts.extend([
                ('output_bytes', bytes_val),
                ('tree_cpu_secs', f'{cpu_val:.2f}'), ('cpu_gain_in_window_secs', f'{window_gain_val:.2f}'),
                ('idle_cpu_floor', f'{IDLE_CPU_FLOOR_SECS}s per {IDLE_CPU_WINDOW_SECS}s'),
                ('telemetry', 'blind' if blind else 'sampled'),
            ])
            if max_silent > 0:
                facts.append(('max_silent_secs', f'{max_silent:g}'))
            return tuple(facts)

        def emit_stop_scalar(rule, idle, silent, snapshot):
            if rule == 'max_silent':
                suffix = f'; snapshot={snapshot}' if inactivity is None else ''
                scalar('max_silent', f'fm-duration: command produced no output for {silent:.0f}s '
                       f'(--max-silent-seconds={max_silent:g}) for {key}; stopping{suffix}', sys.stderr)
            elif inactivity is not None:
                scalar('no_progress', f'{key} made no output or CPU progress for {idle:.0f}s; stopping', sys.stderr)
            else:
                scalar('no_progress', f'{key} made no output and no CPU progress above the idle floor '
                       f'({IDLE_CPU_FLOOR_SECS}s per {IDLE_CPU_WINDOW_SECS}s) for {idle:.0f}s; stopping; snapshot={snapshot}', sys.stderr)

        def emit_stop_diagnostic(rule, now_at, idle, silent, bytes_val, cpu_val, window_gain_val):
            snapshot = ''
            if inactivity is None:
                try:
                    facts = build_trip_facts(now_at, idle, silent, bytes_val, cpu_val, window_gain_val)
                    snapshot = run_bounded_trip_snapshot(key, rule, child.pid, facts, None)
                except Exception as error:
                    snapshot = f'unavailable (snapshot failed: {type(error).__name__})'
            emit_stop_scalar(rule, idle, silent, snapshot)

        def trigger_max_silent_stop(rule, now_at, idle, silent, bytes_val, cpu_val, window_gain_val, row_budget):
            nonlocal stopping_pending, cleanup_probe_thread
            facts = ()
            pre_rows = None
            pre_timed_out = False
            custom_snapshot = None
            snap_err = None
            if inactivity is None:
                facts = build_trip_facts(now_at, idle, silent, bytes_val, cpu_val, window_gain_val)
                try:
                    if write_trip_snapshot is _DEFAULT_WRITE_TRIP_SNAPSHOT:
                        pre_rows, pre_timed_out = capture_pre_signal_rows(child.pid, row_budget)
                    else:
                        custom_snapshot = run_bounded_trip_snapshot(key, rule, child.pid, facts, row_budget)
                except Exception as error:
                    snap_err = error
            start_probe_now = False
            with stop_state_lock:
                if not stopping_since and not interrupted_since:
                    stopping_since.append(time.monotonic())
                    signal_child_group(signal.SIGTERM)
                    start_probe_now = True
                stopping_pending = False
            if start_probe_now:
                for p in pumps_by_fd.values():
                    p.raise_cap_for_stopping()
                if not done_event.is_set():
                    if cleanup_probe_thread is None:
                        cleanup_probe_thread = _start_masked_daemon_thread(cleanup_probe_worker)
                    probe_wake_event.set()
            snapshot = ''
            if inactivity is None:
                if snap_err is not None:
                    snapshot = f'unavailable (snapshot failed: {type(snap_err).__name__})'
                elif custom_snapshot is not None:
                    snapshot = custom_snapshot
                elif pre_timed_out:
                    snapshot = 'unavailable (snapshot timed out before stop signal)'
                else:
                    try:
                        text = format_trip_snapshot_text(key, rule, child.pid, facts, pre_rows)
                        snapshot = persist_captured_snapshot(key, child.pid, text, snapshot_persist_budget)
                    except Exception as error:
                        snapshot = f'unavailable (snapshot failed: {type(error).__name__})'
            emit_stop_scalar(rule, idle, silent, snapshot)

        def report_stop_if_needed():
            nonlocal stop_reported
            if max_silent <= 0:
                return
            with stop_state_lock:
                if stop_reported or stop_rule is None or stop_facts is None:
                    return
                rule = stop_rule
                facts_tuple = stop_facts
                stop_reported = True
            now_at, bytes_val, silent = facts_tuple
            idle = max(0.0, now_at - last_progress)
            trigger_max_silent_stop(rule, now_at, idle, silent, bytes_val, max(0, previous_cpu), window_gain, pre_signal_cap)

        def stream_relay_worker(stream, sink):
            nonlocal bytes_seen, last_output_at, last_progress_paused_until, active_sink_writes
            s_fd = sink_fd_by_id.get(id(sink))
            my_pump = pumps_by_fd.get(s_fd) if s_fd is not None else None
            try:
                stream_fd = stream.fileno()
                while not done_event.is_set():
                    if my_pump is not None and my_pump.error is not None:
                        close_child_stream(stream)
                        return
                    if not poll_fd_readable(stream_fd, PROGRESS_REPORT_AFTER / 1200):
                        continue
                    try:
                        chunk = os.read(stream_fd, 65536)
                    except OSError as exc:
                        if exc.errno in (errno.EINTR, errno.EAGAIN, errno.EWOULDBLOCK):
                            continue
                        raise
                    if not chunk:
                        with relay_lock:
                            relay_drained.add(id(stream))
                        return
                    with relay_lock:
                        bytes_seen += len(chunk)
                        now_out = time.monotonic()
                        last_output_at = max(last_output_at, now_out)
                        last_progress_paused_until = max(last_progress_paused_until, now_out)
                        active_sink_writes += 1
                    sink_err = None
                    try:
                        write_relay_sink(sink, chunk)
                    except (BrokenPipeError, OSError, ValueError) as exc:
                        sink_err = exc
                    finally:
                        finished_at = time.monotonic()
                        with relay_lock:
                            last_output_at = max(last_output_at, finished_at)
                            last_progress_paused_until = max(last_progress_paused_until, finished_at)
                            active_sink_writes -= 1
                    if sink_err is not None or (my_pump is not None and my_pump.error is not None):
                        close_child_stream(stream)
                        return
                if id(stream) not in closed_child_streams and (my_pump is None or my_pump.error is None) and len(interrupted) <= 1 and not killed:
                    try:
                        remaining = struct.unpack('i', fcntl.ioctl(stream_fd, termios.FIONREAD, bytes(4)))[0]
                    except OSError:
                        remaining = 0
                    while remaining > 0 and id(stream) not in closed_child_streams:
                        if my_pump is not None and my_pump.error is not None:
                            return
                        if len(interrupted) > 1 or killed:
                            return
                        try:
                            chunk = os.read(stream_fd, min(remaining, 65536))
                        except OSError as exc:
                            if exc.errno in (errno.EINTR, errno.EAGAIN, errno.EWOULDBLOCK):
                                break
                            raise
                        if not chunk:
                            break
                        remaining -= len(chunk)
                        with relay_lock:
                            bytes_seen += len(chunk)
                        with contextlib.suppress(BrokenPipeError, OSError, ValueError):
                            write_relay_sink(sink, chunk)
                    with relay_lock:
                        relay_drained.add(id(stream))
            except Exception as exc:
                with relay_lock:
                    stream_errors.append(exc)
                close_child_stream(stream)
            finally:
                notify_wake()

        def cpu_sampler_worker():
            nonlocal sampler_in_flight, sampler_started_at
            while not done_event.is_set():
                if not sampler_req_event.wait(cadence):
                    continue
                sampler_req_event.clear()
                if done_event.is_set() or not child_running():
                    with sampler_lock:
                        sampler_in_flight = False
                        sampler_started_at = 0.0
                    break
                with sampler_lock:
                    sampler_started_at = time.monotonic()
                try:
                    sample, runnable = tree_cpu(child.pid, observed_cpu, on_proc=set_active_ps)
                except TypeError:
                    sample, runnable = tree_cpu(child.pid, observed_cpu)
                sampled_at = time.monotonic()
                aborted = ps_aborted.is_set()
                with sampler_lock:
                    sampler_ready.append((sample, runnable, sampled_at, aborted))
                    sampler_in_flight = False
                    sampler_started_at = 0.0
                notify_wake()

        def cleanup_probe_worker():
            nonlocal killed, last_progress_snap
            cleanup_observed = {}
            cleanup_window = collections.deque()
            cleanup_sighted_since = None
            cleanup_prev_cpu = -1.0
            next_kernel_probe = 0.0
            while not done_event.is_set():
                probe_wake_event.wait(cadence)
                probe_wake_event.clear()
                if done_event.is_set() or not child_running():
                    break
                now_p = time.monotonic()
                with stop_state_lock:
                    if killed:
                        break
                    stop_at = stopping_since[0] if stopping_since else (interrupted_since[0] if interrupted_since else None)
                if stop_at is None:
                    continue
                with active_ps_lock:
                    ps_since = ps_call_started_at[0]
                with sampler_lock:
                    samp_since = sampler_started_at
                need_probe = cleanup_sighted_since is None or ((ps_since > 0.0 or samp_since > 0.0) and now_p >= next_kernel_probe)
                if not need_probe or not child_running():
                    continue
                k_sample, k_runnable = kernel_tree_cpu(child.pid, cleanup_observed)
                probe_at = time.monotonic()
                next_kernel_probe = probe_at + cadence
                if done_event.is_set() or not child_running():
                    break
                active_now = is_baseline = False
                if k_sample is None:
                    cleanup_window.clear()
                    cleanup_sighted_since = None
                    cleanup_prev_cpu = -1.0
                else:
                    is_baseline = cleanup_sighted_since is None
                    if is_baseline:
                        cleanup_sighted_since = probe_at
                    cleanup_window.append((probe_at, k_sample))
                    while cleanup_window[0][0] < probe_at - IDLE_CPU_WINDOW_SECS:
                        cleanup_window.popleft()
                    k_gain = k_sample - cleanup_window[0][1]
                    if cleanup_prev_cpu < 0:
                        cleanup_prev_cpu = k_sample
                        k_progress = False
                    else:
                        k_progress = k_sample > cleanup_prev_cpu if inactivity is not None else k_gain > IDLE_CPU_FLOOR_SECS
                    active_now = (not is_baseline and k_runnable) or k_progress
                    if active_now:
                        cleanup_prev_cpu = max(cleanup_prev_cpu, k_sample)
                need_wake_p = False
                with stop_state_lock:
                    if active_now:
                        last_progress_snap = max(last_progress_snap, probe_at)
                    elif not killed and not is_baseline:
                        with active_ps_lock:
                            ps_since = ps_call_started_at[0]
                        with sampler_lock:
                            samp_since = sampler_started_at
                        with relay_lock:
                            out_at = last_output_at
                        if ((ps_since > 0.0 or samp_since > 0.0)
                                and (cleanup_sighted_since is None or probe_at - cleanup_sighted_since >= no_progress)
                                and probe_at - max(stop_at, last_progress_snap, out_at) >= no_progress):
                            killed = True
                            signal_child_group(signal.SIGKILL)
                            kill_active_ps()
                            need_wake_p = True
                if need_wake_p:
                    notify_wake()

        def watchdog_worker():
            nonlocal expired, stop_rule, stop_facts, killed, stopping_pending, stopping_pending_since, cleanup_probe_thread
            watch_interval = min(PROGRESS_REPORT_AFTER / 3000, max_silent / 25)
            fallback_grace = pre_signal_cap + PROGRESS_REPORT_AFTER / 2000
            while not done_event.wait(watch_interval):
                if not child_running():
                    kill_active_ps()
                    notify_wake()
                    break
                now_w = time.monotonic()
                need_wake = False
                start_probe = False
                raised_cap = False
                with stop_state_lock:
                    stop_at = stopping_since[0] if stopping_since else (interrupted_since[0] if interrupted_since else None)
                    pumps_busy = current_pumps_busy()
                    with relay_lock:
                        sink_busy = active_sink_writes + pumps_busy
                        bytes_now = bytes_seen
                        out_at = last_output_at
                    if stop_at is None:
                        silent_hit = sink_busy == 0 and (now_w - out_at) >= max_silent
                        if not stopping_pending and silent_hit:
                            expired = True
                            stop_rule = 'max_silent'
                            stop_facts = (now_w, bytes_now, now_w - out_at)
                            stopping_pending = True
                            stopping_pending_since = now_w
                            need_wake = True
                        elif stopping_pending:
                            pending_elapsed = now_w - stopping_pending_since if stopping_pending_since > 0.0 else fallback_grace
                            preempt_np = (
                                stop_facts is None
                                and sink_busy == 0
                                and (now_w - out_at) >= max_silent + fallback_grace
                                and pending_elapsed >= PROGRESS_REPORT_AFTER / 3000
                            )
                            if pending_elapsed >= fallback_grace or preempt_np:
                                expired = True
                                if stop_rule is None and not stop_reported:
                                    stop_rule = 'max_silent'
                                    stop_facts = (now_w, bytes_now, now_w - out_at)
                                if not stopping_since and not interrupted_since:
                                    stopping_since.append(now_w)
                                    signal_child_group(signal.SIGTERM)
                                    raised_cap = True
                                stopping_pending = False
                                need_wake = True
                                start_probe = True
                    elif not killed:
                        if now_w - stop_at >= cleanup_limit:
                            killed = True
                            signal_child_group(signal.SIGKILL)
                            kill_active_ps()
                            need_wake = True
                        else:
                            start_probe = True
                            if interrupted_since:
                                raised_cap = True
                if raised_cap:
                    for p in pumps_by_fd.values():
                        p.raise_cap_for_stopping()
                if start_probe and not done_event.is_set():
                    if cleanup_probe_thread is None:
                        cleanup_probe_thread = _start_masked_daemon_thread(cleanup_probe_worker)
                    probe_wake_event.set()
                if need_wake:
                    notify_wake()

        if max_silent > 0:
            for p in pumps_by_fd.values():
                p.start_parent_threads()
            relay_threads = [_start_masked_daemon_thread(stream_relay_worker, args=(stream, sink)) for stream, sink in stream_sinks]
            sampler_thread = _start_masked_daemon_thread(cpu_sampler_worker)
            watchdog_thread = _start_masked_daemon_thread(watchdog_worker)
            _start_masked_daemon_thread(_is_system_ps_cached, args=(os.environ.get('PATH'),))

        while child_running():
            if max_silent <= 0:
                if not streams.get_map():
                    poll_end = time.monotonic() + cadence
                    while child_running():
                        rem_c = poll_end - time.monotonic()
                        if rem_c <= 0:
                            break
                        time.sleep(min(rem_c, PROGRESS_REPORT_AFTER / 3000))
                for ready, _ in streams.select(cadence) if streams.get_map() else ():
                    if not relay(ready.fileobj, ready.data, 65536):
                        streams.unregister(ready.fileobj)
            else:
                with sampler_lock:
                    if not sampler_in_flight and not sampler_ready and child_running() and time.monotonic() >= next_cpu_sample:
                        sampler_in_flight = True
                        sampler_req_event.set()
                if poll_fd_readable(wake_r, cadence):
                    while True:
                        try:
                            if not os.read(wake_r, 4096):
                                break
                        except (BlockingIOError, OSError):
                            break
                if interrupted_since:
                    for p in pumps_by_fd.values():
                        p.raise_cap_for_stopping()
                report_stop_if_needed()
                with relay_lock:
                    output_bytes = bytes_seen
                sink_failure = first_sink_error()
                if sink_failure is not None and not expired and not interrupted:
                    raise sink_failure
            elapsed = time.monotonic() - started
            cpu = max(0, previous_cpu)
            runnable = cpu_progress = False
            sample_busy = False
            if max_silent <= 0:
                if child_running() and time.monotonic() >= next_cpu_sample:
                    sample, runnable = tree_cpu(child.pid, observed_cpu)
                    cpu = cpu if sample is None else sample
                    blind = sample is None  # Missing evidence cannot prove a stall.
                    if blind and not warned_blind:
                        warned_blind = True
                        warn_blind_telemetry()
                    sampled_at = time.monotonic()
                    if blind and inactivity is None:
                        if not stopping_since and not interrupted_since:
                            last_progress = min(sampled_at, last_progress + (sampled_at - last_sampled))  # pause the clock
                        cpu_window.clear()
                    last_sampled = sampled_at
                    if sample is not None:
                        cpu_window.append((sampled_at, sample))
                        while cpu_window[0][0] < sampled_at - IDLE_CPU_WINDOW_SECS:
                            cpu_window.popleft()
                        window_gain = sample - cpu_window[0][1]
                        # keep-going keeps any growth as progress; run requires CPU above the idle floor.
                        cpu_progress = sample > previous_cpu if inactivity is not None else window_gain > IDLE_CPU_FLOOR_SECS
                    next_cpu_sample = time.monotonic() + cadence  # Observation, not a deadline.
            else:
                completed_sample = None
                with sampler_lock:
                    if sampler_ready:
                        completed_sample = sampler_ready.pop(0)
                    elif not sampler_in_flight and child_running() and time.monotonic() >= next_cpu_sample:
                        sampler_in_flight = True
                        sampler_req_event.set()
                    sample_busy = sampler_in_flight or bool(sampler_ready)
                if completed_sample is not None:
                    sample, runnable, sampled_at, aborted = completed_sample
                    cpu = cpu if sample is None else sample
                    blind = sample is None
                    if blind and not warned_blind and child_running() and not aborted and not ps_aborted.is_set():
                        warned_blind = True
                        warn_blind_telemetry()
                    if blind and inactivity is None:
                        if not stopping_since and not interrupted_since:
                            last_progress = min(sampled_at, last_progress + (sampled_at - last_sampled))
                        cpu_window.clear()
                    last_sampled = sampled_at
                    if sample is not None:
                        cpu_window.append((sampled_at, sample))
                        while cpu_window[0][0] < sampled_at - IDLE_CPU_WINDOW_SECS:
                            cpu_window.popleft()
                        window_gain = sample - cpu_window[0][1]
                        cpu_progress = sample > previous_cpu if inactivity is not None else window_gain > IDLE_CPU_FLOOR_SECS
                    next_cpu_sample = sampled_at + cadence
            if max_silent > 0:
                report_stop_if_needed()
                pumps_busy_now = current_pumps_busy()
                with relay_lock:
                    sink_busy_now = active_sink_writes + pumps_busy_now
                    output_bytes = bytes_seen
                    paused_until_now = last_progress_paused_until
                sink_failure = first_sink_error()
                if sink_failure is not None and not expired and not interrupted:
                    raise sink_failure
            now = time.monotonic()
            if runnable or cpu_progress or output_bytes > previous_bytes:
                last_progress = now
                if now >= next_progress_report and inactivity is None:
                    scalar('progress', f'{key} elapsed={elapsed:.1f}s output_bytes={output_bytes} tree_cpu={cpu:.2f}s', sys.stderr)
                    next_progress_report = now + PROGRESS_REPORT_AFTER
                previous_cpu, previous_bytes = max(previous_cpu, cpu), output_bytes
            stop_at = stopping_since[0] if stopping_since else (interrupted_since[0] if interrupted_since else None)
            if max_silent > 0 and stop_at is None:
                if sink_busy_now > 0:
                    last_progress = max(last_progress, now)
                elif paused_until_now > last_progress:
                    last_progress = paused_until_now
            if max_silent > 0:
                with stop_state_lock:
                    last_progress = max(last_progress, last_progress_snap)
                    last_progress_snap = last_progress
            if child_running() and stop_at is not None:
                if max_silent <= 0:
                    if not killed and (now - stop_at >= cleanup_limit or now - max(last_progress, stop_at) >= no_progress):
                        killed = True  # once: a repeat on a group that is still exiting is EPERM on Darwin
                        signal_child_group(signal.SIGKILL)  # the cleanup stalled or outlived the cleanup limit
                else:
                    with stop_state_lock:
                        should_kill = not killed and (now - stop_at >= cleanup_limit or (not sample_busy and now - max(last_progress, stop_at) >= no_progress))
                        if should_kill:
                            killed = True
                            signal_child_group(signal.SIGKILL)
                            kill_active_ps()
            elif child_running():
                idle = now - last_progress
                if inactivity is not None and os.getppid() != owner:
                    interrupted.append(signal.SIGTERM)
                    begin_stop()
                elif not sample_busy and idle >= no_progress and not blind:
                    if max_silent <= 0:
                        expired = True
                        rule = 'no_progress'
                        emit_stop_diagnostic(rule, now, idle, 0.0, output_bytes, cpu, window_gain)
                        begin_stop()
                    else:
                        rule = 'no_progress'
                        claimed = False
                        with stop_state_lock:
                            if not stopping_since and not interrupted_since and not stopping_pending:
                                expired = True
                                stop_rule = rule
                                stop_reported = True
                                stopping_pending = True
                                stopping_pending_since = now
                                claimed = True
                        if claimed:
                            pumps_busy_np = current_pumps_busy()
                            with relay_lock:
                                busy_np = active_sink_writes + pumps_busy_np
                                out_at_np = last_output_at
                            rem_silent = math.inf if busy_np > 0 else max(0.0, (max_silent + pre_signal_cap) - (now - out_at_np))
                            np_row_budget = min(pre_signal_cap, max(PROGRESS_REPORT_AFTER / 3000, rem_silent))
                            trigger_max_silent_stop(rule, now, idle, max(0.0, now - out_at_np), output_bytes, cpu, window_gain, np_row_budget)
                elif advisory and elapsed >= advisory and not slower_reported:
                    slower_reported = True
                    scalar('slower_than_usual', f'{key} elapsed={elapsed:.1f}s measured_ceiling={advisory}s; still making progress, so this is reported and not stopped', sys.stderr)
        report_stop_if_needed()
        if stopping_since or interrupted_since:
            signal_child_group(signal.SIGKILL)  # the leader is gone; sweep any remaining group members
            group_swept_after_exit = True
        for p in pumps_by_fd.values():
            p.set_closing()
        done_event.set()
        sampler_req_event.set()
        probe_wake_event.set()
        for worker_thread in (watchdog_thread, sampler_thread, cleanup_probe_thread):
            if worker_thread is not None:
                worker_thread.join(timeout=exit_stderr_flush_budget)
        for rt in relay_threads:
            rt.join()
        if (stopping_since or interrupted_since) and not group_swept_after_exit:
            signal_child_group(signal.SIGKILL)
            group_swept_after_exit = True
        # The leader's exit is the result. Relay the output buffered by then,
        # but do not wait for descendants that outlive the leader and still
        # hold its streams; they are not live work under the progress rule.
        for stream, sink in stream_sinks:
            s_fd = sink_fd_by_id.get(id(sink))
            my_pump = pumps_by_fd.get(s_fd) if s_fd is not None else None
            with relay_lock:
                already_drained = id(stream) in relay_drained
            if already_drained or id(stream) in closed_child_streams or (my_pump is not None and my_pump.error is not None):
                continue
            try:
                remaining = struct.unpack('i', fcntl.ioctl(stream.fileno(), termios.FIONREAD, bytes(4)))[0]
            except OSError:
                remaining = 0
            while remaining > 0:
                try:
                    copied = relay(stream, sink, min(remaining, 65536))
                except (BrokenPipeError, OSError, ValueError) as exc:
                    if max_silent > 0:
                        if my_pump is None:
                            with relay_lock:
                                stream_errors.append(exc)
                        break
                    raise
                if not copied:
                    break
                remaining -= copied
        if max_silent > 0:
            err_sink_fd = sink_fd_by_id.get(id(sys.stderr.buffer))
            pre_rec_budget = None if (expired or interrupted or killed) else (PROGRESS_REPORT_AFTER / 60)
            for s_fd, p in pumps_by_fd.items():
                if s_fd != err_sink_fd:
                    p.finish_input(pre_rec_budget)
                elif pre_rec_budget is not None:
                    p.flush_feeder(pre_rec_budget)
            while not (expired or interrupted or killed) and any(
                p.is_relay_busy() or p.has_queued_feeder_bytes() for p in pumps_by_fd.values()
            ):
                if first_sink_error() is not None:
                    break
                poll_fd_readable(wake_r, PROGRESS_REPORT_AFTER / 3000)
                while True:
                    try:
                        if not os.read(wake_r, 4096):
                            break
                    except (BlockingIOError, OSError):
                        break
            sink_failure = first_sink_error()
            if sink_failure is not None and not expired and not interrupted:
                raise sink_failure
        if (stopping_since or interrupted_since) and not group_swept_after_exit:
            signal_child_group(signal.SIGKILL)
            group_swept_after_exit = True
        base_code = 124 if expired else child_exit_code_unreaped(child)
        code = (128 + interrupted[-1]) if interrupted else base_code
        timed_out = expired and not interrupted

        def resolve_outcome():
            nonlocal outcome_resolved, group_swept_after_exit, code, timed_out
            if not outcome_resolved:
                block_guarded_signals_and_drain()
                if (stopping_since or interrupted_since) and not group_swept_after_exit:
                    signal_child_group(signal.SIGKILL)
                    group_swept_after_exit = True
                code = (128 + interrupted[-1]) if interrupted else base_code
                timed_out = expired and not interrupted
                outcome_resolved = True
            return code, timed_out

        def before_timeout_bookkeeping():
            nonlocal signals_masked_for_exit, clean_pump_handoff, wake_r, wake_w, streams
            if max_silent > 0 and not pumps_retired:
                for p in pumps_by_fd.values():
                    p.finish_input(None)
                clean_pump_handoff = len(interrupted) <= 1
            retire_pumps_and_child(for_bookkeeping=True)
            for fd_box in (wake_r, wake_w):
                if fd_box is not None:
                    with contextlib.suppress(OSError):
                        os.close(fd_box)
            wake_r = wake_w = None
            if streams is not None:
                with contextlib.suppress(OSError):
                    streams.close()
                streams = None
            for idx, (stream, _sink) in enumerate(stream_sinks):
                if not relay_threads or not relay_threads[idx].is_alive():
                    close_child_stream(stream)
            if admission is not None:
                admission.release()
            if signals_masked_for_exit and orig_sigmask is not None:
                signals_masked_for_exit = False
                signal.pthread_sigmask(signal.SIG_SETMASK, orig_sigmask)

        if inactivity is not None:
            for p in pumps_by_fd.values():
                p.finish_input(PROGRESS_REPORT_AFTER / 60)
            code, _ = resolve_outcome()
            clean_pump_handoff = len(interrupted) <= 1
            run_completed = True
            return code  # Read-only operational mode never writes timing/backlog records.
        duration_ms = round((time.monotonic() - started) * 1000)
        calibration = calibration_file is None or not calibration_file.exists() or calibration_file.read_text().strip() == '1'
        try:
            record(
                key, duration_ms, code, occurrence_id, calibration, load_start, timed_out,
                resolve_outcome=resolve_outcome,
                before_timeout_bookkeeping=before_timeout_bookkeeping,
            )
        except (OSError, ValueError, RuntimeError) as error:
            code, timed_out = resolve_outcome()
            scalar('recording_error', str(error), sys.stderr)
            # Absolute paths: the replay must derive this command's repo() from any directory.
            scalar('help', f'cd {shlex.quote(os.getcwd())} && python3 {shlex.quote(str(Path(__file__).resolve()))} record {shlex.quote(key)} {duration_ms} {code} --sample-id {occurrence_id}{"" if calibration else " --uncalibrated"}{"" if load_start is None else f" --load-start {load_start}"}{" --timed-out" if timed_out else ""}; command result preserved', sys.stderr)
        if max_silent > 0 and not pumps_retired:
            post_rec_budget = None if (expired or interrupted or killed) else (PROGRESS_REPORT_AFTER / 60)
            for p in pumps_by_fd.values():
                p.finish_input(post_rec_budget)
            if not (expired or interrupted or killed):
                err_end_at = time.monotonic() + exit_stderr_flush_budget
                while (
                    any(p.has_unflushed_bytes() for p in pumps_by_fd.values())
                    and not interrupted
                    and time.monotonic() < err_end_at
                ):
                    rem_err = err_end_at - time.monotonic()
                    if rem_err <= 0:
                        break
                    poll_fd_readable(wake_r, min(PROGRESS_REPORT_AFTER / 3000, rem_err))
                    while True:
                        try:
                            if not os.read(wake_r, 4096):
                                break
                        except (BlockingIOError, OSError):
                            break
            clean_pump_handoff = len(interrupted) <= 1
        run_completed = True
        return code
    finally:
        if admission is not None:
            with contextlib.suppress(Exception):
                admission.close_guard_write()
        done_event.set()
        sampler_req_event.set()
        probe_wake_event.set()
        for p in pumps_by_fd.values():
            p.set_closing()
        kill_active_ps()
        for worker_thread in (watchdog_thread, sampler_thread, cleanup_probe_thread):
            if worker_thread is not None:
                worker_thread.join(timeout=exit_stderr_flush_budget)
        for rt in relay_threads:
            if rt.is_alive():
                rt.join(timeout=exit_stderr_flush_budget)
        block_guarded_signals_and_drain()
        _STDERR_WRITE_BUDGET = saved_stderr_budget
        retire_pumps_and_child(for_bookkeeping=False)
        for fd in (wake_r, wake_w):
            if fd is not None:
                with contextlib.suppress(OSError):
                    os.close(fd)
        if streams is not None:
            streams.close()
        for idx, (stream, _sink) in enumerate(stream_sinks):
            if not relay_threads or not relay_threads[idx].is_alive():
                close_child_stream(stream)
        if signals_masked_for_exit and orig_sigmask is not None:
            signal.pthread_sigmask(signal.SIG_SETMASK, orig_sigmask)


BOUND = re.compile(r'''(?ix)
    (?:\bfm_(?:run|exec)_timed\s+|\b(?:fm_nm_(?:bounded|run_bounded|run_checked|run)|fm_duration_(?:limit|timed))\s+(?:"(?!\$@)[^"]*"|'[^']*'|[^\s"']+)\s+)["']?(?P<call>\d+(?:\.\d+)?)(?:["']|\b)(?![>\d])
    |\b(?:g?timeout)\s+(?:-\w+\s+\d+\s+)?(?P<external>\d+(?:\.\d+)?)(?:ms|[smhd])?\b
    |--(?:[\w-]*timeout[\w-]*|max-time|connect-timeout|wait|deadline)(?:[=\s]+)(?P<flag>\d+(?:\.\d+)?)(?:ms|[smhd])?\b
    |\b[\w]*(?:TIMEOUT|DEADLINE|SECONDS|_SECS|_MS|_GRACE)[\w]*\s*=\s*["']?(?:\$\{[^}\n]*:-)?["']?(?P<assignment>\d+(?:\.\d+)?)\b
    |\b(?:timeout|deadline)["']?\s*[:=]\s*(?P<keyword>\d+(?:\.\d+)?)\b
    |\bread\s+(?:-[A-Za-z]+\s+)*-t\s+["']?(?P<read>\d+(?:\.\d+)?)\b
    |\balarm\s*\(?\s*(?P<alarm>\d+(?:\.\d+)?)\b
    |\b(?:AbortSignal\.timeout|setTimeout|setInterval)\s*\([^\n]*?\b(?P<timer>\d+(?:\.\d+)?)\s*\)
''')
NOTE = re.compile(r'measured:.*value=([^\s,]+).*date=\d{4}-\d{2}-\d{2}.*host=\S+.*margin=\S+')


def literals(text):
    lines = text.splitlines()
    consumed_through = -1
    for index, line in enumerate(lines):
        if index <= consumed_through or line.lstrip().startswith(('#', '//', '*')):
            continue
        end = index
        while line.rstrip().endswith('\\') and end + 1 < len(lines):
            end += 1
            line = line.rstrip()[:-1] + ' ' + lines[end].lstrip()
        consumed_through = end
        for match in BOUND.finditer(line):
            value = next(v for v in match.groupdict().values() if v is not None)
            if float(value) == 0:
                continue  # zero disables a deadline, not a time limit
            note = NOTE.search('\n'.join(lines[max(0, index - 1):end + 2]))
            annotated = False
            if note and re.sub(r'(?:ms|[smhd])$', '', note.group(1)) == value:
                fields = dict(re.findall(r'(date|margin)=([^\s,]+)', note.group(0)))
                try:
                    datetime.date.fromisoformat(fields['date'])
                    margin = float(fields['margin'].rstrip('x'))
                    annotated = math.isfinite(margin) and margin >= 1
                except (ValueError, KeyError):
                    pass
            yield index + 1, line.strip(), value, annotated


def git(*args):
    return subprocess.run(['git', '-C', str(ROOT), *args], capture_output=True, text=True, check=True).stdout


def sources(base):
    process = None
    if base:
        process = subprocess.Popen(['git', '-C', str(ROOT), 'cat-file', '--batch'], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
    try:
        for path in sorted((ROOT / 'bin').rglob('*')):
            if not path.is_file() or path.suffix not in ('.sh', '.py', '.js', '.ts', '.pl'):
                continue
            relative = str(path.relative_to(ROOT))
            previous = ''
            if process:
                process.stdin.write((base + ':' + relative + '\n').encode())
                process.stdin.flush()
                header = process.stdout.readline().decode().split()
                if len(header) == 3 and header[1] == 'blob':
                    previous = process.stdout.read(int(header[2])).decode()
                    process.stdout.read(1)  # batch frame terminator
                elif not header or header[-1] != 'missing':
                    raise ValueError('cannot read literal baseline for ' + relative)
            yield relative, path.read_text(), previous
    finally:
        if process:
            process.stdin.close()
            process.stdout.close()
            process.wait()


def moved_limits():
    moved = collections.Counter()
    listing = ROOT / 'bin/fm-duration-existing-limits.tsv'
    if listing.exists():
        for line in listing.read_text().splitlines():
            if line.strip() and not line.startswith('#'):
                relative, value, statement = line.split('\t', 2)
                moved[relative, statement, value] += 1
    return moved


def check_literals(base, report):
    if report:
        for relative, current, _ in sources(None):
            for line, statement, value, _ in literals(current):
                print(f'{relative}:{line}\t{value}\t{statement}')
        return 0
    if not base:
        for ref in ('origin/main', 'main'):
            try:
                base = git('merge-base', 'HEAD', ref).strip()
                break
            except subprocess.CalledProcessError:
                continue
    if not base:
        raise ValueError('no comparison base; pass --base REF')
    base = git('rev-parse', '--verify', base + '^{commit}').strip()
    moved = moved_limits()
    failures = []
    for relative, current, original in sources(base):
        previous = collections.Counter((statement, value) for _, statement, value, _ in literals(original))
        previous.update({(statement, value): count for (path, statement, value), count in moved.items() if path == relative})
        for line, statement, value, annotated in literals(current):
            identity = statement, value
            if previous[identity]:
                previous[identity] -= 1
            elif not annotated:
                failures.append(f'{relative}:{line}: new time limit {value}; add adjacent measured: value={value} date=YYYY-MM-DD host=<host> margin=<factor> with empirical evidence, or use fm-duration.py limit')
    for failure in failures:
        scalar('error', failure)
    return int(bool(failures))


def nonnegative(value):
    number = int(value)
    if number < 0:
        raise argparse.ArgumentTypeError('must be nonnegative')
    return number


def nonnegative_float(value):
    number = float(value)
    if not math.isfinite(number) or number < 0:
        raise argparse.ArgumentTypeError('must be finite and nonnegative')
    return number


class Parser(argparse.ArgumentParser):
    def error(self, message):
        scalar('error', message)
        scalar('help', 'python3 bin/fm-duration.py --help')
        self.exit(2)


def main():
    if len(sys.argv) == 2 and sys.argv[1] in ('-v', '-V', '--version'):
        print('1.0.0')
        return 0
    if len(sys.argv) == 1:
        scalar('bin', str(Path(__file__).resolve()))
        scalar('description', 'Measure host command latency and own repeated timeouts')
        with ledger(write=False) as (_, rows):
            counts = collections.Counter(r['key'] for r in sample_rows(rows) if mine(r))
        print(f'durations[{len(counts)}]{{key,samples}}:')
        for key, count in sorted(counts.items()):
            print(f'  {json.dumps(key)},{count}')
        if not counts:
            scalar('durations', '0 recorded command samples on this host')
        scalar('help', 'python3 bin/fm-duration.py run <key> -- <command>; python3 bin/fm-duration.py limit <key>')
        return 0
    parser = Parser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='action', required=True)
    rec = commands.add_parser('record')
    rec.add_argument('key'); rec.add_argument('milliseconds', type=nonnegative); rec.add_argument('exit', type=nonnegative)
    rec.add_argument('--sample-id')
    rec.add_argument('--uncalibrated', action='store_true')
    rec.add_argument('--load-start', type=float)
    rec.add_argument('--timed-out', action='store_true')
    commands.add_parser('record-batch')
    lim = commands.add_parser('limit')
    lim.add_argument('key'); lim.add_argument('--percentile', type=int, choices=(95, 99), default=95)
    lim.add_argument('--margin', type=float, default=3); lim.add_argument('--fallback', type=nonnegative, default=0)
    runner = commands.add_parser('run')
    runner.add_argument('--pipeline-priority', help=argparse.SUPPRESS)
    runner.add_argument('--pipeline-admitted', action='store_true', help=argparse.SUPPRESS)
    runner.add_argument('--max-silent-seconds', type=nonnegative_float, default=None,
                        help='stop with exit 124 after N seconds with zero stdout/stderr bytes (default 0, off)')
    runner.add_argument('key'); runner.add_argument('command', nargs=argparse.REMAINDER)
    progress = commands.add_parser('keep-going')
    progress.add_argument('inactivity', type=float)
    progress.add_argument('command', nargs=argparse.REMAINDER)
    observer = commands.add_parser('progress-check')
    observer.add_argument('record', type=Path)
    observer.add_argument('pid', type=int)
    observer.add_argument('inactivity', type=lambda value: float(
        positive_override('FM_DURATION_NO_PROGRESS_SECS', NO_PROGRESS_LIMIT) if value == 'default' else value))
    observer.add_argument('paths', nargs='*')
    observer.add_argument('--while-alive', action='store_true')
    gater = commands.add_parser('gate')
    gater.add_argument('key'); gater.add_argument('--log-fd', type=nonnegative, default=2); gater.add_argument('--wait-file'); gater.add_argument('--pass-wait-file'); gater.add_argument('--cpu-file'); gater.add_argument('--cpu-pass', metavar='LABEL'); gater.add_argument('--passes', type=int, default=1); gater.add_argument('command', nargs=argparse.REMAINDER)
    timeout = commands.add_parser('timeout')
    timeout.add_argument('key'); timeout.add_argument('milliseconds', type=nonnegative); timeout.add_argument('--event-id')
    commands.add_parser('path')
    check = commands.add_parser('check-literals').add_mutually_exclusive_group()
    check.add_argument('--base'); check.add_argument('--report', action='store_true')
    args = parser.parse_args()
    if args.action == 'record':
        record(args.key, args.milliseconds, args.exit, args.sample_id, not args.uncalibrated, args.load_start, args.timed_out)
    elif args.action == 'record-batch':
        record_batch(sys.stdin)
    elif args.action == 'limit':
        if not math.isfinite(args.margin) or args.margin < 1:
            parser.error('--margin must be finite and >= 1')
        print(limit(args.key, args.percentile, args.margin, args.fallback))
    elif args.action == 'timeout':
        own_timeout(args.key, args.milliseconds, args.event_id)
    elif args.action == 'path':
        path = ledger_path()
        if path is not None:
            note_local(path)
        print(path or 'off')
    elif args.action == 'check-literals':
        return check_literals(args.base, args.report)
    elif args.action in ('keep-going', 'progress-check'):
        if not math.isfinite(args.inactivity) or args.inactivity <= 0:
            parser.error('inactivity must be finite and positive')
        if args.action == 'progress-check':
            if args.pid < 0 or (args.pid == 0 and (args.while_alive or not args.paths)):
                parser.error('progress-check needs a positive PID, or PID 0 with watched files only')
            return progress_check(args.record, args.pid, args.inactivity, args.paths, args.while_alive)
        command = args.command[1:] if args.command[:1] == ['--'] else args.command
        if not command:
            parser.error('keep-going requires -- COMMAND')
        return run('operational-read', command, None, inactivity=args.inactivity, cli_exit=True)
    elif args.action == 'run':
        command = args.command[1:] if args.command[:1] == ['--'] else args.command
        if not command:
            parser.error('run requires -- COMMAND')
        max_silent = positive_float_override('FM_DURATION_MAX_SILENT_SECS', 0) if args.max_silent_seconds is None else args.max_silent_seconds
        author_models = merged_author_models_value()
        if author_models is not None:
            os.environ['NM_AUTHOR_MODELS'] = author_models
        try:
            admission = admit(args.key, 2, None, f'fm-duration run {args.key}', share=True, kind='run')
        except ValueError as error:
            err_line = f'error: {json.dumps(str(error), ensure_ascii=False)}\n'
            if not write_cli_error_bounded(sys.stdout, err_line, PROGRESS_REPORT_AFTER / 240):
                write_cli_error_bounded(sys.stderr, err_line, PROGRESS_REPORT_AFTER / 240)
            return 125
        except KeyboardInterrupt:
            return 130
        try:
            with calibration_scratch() as calibration_file:
                return run(args.key, command, calibration_file, admission=admission, max_silent=max_silent, cli_exit=True)
        except KeyboardInterrupt:
            return 130
        finally:
            admission.release()
    elif args.action == 'gate':
        command = args.command[1:] if args.command[:1] == ['--'] else args.command
        if not command:
            parser.error('gate requires -- COMMAND')
        return gate(args.key, command, args.log_fd, args.wait_file, args.cpu_file, args.cpu_pass or f'fm-duration gate {args.key}', args.passes, args.pass_wait_file)
    return 0


if __name__ == '__main__':
    try:
        rc = main()
    except (OSError, ValueError, RuntimeError, ImportError, subprocess.CalledProcessError) as error:
        err_line = f'error: {json.dumps(str(error), ensure_ascii=False)}\n'
        err_budget = PROGRESS_REPORT_AFTER / 240
        if not write_cli_error_bounded(sys.stdout, err_line, err_budget):
            write_cli_error_bounded(sys.stderr, err_line, err_budget)
        os._exit(1)
    if _BG_WRITER_ABANDONED:
        os._exit(rc or 0)
    sys.exit(rc)
