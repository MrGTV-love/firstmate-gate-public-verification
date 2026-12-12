#!/usr/bin/env bash
# Public CLI regressions for measured limits, progress-based command lifetime,
# durable repeated-timeout ownership, and the new-literal lint guard.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-duration)
export FM_DURATION_TEST_ROOT="$ROOT" FM_DURATION_TEST_TMP="$TMP_ROOT"
"$ROOT/bin/fm-proc-budget.sh" -- python3 - <<'PY'
import contextlib
import hashlib
import json
import os
import signal
from pathlib import Path
import platform
import re
import shlex
import shutil
import subprocess
import sys
import time

root = Path(os.environ['FM_DURATION_TEST_ROOT'])
tmp = Path(os.environ['FM_DURATION_TEST_TMP'])
helper = root / 'bin/fm-duration.py'
ledger = tmp / 'durations.jsonl'
env = dict(os.environ, FM_DURATION_FILE=str(ledger), FM_HOME=str(tmp), FM_DATA_OVERRIDE=str(tmp / 'data'), FM_CONFIG_OVERRIDE=str(tmp / 'config'), FM_STATE_OVERRIDE=str(tmp / 'state'),
           FM_CPU_POOL_DIR=str(tmp / 'cpu-pool'))
# A test.* run takes a CPU pass, so no case may reach the host's real pool or inherit an outer runner's pass.
env.pop('FM_CPU_PASS_HELD', None)
# Nor may it inherit the slots an outer runner holds: a gate that finds one counts as nested, at a deeper level.
env.pop('FM_TEST_SLOT_HELD', None)
env.pop('FM_TEST_SLOT_PIDS', None)
env.pop('FM_CPU_PASS_TOKENS', None)
for name in ('data', 'config', 'state'):
    (tmp / name).mkdir()
(tmp / 'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')


def make_repo(name, origin=None):
    path = tmp / name
    path.mkdir()
    subprocess.run(['git', 'init', '-q', str(path)], check=True)
    if origin:
        subprocess.run(['git', '-C', str(path), 'remote', 'add', 'origin', origin], check=True)
    return path


workrepo = make_repo('work-x', 'git@github.com:acme/widgets.git')
REPO = 'acme/widgets'


def cli(*args, expected=0, tool=helper, cwd=None):
    result = subprocess.run([sys.executable, str(tool), *map(str, args)], env=env, cwd=cwd or workrepo, capture_output=True, text=True)
    assert result.returncode == expected, (args, result.returncode, result.stdout, result.stderr)
    return result


def rows():
    return [json.loads(line) for line in ledger.read_text().splitlines()]


def write_rows(rows_to_add, path=None):
    with (path or ledger).open('a') as output:
        for row in rows_to_add:
            output.write(json.dumps(row) + '\n')


def sample(key, duration, code=0, **extra):
    row = dict(host=platform.node(), repo=REPO, key=key, duration_ms=duration, exit=code)
    row.update(extra)
    return row


cold = cli('limit', 'lint.full.whole', '--fallback', 30)
assert cold.stdout.strip() == '30' and '0 of 5 samples' in cold.stderr
assert cli('limit', 'uncalibrated').stdout.strip() == '0'
cli('record', 'sample', 42, 0, '--sample-id', 'once', '--load-start', '1.5')
cli('record', 'sample', 42, 0, '--sample-id', 'once')
assert len([r for r in rows() if r.get('sample_id') == 'once']) == 1
assert rows()[0]['host'] == platform.node() and rows()[0]['duration_ms'] == 42
assert rows()[0]['load_start'] == 1.5 and isinstance(rows()[0]['load_end'], float)
assert cli('path').stdout.strip() == str(ledger)

# Sample-count policy: fewer than five eligible samples keep the caller's bound.
write_rows([sample('few', 1000 * index) for index in range(1, 5)])
few = cli('limit', 'few', '--fallback', 30)
assert few.stdout.strip() == '30' and '4 of 5 samples' in few.stderr

# Independent timing-table fixture: exact ranks over every eligible sample, while
# failed/censored/uncalibrated samples and another host do not bias this host.
write_rows([sample('rank', index * 1000) for index in range(1, 101)] + [
    dict(sample('rank', 999999999), host='another-host'),
    sample('rank', 999999999, 124),
    sample('rank', 1, 1),
    sample('rank', 999999999, calibration=False),
])
assert cli('limit', 'rank', '--margin', 2).stdout.strip() == '190'
assert cli('limit', 'rank', '--percentile', 99, '--margin', 2).stdout.strip() == '198'
# A measured value can raise an explicit bound but never lower it.
assert cli('limit', 'rank', '--margin', 2, '--fallback', 30).stdout.strip() == '190'
assert cli('limit', 'rank', '--margin', 2, '--fallback', 500).stdout.strip() == '500'
cli('limit', 'rank', '--margin', 'nan', expected=2)
cli('limit', 'rank', '--fallback', -1, expected=2)

# The shell adapter keeps the caller's bound when the helper cannot read its table.
corrupt = tmp / 'corrupt.jsonl'
corrupt.write_text('{"host":\n')
adapter = subprocess.run(['bash', '-c', '. "$1/bin/fm-duration-lib.sh"; fm_duration_limit corrupt.key 30', '_', str(root)],
                         env=dict(env, FM_DURATION_FILE=str(corrupt)), capture_output=True, text=True)
assert adapter.returncode == 0 and adapter.stdout == '30\n' and 'existing fallback 30s' in adapter.stderr, adapter

sentinel = tmp / 'corrupt-ran'
unread = subprocess.run([sys.executable, str(helper), 'run', 'corrupt.run', '--', 'bash', '-c', 'echo ran > "$1"; echo child-out', '_', str(sentinel)],
                        env=dict(env, FM_DURATION_FILE=str(corrupt)), cwd=workrepo, capture_output=True, text=True)
assert unread.returncode == 0 and unread.stdout == 'child-out\n' and sentinel.read_text() == 'ran\n', unread
assert 'calibration_error' in unread.stderr and 'no measured advisory' in unread.stderr, unread

batch = subprocess.run([sys.executable, str(helper), 'record-batch'], env=env, cwd=workrepo, input='batch.a\t100\t0\t1\t1.5\t2.5\t0\nbatch.b\t200\t3\t0\t\t\t0\n', capture_output=True, text=True)
assert batch.returncode == 0, batch
batched = {r['key']: r for r in rows() if r.get('key', '').startswith('batch.')}
assert (batched['batch.a']['duration_ms'], batched['batch.a']['load_start'], batched['batch.a']['load_end'], batched['batch.a']['calibration']) == (100, 1.5, 2.5, True)
assert (batched['batch.b']['exit'], batched['batch.b']['load_end'], batched['batch.b']['calibration']) == (3, None, False)

failed = cli('run', 'consumer.failure', '--', sys.executable, '-c', 'import sys; print("stdout-result"); print("stderr-result", file=sys.stderr); sys.exit(7)', expected=7)
assert failed.stdout == 'stdout-result\n' and 'stderr-result' in failed.stderr
assert 'output_bytes=' in failed.stderr and rows()[-1]['exit'] == 7
assert rows()[-1]['load_start'] is not None and rows()[-1]['load_end'] is not None

# Simulate a read returning while a real background command remains alive.
# A sentinel controls completion, not a guessed sleep duration.
release = tmp / 'release'
code = 'import pathlib,sys; print("started", flush=True); p=pathlib.Path(sys.argv[1]);\nwhile not p.exists(): pass\nprint("completed", flush=True)'
job = subprocess.Popen([sys.executable, str(helper), 'run', 'progress.handshake', '--', sys.executable, '-c', code, str(release)], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
assert job.stdout.readline() == 'started\n'
assert job.poll() is None, 'the initial read must not stop the running job'
release.touch()
out, err = job.communicate()
assert job.returncode == 0 and out == 'completed\n' and 'progress:' in err, (job.returncode, out, err)
assert rows()[-1]['key'] == 'progress.handshake' and rows()[-1]['exit'] == 0

# Cancellation is a real signal result, not a telemetry or dead-group error.
cancel = subprocess.Popen([sys.executable, str(helper), 'run', 'consumer.cancel', '--', sys.executable, '-c', 'print("started", flush=True)\nwhile True: pass'], env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
assert cancel.stdout.readline() == 'started\n'
cancel.terminate()
cancel_out, cancel_err = cancel.communicate()
assert cancel.returncode == 143 and cancel_out == '', (cancel.returncode, cancel_out, cancel_err)

# A measured p99 x 3 is an advisory, not a kill: healthy slow work that keeps
# making progress runs to completion and the excess (3 s past the ceiling) is reported.
write_rows([sample('advisory', 1000) for _ in range(5)])
slow = cli('run', 'advisory', '--', sys.executable, '-c', 'import time; time.sleep(6)')
assert 'slower_than_usual' in slow.stderr and 'measured_ceiling=' in slow.stderr, slow.stderr
assert rows()[-1]['key'] == 'advisory' and rows()[-1]['exit'] == 0
assert not any(r.get('event') == 'timeout' and r['key'] == 'advisory' for r in rows())


def override_run(key, command, **extra):
    return subprocess.run([sys.executable, str(helper), 'run', key, '--', *command],
                          env=dict(env, **extra), cwd=workrepo, capture_output=True, text=True)


# The only extreme that stops a silent command is a real stall: no output, no
# runnable descendant and no process-tree CPU above the idle floor for the
# no-progress bound.
write_rows([sample('stall', 1) for _ in range(5)])
stalled = override_run('stall', ['sleep', '30'], FM_DURATION_NO_PROGRESS_SECS='2')
assert stalled.returncode == 124 and 'no_progress' in stalled.stderr, (stalled.returncode, stalled.stderr)
assert any(r.get('event') == 'timeout' and r['key'] == 'stall' for r in rows())

# Silence without CPU progress stops any key, including former no-mistakes.*
# keys now that the quiet-wait exemption has been removed.
quiet_wait = [sys.executable, '-c', 'import time; time.sleep(4)']
quiet_suite = override_run('test.tests/quiet.test.sh', quiet_wait, FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='60')
assert quiet_suite.returncode == 124 and 'no_progress' in quiet_suite.stderr, (quiet_suite.returncode, quiet_suite.stderr)
assert any(r.get('event') == 'timeout' and r['key'] == 'test.tests/quiet.test.sh' for r in rows())
former_quiet = override_run('no-mistakes.drive', quiet_wait, FM_DURATION_NO_PROGRESS_SECS='1', FM_DURATION_ABSOLUTE_SECS='60')
assert former_quiet.returncode == 124 and 'no_progress' in former_quiet.stderr, (former_quiet.returncode, former_quiet.stderr)
assert any(r.get('event') == 'timeout' and r['key'] == 'no-mistakes.drive' for r in rows())

# CPU growth is progress even with no output, so a busy command outlives the stall
# bound. The bound is several times the one-second CPU-time granularity of Linux
# ps, so a loaded host that gives the loop under half a core still shows growth.
busy_done = tmp / 'busy-cpu.done'
busy = override_run('busy.cpu', [sys.executable, '-c', 'import pathlib, sys, time\nend = time.monotonic() + 10\nwhile time.monotonic() < end: pass\npathlib.Path(sys.argv[1]).touch()', str(busy_done)],  # fixed-wait: pacing - a 10s CPU-burn fixture; the product's 5s stall bound is under test
                    FM_DURATION_NO_PROGRESS_SECS='5', FM_DURATION_ABSOLUTE_SECS='60')
assert busy.returncode == 0 and busy_done.exists(), busy.stderr
assert not any(r.get('event') == 'timeout' and r['key'] == 'busy.cpu' for r in rows())

# No wall-clock limit stops a command that is still producing output, however
# long it runs; the former absolute seam no longer applies.
# fixed-wait: pacing - the loud child prints 40 ticks; the test asserts it runs to completion
loud_run = override_run('loud.long', ['bash', '-c', 'for i in $(seq 40); do echo tick; sleep 0.1; done'], FM_DURATION_NO_PROGRESS_SECS='2', FM_DURATION_ABSOLUTE_SECS='1')
assert loud_run.returncode == 0 and loud_run.stdout.count('tick') == 40 and 'absolute_limit' not in loud_run.stderr, (loud_run.returncode, loud_run.stderr)
assert not any(r.get('event') == 'timeout' and r['key'] == 'loud.long' for r in rows())


def trip_snapshot(stderr, rule):
    """The snapshot file a trip line names, read from disk."""
    match = re.search(rf'^{rule}: .*snapshot=([^"]+)"$', stderr, re.M)
    assert match, (rule, stderr)
    path = Path(match.group(1))
    assert path.parent == ledger.parent / 'command-duration-trips' and path.is_file(), (path, stderr)
    return path.read_text()


# Idle CPU creep is not progress. A command blocked on a peer keeps accruing
# housekeeping CPU in its sleeping processes; the stalled C5 corpus run crept
# 0.03-0.08 s per minute and was stopped only by the 6 hour absolute limit.
# This child creeps faster (about 0.36 s per minute, a tick every two seconds,
# so any-growth would reset a 4 second clock forever) but stays under the
# 0.5 s per minute floor. It records its own CPU, pid and an argv marker; the
# environment carries another marker that the snapshot must not copy. Each
# record is written beside its file and renamed into place, so a stop that lands
# mid-write never leaves the parent an empty file.
creep = """import os, pathlib, sys, time
cpu_file, pid_file = sys.argv[1:3]
def record(path, text):
    pathlib.Path(path + '.part').write_text(text)
    os.replace(path + '.part', path)
record(pid_file, str(os.getpid()))
until = time.monotonic() + float(os.environ.get('FM_TEST_CREEP_SECS', 'inf'))
# fixed-wait: pacing - the creeping child's own lifetime, unbounded unless FM_TEST_CREEP_SECS ends it; the product's stop decides
while time.monotonic() < until:
    mark = time.process_time()
    while time.process_time() - mark < 0.003:
        pass
    record(cpu_file, repr(time.process_time()))
    time.sleep(0.5)
"""


def creep_run(key, case, **extra):
    cpu_file, pid_file = tmp / f'{case}.cpu', tmp / f'{case}.pid'
    begun = time.monotonic()
    # The child runs under an argv[0] marker as well as a later argv marker.
    result = subprocess.run([sys.executable, str(helper), 'run', key, '--', 'bash', '-c', 'exec -a MARKER_ARGV0_c5creep "$0" "$@"',
                             sys.executable, '-c', creep, str(cpu_file), str(pid_file), 'MARKER_ARGV_c5creep'],
                            env=dict(env, FM_TEST_SNAPSHOT_SECRET='MARKER_ENV_c5creep', **extra), cwd=workrepo, capture_output=True, text=True)
    elapsed = time.monotonic() - begun
    child_cpu = float(cpu_file.read_text()) if cpu_file.exists() else 0.0
    child_pid = int(pid_file.read_text())
    with contextlib.suppress(ProcessLookupError):
        os.kill(child_pid, 0)
        raise AssertionError(f'{key}: creeping child {child_pid} outlived its run')
    return result, elapsed, child_cpu, child_pid


crept, crept_elapsed, crept_cpu, crept_pid = creep_run('creep.stall', 'creep', FM_DURATION_NO_PROGRESS_SECS='4', FM_DURATION_ABSOLUTE_SECS='60')
assert crept.returncode == 124 and 'no_progress' in crept.stderr and 'absolute_limit' not in crept.stderr, (crept.returncode, crept.stderr)
assert crept_elapsed < 30, f'idle CPU creep held off the no-progress stop: {crept_elapsed:.1f}s'
# Precondition: the creep really grew the child's CPU, yet the run (shorter than
# the 60 s window) gained less than the 0.5 s floor in total, startup included.
assert 0.02 <= crept_cpu < 0.5, (crept_cpu, crept_elapsed)
assert any(r.get('event') == 'timeout' and r['key'] == 'creep.stall' for r in rows())
snapshot = trip_snapshot(crept.stderr, 'no_progress')
assert 'rule: no_progress' in snapshot and 'columns: pid ppid stat cpu elapsed comm' in snapshot, snapshot
assert any(line.split()[0] == str(crept_pid) for line in snapshot.splitlines() if line[:1].isdigit()), (crept_pid, snapshot)
assert not any(marker in snapshot for marker in ('MARKER_ARGV0_c5creep', 'MARKER_ARGV_c5creep', 'MARKER_ENV_c5creep')), snapshot

# Missing telemetry is never a stall: with no complete CPU sample the creeping
# child is not stopped and runs to completion.
blind_modules = tmp / 'blind-modules'
blind_modules.mkdir()
(blind_modules / 'ctypes.py').write_text('raise ImportError("fixture: ctypes unavailable")\n')
(blind_modules / 'sitecustomize.py').write_text('import sys\nsys.platform = "darwin"\n')
blind, blind_elapsed, _, _ = creep_run('creep.blind', 'blind-creep', FM_DURATION_NO_PROGRESS_SECS='2', FM_TEST_CREEP_SECS='6',
                                       PYTHONPATH=str(blind_modules), FM_PROC_ROOT_OVERRIDE=str(tmp / 'no-proc'))
assert blind.returncode == 0 and 'no_progress' not in blind.stderr, (blind.returncode, blind.stderr)
assert 'cpu_telemetry_unavailable' in blind.stderr and blind_elapsed >= 6, (blind_elapsed, blind.stderr)

# Output alone is progress: a slow child that prints each second and uses
# almost no CPU outlives a 3 second no-progress bound.
slow_done = tmp / 'slow-output.done'
slow_output = override_run('slow.output', [sys.executable, '-c', 'import pathlib, sys, time\nfor i in range(8):\n    print(i, flush=True)\n    time.sleep(1)\npathlib.Path(sys.argv[1]).touch()', str(slow_done)],
                           FM_DURATION_NO_PROGRESS_SECS='3', FM_DURATION_ABSOLUTE_SECS='60')
assert slow_output.returncode == 0 and 'no_progress' not in slow_output.stderr and slow_done.exists(), (slow_output.returncode, slow_output.stderr)

# A stop never starts a fixed kill clock. The cleanup a stop asks for runs for as
# long as it keeps making progress, however long that is; it is killed only when
# it goes silent for the no-progress interval or has run for the absolute limit.
# These cases run the helper under a clock that runs 30 times fast, so a cleanup
# of 90 scaled seconds, longer than any minute-scale kill clock, takes 3 real ones.
scaled_clock = tmp / 'scaled-clock-run.py'
scaled_clock.write_text("""import importlib.util, sys, time
real = time.monotonic
time.monotonic = lambda: real() * 30
spec = importlib.util.spec_from_file_location('fm_duration', sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules['fm_duration'] = module
spec.loader.exec_module(module)
sys.argv = sys.argv[1:]
sys.exit(module.main())
""")

# The C5 shape: a real CPU burst, then creep. The burst is progress while it is
# inside the trailing window; once the window slides past it the creep alone
# is idle. Under a 10x clock the 60 s window is 6 real seconds, about six CPU
# samples (one per real second), and the 30 s bound 3, so the stop lands about
# nine real seconds after the 3 s burst ends; a window that never slid past the
# burst would never stop the run.
tenfold_clock = tmp / 'tenfold-clock-run.py'
tenfold_clock.write_text(scaled_clock.read_text().replace('real() * 30', 'real() * 10'))
burst = creep.replace('while time.monotonic() < until:', 'while time.process_time() < 3:\n    pass\nwhile time.monotonic() < until:', 1)  # fixed-wait: pacing - rewrites the creep child's loop text, not a wait
assert burst != creep, 'the burst child no longer derives from the creep loop'
burst_cpu, burst_pid = tmp / 'burst.cpu', tmp / 'burst.pid'
begun = time.monotonic()
bursted = subprocess.run([sys.executable, str(tenfold_clock), str(helper), 'run', 'creep.burst', '--', sys.executable, '-c', burst, str(burst_cpu), str(burst_pid)],
                         env=dict(env, FM_DURATION_NO_PROGRESS_SECS='30', FM_DURATION_ABSOLUTE_SECS='600'), cwd=workrepo, capture_output=True, text=True)
bursted_elapsed = time.monotonic() - begun
assert bursted.returncode == 124 and 'no_progress' in bursted.stderr and 'absolute_limit' not in bursted.stderr, (bursted.returncode, bursted.stderr)
assert bursted_elapsed < 40, f'a past CPU burst held off the no-progress stop: {bursted_elapsed:.1f}s'
assert float(burst_cpu.read_text()) >= 3, burst_cpu.read_text()

# The floor's value is decided at its edge: under the same 10x clock a silent
# child at about 5% of a core (about 0.3 s per 6 real second window) is idle,
# while one at about 20% (about 1.2 s per window) is working and finishes.
duty = """import pathlib, sys, time
share, seconds, done = float(sys.argv[1]), float(sys.argv[2]), pathlib.Path(sys.argv[3])
end = time.monotonic() + seconds
while time.monotonic() < end:  # fixed-wait: pacing - a duty-cycle fixture that works for its stated seconds
    mark = time.process_time()
    while time.process_time() - mark < share * 0.1:
        pass
    time.sleep(0.1 * (1 - share))
done.touch()
"""
# A sampler wrapper for the telemetry cases: FM_TEST_CLOCK scales the clock,
# FM_TEST_BLIND=FROM:TO blinds tree_cpu between those real seconds after
# start, FM_TEST_BLIND_PERIOD=P:B blinds the first B real seconds of every P,
# FM_TEST_BLIND_WHEN=PATH blinds it once PATH exists,
# FM_TEST_NOT_RUNNABLE hides runnable state so CPU alone decides, and
# FM_TEST_PLATFORM stands in for sys.platform after the module has loaded.
sampler = tmp / 'sampler-run.py'
sampler.write_text("""import importlib.util, os, sys, time
real = time.monotonic
start = real()
factor = float(os.environ.get('FM_TEST_CLOCK', '1'))
time.monotonic = lambda: real() * factor
spec = importlib.util.spec_from_file_location('fm_duration', sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules['fm_duration'] = module
spec.loader.exec_module(module)
blind_from, blind_to = map(float, os.environ.get('FM_TEST_BLIND', '-1:-1').split(':'))
period, blind_part = map(float, os.environ.get('FM_TEST_BLIND_PERIOD', '0:0').split(':'))
blind_when = os.environ.get('FM_TEST_BLIND_WHEN')
if os.environ.get('FM_TEST_PLATFORM'):
    sys.platform = os.environ['FM_TEST_PLATFORM']
sampled = module.tree_cpu
def tree_cpu(pid, observed):
    cpu, runnable = sampled(pid, observed)
    at = real() - start
    if blind_from <= at < blind_to or (period and at % period < blind_part) or (blind_when and os.path.exists(blind_when)):
        return None, False
    return cpu, runnable and not os.environ.get('FM_TEST_NOT_RUNNABLE')
module.tree_cpu = tree_cpu
sys.argv = sys.argv[1:]
sys.exit(module.main())
""")


def sampler_run(key, program, args, **extra):
    begun = time.monotonic()
    result = subprocess.run([sys.executable, str(sampler), str(helper), 'run', key, '--', sys.executable, '-c', program, *map(str, args)],
                            env=dict(env, FM_TEST_NOT_RUNNABLE='1', **extra), cwd=workrepo, capture_output=True, text=True)
    return result, time.monotonic() - begun


# CPU alone keeps a bursty silent child alive: runnable state is hidden at
# every sample, and a 40% duty cycle stays well above the floor.
bursty_done = tmp / 'bursty.done'
bursty, _ = sampler_run('busy.bursty', duty, ['0.4', '12', bursty_done], FM_DURATION_NO_PROGRESS_SECS='4', FM_DURATION_ABSOLUTE_SECS='60')
assert bursty.returncode == 0 and 'no_progress' not in bursty.stderr and bursty_done.exists(), (bursty.returncode, bursty.stderr)

for share, key, trips in (('0.05', 'duty.below-floor', True), ('0.2', 'duty.above-floor', False)):
    done = tmp / f'{key}.done'
    begun = time.monotonic()
    duty_run = subprocess.run([sys.executable, str(tenfold_clock), str(helper), 'run', key, '--', sys.executable, '-c', duty, share, '15', str(done)],
                              env=dict(env, FM_DURATION_NO_PROGRESS_SECS='30', FM_DURATION_ABSOLUTE_SECS='600'), cwd=workrepo, capture_output=True, text=True)
    duty_elapsed = time.monotonic() - begun
    if trips:
        assert duty_run.returncode == 124 and 'no_progress' in duty_run.stderr and not done.exists(), (key, duty_run.returncode, duty_run.stderr)
        assert duty_elapsed < 14, f'{key}: a child below the floor was not stopped: {duty_elapsed:.1f}s'
    else:
        assert duty_run.returncode == 0 and 'no_progress' not in duty_run.stderr and done.exists(), (key, duty_run.returncode, duty_run.stderr)

# A blind stretch from the start is not idle time: blinded for 12 real
# seconds (120 scaled, twice the bound) and then sighted, a silent 40% child
# is not stopped and finishes.
start_done = tmp / 'blind-start.done'
from_start, _ = sampler_run('creep.blind-start', duty, ['0.4', '18', start_done], FM_TEST_CLOCK='10', FM_TEST_BLIND='0:12',
                            FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='600')
assert from_start.returncode == 0 and 'no_progress' not in from_start.stderr and start_done.exists(), (from_start.returncode, from_start.stderr)

# A blind gap after a valid sample is not idle time either. A silent child at
# about 40% of a core is blinded from 2 to 12 real seconds under a 10x clock, a
# gap of 100 scaled seconds, longer than the 60 s window and the 60 s bound.
# The gap pauses the clock and its CPU is not credited; once samples return the
# child is sighted above the floor, so it is not stopped and finishes at 18
# real seconds.
blind_done, blind_cpu = tmp / 'blind-gap.done', tmp / 'blind-gap.cpu'
gap_child = duty.replace('done.touch()', 'done.touch()\npathlib.Path(sys.argv[4]).write_text(repr(time.process_time()))')
gap, gap_elapsed = sampler_run('creep.blind-gap', gap_child, ['0.4', '18', blind_done, blind_cpu], FM_TEST_CLOCK='10', FM_TEST_BLIND='2:12',
                               FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='600')
assert gap.returncode == 0 and 'no_progress' not in gap.stderr and blind_done.exists(), (gap.returncode, gap.stderr)
assert 'cpu_telemetry_unavailable' in gap.stderr and float(blind_cpu.read_text()) >= 3, (gap.stderr, blind_cpu.read_text() if blind_cpu.exists() else None)

# Nor is a gap progress: a silent 7% child (about 0.42 s per 6 real second
# window, under the floor) is blinded for the first 12 s of every 15, so each
# gap gains about 0.84 s. Counted over sighted time only, the 6 real second
# bound is reached during the second sighted stretch; crediting the gaps would
# hold it to the absolute limit.
gaps_done = tmp / 'blind-gaps.done'
gapped, gapped_elapsed = sampler_run('creep.blind-gaps', duty, ['0.07', '80', gaps_done], FM_TEST_CLOCK='10', FM_TEST_BLIND_PERIOD='15:12',
                                     FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_ABSOLUTE_SECS='600')
assert gapped.returncode == 124 and 'no_progress' in gapped.stderr and 'absolute_limit' not in gapped.stderr, (gapped.returncode, gapped.stderr)
assert 20 <= gapped_elapsed < 50 and not gaps_done.exists(), f'a gapped sub-floor tree was not stopped on sighted time: {gapped_elapsed:.1f}s'

# A TERM cleanup is judged by the same floor: one that creeps below it is
# killed after the no-progress interval, one that works above it finishes.
cleanup = """import pathlib, signal, sys, time
ready, done, share, seconds = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]), float(sys.argv[3]), float(sys.argv[4])
def work(signum, frame):
    end = time.monotonic() + seconds
    while time.monotonic() < end:  # fixed-wait: pacing - a duty-cycle cleanup fixture that works for its stated seconds
        mark = time.process_time()
        while time.process_time() - mark < share * 0.1:
            pass
        time.sleep(0.1 * (1 - share))
    done.touch()
    sys.exit(0)
signal.signal(signal.SIGTERM, work)
ready.touch()
while True:
    print('working', flush=True)
    time.sleep(0.2)
"""
for share, seconds, key, killed in (('0.05', '3600', 'cleanup.creep-below', True), ('0.4', '8', 'cleanup.work-above', False)):
    ready, done = tmp / f'{key}.ready', tmp / f'{key}.done'
    job = subprocess.Popen([sys.executable, str(sampler), str(helper), 'run', key, '--', sys.executable, '-c', cleanup, str(ready), str(done), share, seconds],
                           env=dict(env, FM_TEST_CLOCK='10', FM_TEST_NOT_RUNNABLE='1', FM_DURATION_NO_PROGRESS_SECS='30', FM_DURATION_ABSOLUTE_SECS='6000'),
                           cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
    while not ready.exists():
        assert job.poll() is None, f'{key}: the child never became ready'
        time.sleep(0.05)
    job.terminate()
    signalled = time.monotonic()
    try:
        job.communicate(timeout=25 if killed else None)  # fixed-wait: product-timeout - only the creeping case keeps it, past the 20s product bound asserted below, so it only turns a hang into that failure
    except subprocess.TimeoutExpired:
        os.killpg(job.pid, signal.SIGKILL)
        job.communicate()
        raise AssertionError(f'{key}: the TERM cleanup was not killed within 25 s')
    waited = time.monotonic() - signalled
    assert job.returncode == 143, (key, job.returncode)
    if killed:
        assert 2.5 <= waited < 20 and not done.exists(), f'{key}: a cleanup creeping below the floor was not killed after the bound: {waited:.1f}s'
    else:
        assert done.exists() and waited >= 8, f'{key}: a cleanup working above the floor did not finish: {waited:.1f}s'

# A blind sample pauses the no-progress clock only before a stop. Under a 10x
# clock, a silent leader that ignores TERM (it only marks when TERM arrives)
# and goes blind once TERM arrives is killed about one bound after the stop.
term_ignorer = """import pathlib, signal, sys, time
signal.signal(signal.SIGTERM, lambda *_: pathlib.Path(sys.argv[1]).touch())
while True:
    time.sleep(1)
"""


def blind_cleanup_run(key, termed, **extra):
    result, _ = sampler_run(key, term_ignorer, [termed], FM_TEST_CLOCK='10', **extra)
    assert result.returncode == 124 and termed.exists() and 'cpu_telemetry_unavailable' in result.stderr, (key, result.returncode, result.stderr)
    return result, time.time() - termed.stat().st_mtime


# A no-progress stop whose cleanup is blind from TERM on is killed one bound
# (6 real seconds) after the stop, not held to the 60 real second cleanup limit.
after_stop, after_stop_waited = blind_cleanup_run('cleanup.blind-after-stop', tmp / 'blind-after-stop.termed',
                                                  FM_TEST_BLIND_WHEN=str(tmp / 'blind-after-stop.termed'),
                                                  FM_DURATION_NO_PROGRESS_SECS='60', FM_DURATION_CLEANUP_SECS='600')
assert 'no_progress' in after_stop.stderr and 'absolute_limit' not in after_stop.stderr, after_stop.stderr
assert 5 <= after_stop_waited < 30, f'a cleanup blind after a no-progress stop was not killed one bound after it: {after_stop_waited:.1f}s'

# A refused table location is named as refused, not as recording turned off.
refused_repo = make_repo('refused-table')
refused = subprocess.run([sys.executable, str(helper), 'run', 'snapshot.refused', '--', 'sleep', '30'],
                         env=dict(env, FM_DURATION_FILE=str(refused_repo / 'durations.jsonl'), FM_DURATION_NO_PROGRESS_SECS='2'),
                         cwd=workrepo, capture_output=True, text=True)
assert 'snapshot=unavailable (recording refused; rows on stderr)' in refused.stderr, refused.stderr

# The snapshot's process table survives a ps that rejects ucomm (busybox), keeps
# at most 200 rows, keeps the newest 100 snapshots, and goes to stderr when
# recording is off.
no_ucomm = tmp / 'no-ucomm-bin'
no_ucomm.mkdir()
real_ps = shutil.which('ps')
(no_ucomm / 'ps').write_text(f'#!/usr/bin/env bash\ncase "$*" in *ucomm*) echo "ps: bad -o argument ucomm" >&2; exit 1 ;; esac\nexec {shlex.quote(real_ps)} "$@"\n')
(no_ucomm / 'ps').chmod(0o755)
sleeper = 'import os, pathlib, sys, time\npathlib.Path(sys.argv[1] + ".part").write_text(str(os.getpid()))\nos.replace(sys.argv[1] + ".part", sys.argv[1])\ntime.sleep(60)'
fallback_pid = tmp / 'no-ucomm.pid'
fallback = subprocess.run([sys.executable, str(helper), 'run', 'snapshot.no-ucomm', '--', sys.executable, '-c', sleeper, str(fallback_pid)],
                          env=dict(env, PATH=f'{no_ucomm}:{env["PATH"]}', FM_DURATION_NO_PROGRESS_SECS='3'), cwd=workrepo, capture_output=True, text=True)
fallback_snapshot = trip_snapshot(fallback.stderr, 'no_progress')
assert 'process table unavailable' not in fallback_snapshot, fallback_snapshot
assert any(line.split()[0] == fallback_pid.read_text() for line in fallback_snapshot.splitlines() if line[:1].isdigit()), fallback_snapshot

# Off Darwin the fallback is comm, the kernel name there: with sys.platform
# standing in as linux and ucomm rejected, the row still carries a name.
linux_pid = tmp / 'linux-comm.pid'
linux = subprocess.run([sys.executable, str(sampler), str(helper), 'run', 'snapshot.linux-comm', '--', sys.executable, '-c', sleeper, str(linux_pid)],
                       env=dict(env, PATH=f'{no_ucomm}:{env["PATH"]}', FM_TEST_PLATFORM='linux', FM_DURATION_NO_PROGRESS_SECS='3'),
                       cwd=workrepo, capture_output=True, text=True)
linux_snapshot = trip_snapshot(linux.stderr, 'no_progress')
linux_row = next(line.split() for line in linux_snapshot.splitlines() if line[:1].isdigit() and line.split()[0] == linux_pid.read_text())
assert len(linux_row) >= 6 and linux_row[5] != '-', (linux_row, linux_snapshot)

# A ps name column that is not valid UTF-8 (Darwin cuts p_comm at 16 bytes, which
# can split a multibyte name) leaves the table unavailable and never skips the stop.
undecodable_bin = tmp / 'undecodable-ps-bin'
undecodable_bin.mkdir()
(undecodable_bin / 'ps').write_text(f'#!/usr/bin/env bash\ncase "$*" in *ucomm*) {shlex.quote(real_ps)} "$@"; printf \'1 0 1 S 0:00.00 00:01 bad\\377name\\n\'; exit 0 ;; esac\n'
                                    f'exec {shlex.quote(real_ps)} "$@"\n')
(undecodable_bin / 'ps').chmod(0o755)
termed = tmp / 'undecodable.termed'
trapped_sleeper = 'import pathlib, signal, sys, time\ndef on_term(*_):\n    pathlib.Path(sys.argv[1]).touch()\n    sys.exit(0)\nsignal.signal(signal.SIGTERM, on_term)\ntime.sleep(60)'
undecodable = subprocess.run([sys.executable, str(helper), 'run', 'snapshot.undecodable', '--', sys.executable, '-c', trapped_sleeper, str(termed)],
                             env=dict(env, PATH=f'{undecodable_bin}:{env["PATH"]}', FM_DURATION_NO_PROGRESS_SECS='2', FM_DURATION_ABSOLUTE_SECS='60'),
                             cwd=workrepo, capture_output=True, text=True)
assert undecodable.returncode == 124 and 'absolute_limit' not in undecodable.stderr, (undecodable.returncode, undecodable.stderr)
assert termed.exists(), f'the stop skipped TERM before KILL: {undecodable.stderr}'
assert 'process table unavailable' in trip_snapshot(undecodable.stderr, 'no_progress'), undecodable.stderr
assert any(r.get('event') == 'timeout' and r['key'] == 'snapshot.undecodable' for r in rows())

many = subprocess.run([sys.executable, str(helper), 'run', 'snapshot.rows', '--', 'bash', '-c', 'for i in $(seq 1 210); do sleep 60 & done; wait'],  # fixed-wait: pacing - spawns 210 sleepers for the snapshot; the product's 4s no-progress bound decides
                      env=dict(env, FM_DURATION_NO_PROGRESS_SECS='4'), cwd=workrepo, capture_output=True, text=True)
rows_snapshot = trip_snapshot(many.stderr, 'no_progress')
process_rows = [line for line in rows_snapshot.splitlines() if line[:1].isdigit()]
truncated = re.search(r'^truncated: (\d+) more rows$', rows_snapshot, re.M)
assert len(process_rows) == 200 and truncated and int(truncated.group(1)) >= 10, (len(process_rows), rows_snapshot[-300:])

keep_table = tmp / 'keep' / 'durations.jsonl'
trips = keep_table.parent / 'command-duration-trips'
trips.mkdir(parents=True)
for index in range(105):
    old = trips / f'old.{index:03d}.txt'
    old.write_text('old\n')
    os.utime(old, (1_000_000 + index, 1_000_000 + index))
kept = subprocess.run([sys.executable, str(helper), 'run', 'snapshot.keep', '--', 'sleep', '30'],
                      env=dict(env, FM_DURATION_FILE=str(keep_table), FM_DURATION_NO_PROGRESS_SECS='2'), cwd=workrepo, capture_output=True, text=True)
newest = re.search(r'snapshot=([^"]+)"', kept.stderr).group(1)
remaining = sorted(path.name for path in trips.glob('*.txt'))
assert len(remaining) == 100 and Path(newest).name in remaining, (len(remaining), newest)
assert not any(f'old.{index:03d}.txt' in remaining for index in range(6)) and 'old.006.txt' in remaining, remaining[:8]

off = subprocess.run([sys.executable, str(helper), 'run', 'snapshot.off', '--', sys.executable, '-c', sleeper, str(tmp / 'off.pid')],
                     env=dict(env, FM_DURATION_FILE='off', FM_DURATION_NO_PROGRESS_SECS='2'), cwd=workrepo, capture_output=True, text=True)
assert 'snapshot=unavailable (recording is off; rows on stderr)' in off.stderr, off.stderr
assert 'columns: pid ppid stat cpu elapsed comm' in off.stderr, off.stderr
assert any(line.split()[0] == (tmp / 'off.pid').read_text() for line in off.stderr.splitlines() if line[:1].isdigit()), off.stderr


def wait_for(path):
    while not path.exists():
        time.sleep(0.05)


productive_cleanup = """import pathlib, signal, sys, time
ready, done = map(pathlib.Path, sys.argv[1:3])
def cleanup(signum, frame):
    for _ in range(12):  # fixed-wait: pacing - a cleanup that prints 12 steady progress lines
        print('cleaning', flush=True)
        time.sleep(0.25)
    done.touch()
    sys.exit(0)
signal.signal(signal.SIGTERM, cleanup)
ready.touch()
while True:
    print('working', flush=True)
    time.sleep(0.2)
"""
ready, done = tmp / 'productive.ready', tmp / 'productive.done'
job = subprocess.Popen([sys.executable, str(scaled_clock), str(helper), 'run', 'cleanup.productive', '--', sys.executable, '-c', productive_cleanup, str(ready), str(done)],
                       env=env, cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
wait_for(ready)
job.terminate()
out, err = job.communicate()
assert job.returncode == 143 and done.exists() and out.count('cleaning') == 12, (job.returncode, done.exists(), out, err)

silent_cleanup = """import pathlib, signal, sys, time
ready, started = map(pathlib.Path, sys.argv[1:3])
def cleanup(signum, frame):
    started.touch()
    time.sleep(60)
signal.signal(signal.SIGTERM, cleanup)
ready.touch()
while True:
    print('working', flush=True)
    time.sleep(0.2)
"""
ready, started = tmp / 'silent.ready', tmp / 'silent.started'
job = subprocess.Popen([sys.executable, str(helper), 'run', 'cleanup.silent', '--', sys.executable, '-c', silent_cleanup, str(ready), str(started)],
                       env=dict(env, FM_DURATION_NO_PROGRESS_SECS='3'), cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
wait_for(ready)
job.terminate()
signalled = time.monotonic()
job.communicate()
waited = time.monotonic() - signalled
assert job.returncode == 143 and started.exists(), (job.returncode, started.exists())
assert 2.5 <= waited < 30, f'a cleanup silent for the no-progress interval must be killed after it, not at once or never: {waited:.1f}s'

ignores_term = 'import signal, time\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\ntime.sleep(60)'
begun = time.monotonic()
stuck = override_run('cleanup.ignored', [sys.executable, '-c', ignores_term], FM_DURATION_NO_PROGRESS_SECS='2')
waited = time.monotonic() - begun
assert stuck.returncode == 124 and 'no_progress' in stuck.stderr, (stuck.returncode, stuck.stderr)
assert 3.5 <= waited < 30, f'a leader silent through its own no-progress stop gets one more interval before the kill: {waited:.1f}s'
assert any(r.get('event') == 'timeout' and r['key'] == 'cleanup.ignored' for r in rows())

# A stop that a forwarded signal began, against a leader that ignores TERM and
# keeps printing, is killed once the cleanup has run for the cleanup limit.
ignores_term_loud = 'import pathlib, signal, sys, time\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\npathlib.Path(sys.argv[1]).touch()\nwhile True:\n    print("tick", flush=True)\n    time.sleep(0.2)'
loud_ready = tmp / 'cleanup-loud.ready'
loud = subprocess.Popen([sys.executable, str(helper), 'run', 'cleanup.loud', '--', sys.executable, '-c', ignores_term_loud, str(loud_ready)],
                        env=dict(env, FM_DURATION_CLEANUP_SECS='3'), cwd=workrepo, stdout=subprocess.DEVNULL, stderr=subprocess.PIPE, text=True)
wait_for(loud_ready)
loud.terminate()
begun = time.monotonic()
loud.communicate()
waited = time.monotonic() - begun
assert loud.returncode != 0, loud.returncode
assert 2.5 <= waited < 30, f'output-producing cleanup is killed once it has run for the cleanup limit: {waited:.1f}s'

# Darwin answers a repeated killpg on a group that is still exiting with EPERM.
# The stall kill is therefore sent once and then awaited. This stub holds the
# first SIGKILL back for 2.5 seconds and answers every SIGKILL sent before it
# lands with EPERM, as a loaded Mac does while the group exits.
eperm_clock = tmp / 'eperm-killpg-run.py'
eperm_clock.write_text("""import importlib.util, os, signal, sys, threading
real_killpg = os.killpg
lock = threading.Lock()
state = {'held': False, 'landed': False}
def land(pgid):
    real_killpg(pgid, signal.SIGKILL)
    with lock:
        state['landed'] = True
def killpg(pgid, sig):
    if sig == signal.SIGKILL:
        with lock:
            if state['landed']:
                return real_killpg(pgid, sig)
            if state['held']:
                raise PermissionError(1, 'Operation not permitted')
            state['held'] = True
        threading.Timer(2.5, land, (pgid,)).start()
        return None
    return real_killpg(pgid, sig)
os.killpg = killpg
spec = importlib.util.spec_from_file_location('fm_duration', sys.argv[1])
module = importlib.util.module_from_spec(spec)
sys.modules['fm_duration'] = module
spec.loader.exec_module(module)
sys.argv = sys.argv[1:]
sys.exit(module.main())
""")
exiting = subprocess.run([sys.executable, str(eperm_clock), str(helper), 'run', 'cleanup.exiting', '--', sys.executable, '-c', ignores_term],
                         env=dict(env, FM_DURATION_NO_PROGRESS_SECS='1'), cwd=workrepo, capture_output=True, text=True)
assert exiting.returncode == 124 and 'Operation not permitted' not in exiting.stdout + exiting.stderr, (exiting.returncode, exiting.stdout, exiting.stderr)
assert any(r.get('event') == 'timeout' and r['key'] == 'cleanup.exiting' for r in rows())

# After the leader is reaped, the final sweep signals a group whose last member
# is still exiting. Darwin answers that with EPERM and ps lists the member as
# ?E. A member that is exiting can never run again, so the run keeps its
# result. A member that is still live is not accepted as gone.
sweep_clock = tmp / 'eperm-sweep-run.py'
sweep_clock.write_text("""import os, runpy, signal, subprocess, sys
real_killpg, real_run = os.killpg, subprocess.run
state = {'landed': False, 'pgid': None}
def killpg(pgid, sig):
    if sig == signal.SIGKILL:
        if state['landed']:
            state['pgid'] = pgid
            raise PermissionError(1, 'Operation not permitted')
        state['landed'] = True
    return real_killpg(pgid, sig)
def run(args, *rest, **options):
    if list(args[:3]) == ['ps', '-axo', 'pgid=,stat=']:
        member = os.environ['FM_TEST_MEMBER_STAT']
        return subprocess.CompletedProcess(args, 0, f"{os.getpgrp()} S\\n{state['pgid']} {member}\\n", '')
    return real_run(args, *rest, **options)
os.killpg, subprocess.run = killpg, run
sys.argv = sys.argv[1:]
runpy.run_path(sys.argv[0], run_name='__main__')
""")
for key, member, code in (('cleanup.sweep', '?E', 124), ('cleanup.sweep.live', 'S', 1)):
    swept = subprocess.run([sys.executable, str(sweep_clock), str(helper), 'run', key, '--', sys.executable, '-c', ignores_term],
                           env=dict(env, FM_DURATION_NO_PROGRESS_SECS='1', FM_TEST_MEMBER_STAT=member), cwd=workrepo, capture_output=True, text=True)
    assert swept.returncode == code, (key, swept.returncode, swept.stdout, swept.stderr)
    assert ('Operation not permitted' in swept.stdout + swept.stderr) == (code == 1), (key, swept.stdout, swept.stderr)
    assert any(r.get('event') == 'timeout' and r['key'] == key for r in rows()) == (code == 124)

# The leader's exit is the result even while a descendant still holds its
# streams: no wait for the descendant and no false stop.
write_rows([sample('orphan', 20000) for _ in range(5)])
for key in ('orphan', 'orphan.cold'):
    gate = tmp / (key + '.fifo')
    os.mkfifo(gate)
    leader = cli('run', key, '--', 'bash', '-c', '(read -r _ < "$1") & echo leader-done; exit 0', '_', gate)
    assert leader.stdout == 'leader-done\n'
    assert rows()[-1]['key'] == key and rows()[-1]['exit'] == 0
    assert not any(r.get('event') == 'timeout' and r['key'] == key for r in rows())
    with open(gate, 'w') as opener:
        opener.write('release\n')

# A timeout is reported by the owner of the limit, never inferred from an exit code.
for code in (124, 137, 124, 137):
    cli('record', 'inferred', 5, code)
assert not any(r.get('event') for r in rows() if r.get('key') == 'inferred')
cli('run', 'sigkilled', '--', 'bash', '-c', 'kill -9 $$', expected=137)
cli('run', 'sigkilled', '--', 'bash', '-c', 'kill -9 $$', expected=137)
assert rows()[-1]['exit'] == 137 and not any(r.get('event') for r in rows() if r.get('key') == 'sigkilled')
cli('record', 'flagged', 5, 124, '--timed-out')
assert [r['key'] for r in rows() if r.get('event') == 'timeout'].count('flagged') == 1

# Keys are scoped to the repository: another repository's slow samples, or rows
# that carry no repository, never set this repository's limit.
other = make_repo('work-y', 'https://github.com/acme/other.git')
norepo = make_repo('no-origin')
write_rows([sample('scope.lint', 40000, repo='acme/other') for _ in range(5)] + [sample('scope.lint', 40000, repo=None) for _ in range(5)])
scoped = cli('limit', 'scope.lint', '--fallback', 30)
assert scoped.stdout.strip() == '30' and '0 of 5 samples' in scoped.stderr, scoped
assert cli('limit', 'scope.lint', '--fallback', 30, cwd=other).stdout.strip() == '120'
cli('record', 'scope.lint', 7, 0, cwd=norepo)
assert rows()[-1]['repo'] == 'no-origin' and rows()[-1]['key'] == 'scope.lint'
cli('record', 'scope.lint', 7, 0, cwd=other)
assert rows()[-1]['repo'] == 'acme/other'

# A command that had no deadline keeps none: fallback 0 records and never kills.
write_rows([sample('zero.key', 1) for _ in range(5)])
assert cli('limit', 'zero.key').stdout.strip() == '1'
zero = subprocess.run(['bash', '-c', '. "$1/bin/fm-duration-lib.sh"; fm_duration_limit zero.key 0; fm_duration_timed zero.key 0 bash -c "sleep 2; echo finished"', '_', str(root)],
                      env=env, cwd=workrepo, capture_output=True, text=True)
assert zero.returncode == 0 and zero.stdout == '0\nfinished\n', zero
assert rows()[-1]['key'] == 'zero.key' and rows()[-1]['exit'] == 0 and not any(r.get('event') for r in rows() if r.get('key') == 'zero.key')

# A command's own exit 124 well inside its bound is a failed sample, never a
# timeout, in each shell caller; only a bound that actually expired is one.
self124 = subprocess.run(['bash', '-c', '. "$1/bin/fm-duration-lib.sh"; fm_duration_timed self.124 30 bash -c "exit 124"', '_', str(root)],
                         env=env, cwd=workrepo, capture_output=True, text=True)
assert self124.returncode == 124, self124
assert [(r.get('event'), r.get('timed_out')) for r in rows() if r.get('key') == 'self.124'] == [(None, False)]
runrepo = make_repo('run-x', 'git@github.com:acme/widgets.git')
(runrepo / 'bin').mkdir()
(runrepo / 'tests').mkdir()
for name in ('bin/fm-test-run.sh', 'bin/fm-duration-lib.sh', 'bin/fm-duration.py', 'bin/fm-timeout-lib.sh', 'tests/git-config-helpers.sh'):
    shutil.copy2(root / name, runrepo / name)
(runrepo / 'tests/fm-self124.test.sh').write_text('exit 124\n')
(runrepo / 'tests/fm-hang.test.sh').write_text('sleep 30\n')
for _ in range(2):
    run = subprocess.run([str(runrepo / 'bin/fm-test-run.sh'), '--per-script-timeout-secs', '1', 'tests/fm-self124.test.sh', 'tests/fm-hang.test.sh'],
                         env=env, cwd=runrepo, capture_output=True, text=True)
    assert run.returncode != 0 and 'FM_TEST_SUMMARY total=2 failed=2' in run.stdout, run
suite_rows = [(r['key'], r['exit'], r['timed_out']) for r in rows() if r.get('key', '').startswith('test.tests/fm-') and 'event' not in r]
assert suite_rows == [('test.tests/fm-self124.test.sh', 124, False), ('test.tests/fm-hang.test.sh', 124, True)] * 2, suite_rows
events = [r['key'] for r in rows() if r.get('event') == 'timeout' and r.get('key', '').startswith('test.tests/fm-')]
assert events == ['test.tests/fm-hang.test.sh'] * 2, events

def hold_slot(key, name, run_env, cwd):
    """Start `gate KEY` around a command that signals once it runs, so the slot is certainly held."""
    ready = tmp / f'{name}.ready'
    job = subprocess.Popen([sys.executable, str(helper), 'gate', key, '--', 'bash', '-c', 'touch "$1"; exec sleep 20', '_', str(ready)], env=run_env, cwd=cwd)
    while not ready.exists():
        assert job.poll() is None, f'the holder of {key} never started'
        time.sleep(0.1)
    return job


# bin/fm-test-run.sh takes the same per-key slot around every script it runs: with the key's
# only slot held elsewhere it names the key and the holder, keeps waiting while the holder runs
# (no elapsed time admits it, the retired FM_TEST_SLOT_WAIT_SECONDS is ignored), and runs the
# script once the holder ends.
(runrepo / 'tests/fm-slot.test.sh').write_text('echo slot-script-ran\n')
slot_run_env = dict(env, FM_TEST_SLOT_DIR=str(tmp / 'runner-slots'), FM_TEST_KEY_SLOTS='1', FM_TEST_SLOT_WAIT_SECONDS='1')
slot_holder = hold_slot('test.tests/fm-slot.test.sh', 'runner-holder', slot_run_env, runrepo)
slot_run_started = time.monotonic()
slot_run = subprocess.Popen([str(runrepo / 'bin/fm-test-run.sh'), 'tests/fm-slot.test.sh'], env=slot_run_env, cwd=runrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
slot_notice = slot_run.stderr.readline()
time.sleep(1.5)  # past the retired one-second wait: the holder still runs, so the script must still be queued
assert slot_run.poll() is None, 'a waiter must not be admitted by elapsed time while the holder runs'
slot_holder.kill()
slot_holder.communicate()
slot_out, slot_err = slot_run.communicate()
slot_err = slot_notice + slot_err
slot_run_elapsed_ms = (time.monotonic() - slot_run_started) * 1000
assert slot_run.returncode == 0 and 'slot-script-ran' in slot_out, (slot_run.returncode, slot_out, slot_err)
assert 'waiting' in slot_err and 'test.tests/fm-slot.test.sh' in slot_err and f'pid={slot_holder.pid}' in slot_err, slot_err
assert 'running it without a slot' not in slot_err and 'gives up' not in slot_err, slot_err
# The seconds it queued are in neither the FM_TEST_END duration nor the test.* sample.
slot_end = re.search(r'FM_TEST_END \S+ tests/fm-slot\.test\.sh exit=0 duration_ms=(\d+)', slot_out)
slot_sample = [r for r in rows() if r.get('key') == 'test.tests/fm-slot.test.sh' and 'event' not in r][-1]
assert slot_end and int(slot_end.group(1)) <= slot_run_elapsed_ms - 1400, (slot_end, slot_run_elapsed_ms)
assert slot_sample['duration_ms'] <= slot_run_elapsed_ms - 1400, (slot_sample, slot_run_elapsed_ms)
# The load it read before the queue says nothing about the run, so the queued sample has none; a run that finds a free slot keeps its load.
assert slot_sample['load_start'] is None and slot_sample['load_end'] is not None, slot_sample
slot_free_run = subprocess.run([str(runrepo / 'bin/fm-test-run.sh'), 'tests/fm-slot.test.sh'], env=slot_run_env, cwd=runrepo, capture_output=True, text=True)
assert slot_free_run.returncode == 0 and 'waiting' not in slot_free_run.stderr, slot_free_run
slot_free_sample = [r for r in rows() if r.get('key') == 'test.tests/fm-slot.test.sh' and 'event' not in r][-1]
assert slot_free_sample['recorded_at'] != slot_sample['recorded_at'] and slot_free_sample['load_start'] is not None, (slot_free_sample, slot_sample)
print('ok - the test runner waits on a held per-key slot, names the holder, is never admitted by elapsed time, runs once the holder ends, and leaves the wait out of the sample')

# A stop sends TERM and waits for the leader: its own TERM cleanup of a child in
# a separate process group runs and leaves no survivor. The leader reports
# readiness only after installing its handler, so no startup race is possible.
def reap_owned(runner, *pid_files):
    runner.kill()
    for pid_file in pid_files:
        with contextlib.suppress(FileNotFoundError, ValueError, ProcessLookupError, PermissionError):
            os.killpg(int(pid_file.read_text()), signal.SIGKILL)
    runner.communicate()


trap_dir = tmp / 'trap'
trap_dir.mkdir()
leader = r'''
import os, pathlib, signal, subprocess, sys, time
home = pathlib.Path(sys.argv[1])
(home / 'leader.pid').write_text(str(os.getpid()))
child = subprocess.Popen([sys.executable, '-c', 'import time\nwhile True: time.sleep(1)'], start_new_session=True)
(home / 'child.pid').write_text(str(child.pid))
def on_term(sig, frame):
    os.killpg(child.pid, signal.SIGKILL)
    child.wait()
    (home / 'trap-ran').write_text('yes')
    sys.exit(0)
signal.signal(signal.SIGTERM, on_term)
print('started', flush=True)
while True:
    time.sleep(0.1)
'''
trapped = subprocess.Popen([sys.executable, str(helper), 'run', 'trapped', '--', sys.executable, '-c', leader, str(trap_dir)], env=env, cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
try:
    assert trapped.stdout.readline() == 'started\n'
    trapped.send_signal(signal.SIGTERM)
    trapped.communicate()
    assert trapped.returncode == 143, trapped.returncode
    assert (trap_dir / 'trap-ran').read_text() == 'yes'
    try:
        os.kill(int((trap_dir / 'child.pid').read_text()), 0)
        raise AssertionError('the leader\'s child group survived the runner kill')
    except ProcessLookupError:
        pass
except BaseException:
    reap_owned(trapped, trap_dir / 'leader.pid', trap_dir / 'child.pid')
    raise

# A leader that ignores TERM is killed only by a second forwarded signal.
stubborn = tmp / 'stubborn.pid'
code = 'import os, pathlib, signal, sys, time\nsignal.signal(signal.SIGTERM, signal.SIG_IGN)\npathlib.Path(sys.argv[1]).write_text(str(os.getpid()))\nprint("started", flush=True)\nwhile True: time.sleep(0.1)'
job = subprocess.Popen([sys.executable, str(helper), 'run', 'stubborn', '--', sys.executable, '-c', code, str(stubborn)], env=env, cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
try:
    assert job.stdout.readline() == 'started\n'
    job.send_signal(signal.SIGTERM)
    job.send_signal(signal.SIGINT)
    job.communicate()
    assert job.returncode in (130, 143), job.returncode
    try:
        os.kill(int(stubborn.read_text()), 0)
        raise AssertionError('the second signal did not kill the TERM-ignoring leader')
    except ProcessLookupError:
        pass
except BaseException:
    reap_owned(job, stubborn)
    raise

# Retention: once a host/key exceeds the compaction threshold, only its newest
# samples survive; timeout and filed rows are always kept.
compact_ledger = tmp / 'compact.jsonl'
write_rows([sample('busy', n) for n in range(1, 201)] + [sample('quiet', n) for n in range(1, 51)]
           + [dict(host=platform.node(), key='busy', event=event, duration_ms=1) for event in ('timeout', 'filed')], compact_ledger)
subprocess.run([sys.executable, str(helper), 'record', 'busy', '201', '0'], env=dict(env, FM_DURATION_FILE=str(compact_ledger)), cwd=workrepo, check=True, capture_output=True)
kept = [json.loads(line) for line in compact_ledger.read_text().splitlines()]
assert [r['duration_ms'] for r in kept if r['key'] == 'busy' and 'exit' in r] == list(range(102, 202))
assert len([r for r in kept if r['key'] == 'quiet']) == 50
assert sorted(r['event'] for r in kept if 'event' in r) == ['filed', 'timeout']

# The helper has no read-wait record: only a real limit is a timeout, and one alone files nothing.
cli('read-wait', 'waited', 600000, expected=2)
cli('timeout', 'waited', 600000, '--event-id', 'real')
assert [r['event'] for r in rows() if r['key'] == 'waited' and 'event' in r] == ['timeout']

# Without an owning home the code root's table is checkout-local; say so once.
checkout = tmp / 'checkout'
(checkout / 'bin').mkdir(parents=True)
shutil.copyfile(helper, checkout / 'bin/fm-duration.py')
bare = {name: value for name, value in env.items() if name not in ('FM_DURATION_FILE', 'FM_DURATION_HOME', 'FM_HOME', 'FM_DATA_OVERRIDE')}
local = subprocess.run([sys.executable, str(checkout / 'bin/fm-duration.py'), 'record', 'local', '5', '0'], env=bare, capture_output=True, text=True, check=True)
assert local.stderr.count('checkout-local and not durable') == 1
assert (checkout / 'data/command-durations.jsonl').exists()

# A firstmate tool never writes into a project copy. The caller's directory is a
# project-like git repository whose .gitignore hides *.jsonl but not the .lock,
# exactly as the reported tree was; any file the helper leaves there is a failure.
project = make_repo('project-like', 'git@github.com:acme/project.git')
(project / '.gitignore').write_text('*.jsonl\n')
subprocess.run(['git', '-C', str(project), 'add', '.gitignore'], check=True)
subprocess.run(['git', '-C', str(project), '-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '-m', 'init'], check=True)


def project_dirty():
    return subprocess.run(['git', '-C', str(project), 'status', '--porcelain', '--ignored', '-uall'],
                          capture_output=True, text=True, check=True).stdout


def from_project(*args, extra=None, **kwargs):
    environment = dict(bare, **(extra or {}))
    return subprocess.run([sys.executable, str(checkout / 'bin/fm-duration.py'), *map(str, args)],
                          env=environment, cwd=project, capture_output=True, text=True, **kwargs)


assert project_dirty() == ''
for empty in ('FM_DATA_OVERRIDE', 'FM_HOME', 'FM_DURATION_FILE', 'FM_DURATION_HOME'):
    shutil.rmtree(checkout / 'data')
    done = from_project('record', 'empty.' + empty, 7, 0, extra={empty: ''})
    assert done.returncode == 0 and 'refused' not in done.stderr, (empty, done.stdout, done.stderr)
    assert project_dirty() == '', (empty, 'an empty variable wrote into the project', project_dirty())
    assert (checkout / 'data/command-durations.jsonl').exists(), (empty, 'an empty variable is unset, so the code root records')
everything_empty = from_project('record', 'empty.all', 7, 0, extra={name: '' for name in ('FM_DATA_OVERRIDE', 'FM_HOME', 'FM_DURATION_FILE', 'FM_DURATION_HOME')})
assert everything_empty.returncode == 0 and project_dirty() == '', (everything_empty.stderr, project_dirty())
print('ok - empty home variables are unset and never resolve against the caller directory')

# A relative or in-project location refuses once, records nothing, and leaves the tree clean.
for name, value in (('FM_DATA_OVERRIDE', 'data'), ('FM_HOME', '.'), ('FM_DURATION_HOME', 'owner'), ('FM_DURATION_FILE', 'command-durations.jsonl'),
                    ('FM_DURATION_FILE', str(project / 'command-durations.jsonl')),
                    ('FM_DURATION_FILE', str(project / 'nested/dir/command-durations.jsonl'))):
    for args in (('record', 'refused', 5, 0), ('limit', 'refused', '--fallback', 9), ('timeout', 'refused', 5), ('path',)):
        done = from_project(*args, extra={name: value})
        assert done.returncode == 0, (name, value, args, done.stdout, done.stderr)
        assert done.stderr.count('refused, nothing recorded') == 1, (name, value, args, done.stderr)
        assert project_dirty() == '', (name, value, args, 'a refused location still wrote into the project', project_dirty())
        if args[0] == 'limit':
            assert done.stdout.strip() == '9'
        if args[0] == 'path':
            assert done.stdout.strip() == 'off'
print('ok - a ledger or lock location inside a project work tree is refused without writing')

# A declared home that is a plain git work tree or a project copy is refused, whichever variable names it.
for name, value in (('FM_DURATION_HOME', str(project)), ('FM_HOME', str(project)), ('FM_DATA_OVERRIDE', str(project)),
                    ('FM_DATA_OVERRIDE', str(project / 'data')), ('FM_DURATION_HOME', str(project / 'nested/home'))):
    for args in (('record', 'plain', 5, 0), ('limit', 'plain', '--fallback', 9), ('timeout', 'plain', 5), ('path',)):
        done = from_project(*args, extra={name: value})
        assert done.returncode == 0, (name, value, args, done.stdout, done.stderr)
        assert done.stderr.count('refused, nothing recorded') == 1, (name, value, args, done.stderr)
        assert project_dirty() == '' and not (project / 'data').exists(), (name, value, args, 'a plain work tree home was written', project_dirty())
        if args[0] == 'limit':
            assert done.stdout.strip() == '9'
        if args[0] == 'path':
            assert done.stdout.strip() == 'off'
print('ok - a declared home that is a project work tree is refused without writing')

# Normal recording is unchanged: a home that is itself a firstmate git checkout keeps its table under its own data/.
git_home = make_repo('git-home')
(git_home / 'bin').mkdir()
(git_home / 'bin/fm-duration.py').write_text('')
(git_home / 'data').mkdir()
for extra in ({'FM_DURATION_HOME': str(git_home)}, {'FM_HOME': str(git_home)}, {'FM_HOME': str(git_home), 'FM_DATA_OVERRIDE': str(git_home / 'data')}):
    (git_home / 'data/command-durations.jsonl').unlink(missing_ok=True)
    done = from_project('record', 'home.key', 11, 0, extra=extra)
    assert done.returncode == 0 and 'refused' not in done.stderr, (extra, done.stderr)
    assert json.loads((git_home / 'data/command-durations.jsonl').read_text().splitlines()[0])['key'] == 'home.key'
    assert project_dirty() == ''
spread = from_project('record', 'file.key', 11, 0, extra={'FM_DURATION_FILE': str(tmp / 'explicit-outside.jsonl')})
assert spread.returncode == 0 and 'refused' not in spread.stderr and (tmp / 'explicit-outside.jsonl').exists()

# The calibration scratch file follows the same rule: a TMPDIR inside a project work tree is skipped.
inside = project / 'scratch-inside'
inside.mkdir()
calibration = from_project('run', 'calibration.key', '--', sys.executable, '-c', 'import os; print(os.environ.get("FM_DURATION_CALIBRATION_FILE", "none"))',
                           extra={'FM_DURATION_FILE': str(tmp / 'explicit-outside.jsonl'), 'TMPDIR': str(inside)})
assert calibration.returncode == 0, calibration.stderr
assert not calibration.stdout.strip().startswith(str(project)) and not calibration.stdout.strip().startswith(str(project.resolve())), calibration.stdout
assert project_dirty() == '' and not any(inside.iterdir()), (project_dirty(), list(inside.iterdir()))
print('ok - the calibration scratch file never lands in a project work tree')

if shutil.which('tasks-axi'):
    key = 'repeat.consumer'
    task = 'fm-timeout-' + hashlib.sha256((platform.node() + '\0' + REPO + '\0' + key).encode()).hexdigest()[:16]
    wrapper = root / 'bin/fm-tasks-axi.sh'
    cli('timeout', key, 120000, '--event-id', 'first')
    before = subprocess.run([str(wrapper), 'show', task, '--full'], env=env, capture_output=True, text=True)
    assert before.returncode != 0
    cli('timeout', key, 120000, '--event-id', 'first')
    cli('timeout', key, 1200000, '--event-id', 'second')
    cli('timeout', key, 1300000, '--event-id', 'third')
    after = subprocess.run([str(wrapper), 'show', task, '--full'], env=env, capture_output=True, text=True, check=True)
    assert '120000' in after.stdout and '1200000' in after.stdout
    assert len([r for r in rows() if r.get('event') == 'filed' and r.get('key') == key]) == 1
    assert len([r for r in rows() if r.get('event') == 'timeout' and r.get('key') == key]) == 3
    print('ok - real backlog owns the second timeout exactly once')
else:
    print('skip: tasks-axi not found (repeated-timeout publication)')

# A worker-shaped call: the helper runs from a disposable checkout while the
# spawn-exported owning home receives the samples and the owned backlog work.
# Closing that work and seeing the timeout recur files new work naming it.
if shutil.which('tasks-axi'):
    owner = tmp / 'owner-home'
    (owner / 'data').mkdir(parents=True)
    (owner / 'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')
    (owner / 'bin').symlink_to(root / 'bin')
    worktree = tmp / 'worker-worktree'
    (worktree / 'bin').mkdir(parents=True)
    shutil.copyfile(helper, worktree / 'bin/fm-duration.py')
    worker_env = {name: value for name, value in env.items() if name not in ('FM_DURATION_FILE', 'FM_HOME', 'FM_DATA_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_STATE_OVERRIDE')}
    worker_env['FM_DURATION_HOME'] = str(owner)

    def worker(*args):
        result = subprocess.run([sys.executable, str(worktree / 'bin/fm-duration.py'), *map(str, args)], env=worker_env, cwd=workrepo, capture_output=True, text=True)
        assert result.returncode == 0, (args, result.stdout, result.stderr)
        assert 'not durable' not in result.stderr
        return result

    key = 'worker.lint'
    first = 'fm-timeout-' + hashlib.sha256((platform.node() + '\0' + REPO + '\0' + key).encode()).hexdigest()[:16]
    for event_id in ('w1', 'w2', 'w3'):
        worker('timeout', key, 1200000, '--event-id', event_id)
    owner_rows = [json.loads(line) for line in (owner / 'data/command-durations.jsonl').read_text().splitlines()]
    assert [r['task'] for r in owner_rows if r.get('event') == 'filed'] == [first]
    assert (owner / 'data/backlog.md').read_text().count('- [ ] fm-timeout-') == 1
    assert not (worktree / 'data').exists()
    subprocess.run(['tasks-axi', 'done', first, '--note', 'limit repaired', '--keep', '5'], cwd=owner, env=dict(worker_env, TASKS_AXI_FILE=str(owner / 'data/backlog.md')), check=True, capture_output=True)
    worker('timeout', key, 1300000, '--event-id', 'w4')
    worker('timeout', key, 1300000, '--event-id', 'w5')
    owner_rows = [json.loads(line) for line in (owner / 'data/command-durations.jsonl').read_text().splitlines()]
    assert [r['task'] for r in owner_rows if r.get('event') == 'filed'] == [first, first + '-2']
    shown = subprocess.run([str(owner / 'bin/fm-tasks-axi.sh'), 'show', first + '-2', '--full'], env=dict(worker_env, FM_HOME=str(owner)), capture_output=True, text=True, check=True)
    assert 'state: queued' in shown.stdout and first in shown.stdout
    print('ok - worker timings and repeated-timeout work reach the owning home, and a recurrence after closure files new work')

# Repeated-timeout work goes to the project registered under the repository's name in
# the owning home's data/projects.md, and to firstmate when there is no such project.
if shutil.which('tasks-axi'):
    registry = '# Projects\n\n- widgets [no-mistakes] - fixture project (added 2026-10-13)\n- other thing - second project (added 2026-10-13)\n'
    unregistered = make_repo('work-z', 'git@github.com:acme/unregistered.git')

    def filed_item(name, cwd_repo, identity, key):
        home = tmp / name
        (home / 'data').mkdir(parents=True)
        (home / 'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')
        (home / 'data/projects.md').write_text(registry)
        (home / 'bin').symlink_to(root / 'bin')
        route_env = {n: v for n, v in env.items() if n not in ('FM_DURATION_FILE', 'FM_HOME', 'FM_DATA_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_STATE_OVERRIDE')}
        route_env['FM_DURATION_HOME'] = str(home)
        for event_id in ('a', 'b'):
            subprocess.run([sys.executable, str(helper), 'timeout', key, '1000', '--event-id', event_id], env=route_env, cwd=cwd_repo, check=True, capture_output=True)
        task = 'fm-timeout-' + hashlib.sha256((platform.node() + '\0' + identity + '\0' + key).encode()).hexdigest()[:16]
        return subprocess.run([str(home / 'bin/fm-tasks-axi.sh'), 'show', task, '--full'], env=dict(route_env, FM_HOME=str(home)), capture_output=True, text=True, check=True).stdout

    registered_item = filed_item('route-registered', workrepo, REPO, 'route.key')
    assert 'repo: widgets' in registered_item and 'acme/widgets route.key' in registered_item, registered_item
    fallback_item = filed_item('route-unregistered', unregistered, 'acme/unregistered', 'route.key')
    assert 'repo: firstmate' in fallback_item and 'acme/unregistered route.key' in fallback_item, fallback_item
    print('ok - repeated-timeout work routes to the registered project, else to firstmate')

# The recovery command printed when run() cannot record keeps timeout provenance only
# when the runner's own progress rule stopped the command, and replaying it records
# exactly one occurrence.
def recovery(key, leader_tail, samples):
    table = tmp / (key + '.jsonl')
    table.write_text('')
    write_rows([sample(key, 1000) for _ in range(samples)], table)
    swap = 'mv "$L" "$L.bak"; mkdir "$L"; ' + leader_tail
    failed = subprocess.run([sys.executable, str(helper), 'run', key, '--', 'bash', '-c', swap, '_'],
                            env=dict(env, FM_DURATION_FILE=str(table), L=str(table), FM_DURATION_NO_PROGRESS_SECS='2'),
                            cwd=workrepo, capture_output=True, text=True)
    assert 'recording_error' in failed.stderr, failed
    line = next(l for l in failed.stderr.splitlines() if l.startswith('help: '))
    printed = json.loads(line[len('help: '):]).split('; command result preserved')[0]
    table.rmdir()
    (tmp / (key + '.jsonl.bak')).rename(table)
    replay_env = dict(env, FM_DURATION_FILE=str(table))
    # Replay verbatim from the work repo and from the firstmate checkout; both
    # must record under the repository where the command ran.
    for cwd in (workrepo, root):
        subprocess.run(['bash', '-c', printed], env=replay_env, cwd=cwd, check=True, capture_output=True)
    recorded = [json.loads(l) for l in table.read_text().splitlines()]
    assert {r.get('repo') for r in recorded if r['key'] == key} == {REPO}, recorded
    return failed, shlex.split(printed), [r for r in recorded if r['key'] == key and r.get('sample_id')], [r for r in recorded if r.get('event') == 'timeout']

failed, command, sample_rows, timeouts = recovery('recover.ceiling', 'sleep 30', 5)
assert failed.returncode == 124 and '--timed-out' in command, command
assert len(sample_rows) == 1 and sample_rows[0]['exit'] == 124 and len(timeouts) == 1, (sample_rows, timeouts)
failed, command, sample_rows, timeouts = recovery('recover.exit124', 'exit 124', 0)
assert failed.returncode == 124 and '--timed-out' not in command, command
assert len(sample_rows) == 1 and sample_rows[0]['exit'] == 124 and timeouts == [], (sample_rows, timeouts)

# An interrupted publication must remain retryable after samples were imported.
# Use a real incompatible backlog path, then repair that prerequisite; no
# fake tasks-axi response can hide the durable retry bug.
if shutil.which('tasks-axi'):
    retry_home = tmp / 'retry-home'
    for directory in ('data', 'config', 'state'):
        (retry_home / directory).mkdir(parents=True)
    retry_backlog = retry_home / 'data/backlog.md'
    retry_backlog.mkdir()
    original_env = env
    env = dict(env, FM_HOME=str(retry_home), FM_DATA_OVERRIDE=str(retry_home / 'data'), FM_CONFIG_OVERRIDE=str(retry_home / 'config'), FM_STATE_OVERRIDE=str(retry_home / 'state'))
    cli('timeout', 'retry.key', 10000, '--event-id', 'retry1')
    cli('timeout', 'retry.key', 20000, '--event-id', 'retry2', expected=1)
    assert len([r for r in rows() if r.get('key') == 'retry.key' and r.get('event') == 'timeout']) == 2
    assert not any(r.get('key') == 'retry.key' and r.get('event') == 'filed' for r in rows())
    retry_backlog.rmdir()
    retry_backlog.write_text('## In flight\n\n## Queued\n\n## Done\n')
    cli('timeout', 'retry.key', 20000, '--event-id', 'retry2')
    assert len([r for r in rows() if r.get('key') == 'retry.key' and r.get('event') == 'timeout']) == 2
    assert len([r for r in rows() if r.get('key') == 'retry.key' and r.get('event') == 'filed']) == 1
    assert retry_backlog.read_text().count('- [ ] fm-timeout-') == 1
    env = original_env
    print('ok - a failed backlog publication is retried without duplicating events, and imports never guess a timeout')

# The guard runs as a real CLI over a committed baseline and current files.
repo = tmp / 'literal-repo'
(repo / 'bin').mkdir(parents=True)
guard = repo / 'bin/fm-duration.py'
shutil.copyfile(helper, guard)
source = repo / 'bin/example.sh'
source.write_text('#!/bin/bash\nEXISTING_TIMEOUT=15\n')
subprocess.run(['git','init','-q',str(repo)], check=True)
subprocess.run(['git','-C',str(repo),'add','.'], check=True)
subprocess.run(['git','-C',str(repo),'-c','user.name=Fixture','-c','user.email=fixture@example.invalid','commit','-qm','baseline'], check=True)
source.write_text('#!/bin/bash\n# relocated existing limit\nEXISTING_TIMEOUT=15\nNEW_TIMEOUT=12\n')
assert 'new time limit 12' in cli('check-literals','--base','HEAD',expected=1,tool=guard).stdout
source.write_text('#!/bin/bash\nEXISTING_TIMEOUT=15\n# measured: value=12 date=2026-10-12 host=fixture margin=3\nNEW_TIMEOUT=12\n')
cli('check-literals','--base','HEAD',tool=guard)
source.write_text('#!/bin/bash\n# measured: value=11 date=2026-10-12 host=fixture margin=3\nNEW_TIMEOUT=12\n')
cli('check-literals','--base','HEAD',expected=1,tool=guard)
source.write_text('#!/bin/bash\nEXISTING_TIMEOUT=15\nEXISTING_TIMEOUT=15\n')
cli('check-literals','--base','HEAD',expected=1,tool=guard)
source.write_text('#!/bin/bash\nEXISTING_TIMEOUT=16\n')
cli('check-literals','--base','HEAD',expected=1,tool=guard)
report = cli('check-literals','--report',tool=guard).stdout
assert 'bin/example.sh:2\t16\t' in report
cli('check-literals','--report','--base','HEAD',expected=2,tool=guard)
for added in ('fm_duration_timed key.x 5 cmd', 'fm_duration_limit "key.$h" 7', 'cmd --wait 8m', 'curl --timeout 30s'):
    source.write_text('#!/bin/bash\nEXISTING_TIMEOUT=15\n' + added + '\n')
    assert 'new time limit' in cli('check-literals','--base','HEAD',expected=1,tool=guard).stdout, added
    assert added in cli('check-literals','--report',tool=guard).stdout, added
source.write_text('#!/bin/bash\nEXISTING_TIMEOUT=15\nbound=$(fm_duration_limit "key.$h" 30)\nscript=$(fm_duration_limit "test.$s" "$fallback" 99)\n')
cli('check-literals','--base','HEAD',expected=1,tool=guard)
(repo / 'bin/fm-duration-existing-limits.tsv').write_text('# moved\nbin/example.sh\t30\tbound=$(fm_duration_limit "key.$h" 30)\n')
cli('check-literals','--base','HEAD',tool=guard)
print('ok - sample-count limits, retention, progress, leader exit, progress stops, pipeline imports and literal guard')

# Per-key slot gate: at most FM_TEST_KEY_SLOTS concurrent copies of one test.* key, a clear
# waiter notice, release on every exit path, a bounded wait, and no gate for other keys.
slot_dir = tmp / 'slots'
slot_env = dict(env, FM_TEST_SLOT_DIR=str(slot_dir), FM_TEST_KEY_SLOTS='2')
hold_code = ('import os,pathlib,sys\n'
             'pathlib.Path(sys.argv[2]).write_text(str(os.getpid()))\n'
             'print("started", flush=True)\n'
             'p = pathlib.Path(sys.argv[1])\n'
             'while not p.exists(): pass\n'
             'print("finished", flush=True)')


def hold(key, name, extra=None, tool_args=('run',)):
    """Start `fm-duration.py run KEY` around a command that waits for a release file."""
    release, pidfile = tmp / f'{name}.release', tmp / f'{name}.pid'
    job = subprocess.Popen([sys.executable, str(helper), *tool_args, key, '--', sys.executable, '-c', hold_code, str(release), str(pidfile)],
                           env=dict(slot_env, **(extra or {})), cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    return job, release, pidfile


def finish(job, release):
    release.touch()
    return job.communicate()


first, first_release, first_pid = hold('test.slot.key', 'slot-a')
second, second_release, _ = hold('test.slot.key', 'slot-b')
assert first.stdout.readline() == 'started\n' and second.stdout.readline() == 'started\n', 'two copies fit the default limit of two'
third_launched = time.monotonic()
third, third_release, _ = hold('test.slot.key', 'slot-c')
notice = third.stderr.readline()
assert 'waiting' in notice and 'test.slot.key' in notice and f'pid={first.pid}' in notice and f'pid={second.pid}' in notice, notice
assert 'limit 2' in notice and 'FM_TEST_KEY_SLOTS' in notice, notice
assert f'pid={first.pid} alive' in notice and f'pid={second.pid} alive' in notice, notice
assert third.poll() is None, 'a third copy must wait, not run beside the other two'
finish(first, first_release)
assert third.stdout.readline() == 'started\n', 'a released slot goes to the waiter'
third_waited = time.monotonic() - third_launched
finish(second, second_release)
third_out, third_err = finish(third, third_release)
assert 'got a slot of test.slot.key' in third_err and third_out == 'finished\n', third_err
third_total = time.monotonic() - third_launched
third_sample = [r for r in rows() if r['key'] == 'test.slot.key' and 'event' not in r][-1]
assert third_waited >= 2 and third_sample['duration_ms'] / 1000 <= third_total - third_waited + 1.5, (third_waited, third_total, third_sample)

# Other keys take no slot, and the gate can be turned off.
free = [hold('consumer.slot.key', f'free-{i}', dict(FM_TEST_KEY_SLOTS='1')) for i in range(2)]
assert all(job.stdout.readline() == 'started\n' for job, _, _ in free), 'only test.* keys are gated'
for job, release, _ in free:
    finish(job, release)
off = [hold('test.slot.off', f'off-{i}', dict(FM_TEST_KEY_SLOTS='0')) for i in range(3)]
assert all(job.stdout.readline() == 'started\n' for job, _, _ in off), 'FM_TEST_KEY_SLOTS=0 turns the gate off'
for job, release, _ in off:
    finish(job, release)

# A killed holder frees its slot at once: the kernel drops the lock with the process.
one = dict(FM_TEST_KEY_SLOTS='1')
victim, victim_release, victim_pid = hold('test.slot.kill', 'kill-a', one)
assert victim.stdout.readline() == 'started\n'
waiter, waiter_release, _ = hold('test.slot.kill', 'kill-b', one)
assert 'waiting' in waiter.stderr.readline()
victim.kill()
victim.communicate()
assert waiter.stdout.readline() == 'started\n', 'a SIGKILLed holder must release its slot'
os.kill(int(victim_pid.read_text()), signal.SIGKILL)
finish(waiter, waiter_release)

# A waiter keeps waiting while a holder lives and runs when it ends. The waiter notice flags a holder whose pid is
# gone, or whose process started more than 2 seconds after the epoch recorded when the slot was
# taken (a reused pid), and calls a holder alive when ps rounds its start up to a second later.
holder_code = (
    'import fcntl,json,os,subprocess,sys,time\n'
    'import importlib.util as u\n'
    's = u.spec_from_file_location("d", sys.argv[1]); d = u.module_from_spec(s); s.loader.exec_module(d)\n'
    'gone = subprocess.Popen(["true"]); gone.wait()\n'
    'listed = d.proc_read(["ps", "-o", "lstart=", "-p", str(os.getpid())], ["lstart", str(os.getpid())], env=dict(os.environ, LC_ALL="C"))[0].stdout\n'
    'started = int(time.mktime(time.strptime(" ".join(listed.split()), "%a %b %d %H:%M:%S %Y")))\n'
    'pid, since = {"gone": (gone.pid, int(time.time())), "reused": (os.getpid(), int(time.time()) - 3600), "live": (os.getpid(), int(time.time())), "later1": (os.getpid(), started - 1), "later3": (os.getpid(), started - 3)}[sys.argv[3]]\n'
    'directory = d.slot_directory(sys.argv[2])\n'
    'fd = os.open(directory / "slot-0.lock", os.O_RDWR | os.O_CREAT, 0o600)\n'
    'fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)\n'
    'os.write(fd, json.dumps(dict(pid=pid, since=since)).encode())\n'
    'print("held", flush=True)\n'
    'time.sleep(60)')
for stale_case, flagged in (('gone', True), ('reused', True), ('live', False), ('later1', False), ('later3', True)):
    stale_key = f'test.slot.stale-{stale_case}'
    stale_holder = subprocess.Popen([sys.executable, '-c', holder_code, str(helper), stale_key, stale_case], env=slot_env, stdout=subprocess.PIPE, text=True)
    assert stale_holder.stdout.readline() == 'held\n'
    # The retired wait variable is ignored: a one-second value must not admit the waiter beside the holder.
    waiter = subprocess.Popen([sys.executable, str(helper), 'run', stale_key, '--', sys.executable, '-c', 'print("ran anyway")'],
                              env=dict(slot_env, FM_TEST_KEY_SLOTS='1', FM_TEST_SLOT_WAIT_SECONDS='1'), cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    notice_line = waiter.stderr.readline()
    time.sleep(1.5)
    assert waiter.poll() is None, (stale_case, 'a waiter must not be admitted by elapsed time while the holder lives')
    stale_holder.kill()
    stale_holder.communicate()
    waited_out, waited_err = waiter.communicate()
    waited_err = notice_line + waited_err
    assert waiter.returncode == 0 and waited_out == 'ran anyway\n', (stale_case, waiter.returncode, waited_out, waited_err)
    assert ('does not match a live process' in notice_line) == flagged, (stale_case, notice_line)
    assert stale_case == 'gone' or f'pid={stale_holder.pid} ' in notice_line, (stale_case, notice_line)
    assert flagged or f'pid={stale_holder.pid} alive' in notice_line, (stale_case, notice_line)
    assert 'got a slot of' in waited_err and 'running it without a slot' not in waited_err and 'gives up' not in waited_err, (stale_case, waited_err)

# A flock that fails for any reason but a held lock is an unusable slot: the command runs at once without
# a slot and says so, and the holder probe lists no phantom holder.
flock_driver = (
    'import errno, sys\n'
    'import importlib.util as u\n'
    's = u.spec_from_file_location("d", sys.argv[1]); d = u.module_from_spec(s); s.loader.exec_module(d)\n'
    'def refuse(*args):\n'
    '    raise OSError(errno.ENOTSUP, "flock is not supported here")\n'
    'd.fcntl.flock = refuse\n'
    'if sys.argv[2] == "probe":\n'
    '    import pathlib, tempfile\n'
    '    try:\n'
    '        print("listed", d.slot_holders(pathlib.Path(tempfile.mkdtemp()), 1))\n'
    '    except OSError:\n'
    '        print("raised")\n'
    '    sys.exit(0)\n'
    'sys.argv = ["fm-duration.py", "gate", "test.slot.flockfail", "--", "echo", "ran"]\n'
    'sys.exit(d.main())')
flock_failed = subprocess.run([sys.executable, '-c', flock_driver, str(helper), 'gate'], env=slot_env, cwd=workrepo, capture_output=True, text=True)
assert flock_failed.returncode == 0 and flock_failed.stdout == 'ran\n' and 'running test.slot.flockfail without a slot' in flock_failed.stderr, flock_failed
flock_probe = subprocess.run([sys.executable, '-c', flock_driver, str(helper), 'probe'], env=slot_env, cwd=workrepo, capture_output=True, text=True)
assert flock_probe.stdout == 'raised\n', flock_probe

# Taking a free slot runs no ps; a waiter's notice runs one ps call for each holder it names.
ps_dir, ps_log = tmp / 'ps-stub', tmp / 'ps.calls'
ps_dir.mkdir()
(ps_dir / 'ps').write_text(f'#!/bin/sh\necho "$*" >> "{ps_log}"\nexec "{shutil.which("ps")}" "$@"\n')
(ps_dir / 'ps').chmod(0o755)
ps_env = dict(slot_env, PATH=f'{ps_dir}{os.pathsep}{os.environ["PATH"]}', FM_TEST_KEY_SLOTS='1')
free_slot = subprocess.run([sys.executable, str(helper), 'gate', 'test.slot.ps', '--', 'true'], env=ps_env, cwd=workrepo, capture_output=True, text=True)
assert free_slot.returncode == 0 and not ps_log.exists(), (free_slot, ps_log.exists() and ps_log.read_text())
ps_holder = hold_slot('test.slot.ps', 'ps-holder', ps_env, workrepo)
queued_ps = subprocess.Popen([sys.executable, str(helper), 'gate', 'test.slot.ps', '--', 'true'], env=ps_env, cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
queued_ps_notice = queued_ps.stderr.readline()
ps_holder.kill()
ps_holder.communicate()
queued_ps.communicate()
ps_calls = ps_log.read_text().splitlines()
assert queued_ps.returncode == 0 and 'waiting' in queued_ps_notice and len(ps_calls) == 1 and f'-p {ps_holder.pid}' in ps_calls[0], (queued_ps_notice, ps_calls)

# The same key nested inside a held slot takes no second slot, so a limit of one cannot deadlock.
nested = subprocess.run([sys.executable, str(helper), 'run', 'test.slot.nest', '--', sys.executable, str(helper), 'run', 'test.slot.nest', '--', 'true'],
                        env=dict(slot_env, FM_TEST_KEY_SLOTS='1'), cwd=workrepo, capture_output=True, text=True)
assert nested.returncode == 0 and 'waiting' not in nested.stderr, nested

# gate runs a command under a slot with its exit status and output; bad settings are refused by name.
gated = subprocess.run([sys.executable, str(helper), 'gate', 'test.slot.gate', '--', 'bash', '-c', 'echo out; echo err >&2; exit 7'],
                       env=slot_env, cwd=workrepo, capture_output=True, text=True)
assert gated.returncode == 7 and gated.stdout == 'out\n' and gated.stderr == 'err\n', gated
missing = subprocess.run([sys.executable, str(helper), 'gate', 'test.slot.gate', '--', str(tmp / 'no-such-command')], env=slot_env, cwd=workrepo, capture_output=True, text=True)
assert missing.returncode == 127, missing
for variable, value in (('FM_TEST_KEY_SLOTS', 'many'), ('FM_TEST_KEY_SLOTS', '17'), ('FM_CPU_PASS_HELD', 'many'), ('FM_CPU_PASS_HELD', '')):
    refused = subprocess.run([sys.executable, str(helper), 'gate', 'test.slot.gate', '--', 'true'], env=dict(slot_env, **{variable: value}), cwd=workrepo, capture_output=True, text=True)
    assert refused.returncode == 125 and variable in refused.stderr, (variable, value, refused)
    refused = subprocess.run([sys.executable, str(helper), 'run', 'test.slot.gate', '--', 'true'], env=dict(slot_env, **{variable: value}), cwd=workrepo, capture_output=True, text=True)
    assert refused.returncode == 125 and variable in refused.stdout, (variable, value, refused)
# The retired wait variable is read by nothing: even a value it used to refuse changes no behavior.
for value in ('0', 'many', '1'):
    ignored = subprocess.run([sys.executable, str(helper), 'gate', 'test.slot.gate', '--', 'echo', 'ran'], env=dict(slot_env, FM_TEST_SLOT_WAIT_SECONDS=value), cwd=workrepo, capture_output=True, text=True)
    assert ignored.returncode == 0 and ignored.stdout == 'ran\n', (value, ignored)

# gate reports the wait it spent, so a caller that times COMMAND itself can leave it out.
wait_env = dict(slot_env, FM_TEST_KEY_SLOTS='1')
wait_holder = hold_slot('test.slot.wait', 'wait-holder', wait_env, workrepo)
waited_file, unwaited_file = tmp / 'waited.ms', tmp / 'unwaited.ms'
queued = subprocess.Popen([sys.executable, str(helper), 'gate', '--wait-file', str(waited_file), 'test.slot.wait', '--', 'true'], env=wait_env, cwd=workrepo, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
queued.stderr.readline()  # the first notice comes after 2 seconds of waiting
wait_holder.kill()
wait_holder.communicate()
queued.communicate()
assert queued.returncode == 0 and 1900 <= int(waited_file.read_text()) < 60000, (queued.returncode, waited_file.read_text())
subprocess.run([sys.executable, str(helper), 'gate', '--wait-file', str(unwaited_file), 'test.slot.wait', '--', 'true'], env=wait_env, cwd=workrepo, check=True, capture_output=True)
assert unwaited_file.read_text() == '0\n', unwaited_file.read_text()
# --pass-wait-file reports the milliseconds spent waiting for a pass or a token lease, apart from the slot wait.
pass_wait_file = tmp / 'passwait.ms'
subprocess.run([sys.executable, str(helper), 'gate', '--pass-wait-file', str(pass_wait_file), 'test.slot.passwait', '--', 'true'], env=wait_env, cwd=workrepo, check=True, capture_output=True)
assert pass_wait_file.read_text().strip().isdigit(), pass_wait_file.read_text()
unwritable = subprocess.run([sys.executable, str(helper), 'gate', '--wait-file', str(tmp / 'no-such-dir/waited.ms'), 'test.slot.wait', '--', 'echo', 'ran'], env=wait_env, cwd=workrepo, capture_output=True, text=True)
assert unwritable.returncode == 0 and unwritable.stdout == 'ran\n', unwritable

# gate hands COMMAND its --log-fd descriptor, so a notice the command's own wrapper writes there is not lost.
log_file = tmp / 'log-fd.out'
passed = subprocess.run(['bash', '-c', 'exec 8>"$1"; shift; exec "$@"', '_', str(log_file), sys.executable, str(helper), 'gate', '--log-fd', '8', 'test.slot.logfd', '--', 'bash', '-c', 'echo from-command >&8'],
                        env=slot_env, cwd=workrepo, capture_output=True, text=True)
assert passed.returncode == 0 and log_file.read_text() == 'from-command\n', (passed, log_file.read_text())
# A --log-fd that is not open falls back to stderr instead of stopping the command.
closed = subprocess.run([sys.executable, str(helper), 'gate', '--log-fd', '57', 'test.slot.logfd', '--', 'echo', 'ran'], env=slot_env, cwd=workrepo, capture_output=True, text=True)
assert closed.returncode == 0 and closed.stdout == 'ran\n', closed

# --cpu-file reports the command tree's CPU, including a descendant reaped
# before the sample, so a suite's CPU can be compared with its wall time.
burn = tmp / 'cpu-burn.py'
burn.write_text('import time\nend = time.process_time() + 1.5\nwhile time.process_time() < end:\n    pass\n', encoding='utf-8')
cpu_file = tmp / 'cpu.ms'
cpu_run = subprocess.run([sys.executable, str(helper), 'gate', '--cpu-file', str(cpu_file), 'test.slot.cpu', '--', sys.executable, str(burn)],
                         env=slot_env, cwd=workrepo, capture_output=True, text=True)
assert cpu_run.returncode == 0, cpu_run
reported_cpu = int(cpu_file.read_text().strip())
assert 1400 <= reported_cpu <= 20000, reported_cpu
# A cpu file that cannot be written never changes the command's exit status.
unwritable_cpu = subprocess.run([sys.executable, str(helper), 'gate', '--cpu-file', str(tmp / 'no-such-dir/cpu.ms'), 'test.slot.cpu', '--', 'echo', 'ran'],
                                env=slot_env, cwd=workrepo, capture_output=True, text=True)
assert unwritable_cpu.returncode == 0 and unwritable_cpu.stdout == 'ran\n', unwritable_cpu

# An unusable slot file, or a Python with no POSIX file locks, runs the command without a slot and says so.
fault_env = dict(slot_env, FM_TEST_SLOT_DIR=str(tmp / 'fault-slots'))
subprocess.run([sys.executable, str(helper), 'gate', 'test.slot.fault', '--', 'true'], env=fault_env, cwd=workrepo, check=True, capture_output=True)
[fault_directory] = (tmp / 'fault-slots').iterdir()
for index in range(2):
    (fault_directory / f'slot-{index}.lock').unlink(missing_ok=True)
    (fault_directory / f'slot-{index}.lock').mkdir()
for action in ('gate', 'run'):
    faulted = subprocess.run([sys.executable, str(helper), action, 'test.slot.fault', '--', 'echo', 'ran'], env=fault_env, cwd=workrepo, capture_output=True, text=True)
    assert faulted.returncode == 0 and faulted.stdout == 'ran\n' and 'running test.slot.fault without a slot' in faulted.stderr, (action, faulted)
no_locks = subprocess.run([sys.executable, '-c', (
    'import sys\n'
    'sys.modules["fcntl"] = None\n'
    'import importlib.util as u\n'
    's = u.spec_from_file_location("d", sys.argv[1]); d = u.module_from_spec(s); s.loader.exec_module(d)\n'
    'sys.argv = ["fm-duration.py", "gate", "test.slot.nolocks", "--", "echo", "ran"]\n'
    'sys.exit(d.main())'), str(helper)], env=slot_env, cwd=workrepo, capture_output=True, text=True)
assert no_locks.returncode == 0 and no_locks.stdout == 'ran\n' and 'without a slot' in no_locks.stderr and 'POSIX file locks' in no_locks.stderr, no_locks
print('ok - a test.* key admits at most the configured copies, names its holders while waiting, frees a killed holder, reports its wait, keeps the log descriptor, never stops a command, and stays out of the sample')
PY
pass "measured command behavior"
