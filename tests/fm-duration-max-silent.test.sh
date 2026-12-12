#!/usr/bin/env bash
# Behavior tests for --max-silent-seconds and FM_DURATION_MAX_SILENT_SECS in bin/fm-duration.py run.
set -eu

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-duration-max-silent)
export FM_DURATION_TEST_ROOT="$ROOT" FM_DURATION_TEST_TMP="$TMP_ROOT"

"$ROOT/bin/fm-proc-budget.sh" -- python3 - <<'PY'
import contextlib
import fcntl
import json
import os
from pathlib import Path
import re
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
    return [json.loads(line) for line in ledger.read_text().splitlines() if line.strip()] if ledger.exists() else []

# 1a. CPU-spinning silent child is stopped promptly near --max-silent-seconds 1.5 (not doubled to ~3s).
pid_file = tmp / 'spin-run.pid'
spin_script = 'import os, pathlib, sys, time\npathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\nwhile True:\n    end = time.monotonic() + 0.05\n    while time.monotonic() < end: pass\n    time.sleep(0.05)\n'  # fixed-wait: pacing - a silent CPU-spinning fixture
begun = time.monotonic()
res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'spin.silent', '--', sys.executable, '-c', spin_script, str(pid_file)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='120'), cwd=workrepo, capture_output=True, text=True,
)
elapsed = time.monotonic() - begun
assert res.returncode == 124, (res.returncode, res.stderr)
assert 1.3 <= elapsed < 6.0, f'initial silence window drifted (expected ~1.5s + snapshot): {elapsed:.2f}s'  # fixed-wait: product-timeout - the 1.5s --max-silent-seconds stop under test
assert 'fm-duration: command produced no output for ' in res.stderr and '(--max-silent-seconds=1.5)' in res.stderr, res.stderr
snap_match = re.search(r'^max_silent: .*snapshot=([^"]+)"$', res.stderr, re.M)
assert snap_match and Path(snap_match.group(1)).is_file(), res.stderr
snap_text = Path(snap_match.group(1)).read_text()
assert 'rule: max_silent' in snap_text, snap_text
silent_match = re.search(r'^silent_secs: ([0-9.]+)$', snap_text, re.M)
assert silent_match and 1.4 <= float(silent_match.group(1)) <= 2.3, snap_text
assert any(r.get('event') == 'timeout' and r.get('key') == 'spin.silent' for r in rows()), rows()
child_pid = int(pid_file.read_text())
with contextlib.suppress(ProcessLookupError):
    os.kill(child_pid, 0)
    raise AssertionError(f'silent CPU-spinning child {child_pid} survived --max-silent-seconds stop')

# 1b. FM_DURATION_MAX_SILENT_SECS=1 on run: a SIGTERM-ignoring CPU spinner is bounded by run's absolute cleanup.
ign_pid_file = tmp / 'spin-ign.pid'
ignore_term_spin = (
    'import os, pathlib, signal, sys, time\n'
    'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
    'pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\n'
    'print("started", flush=True)\n'
    'while True:\n'
    '    end = time.monotonic() + 0.05\n'
    '    while time.monotonic() < end:\n'  # fixed-wait: pacing - a CPU-working fixture loop; the product bound decides
    '        pass\n'
    '    time.sleep(0.05)\n'
)
begun = time.monotonic()
ign_res = subprocess.run(
    [sys.executable, str(helper), 'run', 'spin.ignore-term', '--',
     sys.executable, '-c', ignore_term_spin, str(ign_pid_file)],
    env=dict(env, FM_DURATION_MAX_SILENT_SECS='1', FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_CLEANUP_SECS='4'),
    cwd=workrepo, capture_output=True, text=True,
)
ign_elapsed = time.monotonic() - begun
assert ign_res.returncode == 124, (ign_res.returncode, ign_res.stderr)
assert 'started\n' == ign_res.stdout, ign_res.stdout
assert ign_elapsed < 10, f'SIGTERM-ignoring silent spinner survived the cleanup limit: {ign_elapsed:.1f}s'
assert 'fm-duration: command produced no output for ' in ign_res.stderr and '(--max-silent-seconds=1)' in ign_res.stderr, ign_res.stderr
ign_pid = int(ign_pid_file.read_text())
with contextlib.suppress(ProcessLookupError):
    os.kill(ign_pid, 0)
    raise AssertionError(f'SIGTERM-ignoring spinner {ign_pid} survived stop')

# 1c. Productive CPU-making silent cleanup after max_silent SIGTERM finishes when under run's cleanup limit.
cleanup_done = tmp / 'cleanup.done'
cleanup_script = (
    'import pathlib, signal, sys, time\n'
    'stop = False\n'
    'def on_term(_sig, _frame):\n'
    '    global stop\n'
    '    stop = True\n'
    'signal.signal(signal.SIGTERM, on_term)\n'
    'while not stop:\n'
    '    end = time.monotonic() + 0.05\n'
    '    while time.monotonic() < end:\n'  # fixed-wait: pacing - a CPU-working fixture loop; the product bound decides
    '        pass\n'
    '    time.sleep(0.05)\n'
    'clean_end = time.monotonic() + 2.2\n'
    'while time.monotonic() < clean_end:\n'  # fixed-wait: pacing - a CPU-working fixture loop; the product bound decides
    '    pass\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
cleanup_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1', 'spin.cleanup', '--',
     sys.executable, '-c', cleanup_script, str(cleanup_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_CLEANUP_SECS='10'),
    cwd=workrepo, capture_output=True, text=True,
)
assert cleanup_res.returncode == 124, (cleanup_res.returncode, cleanup_res.stderr)
assert 'fm-duration: command produced no output for ' in cleanup_res.stderr, cleanup_res.stderr
assert cleanup_done.exists(), 'productive silent CPU cleanup was killed before finishing'

# 1d. Hung SIGTERM-ignoring ps + SIGTERM-ignoring sleeping child still trigger cleanup SIGKILL via kernel probe and reap ps.
hang_ps_ign_bin = tmp / 'hang-ps-ign-bin'
hang_ps_ign_bin.mkdir()
hang_ps_pid_file = tmp / 'hang-ps-ign.pid'
hang_ps_ign = hang_ps_ign_bin / 'ps'
hang_ps_ign.write_text(
    f'#!{sys.executable}\n'
    'import os, pathlib, signal, time\n'
    'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
    f'pathlib.Path({str(hang_ps_pid_file)!r}).write_text(str(os.getpid()))\n'
    'time.sleep(30)\n'
)
hang_ps_ign.chmod(0o755)
ignore_term_sleep = (
    'import os, pathlib, signal, sys, time\n'
    'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
    'pathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\n'
    'time.sleep(60)\n'
)
ign_hang_child_pid = tmp / 'ign-hang-child.pid'
begun = time.monotonic()
ign_hang_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1', 'ps.hang.ign-child', '--',
     sys.executable, '-c', ignore_term_sleep, str(ign_hang_child_pid)],
    env=dict(
        env,
        PATH=f'{hang_ps_ign_bin}:{env["PATH"]}',
        FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'),
        FM_DURATION_NO_PROGRESS_SECS='2',
    ),
    cwd=workrepo, capture_output=True, text=True,
)
ign_hang_elapsed = time.monotonic() - begun
assert ign_hang_res.returncode == 124 and ign_hang_elapsed < 10, (
    ign_hang_res.returncode, ign_hang_elapsed, ign_hang_res.stderr,
)
assert 'fm-duration: command produced no output for ' in ign_hang_res.stderr, ign_hang_res.stderr
with contextlib.suppress(ProcessLookupError):
    os.kill(int(ign_hang_child_pid.read_text()), 0)
    raise AssertionError('SIGTERM-ignoring sleeping child survived cleanup SIGKILL under hung ps')
if hang_ps_pid_file.exists():
    with contextlib.suppress(ProcessLookupError):
        os.kill(int(hang_ps_pid_file.read_text()), 0)
        raise AssertionError('hung SIGTERM-ignoring ps survived kill_active_ps SIGKILL')

# 1e. Slow ps (3.0s > FM_DURATION_NO_PROGRESS_SECS=2) does NOT SIGKILL a 4.5s CPU-active cleanup after SIGTERM.
slow_ps_bin = tmp / 'slow-ps-bin'
slow_ps_bin.mkdir()
slow_ps = slow_ps_bin / 'ps'
slow_ps.write_text(f'#!{sys.executable}\nimport os, sys, time\ntime.sleep(3.0)\nos.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n')
slow_ps.chmod(0o755)
slow_ps_env = dict(env, PATH=f'{slow_ps_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))

slow_np2_clean_done = tmp / 'slow-ps-np2-cleanup.done'
slow_np2_clean_script = cleanup_script.replace('time.monotonic() + 2.2', 'time.monotonic() + 4.5')
slow_np2_clean_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1', 'ps.slow.np2.cleanup', '--',
     sys.executable, '-c', slow_np2_clean_script, str(slow_np2_clean_done)],
    env=dict(slow_ps_env, FM_DURATION_NO_PROGRESS_SECS='2', FM_DURATION_ABSOLUTE_SECS='20'),
    cwd=workrepo, capture_output=True, text=True,
)
assert slow_np2_clean_res.returncode == 124 and slow_np2_clean_done.exists(), (
    slow_np2_clean_res.returncode, slow_np2_clean_res.stderr,
)
assert 'fm-duration: command produced no output for ' in slow_np2_clean_res.stderr, slow_np2_clean_res.stderr
assert 'cpu_telemetry_unavailable' not in slow_np2_clean_res.stderr, slow_np2_clean_res.stderr

# 2a. Slow ps (3s) does NOT trigger blind telemetry when max_silent == 0 (timeout=None) or max_silent > 0 (budget >= 10s),
# while a genuinely hung ps (30s) is still bounded so max_silent + trip snapshot complete promptly.

# With max_silent=0 and 3s ps, a sleeping child is still stopped by no_progress once the slow ps sample finishes (not blinded!).
slow_ps_stall = subprocess.run(
    [sys.executable, str(helper), 'run', 'ps.slow.default', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=dict(slow_ps_env, FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='30'),
    cwd=workrepo, capture_output=True, text=True,
)
assert slow_ps_stall.returncode == 124 and 'no_progress' in slow_ps_stall.stderr, (slow_ps_stall.returncode, slow_ps_stall.stderr)
assert 'cpu_telemetry_unavailable' not in slow_ps_stall.stderr, slow_ps_stall.stderr

# With max_silent=1.5 and a genuinely hung ps (30s), ps_budget bounds ps and stops the silent child cleanly.
hang_ps_bin = tmp / 'hang-ps-bin'
hang_ps_bin.mkdir()
hang_ps = hang_ps_bin / 'ps'
hang_ps.write_text(f'#!{sys.executable}\nimport time\ntime.sleep(30)\n')
hang_ps.chmod(0o755)
hang_ps_env = dict(env, PATH=f'{hang_ps_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))
begun = time.monotonic()
ps_hang_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'ps.hang.stop', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=dict(hang_ps_env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
ps_hang_elapsed = time.monotonic() - begun
assert ps_hang_res.returncode == 124 and ps_hang_elapsed < 22, (ps_hang_res.returncode, ps_hang_elapsed, ps_hang_res.stderr)
assert 'fm-duration: command produced no output for ' in ps_hang_res.stderr, ps_hang_res.stderr

# 2b. Slow ps (2.2s) neither causes false max_silent trips during heartbeats nor hides an intervening silent gap.
slow_ps_mid_bin = tmp / 'slow-ps-mid-bin'
slow_ps_mid_bin.mkdir()
slow_ps_mid = slow_ps_mid_bin / 'ps'
slow_ps_mid.write_text(f'#!{sys.executable}\nimport os, sys, time\ntime.sleep(2.2)\nos.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n')
slow_ps_mid.chmod(0o755)
slow_ps_mid_env = dict(env, PATH=f'{slow_ps_mid_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))

slow_sampler_done = tmp / 'slow-sampler.done'
slow_sampler_child = (
    'import pathlib, sys, time\n'
    'for i in range(4):\n'
    '    time.sleep(0.7)\n'
    '    print(f"hb-{i}", flush=True)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
slow_sampler_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'slow.sampler', '--',
     sys.executable, '-c', slow_sampler_child, str(slow_sampler_done)],
    env=dict(slow_ps_mid_env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
assert slow_sampler_res.returncode == 0 and slow_sampler_done.exists(), (slow_sampler_res.returncode, slow_sampler_res.stderr)
assert 'hb-0\n' in slow_sampler_res.stdout and 'max_silent' not in slow_sampler_res.stderr, (slow_sampler_res.stdout, slow_sampler_res.stderr)

slow_ps_gap_bin = tmp / 'slow-ps-gap-bin'
slow_ps_gap_bin.mkdir()
slow_ps_gap = slow_ps_gap_bin / 'ps'
slow_ps_gap.write_text(f'#!{sys.executable}\nimport os, sys, time\ntime.sleep(1.1)\nos.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n')
slow_ps_gap.chmod(0o755)
slow_ps_gap_env = dict(env, PATH=f'{slow_ps_gap_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))

gap_done = tmp / 'slow-ps-gap.done'
gap_child = (
    'import pathlib, sys, time\n'
    'time.sleep(0.4)\n'
    'print("a", flush=True)\n'
    'time.sleep(1.7)\n'
    'print("b", flush=True)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
gap_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'slow.ps.gap', '--',
     sys.executable, '-c', gap_child, str(gap_done)],
    env=dict(slow_ps_gap_env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
assert gap_res.returncode == 124 and not gap_done.exists(), (gap_res.returncode, gap_res.stdout, gap_res.stderr)
assert 'a\n' in gap_res.stdout and 'b' not in gap_res.stdout, (gap_res.stdout, gap_res.stderr)
assert 'fm-duration: command produced no output for ' in gap_res.stderr, gap_res.stderr

# 2c. Slow ps (3s) cannot hide a 2.2s silence interval before a late print under --max-silent-seconds 1.5.
late_done = tmp / 'late-print.done'
begun = time.monotonic()
late_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.5', 'ps.slow.hide', '--',
     sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2.2); print("late", flush=True); pathlib.Path(sys.argv[1]).touch()', str(late_done)],
    env=dict(slow_ps_env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
late_elapsed = time.monotonic() - begun
assert late_res.returncode == 124 and not late_done.exists(), (late_res.returncode, late_res.stdout, late_res.stderr)
assert 'late' not in late_res.stdout and late_elapsed < 10, (late_elapsed, late_res.stdout, late_res.stderr)
assert 'fm-duration: command produced no output for ' in late_res.stderr, late_res.stderr

# 2d. Slow valid ps (3s) with --max-silent-seconds 120 neither blinds no_progress nor stops CPU-active cleanup.
begun = time.monotonic()
slow_np_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '120', 'ps.slow.noprogress', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=dict(slow_ps_env, FM_DURATION_NO_PROGRESS_SECS='4', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
slow_np_elapsed = time.monotonic() - begun
assert slow_np_res.returncode == 124 and slow_np_elapsed < 14, (slow_np_res.returncode, slow_np_elapsed, slow_np_res.stderr)
assert 'no_progress:' in slow_np_res.stderr and 'max_silent:' not in slow_np_res.stderr, slow_np_res.stderr
assert 'cpu_telemetry_unavailable' not in slow_np_res.stderr, slow_np_res.stderr

slow_clean_done = tmp / 'slow-ps-cleanup.done'
slow_clean_script = cleanup_script.replace('time.monotonic() + 2.2', 'time.monotonic() + 5.0')
slow_clean_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1', 'ps.slow.cleanup', '--',
     sys.executable, '-c', slow_clean_script, str(slow_clean_done)],
    env=dict(slow_ps_env, FM_DURATION_NO_PROGRESS_SECS='4', FM_DURATION_ABSOLUTE_SECS='15'),
    cwd=workrepo, capture_output=True, text=True,
)
assert slow_clean_res.returncode == 124 and slow_clean_done.exists(), (slow_clean_res.returncode, slow_clean_res.stderr)
assert 'cpu_telemetry_unavailable' not in slow_clean_res.stderr, slow_clean_res.stderr

# 2e. Slow /proc scan (proc_table taking 1.6s or 10s) neither blocks output relay nor suspends post-SIGTERM absolute cleanup SIGKILL.
slow_proc_wrapper = tmp / 'slow-proc-wrapper.py'
slow_proc_wrapper.write_text(
    'import importlib.util, os, sys, time\n'
    'delay = float(os.environ.get("FM_TEST_PROC_SLEEP", "1.6"))\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'def slow_proc_table(pid):\n'
    '    time.sleep(delay)\n'
    '    return {pid: (1, 0.0, ("proc", "1"), False)}\n'
    'module.proc_table = slow_proc_table\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
slow_proc_done = tmp / 'slow-proc.done'
slow_proc_child = (
    'import pathlib, sys, time\n'
    'for i in range(10):\n'
    '    time.sleep(0.2)\n'
    '    print(f"p-{i}", flush=True)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
slow_proc_res = subprocess.run(
    [sys.executable, str(slow_proc_wrapper), str(helper), 'run', '--max-silent-seconds', '1.0', 'proc.slow.ok', '--',
     sys.executable, '-c', slow_proc_child, str(slow_proc_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
assert slow_proc_res.returncode == 0 and slow_proc_done.exists(), (slow_proc_res.returncode, slow_proc_res.stderr)
assert 'p-9\n' in slow_proc_res.stdout and 'max_silent' not in slow_proc_res.stderr, (slow_proc_res.stdout, slow_proc_res.stderr)

slow_proc_abs_pid = tmp / 'slow-proc-abs.pid'
begun = time.monotonic()
slow_proc_abs = subprocess.run(
    [sys.executable, str(slow_proc_wrapper), str(helper), 'run', '--max-silent-seconds', '1.0', 'proc.slow.abs-cleanup', '--',
     sys.executable, '-c', ignore_term_sleep, str(slow_proc_abs_pid)],
    env=dict(env, FM_TEST_PROC_SLEEP='10.0', FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_CLEANUP_SECS='2'),
    cwd=workrepo, capture_output=True, text=True,
)
slow_proc_abs_elapsed = time.monotonic() - begun
assert slow_proc_abs.returncode == 124 and 2.5 <= slow_proc_abs_elapsed < 6.5, (slow_proc_abs.returncode, slow_proc_abs_elapsed, slow_proc_abs.stderr)
assert 'max_silent:' in slow_proc_abs.stderr, slow_proc_abs.stderr
with contextlib.suppress(ProcessLookupError):
    os.kill(int(slow_proc_abs_pid.read_text()), 0)
    raise AssertionError('SIGTERM-ignoring child survived the 2s cleanup limit under 10s proc_table scan')

# 2f. ps closing stdout immediately and hanging (SIGTERM-ignored) never blocks max_silent and is reaped on exit.
eof_hang_bin = tmp / 'eof-hang-ps-bin'
eof_hang_bin.mkdir()
eof_hang_pid = tmp / 'eof-hang-ps.pid'
eof_hang_ps = eof_hang_bin / 'ps'
eof_hang_ps.write_text(
    f'#!{sys.executable}\n'
    'import os, pathlib, signal, sys, time\n'
    'signal.signal(signal.SIGTERM, signal.SIG_IGN)\n'
    f'pathlib.Path({str(eof_hang_pid)!r}).write_text(str(os.getpid()))\n'
    'os.close(1)\n'
    'time.sleep(30)\n'
)
eof_hang_ps.chmod(0o755)
begun = time.monotonic()
eof_hang_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'ps.eof.hang', '--',
     sys.executable, '-c', 'import time; time.sleep(30)'],
    env=dict(env, PATH=f'{eof_hang_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'),
             FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
eof_hang_elapsed = time.monotonic() - begun
assert eof_hang_res.returncode == 124 and eof_hang_elapsed < 8, (eof_hang_res.returncode, eof_hang_elapsed, eof_hang_res.stderr)
assert 'fm-duration: command produced no output for ' in eof_hang_res.stderr, eof_hang_res.stderr
if eof_hang_pid.exists():
    with contextlib.suppress(ProcessLookupError):
        os.kill(int(eof_hang_pid.read_text()), 0)
        raise AssertionError('EOF-then-hang ps survived kill_active_ps SIGKILL')

# 2g (S1). Valid 11s ps (>10s) with --max-silent-seconds 120 is NOT cut off and still stops idle child via no_progress.
ps11_bin = tmp / 'ps11-bin'
ps11_bin.mkdir()
ps11 = ps11_bin / 'ps'
ps11.write_text(f'#!{sys.executable}\nimport os, sys, time\ntime.sleep(11.0)\nos.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n')
ps11.chmod(0o755)
ps11_env = dict(env, PATH=f'{ps11_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))
begun = time.monotonic()
ps11_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '120', 'ps.11s.noprogress', '--',
     sys.executable, '-c', 'import time; time.sleep(90)'],
    env=dict(ps11_env, FM_DURATION_NO_PROGRESS_SECS='13', FM_DURATION_ABSOLUTE_SECS='120'),
    cwd=workrepo, capture_output=True, text=True,
)
ps11_elapsed = time.monotonic() - begun
assert ps11_res.returncode == 124 and ps11_elapsed < 60, (ps11_res.returncode, ps11_elapsed, ps11_res.stderr)
assert 'no_progress:' in ps11_res.stderr and 'max_silent:' not in ps11_res.stderr, ps11_res.stderr
assert 'cpu_telemetry_unavailable' not in ps11_res.stderr, ps11_res.stderr

# 2h (C2). --max-silent-seconds 10, no_progress=2, 2.5s slow ps: CPU-burning child after initial print completes 0.
ps25_bin = tmp / 'ps25-bin'
ps25_bin.mkdir()
ps25 = ps25_bin / 'ps'
ps25.write_text(f'#!{sys.executable}\nimport os, sys, time\ntime.sleep(2.5)\nos.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n')
ps25.chmod(0o755)
ps25_env = dict(env, PATH=f'{ps25_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))
c2_done = tmp / 'c2-cpu.done'
c2_child = (
    'import pathlib, sys, time\n'
    'time.sleep(0.1)\n'
    'print("c2-start", flush=True)\n'
    'end = time.monotonic() + 3.5\n'
    'while time.monotonic() < end:\n'  # fixed-wait: pacing - a CPU-working fixture loop; the product bound decides
    '    pass\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
)
c2_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '10', 'c2.slowps.cpu', '--',
     sys.executable, '-c', c2_child, str(c2_done)],
    env=dict(ps25_env, FM_DURATION_NO_PROGRESS_SECS='2', FM_DURATION_ABSOLUTE_SECS='30'),
    cwd=workrepo, capture_output=True, text=True,
)
assert c2_res.returncode == 0 and c2_done.exists(), (c2_res.returncode, c2_res.stderr)
assert 'no_progress:' not in c2_res.stderr, c2_res.stderr

# 2i. Forwarded SIGTERM during an active max_silent cleanup does NOT send a duplicate SIGTERM when handler restored SIG_DFL.
dup_term_ready = tmp / 'dup-term.cleaning'
dup_term_done = tmp / 'dup-term.done'
dup_term_child = (
    'import pathlib, signal, sys, time\n'
    'cleaning = False\n'
    'def on_term(_sig, _frame):\n'
    '    global cleaning\n'
    '    signal.signal(signal.SIGTERM, signal.SIG_DFL)\n'
    '    cleaning = True\n'
    'signal.signal(signal.SIGTERM, on_term)\n'
    'while not cleaning:\n'
    '    time.sleep(0.05)\n'
    'pathlib.Path(sys.argv[1]).touch()\n'
    'end = time.monotonic() + 1.2\n'
    'while time.monotonic() < end:\n'  # fixed-wait: pacing - a CPU-working fixture loop; the product bound decides
    '    pass\n'
    'pathlib.Path(sys.argv[2]).touch()\n'
)
dup_proc = subprocess.Popen(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'dup.term.cleanup', '--',
     sys.executable, '-c', dup_term_child, str(dup_term_ready), str(dup_term_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='30'),
    cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True,
)
while not dup_term_ready.exists() and dup_proc.poll() is None:
    time.sleep(0.05)
assert dup_term_ready.exists(), 'child did not enter max_silent cleanup'
dup_proc.send_signal(signal.SIGTERM)
_, dup_err = dup_proc.communicate()
assert dup_proc.returncode == 143 and dup_term_done.exists(), (dup_proc.returncode, dup_term_done.exists(), dup_err)

# 2j. Snapshot ps on no_progress (1.0s) with slow 1.5s snapshot ps cannot suspend --max-silent-seconds 1.8 past 1.8s.
snap_ps_bin = tmp / 'snap-ps15-bin'
snap_ps_bin.mkdir()
snap_ps = snap_ps_bin / 'ps'
snap_ps.write_text(
    f'#!{sys.executable}\n'
    'import os, sys, time\n'
    'if any("ucomm" in a or "comm" in a for a in sys.argv[1:]):\n'
    '    time.sleep(1.5)\n'
    'os.execv("/bin/ps", ["/bin/ps", *sys.argv[1:]])\n'
)
snap_ps.chmod(0o755)
term_stamp = tmp / 'np-before-silent.stamp'
stamp_child = (
    'import pathlib, signal, sys, time\n'
    't0 = time.monotonic()\n'
    'def on_term(_s, _f):\n'
    '    pathlib.Path(sys.argv[1]).write_text(f"{time.monotonic() - t0:.3f}")\n'
    '    sys.exit(0)\n'
    'signal.signal(signal.SIGTERM, on_term)\n'
    'time.sleep(30)\n'
)
np_sil_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '1.8', 'np.before.silent', '--',
     sys.executable, '-c', stamp_child, str(term_stamp)],
    env=dict(env, PATH=f'{snap_ps_bin}:{env["PATH"]}', FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='30'),
    cwd=workrepo, capture_output=True, text=True,
)
assert np_sil_res.returncode == 124 and term_stamp.exists(), (np_sil_res.returncode, np_sil_res.stderr)
assert float(term_stamp.read_text()) < 1.85, (term_stamp.read_text(), np_sil_res.stderr)

# 2k. Trip snapshot captures fast-exiting leader + descendant BEFORE SIGTERM on max_silent and overlapping no_progress (clock gated on atomic PID publication).
presig_wrapper = tmp / 'presig-wrapper.py'
presig_wrapper.write_text(
    'import importlib.util, os, sys, threading, time, types\n'
    's = importlib.util.spec_from_file_location("fm_duration", sys.argv[1]); m = importlib.util.module_from_spec(s); sys.modules["fm_duration"] = m; s.loader.exec_module(m)\n'
    'rm, gate, orig, lk, up = time.monotonic, os.environ["FM_TEST_TREE_READY_FILE"], time.monotonic(), threading.Lock(), [None]\n'
    'np_ov, wd_id, snap_in, wd_done, wd_n = os.environ.get("FM_TEST_PRESIG_NP_OVERLAP") == "1", [None], threading.Event(), threading.Event(), [0]\n'
    'if np_ov:\n'
    '    m.tree_cpu = lambda pid, observed, on_proc=None: (0.0, False); orig_start, orig_rows = m._start_masked_daemon_thread, m.snapshot_rows\n'
    '    m._start_masked_daemon_thread = lambda fn, *a, **kw: orig_start((lambda *fa, **fkw: (wd_id.__setitem__(0, threading.get_ident()), fn(*fa, **fkw))[1]) if getattr(fn, "__name__", "") == "watchdog_worker" else fn, *a, **kw)\n'
    '    m.snapshot_rows = lambda pid, *a, **kw: (snap_in.set(), wd_done.wait(), orig_rows(pid, *a, **kw))[2]\n'
    'def gm():\n    with lk:\n        if up[0] is None:\n            if not os.path.exists(gate): return orig\n            up[0] = rm()\n        el = max(0.0, rm() - up[0])\n'
    '        if np_ov and threading.get_ident() == wd_id[0]:\n            if not snap_in.is_set(): return orig + min(0.95, el)\n            wd_n[0] += 1; wd_n[0] >= 2 and wd_done.set()\n        return orig + el\n'
    'ns = types.SimpleNamespace(**{k: getattr(time, k) for k in dir(time)}); ns.monotonic = gm; m.time = ns; sys.argv = sys.argv[1:]; sys.exit(m.main())\n'
)
tree_child = (
    'import os, sys, time\nsub_pid = os.fork()\nif sub_pid == 0: time.sleep(60); os._exit(0)\n'
    'p = sys.argv[1]; f = open(p + ".tmp", "w"); f.write(f"{os.getpid()} {sub_pid}"); f.close(); os.replace(p + ".tmp", p); print("ready", flush=True)\n'
    'time.sleep(60)\n'
)
for mode_tag, rule_name, max_sil, extra_env in (
    ('silent', 'max_silent', '1.2', dict(FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_CLEANUP_SECS='60')),
    ('np_at_silent', 'no_progress', '1.0', dict(FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_CLEANUP_SECS='60', FM_TEST_PRESIG_NP_OVERLAP='1')),
):
    pids_file = tmp / f'presig-{mode_tag}.pids'
    pre_res = subprocess.run([sys.executable, str(presig_wrapper), str(helper), 'run', '--max-silent-seconds', max_sil, f'presig.{mode_tag}', '--', sys.executable, '-c', tree_child, str(pids_file), mode_tag], env=dict(env, FM_TEST_TREE_READY_FILE=str(pids_file), **extra_env), cwd=workrepo, capture_output=True, text=True)
    assert pre_res.returncode == 124 and pids_file.exists(), (mode_tag, pre_res.returncode, pre_res.stderr)
    leader_p, sub_p = pids_file.read_text().split()
    pre_snap = re.search(rf'^{rule_name}: .*snapshot=([^"]+)"$', pre_res.stderr, re.M)
    assert pre_snap and Path(pre_snap.group(1)).is_file(), (mode_tag, pre_res.stderr)
    snap_pids = {ln.split()[0] for ln in Path(pre_snap.group(1)).read_text().splitlines() if ln[:1].isdigit()}
    assert leader_p in snap_pids and sub_p in snap_pids, (mode_tag, leader_p, sub_p, snap_pids)

# 2k2. No wall-clock limit: a command that keeps printing runs to completion well past the former 6 hour seam's test value.
loud_res = subprocess.run(
    [sys.executable, str(helper), 'run', 'loud.no-wall-clock', '--', sys.executable, '-c', 'import time\nfor _ in range(15): print("tick", flush=True); time.sleep(0.2)\n'],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='2', FM_DURATION_ABSOLUTE_SECS='1'), cwd=workrepo, capture_output=True, text=True,
)
assert loud_res.returncode == 0 and loud_res.stdout.count('tick') == 15, (loud_res.returncode, loud_res.stderr)
assert 'absolute' not in loud_res.stderr, loud_res.stderr

# 2l. Valid 3.0s sampler (> max_silent/2) under 5.0s max_silent AND rejected first ucomm ps attempt + valid fallback ps still capture live pre-signal snapshot.
fb_ps_bin = tmp / 'fallback-ps-bin'
fb_ps_bin.mkdir()
fb_ps = fb_ps_bin / 'ps'
fb_ps.write_text(
    '#!/bin/sh\n'
    'case " $* " in\n'
    '  *" -S "*) sleep 3.0; exec /bin/ps "$@" ;;\n'
    '  *ucomm*) exit 1 ;;\n'
    'esac\n'
    'if [ "$1" = "-p" ]; then\n'
    '  leader=${2%%,*}\n'
    '  OLD_IFS=$IFS; IFS=,\n'
    '  for p in $2; do\n'
    '    if kill -0 "$p" 2>/dev/null; then\n'
    '      pp=$leader; [ "$p" = "$leader" ] && pp=1\n'
    '      printf "%s %s %s S 0:00.01 00:01 python3\\n" "$p" "$pp" "$leader"\n'
    '    fi\n'
    '  done\n'
    '  IFS=$OLD_IFS\n'
    '  exit 0\n'
    'fi\n'
    'exec /bin/ps "$@"\n'
)
fb_ps.chmod(0o755)
fb_pids_file = tmp / 'presig-fallback.pids'
fb_res = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'presig.fallback', '--',
     sys.executable, '-c', tree_child, str(fb_pids_file), 'silent'],
    env=dict(env, PATH=f'{fb_ps_bin}:{env["PATH"]}', FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'),
             FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
assert fb_res.returncode == 124 and fb_pids_file.exists(), (fb_res.returncode, fb_res.stderr)
fb_leader, fb_sub = fb_pids_file.read_text().split()
fb_snap = re.search(r'^max_silent: .*snapshot=([^"]+)"$', fb_res.stderr, re.M)
assert fb_snap and Path(fb_snap.group(1)).is_file(), fb_res.stderr
fb_snap_text = Path(fb_snap.group(1)).read_text()
fb_snap_pids = {ln.split()[0] for ln in fb_snap_text.splitlines() if ln[:1].isdigit()}
assert fb_leader in fb_snap_pids and fb_sub in fb_snap_pids, (fb_leader, fb_sub, fb_snap_text)

# 2m. Stalled snapshot storage (persist_trip_snapshot_text or write_trip_snapshot) never lets a child waking <0.3s after trip finish unsignalled,
# including on a no_progress trip when child output resumes right after the stall triggers.
stall_persist_wrapper = tmp / 'stall-persist-wrapper.py'
stall_persist_wrapper.write_text(
    'import importlib.util, os, pathlib, sys, time\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'def stalled_persist(*_args, **_kwargs):\n'
    '    entered = os.environ.get("FM_TEST_SNAP_ENTERED_FILE")\n'
    '    if entered:\n'
    '        pathlib.Path(entered).write_text(f"{time.monotonic():.6f}")\n'
    '    time.sleep(30)\n'
    '    return "never"\n'
    'if os.environ.get("FM_TEST_STALL_MODE") == "write_trip":\n'
    '    module.write_trip_snapshot = stalled_persist\n'
    'else:\n'
    '    module.persist_trip_snapshot_text = stalled_persist\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
for stall_mode in ('persist', 'write_trip'):
    stall_snap_done = tmp / f'stall-snap-{stall_mode}.done'
    begun = time.monotonic()
    stall_snap_res = subprocess.run(
        [sys.executable, str(stall_persist_wrapper), str(helper), 'run', '--max-silent-seconds', '1.0', f'snap.io.{stall_mode}', '--',
         sys.executable, '-c', 'import pathlib, sys, time; time.sleep(1.25); pathlib.Path(sys.argv[1]).touch()', str(stall_snap_done)],
        env=dict(env, FM_TEST_STALL_MODE=stall_mode, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
        cwd=workrepo, capture_output=True, text=True,
    )
    stall_snap_elapsed = time.monotonic() - begun
    assert stall_snap_res.returncode == 124 and not stall_snap_done.exists() and stall_snap_elapsed < 4.0, (
        stall_mode, stall_snap_res.returncode, stall_snap_done.exists(), stall_snap_elapsed, stall_snap_res.stderr
    )
    assert 'snapshot=unavailable (snapshot timed out before stop signal)' in stall_snap_res.stderr, stall_snap_res.stderr

stall_np_entered = tmp / 'stall-np.entered'
stall_np_done = tmp / 'stall-np.done'
stall_np_child = (
    'import pathlib, sys, time\n'
    'entered = pathlib.Path(sys.argv[1])\n'
    'while not entered.exists():\n'
    '    time.sleep(0.02)\n'
    'print("resumed-after-np", flush=True)\n'
    'time.sleep(0.35)\n'
    'pathlib.Path(sys.argv[2]).touch()\n'
)
begun = time.monotonic()
stall_np_res = subprocess.run(
    [sys.executable, str(stall_persist_wrapper), str(helper), 'run', '--max-silent-seconds', '5.0', 'snap.np.stalled', '--',
     sys.executable, '-c', stall_np_child, str(stall_np_entered), str(stall_np_done)],
    env=dict(env, FM_TEST_STALL_MODE='write_trip', FM_TEST_SNAP_ENTERED_FILE=str(stall_np_entered),
             FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
stall_np_done_at = time.monotonic()
stall_np_elapsed = stall_np_done_at - begun
assert stall_np_res.returncode == 124 and stall_np_entered.exists() and not stall_np_done.exists(), (
    stall_np_res.returncode, stall_np_entered.exists(), stall_np_done.exists(), stall_np_elapsed, stall_np_res.stderr
)
stall_np_post_trip = stall_np_done_at - float(stall_np_entered.read_text())
assert stall_np_post_trip < 1.2 and stall_np_elapsed < 6.0, (stall_np_post_trip, stall_np_elapsed, stall_np_res.stderr)

# 2o. Unresponsive network-mounted PATH entry blocking shutil.which('ps') never delays monitoring startup or SIGTERM.
stall_path_wrapper = tmp / 'stall-path-wrapper.py'
stall_path_wrapper.write_text(
    'import importlib.util, shutil, sys, time\n'
    'orig_which = shutil.which\n'
    'def stalled_which(cmd, *args, **kwargs):\n'
    '    if cmd == "ps":\n'
    '        time.sleep(30)\n'
    '    return orig_which(cmd, *args, **kwargs)\n'
    'shutil.which = stalled_which\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'module = importlib.util.module_from_spec(spec)\n'
    'sys.modules["fm_duration"] = module\n'
    'spec.loader.exec_module(module)\n'
    'sys.argv = sys.argv[1:]\n'
    'sys.exit(module.main())\n'
)
nfs_done = tmp / 'nfs-path.done'
begun = time.monotonic()
nfs_res = subprocess.run(
    [sys.executable, str(stall_path_wrapper), str(helper), 'run', '--max-silent-seconds', '1.0', 'path.nfs.stalled', '--',
     sys.executable, '-c', 'import pathlib, sys, time; time.sleep(1.3); pathlib.Path(sys.argv[1]).touch()', str(nfs_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'),
    cwd=workrepo, capture_output=True, text=True,
)
nfs_elapsed = time.monotonic() - begun
assert nfs_res.returncode == 124 and not nfs_done.exists() and nfs_elapsed < 4.0, (
    nfs_res.returncode, nfs_done.exists(), nfs_elapsed, nfs_res.stderr
)

# 2p. SIGTERM-ignoring descendant spamming stdout after leader exit cannot block relay join or group SIGKILL sweep.
spam_pid_file = tmp / 'spam-desc.pid'
spam_go_file = tmp / 'spam-desc.go'
spam_child = (
    'import os, pathlib, signal, subprocess, sys, time\n'
    'desc_code = (\n'
    '    "import os, pathlib, signal, time\\n"\n'
    '    "signal.signal(signal.SIGTERM, signal.SIG_IGN)\\n"\n'
    f'    "go = pathlib.Path({str(spam_go_file)!r})\\n"\n'
    '    "while not go.exists(): time.sleep(0.01)\\n"\n'
    '    "while True:\\n"\n'
    '    "    try: os.write(1, b\\"Z\\" * 16384)\\n"\n'
    '    "    except OSError: break\\n"\n'
    ')\n'
    'sub = subprocess.Popen([sys.executable, "-c", desc_code])\n'
    f'pathlib.Path({str(spam_pid_file)!r}).write_text(str(sub.pid))\n'
    'def on_term(_s, _f):\n'
    '    os.write(1, b"LEADER_CLEANUP_OK\\n")\n'
    f'    pathlib.Path({str(spam_go_file)!r}).touch()\n'
    '    time.sleep(0.05)\n'
    '    os._exit(0)\n'
    'signal.signal(signal.SIGTERM, on_term)\n'
    'time.sleep(30)\n'
)
begun = time.monotonic()
spam_res = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'desc.spam.sweep', '--', sys.executable, '-c', spam_child], env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, capture_output=True, text=True)
spam_elapsed = time.monotonic() - begun
assert spam_res.returncode == 124 and spam_elapsed < 5.0 and 'LEADER_CLEANUP_OK\n' in spam_res.stdout, (spam_res.returncode, spam_elapsed, spam_res.stderr)
spam_desc_pid = int(spam_pid_file.read_text().strip())
time.sleep(0.1)
with contextlib.suppress(ProcessLookupError):
    os.kill(spam_desc_pid, 0)
    raise AssertionError(f'descendant {spam_desc_pid} survived group SIGKILL sweep')

# 2q. SIGTERM arriving AFTER direct leader exited 0 (during post-exit drain) still sweeps SIGTERM-ignoring group descendant.
import contextlib as _ctx, socket as _socket
ls_r, ls_w = _socket.socketpair(_socket.AF_UNIX, _socket.SOCK_STREAM)
ls_pid_file, ls_exited_file = tmp / 'late-sig-desc.pid', tmp / 'late-sig-leader.exited'
try:
    ls_r.setsockopt(_socket.SOL_SOCKET, _socket.SO_RCVBUF, 4096); ls_w.setsockopt(_socket.SOL_SOCKET, _socket.SO_SNDBUF, 4096)
    ls_child = (
        'import os, pathlib, subprocess, sys\n'
        'sub = subprocess.Popen([sys.executable, "-c", "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(60)"], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)\n'
        f'pathlib.Path({str(ls_pid_file)!r}).write_text(str(sub.pid)); os.write(1, b"L" * 32768); pathlib.Path({str(ls_exited_file)!r}).touch(); os._exit(0)\n'
    )
    ls_proc = subprocess.Popen([sys.executable, str(helper), 'run', '--max-silent-seconds', '5.0', 'late.sig.group.sweep', '--', sys.executable, '-c', ls_child], env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=ls_w, stderr=subprocess.PIPE)
    ls_w.close()
    while not ls_exited_file.exists() and ls_proc.poll() is None:
        time.sleep(0.03)
    assert ls_exited_file.exists(), 'late-sig leader did not exit'
    time.sleep(0.2)
    assert ls_proc.poll() is None, 'wrapper should still be draining unread stdout before SIGTERM'
    ls_proc.send_signal(signal.SIGTERM)
    assert ls_proc.wait() == 143
    ls_desc_pid = int(ls_pid_file.read_text().strip())
    time.sleep(0.1)
    with _ctx.suppress(ProcessLookupError):
        os.kill(ls_desc_pid, 0)
        raise AssertionError(f'descendant {ls_desc_pid} survived late post-exit SIGTERM sweep')
finally:
    for s_obj in (ls_r, ls_w):
        with _ctx.suppress(OSError):
            s_obj.close()

# 2n. Stalled regular-file stderr diagnostic write + late resumed child output never cancels or delays an already-triggered stop.
stall_reg_err_wrapper = tmp / 'stall-reg-err-wrapper.py'
stall_reg_err_wrapper.write_text(
    'import importlib.util, os, sys, time\n'
    'orig_write, err_fd = os.write, sys.stderr.fileno()\n'
    'def slow_err_write(fd, data):\n'
    '    if fd == err_fd and b"max_silent:" in bytes(data): time.sleep(4)\n'
    '    return orig_write(fd, data)\n'
    'os.write = slow_err_write\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'mod = importlib.util.module_from_spec(spec); sys.modules["fm_duration"] = mod; spec.loader.exec_module(mod)\n'
    'sys.argv = sys.argv[1:]; sys.exit(mod.main())\n'
)
stall_err_log, stall_err_done = tmp / 'stall-reg.err.log', tmp / 'stall-reg-err.done'
resumed_child = 'import pathlib, sys, time; time.sleep(1.1); print("resumed-after-trip", flush=True); time.sleep(1.2); pathlib.Path(sys.argv[1]).touch()'
begun = time.monotonic()
with open(stall_err_log, 'wb') as err_fh:
    stall_err_res = subprocess.run(
        [sys.executable, str(stall_reg_err_wrapper), str(helper), 'run', '--max-silent-seconds', '1.0', 'stderr.reg.stalled', '--', sys.executable, '-c', resumed_child, str(stall_err_done)],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=subprocess.PIPE, stderr=err_fh,
    )
assert stall_err_res.returncode == 124 and not stall_err_done.exists() and (time.monotonic() - begun) < 3.2

# 4. Child emitting periodic output completes 0 under --max-silent-seconds 2 (stdout and stderr).
out_done = tmp / 'periodic.done'
periodic_script = 'import pathlib, sys, time\nfor i in range(4): print(f"tick-{i}", file=(sys.stdout if i % 2 == 0 else sys.stderr), flush=True); time.sleep(0.7)\npathlib.Path(sys.argv[1]).touch()\n'
ok_run = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '2', 'periodic.ok', '--', sys.executable, '-c', periodic_script, str(out_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, capture_output=True, text=True,
)
assert ok_run.returncode == 0 and out_done.exists() and 'tick-0\n' in ok_run.stdout and 'tick-1\n' in ok_run.stderr and 'max_silent' not in ok_run.stderr

# 5a-5c. Default off=0, explicit --max-silent-seconds 0, and keep-going unchanged.
silent_done = tmp / 'silent-default.done'
silent_ok = subprocess.run(
    [sys.executable, str(helper), 'run', 'silent.default', '--', sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2); pathlib.Path(sys.argv[1]).touch()', str(silent_done)],
    env=dict(env, FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, capture_output=True, text=True,
)
assert silent_ok.returncode == 0 and silent_done.exists()

override_done = tmp / 'silent-override-zero.done'
override_ok = subprocess.run(
    [sys.executable, str(helper), 'run', '--max-silent-seconds', '0', 'silent.zero', '--', sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2); pathlib.Path(sys.argv[1]).touch()', str(override_done)],
    env=dict(env, FM_DURATION_MAX_SILENT_SECS='1', FM_DURATION_NO_PROGRESS_SECS='10', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, capture_output=True, text=True,
)
assert override_ok.returncode == 0 and override_done.exists()

kg_done = tmp / 'kg-unchanged.done'
kg_ok = subprocess.run(
    [sys.executable, str(helper), 'keep-going', '10', '--', sys.executable, '-c', 'import pathlib, sys, time; time.sleep(2); pathlib.Path(sys.argv[1]).touch()', str(kg_done)],
    env=dict(env, FM_DURATION_MAX_SILENT_SECS='1'), cwd=workrepo, capture_output=True, text=True,
)
assert kg_ok.returncode == 0 and kg_done.exists()
kg_bad = subprocess.run([sys.executable, str(helper), 'keep-going', '--max-silent-seconds', '1', '10', '--', 'true'], env=env, cwd=workrepo, capture_output=True, text=True)
assert kg_bad.returncode == 2

# 5d (S2). keep-going recovering from initial blind telemetry does not treat 0.0 CPU as growth from -1.
blind_rec_wrapper = tmp / 'blind-rec-wrapper.py'
blind_rec_wrapper.write_text(
    'import importlib.util, sys\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'mod = importlib.util.module_from_spec(spec); sys.modules["fm_duration"] = mod; spec.loader.exec_module(mod)\n'
    'calls = [0]\n'
    'def flaky_tree_cpu(pid, observed):\n'
    '    calls[0] += 1\n'
    '    return (None, False) if calls[0] <= 2 else (0.0, False)\n'
    'mod.tree_cpu = flaky_tree_cpu; sys.argv = sys.argv[1:]; sys.exit(mod.main())\n'
)
begun = time.monotonic()
kg_rec = subprocess.run([sys.executable, str(blind_rec_wrapper), str(helper), 'keep-going', '2', '--', sys.executable, '-c', 'import time; time.sleep(30)'], env=env, cwd=workrepo, capture_output=True, text=True)
assert kg_rec.returncode == 124 and (time.monotonic() - begun) < 6

# 5e (C1). Default run (max_silent=0) with 2.5s first ps while sleeping child prints 0.2s heartbeats completes 0.
c1_done = tmp / 'c1-heartbeats.done'
c1_res = subprocess.run(
    [sys.executable, str(helper), 'run', 'c1.default.heartbeats', '--', sys.executable, '-c', 'import pathlib, sys, time\nfor i in range(18): time.sleep(0.2); print(f"c1-{i}", flush=True)\npathlib.Path(sys.argv[1]).touch()\n', str(c1_done)],
    env=dict(ps25_env, FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='30'), cwd=workrepo, capture_output=True, text=True,
)
assert c1_res.returncode == 0 and c1_done.exists()

# 6. Negative --max-silent-seconds is rejected with exit 2.
bad = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '-1', 'bad.silent', '--', 'true'], env=env, cwd=workrepo, capture_output=True, text=True)
assert bad.returncode == 2

# 7. signal_group(), Darwin pre-3.13 libc waitid fallback, default-mode blocked writes, and early Popen/selector errors.
import importlib.util  # noqa: E402
spec_mod = importlib.util.spec_from_file_location('fm_dur_unit', helper)
dur_mod = importlib.util.module_from_spec(spec_mod)
spec_mod.loader.exec_module(dur_mod)
for mask_os_waitid in ((False, True) if sys.platform == 'darwin' else (False,)):
    saved_waitid = getattr(os, 'waitid', None)
    try:
        if mask_os_waitid and hasattr(os, 'waitid'):
            delattr(os, 'waitid')
        z_child = subprocess.Popen([sys.executable, '-c', 'import sys; sys.exit(7)'], start_new_session=True)
        while dur_mod._waitid_exited_info(z_child.pid) is None:
            time.sleep(0.02)
        assert z_child.returncode is None
        dur_mod.signal_group(z_child, signal.SIGTERM)
        dur_mod.signal_group(z_child, signal.SIGKILL)
        assert z_child.returncode is None, f'signal_group reaped exited child early (mask={mask_os_waitid})'
        assert dur_mod.child_exit_code_unreaped(z_child) == 7 and z_child.returncode is None
        assert z_child.wait() == 7
    finally:
        if mask_os_waitid and saved_waitid is not None:
            os.waitid = saved_waitid

def wait_file(p):
    while not p.exists():
        time.sleep(0.02)

def_r, def_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
def_ready, reap_early, def_wrap = tmp / 'def-leader.ready', tmp / 'def-leader.early-reap', tmp / 'def-noreap-wrap.py'
def_wrap.write_text(
    'import importlib.util, pathlib, subprocess, sys, time\n'
    'orig_popen = subprocess.Popen\n'
    'orig_poll = orig_popen.poll\n'
    f'bad_p, rdy_p, kids = pathlib.Path({str(reap_early)!r}), pathlib.Path({str(def_ready)!r}), []\n'
    'def bad_poll(self, *a, **kw):\n'
    '    if list(getattr(self, "args", ()))[:1] == [sys.executable]: bad_p.touch()\n'
    '    return orig_poll(self, *a, **kw)\n'
    'orig_popen.poll = bad_poll\n'
    'def track_popen(*a, **kw):\n'
    '    p = orig_popen(*a, **kw)\n'
    '    if list(getattr(p, "args", ()))[:1] == [sys.executable]: kids.append(p)\n'
    '    return p\n'
    'subprocess.Popen = track_popen\n'
    'spec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1])\n'
    'mod = importlib.util.module_from_spec(spec); sys.modules["fm_duration"] = mod; spec.loader.exec_module(mod)\n'
    'class BlockedOut:\n'
    '    def __init__(self, inner): self._inner = inner\n'
    '    def __getattr__(self, k): return getattr(self._inner, k)\n'
    '    def write(self, data):\n'
    '        if kids and not rdy_p.exists():\n'
    '            while not mod._child_exited_unreaped(kids[-1]): time.sleep(0.01)\n'
    '            assert mod._child_exited_unreaped(kids[-1]), "child had not exited before blocked sink write"\n'
    '            assert kids[-1].poll.__func__ is bad_poll\n'
    '            rdy_p.touch()\n'
    '        return self._inner.write(data)\n'
    'sys.stdout = type("WrapText", (), {"buffer": BlockedOut(sys.stdout.buffer), "__getattr__": lambda s, k: getattr(sys.__stdout__, k)})()\n'
    'sys.argv = sys.argv[1:]; sys.exit(mod.main())\n'
)
try:
    for s_opt in (def_r, def_w):
        s_opt.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096); s_opt.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    def_w.setblocking(False)
    with contextlib.suppress(BlockingIOError):
        while True:
            def_w.send(b'q' * 4096)
    def_w.setblocking(True)
    def_proc = subprocess.Popen(
        [sys.executable, str(def_wrap), str(helper), 'run', 'def.blocked.noreap', '--', sys.executable, '-c', 'import os; os.write(1, b"D" * 4096)'],
        env=dict(env, FM_DURATION_NO_PROGRESS_SECS='30', FM_DURATION_ABSOLUTE_SECS='60'), cwd=workrepo, stdout=def_w, stderr=subprocess.PIPE,
    )
    def_w.close()
    wait_file(def_ready)
    time.sleep(0.08)
    def_proc.send_signal(signal.SIGTERM)
    while def_r.recv(65536):
        pass
    assert def_proc.wait() == 143 and not reap_early.exists()
finally:
    for s in (def_r, def_w):
        with contextlib.suppress(OSError):
            s.close()

pe_r, pe_w = socket.socketpair(socket.AF_UNIX, socket.SOCK_STREAM)
try:
    pe_r.setsockopt(socket.SOL_SOCKET, socket.SO_RCVBUF, 4096); pe_w.setsockopt(socket.SOL_SOCKET, socket.SO_SNDBUF, 4096)
    pe_w.setblocking(False)
    with contextlib.suppress(BlockingIOError):
        while True:
            pe_w.send(b'p' * 4096)
    pe_w.setblocking(True)
    with open(tmp / 'popen-fail.out', 'wb') as pf_fh:
        pf_res = subprocess.run([sys.executable, str(helper), 'run', '--max-silent-seconds', '1.0', 'popen.fail.clean', '--', '/nonexistent/fm-missing-bin'], env=env, cwd=workrepo, stdout=pf_fh, stderr=pe_w)
    pf_bytes = (tmp / 'popen-fail.out').read_bytes()
    assert pf_res.returncode == 1 and b'error:' in pf_bytes and b'UnboundLocalError' not in pf_bytes, pf_bytes
    pf_def = subprocess.run([sys.executable, str(helper), 'run', 'popen.fail.def', '--', '/nonexistent/fm-missing-bin'], env=env, cwd=workrepo, capture_output=True, text=True)
    assert pf_def.returncode == 1 and 'error:' in pf_def.stdout and 'UnboundLocalError' not in pf_def.stdout + pf_def.stderr
finally:
    for s in (pe_r, pe_w):
        with contextlib.suppress(OSError):
            s.close()

sel_pid_file, sel_fail_wrap = tmp / 'sel-fail-child.pid', tmp / 'sel-fail-wrap.py'
sel_fail_wrap.write_text('import errno, importlib.util, selectors, sys\nclass FailSel:\n    def register(self, *_a, **_kw): raise OSError(errno.ENOSPC, "epoll limit")\n    def close(self): pass\nselectors.DefaultSelector = FailSel\nspec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1]); mod = importlib.util.module_from_spec(spec); sys.modules["fm_duration"] = mod; spec.loader.exec_module(mod); sys.argv = sys.argv[1:]; sys.exit(mod.main())\n')
sf_res = subprocess.run([sys.executable, str(sel_fail_wrap), str(helper), 'run', 'sel.fail.reap', '--', sys.executable, '-c', f'import os, pathlib, signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); pathlib.Path({str(sel_pid_file)!r}).write_text(str(os.getpid())); time.sleep(30)'], env=env, cwd=workrepo, capture_output=True, text=True)
assert sf_res.returncode != 0 and 'epoll limit' in sf_res.stdout + sf_res.stderr, (sf_res.returncode, sf_res.stdout, sf_res.stderr)
if sel_pid_file.exists():
    with contextlib.suppress(ProcessLookupError):
        os.kill(int(sel_pid_file.read_text()), 0)
        raise AssertionError('child survived selector.register failure')

fsync_mark, fsync_wrap = tmp / 'ledger-fsync.reached', tmp / 'ledger-fsync-wrap.py'
fsync_wrap.write_text(f'import importlib.util, os, pathlib, sys, time\norig_fsync, fs_p = os.fsync, pathlib.Path({str(fsync_mark)!r})\ndef slow_fsync(fd): fs_p.touch(); time.sleep(0.25); return orig_fsync(fd)\nos.fsync = slow_fsync\nspec = importlib.util.spec_from_file_location("fm_duration", sys.argv[1]); mod = importlib.util.module_from_spec(spec); sys.modules["fm_duration"] = mod; spec.loader.exec_module(mod); sys.argv = sys.argv[1:]; sys.exit(mod.main())\n')
fs_proc = subprocess.Popen([sys.executable, str(fsync_wrap), str(helper), 'run', 'fsync.sig.parity', '--', 'true'], env=env, cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
wait_file(fsync_mark); fs_proc.send_signal(signal.SIGTERM)
assert fs_proc.wait() == 0 and [r['exit'] for r in rows() if r.get('key') == 'fsync.sig.parity'] == [0]

th_masks = []
dur_mod._start_masked_daemon_thread(lambda: th_masks.append(signal.pthread_sigmask(signal.SIG_BLOCK, ()))).join()
assert th_masks and {signal.SIGINT, signal.SIGTERM, signal.SIGHUP} <= set(th_masks[0])

cancel_home, cancel_slots, fake_db = tmp / 'cancel-owner', tmp / 'cancel-slots', tmp / 'fake-created.txt'
for d_sub in ('bin', 'data', 'config', 'state'): (cancel_home / d_sub).mkdir(parents=True)
t_ready, t_mask, fake_db_s = tmp / 'tasks-hang.ready', tmp / 'tasks-hang.mask', str(fake_db)
(cancel_home / 'bin/fm-tasks-axi.sh').write_text(f'#!{sys.executable}\nimport json, os, pathlib, signal, subprocess, sys\ndb = pathlib.Path({fake_db_s!r}); items = set(db.read_text().splitlines()) if db.exists() else set(); joined = " ".join(sys.argv[2:])\nif sys.argv[1:2] == ["show"]:\n    if os.environ.get("FM_TEST_FAIL_SHOW") == "1": sys.stderr.write("decoder broken\\n"); sys.exit(1)\n    if sys.argv[2] in items:\n        if os.environ.get("FM_TEST_FAIL_SHOW_EXISTING") == "1": sys.stderr.write("decoder broken\\n"); sys.exit(1)\n        print("  kind: ship\\n  repo: firstmate\\n  priority: -"); sys.exit(0)\n    print("NOT_FOUND"); sys.exit(1)\nif any(k in joined for k in ("fl-repair", "fl-nobf", "fl-trunc", "fl-rostate")):\n    items.add(sys.argv[2]); db.write_text("\\n".join(sorted(items)) + "\\n")\n    if "fl-trunc" in joined:\n        lp = pathlib.Path(os.environ.get("FM_STATE_OVERRIDE") or (os.environ["FM_HOME"] + "/state")) / "fleet-ledger.jsonl"\n        lp.write_text(json.dumps({{"event": "task.filed", "task": sys.argv[2], "repo": "firstmate"}}) + "\\n" + json.dumps({{"event": "task.status", "pad": "x" * 500}}) + "\\n")\n        sys.exit(143)\n    sys.exit(143 if "fl-repair" in joined else 0)\nsub_t = subprocess.Popen([sys.executable, "-c", "import signal, time; signal.signal(signal.SIGTERM, signal.SIG_IGN); time.sleep(30)"])\npathlib.Path({str(t_mask)!r}).write_text(json.dumps({{"mask": sorted(int(s) for s in signal.pthread_sigmask(signal.SIG_BLOCK, ())), "pid": os.getpid(), "sub_pid": sub_t.pid}})); pathlib.Path({str(t_ready)!r}).touch(); sub_t.wait()\n')
(cancel_home / 'bin/fm-tasks-axi.sh').chmod(0o755)
(cancel_home / 'bin/fm-fleet-ledger.sh').write_text(f'#!{sys.executable}\nimport os, sys\nif os.environ.get("FM_TEST_FAIL_LEDGER") == "1": sys.stderr.write("ledger locked\\n"); sys.exit(1)\nos.execv("/bin/bash", ["/bin/bash", {str(root / "bin/fm-fleet-ledger.sh")!r}, *sys.argv[1:]])\n')
(cancel_home / 'bin/fm-fleet-ledger.sh').chmod(0o755)
c_env = {k: v for k, v in env.items() if k not in ('FM_CONFIG_OVERRIDE', 'FM_STATE_OVERRIDE')}
c_env.update(FM_DURATION_HOME=str(cancel_home), FM_DURATION_FILE=str(cancel_home / 'data/command-durations.jsonl'), FM_TEST_SLOT_DIR=str(cancel_slots), FM_TEST_KEY_SLOTS='1', FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='60')
subprocess.run([sys.executable, str(helper), 'timeout', 'test.own.cancel', '1000', '--event-id', 'pre1'], env=c_env, cwd=workrepo, check=True, capture_output=True)
oc_proc = subprocess.Popen([sys.executable, str(helper), 'run', '--max-silent-seconds', '0.6', 'test.own.cancel', '--', sys.executable, '-c', 'import time; time.sleep(30)'], env=c_env, cwd=workrepo, start_new_session=True, stdout=subprocess.PIPE, stderr=subprocess.PIPE)
wait_file(t_ready); t_info = json.loads(t_mask.read_text())
assert not ({int(signal.SIGINT), int(signal.SIGTERM), int(signal.SIGHUP)} & set(t_info['mask']))
assert subprocess.run([sys.executable, str(helper), 'gate', 'test.own.cancel', '--', 'true'], env=c_env, cwd=workrepo).returncode == 0
begun_oc = time.monotonic(); oc_proc.send_signal(signal.SIGTERM)
assert oc_proc.wait() in (-int(signal.SIGTERM), 128 + int(signal.SIGTERM)) and (time.monotonic() - begun_oc) < 2.0
for dead_pid in (t_info['pid'], t_info['sub_pid']):
    while True:
        try: os.kill(dead_pid, 0); time.sleep(0.02)
        except ProcessLookupError: break
    assert time.monotonic() - begun_oc < 25, f'bookkeeping pid {dead_pid} survived PID SIGTERM'  # fixed-wait: negative-assertion - the TERMed bookkeeping must not live out its own 30s sleep
for eid in ('nb1', 'nb2'): subprocess.run([sys.executable, str(helper), 'timeout', 'fl-nobf', '1000', '--event-id', eid], env=c_env, cwd=workrepo, check=True, capture_output=True)
(cancel_home / 'data/command-durations.jsonl').unlink(); (cancel_home / 'config/fleet-ledger').touch()
for eid in ('nb3', 'nb4'): subprocess.run([sys.executable, str(helper), 'timeout', 'fl-nobf', '1000', '--event-id', eid], env=c_env, cwd=workrepo, check=True, capture_output=True)
assert not (cancel_home / 'state/fleet-ledger.jsonl').exists()
(cancel_home / 'data/command-durations.jsonl').unlink()
for eid in ('nb5', 'nb6'): r_f4 = subprocess.run([sys.executable, str(helper), 'timeout', 'fl-nobf', '1000', '--event-id', eid], env=dict(c_env, FM_TEST_FAIL_SHOW='1'), cwd=workrepo, capture_output=True, text=True)
assert r_f4.returncode != 0 and 'could not be inspected' in (r_f4.stdout + r_f4.stderr) and not (cancel_home / 'state/fleet-ledger.jsonl').exists()
fl_id, tr_id, ro_id = ('fm-timeout-' + dur_mod.hashlib.sha256((dur_mod.HOST + '\0workrepo\0' + k).encode()).hexdigest()[:16] for k in ('fl-repair', 'fl-trunc', 'fl-rostate'))
(cancel_home / 'state/fleet-ledger.jsonl').write_text(json.dumps({'event': 'task.filed', 'task': fl_id, 'repo': 'stale'}) + '\n')
subprocess.run([sys.executable, str(helper), 'timeout', 'fl-repair', '1000', '--event-id', 'r1'], env=c_env, cwd=workrepo, check=True, capture_output=True)
assert subprocess.run([sys.executable, str(helper), 'timeout', 'fl-repair', '1000', '--event-id', 'r2'], env=dict(c_env, FM_TEST_FAIL_SHOW_EXISTING='1'), cwd=workrepo, capture_output=True).returncode != 0 and (cancel_home / f'data/.timeout-filing-{fl_id}.json').is_file()
r2b = subprocess.run([sys.executable, str(helper), 'timeout', 'fl-repair', '1000', '--event-id', 'r2b'], env=dict(c_env, FM_TEST_FAIL_LEDGER='1'), cwd=workrepo, capture_output=True, text=True)
assert r2b.returncode == 0 and 'fm-fleet-ledger:' in r2b.stderr and (cancel_home / f'data/.timeout-filing-{fl_id}.json').is_file()
subprocess.run([sys.executable, str(helper), 'timeout', 'fl-repair', '1000', '--event-id', 'r3'], env=c_env, cwd=workrepo, check=True, capture_output=True)
assert not (cancel_home / f'data/.timeout-filing-{fl_id}.json').exists() and [r.get('repo') for r in (json.loads(ln) for ln in (cancel_home / 'state/fleet-ledger.jsonl').read_text().splitlines() if ln.strip()) if r.get('event') == 'task.filed' and r.get('task') == fl_id] == ['stale', 'firstmate']
for eid in ('t1', 't2', 't3'): subprocess.run([sys.executable, str(helper), 'timeout', 'fl-trunc', '1000', '--event-id', eid], env=c_env, cwd=workrepo, check=True, capture_output=True)
assert [r.get('repo') for r in (json.loads(ln) for ln in (cancel_home / 'state/fleet-ledger.jsonl').read_text().splitlines() if ln.strip()) if r.get('event') == 'task.filed' and r.get('task') == tr_id] == ['firstmate']
ro_st = tmp / 'ro-state'; ro_st.mkdir(mode=0o555)
try:
    for eid in ('ro1', 'ro2'): ro_r = subprocess.run([sys.executable, str(helper), 'timeout', 'fl-rostate', '1000', '--event-id', eid], env=dict(c_env, FM_STATE_OVERRIDE=str(ro_st)), cwd=workrepo, capture_output=True, text=True)
    assert ro_r.returncode == 0 and ro_id in fake_db.read_text().splitlines() and 'fm-fleet-ledger:' in ro_r.stderr
finally: ro_st.chmod(0o755)
subprocess.run([sys.executable, str(helper), 'timeout', 'fl-rostate', '1000', '--event-id', 'ro3'], env=dict(c_env, FM_STATE_OVERRIDE=str(ro_st)), cwd=workrepo, check=True, capture_output=True)
assert any(json.loads(ln).get('task') == ro_id for ln in (ro_st / 'fleet-ledger.jsonl').read_text().splitlines() if ln.strip())
PY

pass "fm-duration run --max-silent-seconds handles silence, cleanup, pre-signal snapshots, and slow samplers without touching keep-going"
