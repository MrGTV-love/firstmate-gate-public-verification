#!/usr/bin/env bash
# Relay, backpressure, regular-file sink, sink-error, and post-exit signal tests for fm-duration.py --max-silent-seconds.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-duration-max-silent-relay)
export FM_DURATION_TEST_ROOT="$ROOT" FM_DURATION_TEST_TMP="$TMP_ROOT"

"$ROOT/bin/fm-proc-budget.sh" -- python3 - <<'PY'
import contextlib
import fcntl
import json
import os
from pathlib import Path
import select
import shutil
import signal
import socket
import subprocess
import sys
import time

root = Path(os.environ['FM_DURATION_TEST_ROOT'])
tmp = Path(os.environ['FM_DURATION_TEST_TMP'])
helper = root / 'bin/fm-duration.py'
ledger = tmp / 'durations.jsonl'
workrepo = tmp / 'workrepo'
workrepo.mkdir()
subprocess.run(['git', 'init', '-q', str(workrepo)], check=True)
for name in ('data', 'config', 'state'):
    (tmp / name).mkdir()
(tmp / 'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')

env = dict(
    os.environ,
    FM_DURATION_FILE=str(ledger),
    FM_HOME=str(tmp),
    FM_DATA_OVERRIDE=str(tmp / 'data'),
    FM_CONFIG_OVERRIDE=str(tmp / 'config'),
    FM_STATE_OVERRIDE=str(tmp / 'state'),
    FM_CPU_POOL_DIR=str(tmp / 'cpu-pool'),
)
for k in ('FM_CPU_PASS_HELD', 'FM_TEST_SLOT_HELD', 'FM_TEST_SLOT_PIDS', 'FM_CPU_PASS_TOKENS', 'FM_DURATION_MAX_SILENT_SECS'):
    env.pop(k, None)

def rows():
    if not ledger.exists():
        return []
    return [json.loads(line) for line in ledger.read_text().splitlines() if line.strip()]

expected_payload = ('0123456789abcdef' * 10240).encode('ascii')  # 160 KiB (> 64 KiB pipe + 64 KiB buffer)

def make_4k_pair(fill=None):
    r_sock, w_sock = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
    r_sock.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096)
    w_sock.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    if fill is not None:
        w_sock.setblocking(False)
        with contextlib.suppress(BlockingIOError):
            while True:
                w_sock.send(fill * 4096)
        w_sock.setblocking(True)
    return r_sock, w_sock


def drain_sock(sock):
    sock.settimeout(None)
    buf = bytearray()
    while True:
        chunk = sock.recv(65536)
        if not chunk:
            return bytes(buf)
        buf.extend(chunk)

def wait_file(path):
    while not path.exists(): time.sleep(0.03)

def write_mod_wrapper(path, pre_src='', post_src=''):
    path.write_text('import errno, importlib.util, os, pathlib, select, selectors, signal, stat, subprocess, sys, threading, time\n' + pre_src + 'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1]); module = importlib.util.module_from_spec(spec); sys.modules["fm_duration"] = module; spec.loader.exec_module(module)\n' + post_src + 'sys.argv = sys.argv[1:]; sys.exit(module.main())\n')

# 3d (C4 + F1 + F6). Unread full stderr with checkout-local defaults (in isolated temp copy, never touching real data/)
# exits 124 promptly without holding ledger lock AND delivers max_silent diagnostic when reader drains after exit.
fake_repo = tmp / 'fake-repo'
(fake_repo / 'bin').mkdir(parents=True)
shutil.copy2(helper, fake_repo / 'bin/fm-duration.py')
shutil.copy2(root / 'bin/fm-proc-info.py', fake_repo / 'bin/fm-proc-info.py')
subprocess.run(['git', 'init', '-q', str(fake_repo)], check=True)
s1, s2 = make_4k_pair(b'p')
local_env = dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60')
for k in ('FM_DURATION_FILE', 'FM_DURATION_HOME', 'FM_HOME', 'FM_DATA_OVERRIDE'):
    local_env.pop(k, None)
try:
    begun = time.monotonic()
    unread_err_proc = subprocess.Popen(
        [sys.executable, str(fake_repo / 'bin/fm-duration.py'), 'run', '--max-silent-seconds', '1.0', 'bp.stderr.unread', '--',
         sys.executable, '-c', 'import time; time.sleep(30)'],
        env=local_env, cwd=fake_repo, stdout=subprocess.DEVNULL, stderr=s2,
    )
    s2.close()
    unread_code = unread_err_proc.wait()
    unread_elapsed = time.monotonic() - begun
    assert unread_code == 124 and unread_elapsed < 10, (unread_code, unread_elapsed)
    lock_file = fake_repo / 'data/command-durations.jsonl.lock'
    assert lock_file.exists(), 'checkout-local ledger lock should exist in temp fake-repo'
    lock_fd = os.open(lock_file, os.O_RDWR)
    try:
        fcntl.flock(lock_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        fcntl.flock(lock_fd, fcntl.LOCK_UN)
    finally:
        os.close(lock_fd)
    drained = drain_sock(s1)
    assert b'max_silent:' in drained and b'bp.stderr.unread' in drained, drained[-400:]
finally:
    for sock in (s1, s2):
        with contextlib.suppress(OSError):
            sock.close()

# Start a second full-stderr timeout whose reader stays delayed >15s while remaining cases run concurrently,
# plus one whose reader closes immediately without draining (proving detached writer neither abandons at 15s nor leaks).
delayed_s1, delayed_s2 = make_4k_pair(b'q')
delayed_err_proc = subprocess.Popen(
    [sys.executable, str(fake_repo / 'bin/fm-duration.py'), 'run', '--max-silent-seconds', '1.0', 'bp.stderr.delayed15s', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=local_env, cwd=fake_repo, stdout=subprocess.DEVNULL, stderr=delayed_s2,
)
delayed_s2.close()
assert delayed_err_proc.wait() == 124
delayed_exited_at = time.monotonic()

closed_s1, closed_s2 = make_4k_pair(b'z')
try:
    closed_err_proc = subprocess.Popen(
        [sys.executable, str(fake_repo / 'bin/fm-duration.py'), 'run', '--max-silent-seconds', '1.0', 'bp.stderr.readerclosed', '--',
         sys.executable, '-c', 'import time; time.sleep(30)'],
        env=local_env, cwd=fake_repo, stdout=subprocess.DEVNULL, stderr=closed_s2,
    )
    closed_s2.close()
    assert closed_err_proc.wait() == 124
finally:
    closed_s1.close()

# 3a. Temporary downstream backpressure (>150KB, paused 2.2s > max_silent=1.5 and > no_progress=1) completes 0 without truncation.
slow_bp_proc = subprocess.Popen(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'bp.complete', '--',
     sys.executable, '-c', 'import sys; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush()'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
time.sleep(2.2)
got_stdout, got_stderr = slow_bp_proc.communicate()
assert slow_bp_proc.returncode == 0 and 'max_silent' not in got_stderr.decode('utf-8', 'replace'), got_stderr
assert got_stdout == expected_payload, len(got_stdout)

# 3b. Unread downstream pipe below pause threshold (4 KiB) + silent child still fires max_silent.
bp_r, bp_w = os.pipe()
bp_err_r, bp_err_w = os.pipe()
try:
    begun = time.monotonic()
    bp_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'bp.silent', '--',
         sys.executable, '-c', 'import sys, time; sys.stdout.write("x" * 4096); sys.stdout.flush(); time.sleep(30)'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=bp_w, stderr=bp_err_w,
    )
    os.close(bp_w); os.close(bp_err_w)
    bp_code = bp_proc.wait()
    bp_stderr = os.read(bp_err_r, 65536).decode('utf-8', 'replace')
    assert bp_code == 124 and (time.monotonic() - begun) < 6 and 'fm-duration: command produced no output for ' in bp_stderr, bp_stderr
finally:
    for fd in (bp_r, bp_err_r):
        with contextlib.suppress(OSError):
            os.close(fd)

# 3c. Full stderr buffer on timeout still delivers max_silent diagnostic when reader drains after pause.
err_bp_proc = subprocess.Popen(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'bp.stderr', '--',
     sys.executable, '-c', 'import sys, time; sys.stderr.write("e" * 70000); sys.stderr.flush(); time.sleep(30)'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
time.sleep(2.2)
_, err_bp_stderr = err_bp_proc.communicate()
err_bp_text = err_bp_stderr.decode('utf-8', 'replace')
assert err_bp_proc.returncode == 124 and 'fm-duration: command produced no output for ' in err_bp_text, err_bp_text[-500:]

# 3e (C3). Blocked downstream backpressure does NOT pause no_progress cleanup after SIGTERM when child ignores SIGTERM.
c3_r, c3_w = os.pipe()
c3_err_r, c3_err_w = os.pipe()
c3_ready = tmp / 'c3.ready'
try:
    c3_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'bp.cleanup.noprogress', '--',
         sys.executable, '-c',
         f'import pathlib, signal, sys; signal.signal(signal.SIGTERM, signal.SIG_IGN); pathlib.Path({str(c3_ready)!r}).touch(); sys.stdout.write("x" * 200000); sys.stdout.flush()'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='2', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=c3_w, stderr=c3_err_w,
    )
    os.close(c3_w); os.close(c3_err_w)
    wait_file(c3_ready)
    time.sleep(0.3)
    begun = time.monotonic()
    c3_proc.send_signal(signal.SIGTERM)
    assert c3_proc.wait() == 143 and (time.monotonic() - begun) < 6
finally:
    for fd in (c3_r, c3_err_r):
        with contextlib.suppress(OSError):
            os.close(fd)

# 3f (C5). Concurrent --max-silent-seconds runners never mutate shared stdout/stderr O_NONBLOCK flags.
c5_r, c5_w = os.pipe()
try:
    c5_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'c5.blocking', '--',
         sys.executable, '-c', 'import sys, time; [print(f"line-{i}", flush=True) or time.sleep(0.1) for i in range(15)]'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='30'),
        cwd=workrepo, stdout=c5_w, stderr=subprocess.DEVNULL,
    )
    os.close(c5_w)
    while c5_proc.poll() is None:
        assert os.get_blocking(c5_r) is True, 'shared pipe read fd changed to nonblocking'
        time.sleep(0.05)
    assert c5_proc.wait() == 0
finally:
    with contextlib.suppress(OSError):
        os.close(c5_r)

# 3g (C8). After 2.2s downstream backpressure clears, child still gets the full 1.5s silence window before exit.
c8_done = tmp / 'c8-after-bp.done'
c8_proc = subprocess.Popen(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'c8.bp.window', '--',
     sys.executable, '-c', 'import pathlib, sys, time; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush(); time.sleep(0.8); print("after-bp", flush=True); pathlib.Path(sys.argv[1]).touch()', str(c8_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
time.sleep(2.2)
c8_out, c8_err = c8_proc.communicate()
assert c8_proc.returncode == 0 and c8_done.exists() and b'after-bp\n' in c8_out, (c8_proc.returncode, c8_err)

# Pump-only drain (> max_silent) after child already finished writing first burst still grants full fresh silence window.
seq_r, seq_w = make_4k_pair()
seq_ready = tmp / 'seq-bp.ready'
seq_done = tmp / 'seq-bp.done'
try:
    seq_child = (
        'import os, pathlib, time\n'
        'os.write(1, b"Q" * 24576)\n'
        f'pathlib.Path({str(seq_ready)!r}).touch()\n'
        'time.sleep(2.8)\n'
        'os.write(1, b"AFTER_DRAIN_OK\\n")\n'
        f'pathlib.Path({str(seq_done)!r}).touch()\n'
    )
    seq_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'seq.bp.fresh.window', '--',
         sys.executable, '-c', seq_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=seq_w, stderr=subprocess.PIPE,
    )
    seq_w.close()
    wait_file(seq_ready)
    time.sleep(2.0)  # Exceed 1.5s max_silent while bytes sit strictly in SinkPump!
    seq_buf = drain_sock(seq_r)
    _, seq_err = seq_proc.communicate()
    assert seq_proc.returncode == 0 and seq_done.exists(), (seq_proc.returncode, seq_err)
    assert seq_buf == (b'Q' * 24576 + b'AFTER_DRAIN_OK\n'), len(seq_buf)
finally:
    for sock in (seq_r, seq_w):
        with contextlib.suppress(OSError):
            sock.close()

# 3h (F3). Prolonged downstream backpressure (3.5s > no_progress=1 and > max_silent=1.5) pauses BOTH clocks cleanly.
f3_done = tmp / 'f3-bp.done'
f3_proc = subprocess.Popen(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'f3.bp.noprogress', '--',
     sys.executable, '-c', f'import pathlib, sys; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush(); pathlib.Path({str(f3_done)!r}).touch()'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
)
time.sleep(3.5)
f3_out, f3_err = f3_proc.communicate()
assert f3_proc.returncode == 0 and f3_done.exists(), (f3_proc.returncode, f3_err.decode('utf-8', 'replace'))
assert f3_out == expected_payload, len(f3_out)

# 3i (F4). Full small-buffer (4 KiB) stderr sink does NOT block stdout delivery or normal exit.
f4_err_r, f4_err_w = make_4k_pair()
try:
    f4_child = (
        'import os, threading, time; started = threading.Event()\n'
        'def fill():\n'
        '    started.set(); payload, pos = b"E" * 70000, 0\n'
        '    while pos < len(payload): pos += os.write(2, payload[pos:pos + 4096])\n'
        'w = threading.Thread(target=fill); w.start(); started.wait(); time.sleep(0.2); print("READY", flush=True); w.join()\n'
    )
    f4_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'f4.independent.streams', '--', sys.executable, '-c', f4_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=subprocess.PIPE, stderr=f4_err_w,
    )
    f4_err_w.close()
    assert f4_proc.stdout.readline() == b'READY\n'
    f4_err_chunks = drain_sock(f4_err_r)
    assert f4_proc.wait() == 0 and f4_proc.stdout.read() == b''
    f4_proc.stdout.close()
    assert f4_err_chunks.count(b'E') == 70000, len(f4_err_chunks)
finally:
    for sock in (f4_err_r, f4_err_w):
        with contextlib.suppress(OSError):
            sock.close()


def drain_nonblock_pipe(r_fd):
    buf = bytearray()
    while True:
        time.sleep(0.015)
        try:
            chunk = os.read(r_fd, 16384)
        except BlockingIOError:
            continue
        if not chunk:
            return bytes(buf)
        buf.extend(chunk)


# 3j (F5a). Inherited non-blocking stdout sink hitting EAGAIN retries without dropping chunks.
f5_r, f5_w = os.pipe()
try:
    os.set_blocking(f5_w, False)
    f5_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '2.0', 'f5.nonblock.sink', '--',
         sys.executable, '-c', 'import sys; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush()'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=f5_w, stderr=subprocess.PIPE,
    )
    os.close(f5_w)
    chunks = drain_nonblock_pipe(f5_r)
    _, f5_err = f5_proc.communicate()
    assert f5_proc.returncode == 0 and chunks == expected_payload, (f5_proc.returncode, len(chunks), f5_err)
finally:
    for fd in (f5_r, f5_w):
        with contextlib.suppress(OSError):
            os.close(fd)

# 3k (F5b + Finding #3). Early closed downstream stdout (EPIPE) and ENOSPC sink failures exit nonzero and never record exit 0.
epipe_r, epipe_w = os.pipe()
os.close(epipe_r)
begun = time.monotonic()
epipe_proc = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '10', 'f5.epipe', '--', sys.executable, '-c', 'import sys; sys.stdout.write("x" * 200000); sys.stdout.flush()'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=epipe_w, stderr=subprocess.PIPE,
)
os.close(epipe_w)
assert epipe_proc.returncode != 0 and (time.monotonic() - begun) < 5
assert not any(r.get('key') == 'f5.epipe' and r.get('exit') == 0 for r in rows()), rows()

enospc_wrapper = tmp / 'enospc-sink-wrapper.py'
write_mod_wrapper(
    enospc_wrapper,
    pre_src=(
        'orig_write, stdout_fd = os.write, sys.stdout.fileno()\n'
        'def failing_write(fd, data):\n'
        '    if fd == stdout_fd: raise OSError(errno.ENOSPC, "No space left on device")\n'
        '    return orig_write(fd, data)\n'
        'os.write = failing_write\n'
    ),
)
with open(tmp / 'enospc.out', 'wb') as out_fh:
    enospc_res = subprocess.run(
        [sys.executable, str(enospc_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'sink.enospc', '--', sys.executable, '-c', 'print("important-result")'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=out_fh, stderr=subprocess.PIPE,
    )
assert enospc_res.returncode != 0 and not any(r.get('key') == 'sink.enospc' and r.get('exit') == 0 for r in rows()), rows()

# 3l. Regular-file stdout/stderr redirections (> out.log 2> err.log) preserve all output and timeout diagnostics under simulated EPERM.
eperm_sel_wrapper = tmp / 'eperm-sel-wrapper.py'
write_mod_wrapper(
    eperm_sel_wrapper,
    pre_src=(
        'force_all = os.environ.get("FM_TEST_EPERM_ALL_WRITE_POLL") == "1"\n'
        'def check_eperm(fileobj):\n'
        '    fd = fileobj if isinstance(fileobj, int) else fileobj.fileno()\n'
        '    if force_all or stat.S_ISREG(os.fstat(fd).st_mode): raise PermissionError(errno.EPERM, "Operation not permitted")\n'
        'for cls_name in ("DefaultSelector", "SelectSelector", "PollSelector", "EpollSelector", "KqueueSelector"):\n'
        '    cls = getattr(selectors, cls_name, None)\n'
        '    if cls is not None and "register" in cls.__dict__:\n'
        '        orig_reg = cls.register\n'
        '        def make_reg(orig):\n'
        '            return lambda self, fileobj, events, data=None: (check_eperm(fileobj) if events & selectors.EVENT_WRITE else None) or orig(self, fileobj, events, data)\n'
        '        cls.register = make_reg(orig_reg)\n'
        'if hasattr(select, "poll"):\n'
        '    orig_poll = select.poll\n'
        '    class EpermPoll:\n'
        '        def __init__(self): self._inner = orig_poll()\n'
        '        def register(self, fd, eventmask=select.POLLIN | select.POLLPRI | select.POLLOUT):\n'
        '            if eventmask & select.POLLOUT: check_eperm(fd)\n'
        '            return self._inner.register(fd, eventmask)\n'
        '        def poll(self, *args): return self._inner.poll(*args)\n'
        '    select.poll = EpermPoll\n'
    ),
)
reg_out_ok, reg_err_ok = tmp / 'reg-ok.out.log', tmp / 'reg-ok.err.log'
with open(reg_out_ok, 'wb') as out_fh, open(reg_err_ok, 'wb') as err_fh:
    reg_ok = subprocess.run(
        [sys.executable, str(eperm_sel_wrapper), str(helper), 'run', '--max-silent-seconds', '2.0', 'regfile.ok', '--',
         sys.executable, '-c', 'import sys; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush(); sys.stderr.write("reg-stderr-line\\n"); sys.stderr.flush()'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=out_fh, stderr=err_fh,
    )
assert reg_ok.returncode == 0 and reg_out_ok.read_bytes() == expected_payload and 'reg-stderr-line\n' in reg_err_ok.read_text()

reg_out_to, reg_err_to = tmp / 'reg-timeout.out.log', tmp / 'reg-timeout.err.log'
with open(reg_out_to, 'wb') as out_fh, open(reg_err_to, 'wb') as err_fh:
    reg_to = subprocess.run(
        [sys.executable, str(eperm_sel_wrapper), str(helper), 'run', '--max-silent-seconds', '1.0', 'regfile.timeout', '--',
         sys.executable, '-c', 'import sys, time; print("before-silence", flush=True); time.sleep(30)'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=out_fh, stderr=err_fh,
    )
assert reg_to.returncode == 124 and reg_out_to.read_text() == 'before-silence\n' and 'max_silent:' in reg_err_to.read_text()

ep_r, ep_w = os.pipe()
try:
    os.set_blocking(ep_w, False)
    ep_proc = subprocess.Popen(
        [sys.executable, str(eperm_sel_wrapper), str(helper), 'run', '--max-silent-seconds', '2.0', 'eperm.nonblock.sink', '--',
         sys.executable, '-c', 'import sys; sys.stdout.write("0123456789abcdef" * 10240); sys.stdout.flush()'],
        env=dict(env, FM_TEST_EPERM_ALL_WRITE_POLL='1', FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=ep_w, stderr=subprocess.PIPE,
    )
    os.close(ep_w)
    ep_chunks = drain_nonblock_pipe(ep_r)
    _, ep_err = ep_proc.communicate()
    assert ep_proc.returncode == 0 and ep_chunks == expected_payload, (ep_proc.returncode, len(ep_chunks), ep_err)
finally:
    for fd in (ep_r, ep_w):
        with contextlib.suppress(OSError):
            os.close(fd)

# 3m (Finding #4). Blocked relay after leader exit 0 remains responsive to SIGTERM (returns 143 without waiting on reader).
post_r, post_w = make_4k_pair()
post_exited = tmp / 'post-leader.exited'
try:
    post_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'post.exit.term', '--',
         sys.executable, '-c', f'import os, pathlib; os.write(1, b"X" * 32768); pathlib.Path({str(post_exited)!r}).touch()'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=post_w, stderr=subprocess.PIPE,
    )
    post_w.close()
    wait_file(post_exited)
    time.sleep(0.2)
    assert post_proc.poll() is None, 'wrapper should still be blocked on unread downstream socket before SIGTERM'
    begun = time.monotonic()
    post_proc.send_signal(signal.SIGTERM)
    post_code = post_proc.wait()
    post_elapsed = time.monotonic() - begun
    assert post_code == 143 and post_elapsed < 2.0, (post_code, post_elapsed)
finally:
    for sock in (post_r, post_w):
        with contextlib.suppress(OSError):
            sock.close()

# 3n. Failed relay poll setup (EMFILE) propagates non-zero instead of losing output and returning 0.
emfile_wrapper = tmp / 'emfile-poll-wrapper.py'
write_mod_wrapper(
    emfile_wrapper,
    post_src=(
        'orig_poll_readable = module.poll_fd_readable\n'
        'calls = [0]\n'
        'def fail_relay_poll(fd, wait_secs):\n'
        '    calls[0] += 1\n'
        '    if calls[0] == 1:\n'
        '        raise OSError(errno.EMFILE, "Too many open files")\n'
        '    return orig_poll_readable(fd, wait_secs)\n'
        'module.poll_fd_readable = fail_relay_poll\n'
    ),
)
emfile_res = subprocess.run(
    [sys.executable, str(emfile_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'relay.emfile', '--',
     sys.executable, '-c', 'print("must-not-vanish")'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
assert emfile_res.returncode != 0, (emfile_res.returncode, emfile_res.stdout, emfile_res.stderr)
assert not any(r.get('key') == 'relay.emfile' and r.get('exit') == 0 for r in rows()), rows()

# Failed SinkPump handshake & task exhaustion through real __main__ CLI fail closed promptly without thread/FUSE hangs.
site_dir = tmp / 'site-hooks'
site_dir.mkdir()
(site_dir / 'sitecustomize.py').write_text(
    'import contextlib, errno, os, threading, time\n'
    'if os.environ.pop("FM_TEST_SITE_ACTIVE", None) == "1":\n'
    '    root_pid = os.getpid()\n'
    '    if os.environ.get("FM_TEST_FAIL_FIRST_FORK") == "1":\n'
    '        def fail_fork(): raise OSError(errno.EAGAIN, "Resource temporarily unavailable")\n'
    '        os.fork = fail_fork\n'
    '    if os.environ.get("FM_TEST_FAIL_SECOND_FORK") == "1":\n'
    '        orig_fork, p_forks = os.fork, [0]\n'
    '        def fail_second_fork():\n'
    '            if os.getpid() == root_pid: p_forks[0] += 1\n'
    '            elif p_forks[0] == 1: raise OSError(errno.EAGAIN, "Resource temporarily unavailable")\n'
    '            return orig_fork()\n'
    '        os.fork = fail_second_fork\n'
    '    if os.environ.get("FM_TEST_EXHAUST_TASKS") == "1":\n'
    '        def deny_fork(): raise OSError(errno.EAGAIN, "Resource temporarily unavailable")\n'
    '        def deny_thread(_self): raise RuntimeError("can\'t start new thread")\n'
    '        os.fork, threading.Thread.start = deny_fork, deny_thread\n'
    '    if os.environ.get("FM_TEST_DENY_PIPE_EXHAUST") == "1":\n'
    '        def deny_pipe(): raise OSError(errno.EMFILE, "Too many open files")\n'
    '        def deny_th2(_self): raise RuntimeError("can\'t start new thread")\n'
    '        os.pipe, threading.Thread.start = deny_pipe, deny_th2\n'
    '    if os.environ.get("FM_TEST_STALL_STDOUT_WRITE") == "1" or os.environ.get("FM_TEST_SIM_NOWAIT") in ("1", "lock", "cow"):\n'
    '        nw_mode = os.environ.get("FM_TEST_SIM_NOWAIT", "")\n'
    '        if hasattr(os, "pwritev") or nw_mode:\n'
    '            orig_pwritev = getattr(os, "pwritev", None)\n'
    '            if nw_mode: os.RWF_NOWAIT = 8\n'
    '            def stall_pwritev(fd, bufs, off, flags=0):\n'
    '                if fd == 1:\n'
    '                    if nw_mode == "lock": time.sleep(4)\n'
    '                    raise BlockingIOError(errno.EAGAIN, "writeback busy")\n'
    '                return orig_pwritev(fd, bufs, off, flags)\n'
    '            os.pwritev = stall_pwritev\n'
    '        if os.environ.get("FM_TEST_STALL_STDOUT_WRITE") == "1":\n'
    '            orig_write = os.write\n'
    '            def stall_stdout(fd, data):\n'
    '                if fd == 1: time.sleep(4)\n'
    '                return orig_write(fd, data)\n'
    '            os.write = stall_stdout\n'
    '    if os.environ.get("FM_TEST_COMPETE_ERR_STDOUT") == "1":\n'
    '        orig_w2, raced = os.write, [False]\n'
    '        def race_stdout(fd, data):\n'
    '            if fd == 1 and not raced[0]:\n'
    '                raced[0] = True\n'
    '                assert os.get_blocking(1) is True, "shared stdout O_NONBLOCK was mutated"\n'
    '                dup1 = os.dup(1)\n'
    '                os.set_blocking(dup1, False)\n'
    '                with contextlib.suppress(BlockingIOError):\n'
    '                    while True: orig_w2(dup1, b"C" * 4096)\n'
    '                os.set_blocking(dup1, True); os.close(dup1)\n'
    '                assert os.get_blocking(1) is True\n'
    '            return orig_w2(fd, data)\n'
    '        os.write = race_stdout\n'
    '    if os.environ.get("FM_TEST_DELAY_PUMP_READER") in ("1", "stall", "throttle"):\n'
    '        orig_read, delayed_once, r_bytes = os.read, [False], [0]\n'
    '        mode = os.environ["FM_TEST_DELAY_PUMP_READER"]\n'
    '        def slow_pump_read(fd, n):\n'
    '            if os.getpid() != root_pid and threading.current_thread() is not threading.main_thread():\n'
    '                if mode in ("1", "stall") and not delayed_once[0]:\n'
    '                    delayed_once[0] = True\n'
    '                    time.sleep(8.0 if mode == "stall" else 0.45)\n'
    '                elif mode == "throttle":\n'
    '                    chunk = orig_read(fd, n)\n'
    '                    r_bytes[0] += len(chunk)\n'
    '                    if r_bytes[0] >= 16384:\n'
    '                        r_bytes[0] -= 16384; time.sleep(0.15)\n'
    '                    return chunk\n'
    '            return orig_read(fd, n)\n'
    '        os.read = slow_pump_read\n'
)
hook_py_path = f'{site_dir}{os.pathsep}{env["PYTHONPATH"]}' if env.get('PYTHONPATH') else str(site_dir)
with open(tmp / 'cli-ok.out', 'wb') as cli_ok_fh:
    ff_ok = subprocess.run(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'pump.handshake.reg.ok', '--', 'true'],
        env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_FAIL_SECOND_FORK='1'), cwd=workrepo, stdout=cli_ok_fh, stderr=subprocess.PIPE,
    )
assert ff_ok.returncode != 0 and b'error:' in (tmp / 'cli-ok.out').read_bytes(), (ff_ok.returncode, ff_ok.stderr)

for rk, fk_env in (
    ('pump.handshake.reg.stall', dict(FM_TEST_FAIL_SECOND_FORK='1')),
    ('pump.forkfail.osync.stall', dict(FM_TEST_FAIL_FIRST_FORK='1')),
    ('pump.exhaust.buf.stall', dict(FM_TEST_EXHAUST_TASKS='1')),
    ('pump.exhaust.nowait.eagain', dict(FM_TEST_EXHAUST_TASKS='1', FM_TEST_SIM_NOWAIT='1')),
    ('pump.exhaust.nowait.lock', dict(FM_TEST_EXHAUST_TASKS='1', FM_TEST_SIM_NOWAIT='lock')),
    ('pump.pipe.emfile.fork.isolate', dict(FM_TEST_DENY_PIPE_EXHAUST='1')),
):
    with open(tmp / f'{rk}.out', 'wb') as cli_out_fh:
        begun = time.monotonic()
        ff_reg = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', rk, '--', 'true'], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', **fk_env, FM_TEST_STALL_STDOUT_WRITE='1'), cwd=workrepo, stdout=cli_out_fh, stderr=subprocess.PIPE)
        assert ff_reg.returncode != 0 and (time.monotonic() - begun) < 2.0 and b'error:' in ff_reg.stderr, (rk, ff_reg.returncode, ff_reg.stderr)

osync_flag = getattr(os, 'O_SYNC', 0)
osync_stall_fd = os.open(tmp / 'exhaust-osync-stall.out', os.O_WRONLY | os.O_CREAT | os.O_TRUNC | osync_flag, 0o600)
try:
    begun = time.monotonic()
    ex_os_stall = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'pump.exhaust.osync.stall', '--', 'true'], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_EXHAUST_TASKS='1', FM_TEST_STALL_STDOUT_WRITE='1'), cwd=workrepo, stdout=osync_stall_fd, stderr=subprocess.PIPE)
    assert ex_os_stall.returncode == 1 and (time.monotonic() - begun) < 2.0 and b'error:' in ex_os_stall.stderr
finally:
    os.close(osync_stall_fd)

ff_r, ff_w = make_4k_pair(b'f')
fe_r, fe_w = make_4k_pair(b'f')
ex_r, ex_w = make_4k_pair(b'f')
ex2_r, ex2_w = make_4k_pair(b'f')
ex3_r, ex3_w = make_4k_pair(b'f')
ex4_r, ex4_w = make_4k_pair(b'f')
ex5_r, ex5_w = make_4k_pair(b'f')
ce_r, ce_w = make_4k_pair()
al_r, al_w = os.pipe()
try:
    begun = time.monotonic()
    ff_res = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'pump.handshake.fail', '--', sys.executable, '-c', 'import os; os.write(1, b"X" * 32768)'], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_FAIL_SECOND_FORK='1'), cwd=workrepo, stdout=ff_w, stderr=fe_w)
    assert ff_res.returncode != 0 and (time.monotonic() - begun) < 2.5, ff_res.returncode
    begun = time.monotonic()
    ex_pipe = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'pump.exhaust.pipe', '--', 'true'], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_EXHAUST_TASKS='1'), cwd=workrepo, stdout=subprocess.PIPE, stderr=ex_w)
    assert ex_pipe.returncode == 1 and (time.monotonic() - begun) < 2.0 and b'error:' in ex_pipe.stdout and b'Traceback' not in ex_pipe.stdout
    for rk_ok, ok_extra, ok_err_w in (('pump.exhaust.reg', {}, ex4_w), ('pump.exhaust.btrfs.cow.ok', {'FM_TEST_SIM_NOWAIT': 'cow'}, ex5_w)):
        with open(tmp / f'{rk_ok}.out', 'wb') as ex_reg_fh:
            begun = time.monotonic()
            ex_reg = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', rk_ok, '--', 'true'], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_EXHAUST_TASKS='1', **ok_extra), cwd=workrepo, stdout=ex_reg_fh, stderr=ok_err_w)
        assert ex_reg.returncode == 1 and (time.monotonic() - begun) < 2.0 and b'error:' in (tmp / f'{rk_ok}.out').read_bytes()
    osync_ok_path, (ex6_r, ex6_w) = tmp / 'cli-exhaust-osync.out', make_4k_pair(b'f')
    osync_ok_fd = os.open(osync_ok_path, os.O_WRONLY | os.O_CREAT | os.O_TRUNC | osync_flag, 0o600)
    try:
        ex_osync = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'pump.exhaust.osync.ok', '--', 'true'], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_EXHAUST_TASKS='1'), cwd=workrepo, stdout=osync_ok_fd, stderr=ex6_w)
    finally:
        os.close(osync_ok_fd); ex6_r.close(); ex6_w.close()
    assert ex_osync.returncode == 1 and b'error:' in osync_ok_path.read_bytes(), osync_ok_path.read_bytes()
    begun = time.monotonic()
    ex_full = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'pump.exhaust.full', '--', 'true'], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_EXHAUST_TASKS='1'), cwd=workrepo, stdout=ex2_w, stderr=ex3_w)
    assert ex_full.returncode == 1 and (time.monotonic() - begun) < 2.0, ex_full.returncode
    begun = time.monotonic()
    ce_res = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'pump.err.competing', '--', 'true'], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_FAIL_SECOND_FORK='1', FM_TEST_COMPETE_ERR_STDOUT='1'), cwd=workrepo, stdout=ce_w, stderr=subprocess.PIPE)
    assert ce_res.returncode == 1 and (time.monotonic() - begun) < 2.0 and b'error:' in ce_res.stderr and os.get_blocking(ce_w.fileno()) is True
    prev_m = signal.pthread_sigmask(signal.SIG_BLOCK, (signal.SIGALRM,))
    try:
        begun = time.monotonic()
        al_res = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'pump.exhaust.alrm.masked', '--', 'true'], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_EXHAUST_TASKS='1', FM_TEST_COMPETE_ERR_STDOUT='1'), cwd=workrepo, stdout=al_w, stderr=subprocess.PIPE)
    finally:
        signal.pthread_sigmask(signal.SIG_SETMASK, prev_m)
    assert al_res.returncode == 1 and (time.monotonic() - begun) < 2.0 and b'error:' in al_res.stderr, al_res.stderr
    bad_keys = {'pump.handshake.fail', 'pump.handshake.reg.stall', 'pump.forkfail.osync.stall', 'pump.exhaust.buf.stall', 'pump.exhaust.nowait.eagain', 'pump.exhaust.nowait.lock', 'pump.pipe.emfile.fork.isolate', 'pump.exhaust.osync.stall', 'pump.handshake.reg.ok', 'pump.exhaust.pipe', 'pump.exhaust.reg', 'pump.exhaust.btrfs.cow.ok', 'pump.exhaust.osync.ok', 'pump.exhaust.full', 'pump.err.competing', 'pump.exhaust.alrm.masked'}
    assert not any(r.get('key') in bad_keys and r.get('exit') == 0 for r in rows()), rows()
finally:
    for sock in (ff_r, ff_w, fe_r, fe_w, ex_r, ex_w, ex2_r, ex2_w, ex3_r, ex3_w, ex4_r, ex4_w, ex5_r, ex5_w, ce_r, ce_w):
        with contextlib.suppress(OSError):
            sock.close()
    for pfd in (al_r, al_w):
        with contextlib.suppress(OSError):
            os.close(pfd)

pump_die_wrapper = tmp / 'pump-die-wrapper.py'
write_mod_wrapper(
    pump_die_wrapper,
    post_src=(
        'orig_start = module.start_sink_pump\n'
        'killed_one = [False]\n'
        'def kill_first_pump(*args, **kwargs):\n'
        '    pump = orig_start(*args, **kwargs)\n'
        '    if not killed_one[0]:\n'
        '        killed_one[0] = True\n'
        '        os.kill(pump.pid, signal.SIGKILL)\n'
        '    return pump\n'
        'module.start_sink_pump = kill_first_pump\n'
    ),
)
pd_res = subprocess.run(
    [sys.executable, str(pump_die_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'pump.unexpected.exit', '--',
     sys.executable, '-c', 'print("must-not-vanish")'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
assert pd_res.returncode != 0, (pd_res.returncode, pd_res.stdout, pd_res.stderr)
assert not any(r.get('key') == 'pump.unexpected.exit' and r.get('exit') == 0 for r in rows()), rows()

# 3o. Full unread stdout sink never hides stderr EPIPE sink failure after leader exit.
blk_r, blk_w = make_4k_pair()
err_pipe_r, err_pipe_w = os.pipe()
os.close(err_pipe_r)
try:
    begun = time.monotonic()
    cross_res = subprocess.run(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'cross.sink.err', '--',
         sys.executable, '-c', 'import os; os.write(1, b"S" * 32768); os.write(2, b"boom\\n")'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=blk_w, stderr=err_pipe_w,
    )
    assert cross_res.returncode != 0 and (time.monotonic() - begun) < 4.0, cross_res.returncode
    assert not any(r.get('key') == 'cross.sink.err' and r.get('exit') == 0 for r in rows()), rows()
finally:
    for obj in (blk_r, blk_w):
        with contextlib.suppress(OSError):
            obj.close()
    with contextlib.suppress(OSError):
        os.close(err_pipe_w)

# 3p. Backpressured earlier chunk + buffered SIGTERM cleanup marker are BOTH preserved when reader drains >0.8s after exit.
cb_out_r, cb_out_w = make_4k_pair()
cb_err_r, cb_err_w = make_4k_pair()
cb_ready = tmp / 'cleanup-bp.ready'
try:
    bp_cleanup_child = f'import os, pathlib, signal, time\ndef on_term(_s, _f): os.write(1, b"CLEANUP_DONE\\n"); os._exit(0)\nsignal.signal(signal.SIGTERM, on_term); os.write(1, b"E" * 20480); pathlib.Path({str(cb_ready)!r}).touch(); time.sleep(30)\n'
    cb_proc = subprocess.Popen([sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'cleanup.bp.term', '--', sys.executable, '-c', bp_cleanup_child], env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=cb_out_w, stderr=cb_err_w)
    cb_out_w.close(); cb_err_w.close(); wait_file(cb_ready); time.sleep(0.2)
    cb_proc.send_signal(signal.SIGTERM); assert cb_proc.wait() == 143
    time.sleep(0.8)  # Exceed 0.25s post-exit flush deadline before draining!
    cb_drained = drain_sock(cb_out_r)
    assert cb_drained == (b'E' * 20480 + b'CLEANUP_DONE\n'), (len(cb_drained), cb_drained[-64:])
finally:
    for sock in (cb_out_r, cb_out_w, cb_err_r, cb_err_w):
        with contextlib.suppress(OSError):
            sock.close()

to_out_r, to_out_w = make_4k_pair()
to_err_r, to_err_w = make_4k_pair()
try:
    to_cleanup_child = 'import os, signal, time\ndef on_term(_s, _f): os.write(1, b"M" * 20480 + b"CLEANUP_DONE\\n"); os.write(2, b"CLEANUP_ERR_DONE\\n"); os._exit(0)\nsignal.signal(signal.SIGTERM, on_term); time.sleep(30)\n'
    to_proc = subprocess.Popen([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'cleanup.buffered.out', '--', sys.executable, '-c', to_cleanup_child], env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=to_out_w, stderr=to_err_w)
    to_out_w.close(); to_err_w.close(); assert to_proc.wait() == 124
    time.sleep(0.8)  # Exceed 0.25s post-exit flush deadline before draining!
    to_out_bytes, to_err_bytes = drain_sock(to_out_r), drain_sock(to_err_r)
    assert to_out_bytes == (b'M' * 20480 + b'CLEANUP_DONE\n'), (len(to_out_bytes), to_out_bytes[-64:])
    assert b'max_silent:' in to_err_bytes and b'CLEANUP_ERR_DONE\n' in to_err_bytes, to_err_bytes[-200:]
finally:
    for sock in (to_out_r, to_out_w, to_err_r, to_err_w):
        with contextlib.suppress(OSError):
            sock.close()

# 3q. Competing pipe writer filling sink between poll_fd_writable and blocking os.write never loses or replays chunks.
comp_wrapper = tmp / 'competing-writer-wrapper.py'
write_mod_wrapper(
    comp_wrapper,
    post_src=(
        'orig_poll = module.poll_fd_writable\n'
        'out_fd = sys.stdout.fileno()\n'
        'filled = [False]\n'
        'def competing_poll(fd, wait_secs):\n'
        '    res = orig_poll(fd, wait_secs)\n'
        '    if fd == out_fd and res == "ready" and not filled[0]:\n'
        '        filled[0] = True\n'
        '        dup_out = os.dup(fd)\n'
        '        was_blocking = os.get_blocking(dup_out)\n'
        '        os.set_blocking(dup_out, False)\n'
        '        try:\n'
        '            while True:\n'
        '                os.write(dup_out, b"P" * 4096)\n'
        '        except BlockingIOError:\n'
        '            pass\n'
        '        finally:\n'
        '            os.set_blocking(dup_out, was_blocking)\n'
        '            os.close(dup_out)\n'
        '        assert os.get_blocking(fd) is True\n'
        '    return res\n'
        'module.poll_fd_writable = competing_poll\n'
    ),
)
cw_r, cw_w = make_4k_pair()
cw_ready = tmp / 'competing.ready'
try:
    cw_child = (
        'import os, pathlib, signal, time\n'
        'def on_term(_s, _f):\n'
        '    os.write(1, b"CLEANUP_DONE\\n")\n'
        '    os._exit(0)\n'
        'signal.signal(signal.SIGTERM, on_term)\n'
        'os.write(1, b"FIRST_CHUNK_DATA\\n")\n'
        f'pathlib.Path({str(cw_ready)!r}).touch()\n'
        'time.sleep(30)\n'
    )
    cw_proc = subprocess.Popen(
        [sys.executable, str(comp_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'competing.pipe.out', '--',
         sys.executable, '-c', cw_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=cw_w, stderr=subprocess.PIPE,
    )
    cw_w.close()
    wait_file(cw_ready)
    time.sleep(0.2)
    cw_proc.send_signal(signal.SIGTERM)
    assert cw_proc.wait() == 143
    time.sleep(0.5)
    stripped = drain_sock(cw_r).lstrip(b'P')
    assert stripped == b'FIRST_CHUNK_DATA\nCLEANUP_DONE\n', stripped
finally:
    for sock in (cw_r, cw_w):
        with contextlib.suppress(OSError):
            sock.close()

# 3r. Stalled regular-file stdout sink + forwarded SIGTERM + child cleanup output exits promptly without hanging on fallback drain.
stall_reg_out_wrapper = tmp / 'stall-reg-out-wrapper.py'
write_mod_wrapper(
    stall_reg_out_wrapper,
    pre_src=(
        'orig_write = os.write\n'
        'out_fd = sys.stdout.fileno()\n'
        'def slow_out_write(fd, data):\n'
        '    if fd == out_fd:\n'
        '        time.sleep(4)\n'
        '    return orig_write(fd, data)\n'
        'os.write = slow_out_write\n'
    ),
)
stall_out_file = tmp / 'stall-reg.out.log'
sr_ready = tmp / 'stall-reg.ready'
sr_child = (
    'import os, pathlib, signal, time\n'
    'def on_term(_s, _f):\n'
    '    os.write(1, b"CLEANUP_AFTER_TERM\\n")\n'
    '    os._exit(0)\n'
    'signal.signal(signal.SIGTERM, on_term)\n'
    'os.write(1, b"INITIAL_DATA\\n")\n'
    f'pathlib.Path({str(sr_ready)!r}).touch()\n'
    'time.sleep(30)\n'
)
with open(stall_out_file, 'wb') as sr_fh:
    sr_proc = subprocess.Popen(
        [sys.executable, str(stall_reg_out_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'regfile.stalled.out', '--',
         sys.executable, '-c', sr_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=sr_fh, stderr=subprocess.PIPE,
    )
    wait_file(sr_ready)
    time.sleep(0.15)
    begun = time.monotonic()
    sr_proc.send_signal(signal.SIGTERM)
    sr_code = sr_proc.wait()
    assert sr_code == 143 and (time.monotonic() - begun) < 2.5, sr_code

# 3s. Failed stderr sink (EPIPE) after a forwarded SIGTERM never discards buffered or cleanup stdout bytes.
ep_out_r, ep_out_w = make_4k_pair()
ep_err_r, ep_err_w = os.pipe()
ep_sig_ready = tmp / 'stderr-epipe-sig.ready'
try:
    ep_sig_child = (
        'import os, pathlib, signal, time\n'
        'def on_term(_s, _f):\n'
        '    time.sleep(0.08)\n'
        '    os.write(2, b"err-after-term\\n")\n'
        '    os.write(1, b"CLEANUP_DONE\\n")\n'
        '    os._exit(0)\n'
        'signal.signal(signal.SIGTERM, on_term)\n'
        'os.write(1, b"K" * 20480)\n'
        f'pathlib.Path({str(ep_sig_ready)!r}).touch()\n'
        'time.sleep(30)\n'
    )
    ep_sig_proc = subprocess.Popen(
        [sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'stderr.epipe.stdout.preserved', '--',
         sys.executable, '-c', ep_sig_child],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, stdout=ep_out_w, stderr=ep_err_w,
    )
    ep_out_w.close()
    os.close(ep_err_w)
    ep_err_w = -1
    wait_file(ep_sig_ready)
    time.sleep(0.2)
    ep_sig_proc.send_signal(signal.SIGTERM)
    os.close(ep_err_r)
    ep_err_r = -1
    assert ep_sig_proc.wait() == 143
    time.sleep(0.5)
    ep_out_bytes = drain_sock(ep_out_r)
    assert ep_out_bytes == (b'K' * 20480 + b'CLEANUP_DONE\n'), (len(ep_out_bytes), ep_out_bytes[-64:])
finally:
    for sock in (ep_out_r, ep_out_w):
        with contextlib.suppress(OSError):
            sock.close()
    for fd_val in (ep_err_r, ep_err_w):
        if fd_val >= 0:
            with contextlib.suppress(OSError):
                os.close(fd_val)

# 3t. Delayed/throttled pump_reader & delayed parent _stat_worker preserve 160 KiB cleanup; wedged or post-EOF SIGSTOPped pump is killed for pipe EOF.
dr_child = (
    'import os, pathlib, signal, time\n'
    'def on_term(_s, _f): os.write(1, ("0123456789abcdef" * 10240).encode("ascii")); os._exit(0)\n'
    'signal.signal(signal.SIGTERM, on_term); pathlib.Path(os.environ["FM_DR_READY"]).touch(); time.sleep(30)\n'
)
stat_delay_wrap = tmp / 'stat-delay-wrap.py'
write_mod_wrapper(stat_delay_wrap, pre_src='root_pid, orig_r, slept = os.getpid(), os.read, [False]\ndef slow_r(fd, n):\n    b = orig_r(fd, n)\n    if n == 5 and b and os.getpid() == root_pid and threading.current_thread() is not threading.main_thread() and not slept[0]: slept[0] = True; time.sleep(1.6)\n    return b\nos.read = slow_r\n')
for mode_k, mode_v, cmd_prefix in (('pump.delayed.reader', '1', [str(helper)]), ('pump.throttled.reader', 'throttle', [str(helper)]), ('pump.delayed.stat.worker', 'throttle', [str(stat_delay_wrap), str(helper)])):
    m_ready, m_out = tmp / f'{mode_k}.ready', tmp / f'{mode_k}.out'
    with open(m_out, 'wb') as m_fh:
        m_proc = subprocess.Popen([sys.executable, *cmd_prefix, 'run', '--max-silent-seconds', '5.0', mode_k, '--', sys.executable, '-c', dr_child], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_DELAY_PUMP_READER=mode_v, FM_DR_READY=str(m_ready), FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=m_fh, stderr=subprocess.PIPE)
        wait_file(m_ready); m_proc.send_signal(signal.SIGTERM); assert m_proc.wait() == 143
    time.sleep(0.35)
    assert m_out.read_bytes() == expected_payload, (mode_k, len(m_out.read_bytes()))

st_ready, st_pipe_r, st_pipe_w = tmp / 'stalled-reader.ready', *make_4k_pair()
try:
    st_proc = subprocess.Popen([sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'pump.stalled.reader', '--', sys.executable, '-c', dr_child], env=dict(env, PYTHONPATH=hook_py_path, FM_TEST_SITE_ACTIVE='1', FM_TEST_DELAY_PUMP_READER='stall', FM_DR_READY=str(st_ready), FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=st_pipe_w, stderr=subprocess.PIPE)
    st_pipe_w.close(); wait_file(st_ready); begun = time.monotonic(); st_proc.send_signal(signal.SIGTERM)
    assert st_proc.wait() == 143 and (time.monotonic() - begun) < 3.0
    eof_begun = time.monotonic(); _ = drain_sock(st_pipe_r); assert (time.monotonic() - eof_begun) < 1.0  # fixed-wait: negative-assertion - no descendant may keep the pipe open past the wrapper's exit
finally:
    for s in (st_pipe_r, st_pipe_w):
        with contextlib.suppress(OSError):
            s.close()

se_ready, se_pid_f, se_wrap = tmp / 'se.ready', tmp / 'se.pid', tmp / 'se-wrap.py'
write_mod_wrapper(se_wrap, post_src=f'orig_ds2, seen_r0, stopped_r1 = module.SinkPump._drain_stat_nonblocking, [False], [False]\ndef ds_hook(self):\n    if self.sink_fd == 1 and self.data_w is None and seen_r0[0] and not self.post_close_eof_ack and not stopped_r1[0] and self.stat_r is not None:\n        stopped_r1[0] = True; pathlib.Path({str(se_pid_f)!r}).write_text(str(self.pid)); rdy, _, _ = select.select([self.stat_r], [], [], 2.0); assert rdy; os.kill(self.pid, signal.SIGSTOP); time.sleep(0.03)\n    orig_ds2(self)\n    if self.sink_fd == 1 and self.data_w is None and self.post_close_eof_ack: seen_r0[0] = True\nmodule.SinkPump._drain_stat_nonblocking = ds_hook\n')
se_r, se_w = make_4k_pair()
try:
    se_proc = subprocess.Popen([sys.executable, str(se_wrap), str(helper), 'run', '--max-silent-seconds', '5.0', 'pump.eof.then.sigstop', '--', sys.executable, '-c', f'import os, pathlib, signal, time\ndef on_t(_s, _f): os.write(1, b"B" * 20480); os._exit(0)\nsignal.signal(signal.SIGTERM, on_t); pathlib.Path({str(se_ready)!r}).touch(); time.sleep(30)'], env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=se_w, stderr=subprocess.PIPE)
    se_w.close(); wait_file(se_ready); se_proc.send_signal(signal.SIGTERM)
    assert se_proc.wait() == 143 and se_pid_f.exists()
    eof_t0 = time.monotonic(); _ = drain_sock(se_r); assert (time.monotonic() - eof_t0) < 1.0  # fixed-wait: negative-assertion - no descendant may keep the pipe open past the wrapper's exit
finally:
    if se_pid_f.exists():
        with contextlib.suppress(OSError):
            os.kill(int(se_pid_f.read_text()), signal.SIGKILL)
    for s in (se_r, se_w):
        with contextlib.suppress(OSError):
            s.close()

# 3u. SIGTERM while record() waits on ledger lock sweeps surviving group descendant, avoids post-reap killpg, and records exit 143.
lock_wait_mark = tmp / 'late-rec.lockwait'
reap_mark = tmp / 'late-rec.reaped'
kill_log = tmp / 'late-rec.kills'
lr_desc_pid = tmp / 'late-rec.desc.pid'
late_rec_wrap = tmp / 'late-rec-wrap.py'
write_mod_wrapper(
    late_rec_wrap,
    pre_src=(
        'import fcntl as _fc\n'
        'orig_killpg, orig_wait, orig_flock = os.killpg, subprocess.Popen.wait, _fc.flock\n'
        f'lw_p, reap_p, kill_p = pathlib.Path({str(lock_wait_mark)!r}), pathlib.Path({str(reap_mark)!r}), pathlib.Path({str(kill_log)!r})\n'
        'def rec_flock(fd, op):\n'
        '    if op == _fc.LOCK_EX:\n'
        '        assert not reap_p.exists(), "child was reaped before record() lock acquisition"\n'
        '        lw_p.touch()\n'
        '    return orig_flock(fd, op)\n'
        'def rec_wait(self, *a, **kw):\n'
        '    rc = orig_wait(self, *a, **kw)\n'
        '    if list(getattr(self, "args", ()))[:1] == [sys.executable]:\n'
        '        reap_p.touch()\n'
        '    return rc\n'
        'def rec_killpg(pgid, sig):\n'
        '    if reap_p.exists():\n'
        '        with open(kill_p, "a") as fh:\n'
        '            fh.write(f"{pgid}:{int(sig)}\\n")\n'
        '    return orig_killpg(pgid, sig)\n'
        '_fc.flock, subprocess.Popen.wait, os.killpg = rec_flock, rec_wait, rec_killpg\n'
    ),
)
lr_child = f'import os, pathlib, signal, time\npid = os.fork()\nif pid == 0:\n    signal.signal(signal.SIGTERM, signal.SIG_IGN)\n    for fd in (0, 1, 2): os.close(fd)\n    pathlib.Path({str(lr_desc_pid)!r}).write_text(str(os.getpid())); time.sleep(30)\n'
held_lock_fd = os.open(str(ledger) + '.lock', os.O_RDWR | os.O_CREAT, 0o600)
try:
    fcntl.flock(held_lock_fd, fcntl.LOCK_SH)
    lr_proc = subprocess.Popen([sys.executable, str(late_rec_wrap), str(helper), 'run', '--max-silent-seconds', '5.0', 'late.record.sig', '--', sys.executable, '-c', lr_child], env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
    wait_file(lock_wait_mark); wait_file(lr_desc_pid); desc_pid_val = int(lr_desc_pid.read_text().strip())
    lr_proc.send_signal(signal.SIGTERM); time.sleep(0.1); fcntl.flock(held_lock_fd, fcntl.LOCK_UN)
finally:
    os.close(held_lock_fd)
assert lr_proc.wait() == 143
assert reap_mark.exists() and not kill_log.exists(), kill_log.read_text() if kill_log.exists() else 'missing reap'
with contextlib.suppress(ProcessLookupError):
    os.kill(desc_pid_val, 0)
    raise AssertionError(f'same-group SIGTERM-ignoring descendant {desc_pid_val} survived late record() SIGTERM')
lr_rows = [r for r in rows() if r.get('key') == 'late.record.sig']
assert len(lr_rows) == 1 and lr_rows[0]['exit'] == 143 and lr_rows[0]['timed_out'] is False, lr_rows

# Complete the >15s delayed stderr drain started in 3d: proves detached writer has no 15s abandonment cutoff.
try:
    rem_delay = 15.6 - (time.monotonic() - delayed_exited_at)
    if rem_delay > 0:
        time.sleep(rem_delay)
    delayed_drained = drain_sock(delayed_s1)
    assert b'max_silent:' in delayed_drained and b'bp.stderr.delayed15s' in delayed_drained, delayed_drained[-400:]
finally:
    delayed_s1.close()
import importlib.util as _iu, threading as _th
_sp = _iu.spec_from_file_location('fmd', str(helper)); _m = _iu.module_from_spec(_sp); _sp.loader.exec_module(_m)
_c = subprocess.Popen([sys.executable, '-c', 'import time; time.sleep(10)']); assert not _m._is_pid_stopped(_c.pid); os.kill(_c.pid, signal.SIGSTOP); time.sleep(0.05); assert _m._is_pid_stopped(_c.pid); _c.kill(); _c.wait()
_sr, _sw = os.pipe(); os.set_blocking(_sr, False); _p = _m.SinkPump(1, -1, None, _sr, None, None); _ent, _go = _th.Event(), _th.Event()
class _SlowLk:
    def __init__(self, lk): self._lk = lk
    def __enter__(self):
        if _th.current_thread() is not _th.main_thread(): _ent.set(); _go.wait()
        return self._lk.__enter__()
    def __exit__(self, *a): return self._lk.__exit__(*a)
_p._stat_fd_lock = _SlowLk(_p._stat_fd_lock); _wt = _th.Thread(target=_p._drain_stat_nonblocking); _wt.start(); assert _ent.wait()
_p.kill(); _nr, _nw = os.pipe(); os.write(_nw, b'state: done\n'); _go.set(); _wt.join(); assert _nr == _sr and os.read(_nr, 32) == b'state: done\n'; os.close(_sw); os.close(_nr); os.close(_nw)
subprocess.run([sys.executable, '-c', f'import importlib.util as iu, os; os.close(0); s = iu.spec_from_file_location("m", {str(helper)!r}); m = iu.module_from_spec(s); s.loader.exec_module(m); r = m._run_bookkeeping_subproc([{sys.executable!r}, "-c", "print(42)"], os.environ); assert r.returncode == 0 and r.stdout.strip() == "42", r'], check=True)
import resource as _res; _sl, _hl = _res.getrlimit(_res.RLIMIT_NOFILE); _unlim = _res.RLIM_INFINITY; _orig_pa = _m._pipe_above_stdio
_want = 1100 if (_hl < 0 or _hl == _unlim) else min(1100, _hl)
try:
    if 0 <= _sl < _want and _sl != _unlim:
        with contextlib.suppress(ValueError, OSError): _res.setrlimit(_res.RLIMIT_NOFILE, (_want, _hl))
    _csl, _ = _res.getrlimit(_res.RLIMIT_NOFILE); _tgt_fd = 1050 if (_csl < 0 or _csl == _unlim or _csl >= 1060) else max(3, _csl - 16)
    _m._pipe_above_stdio = lambda: (lambda r, w: (fcntl.fcntl(r, fcntl.F_DUPFD, _tgt_fd), os.close(r), w)[::2])(*_orig_pa())
    _hr = _m._run_bookkeeping_subproc([sys.executable, '-c', 'print("hi_ok")'], os.environ); assert _hr.returncode == 0 and _hr.stdout.strip() == 'hi_ok', _hr
finally:
    _m._pipe_above_stdio = _orig_pa
    with contextlib.suppress(ValueError, OSError): _res.setrlimit(_res.RLIMIT_NOFILE, (_sl, _hl))
_nw_rdy, _nw_pid = tmp / 'nw.rdy', tmp / 'nw.pid'
_nw_p = subprocess.Popen([sys.executable, '-c', f'import importlib.util as iu, os, sys; s = iu.spec_from_file_location("m", {str(helper)!r}); m = iu.module_from_spec(s); s.loader.exec_module(m); m._has_unreaped_waitid = lambda: False; m._run_bookkeeping_subproc([sys.executable, "-c", "import signal, subprocess, sys; g = subprocess.Popen([sys.executable, \\"-c\\", \\"import os, pathlib, signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); pathlib.Path({str(_nw_pid)!r}).write_text(str(os.getpid())); pathlib.Path({str(_nw_rdy)!r}).touch(); time.sleep(30)\\"]); signal.pause()"], os.environ)'], start_new_session=True)
wait_file(_nw_rdy); _g_pid = int(_nw_pid.read_text()); _nw_t0 = time.monotonic(); _nw_p.send_signal(signal.SIGTERM); _nw_p.wait()
while True:
    try: os.kill(_g_pid, 0); time.sleep(0.02)
    except ProcessLookupError: break
assert time.monotonic() - _nw_t0 < 25, 'no-WNOWAIT bookkeeping grandchild survived'  # fixed-wait: negative-assertion - the TERMed grandchild must not live out its own 30s sleep
PY

pass "fm-duration run --max-silent-seconds relay handles backpressure, regular-file sinks, sink errors, and post-exit SIGTERM"
