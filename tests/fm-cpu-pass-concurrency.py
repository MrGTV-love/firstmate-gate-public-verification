#!/usr/bin/env python3
"""Executable concurrency proofs for the CPU pass pool: how many CPU-bound test workers run together.

Usage: fm-cpu-pass-concurrency.py REPO TMPDIR PYTHON

Every case drives bin/fm-cpu-pass.sh, bin/fm-test-run.sh, bin/fm-duration.py or bin/fm-lint.sh as
separate processes against a private pool directory and a private slot directory, so the host's
real pool is never touched. The pool size is shrunk at the process boundary by a python3 shim
(never a production override). A synthetic worker is a fixed busy loop that holds a flock on a
marker file for as long as it lives; a sampler process counts the markers whose lock is held every
20 ms, so it sees grandchildren and a SIGKILLed worker leaves no phantom. The sampled maxima are
printed per case. Settings: FM_CONC_N (pool size, default 4), FM_CONC_LANES and FM_CONC_ROUNDS
(soak lanes, default 2 x N lanes and 5 rounds), FM_CONC_BURNERS (background burners, default 3), FM_CONC_WORK (CPU
seconds of a soak worker, default 0.3).

The fixture itself runs at most CPU_BOUND_MAX CPU-bound processes at once: FM_CONC_N pooled workers plus
FM_CONC_BURNERS pass-less burners in the soak, or the OFF_SWITCH_COPIES ungated copies of the off-switch check.
Its launcher takes that many passes (docs/cpu-pass-pool.md rule 5): CI runs it as its own job under
bin/fm-cpu-pass.sh run --passes, not inside a one-pass test script. Started inside a held reservation smaller
than that (FM_CPU_PASS_HELD), it refuses with exit 125 before any case runs.
"""
import concurrent.futures
import json
import math
import os
from pathlib import Path
import shutil
import signal
import subprocess
import sys
import tempfile
import threading
import time

repo, parent, python = Path(sys.argv[1]).resolve(), Path(sys.argv[2]), sys.argv[3]
N = int(os.environ.get('FM_CONC_N', '4'))
LANES = int(os.environ.get('FM_CONC_LANES', str(2 * N)))
ROUNDS = int(os.environ.get('FM_CONC_ROUNDS', '5'))
BURNERS = int(os.environ.get('FM_CONC_BURNERS', '3'))
WORK = os.environ.get('FM_CONC_WORK', '0.3')  # CPU seconds of each soak worker
assert N >= 2 and N % 2 == 0, 'FM_CONC_N must be an even number of at least 2'
OFF_SWITCH_COPIES = 3  # ungated copies of one key in the off-switch check (case_waiting)
CPU_BOUND_MAX = max(N + BURNERS, OFF_SWITCH_COPIES)
_held = os.environ.get('FM_CPU_PASS_HELD')
if _held is not None and _held.isdigit() and 0 < int(_held) < CPU_BOUND_MAX:
    # Rule 5: the launcher must hold one pass per CPU-bound process this fixture runs (0 is degraded work, no limit).
    sys.stderr.write('fm-cpu-pass-concurrency.py: runs up to %d CPU-bound processes at once but holds FM_CPU_PASS_HELD=%s; '
                     'launch it with bin/fm-cpu-pass.sh run --passes %d\n' % (CPU_BOUND_MAX, _held, CPU_BOUND_MAX))
    sys.exit(125)
root = Path(tempfile.mkdtemp(prefix='concurrency-', dir=parent))
shim = root / 'bin'
shim.mkdir()

# Test-only injection at the process boundary: the pool size, a fake load average and injected
# faults. The same executable owners run underneath.
proxy = shim / 'python3'
proxy.write_text('#!' + python + '\n' + '''import json, os, runpy, sys
real = sys.executable
if len(sys.argv) > 1 and os.path.basename(sys.argv[1]) in ('fm-cpu-pass.py', 'fm-duration.py'):
    if os.environ.get('CASE_CORES'): os.cpu_count = lambda: int(os.environ['CASE_CORES'])
    if os.environ.get('CASE_LOAD'): os.getloadavg = lambda: tuple(json.load(open(os.environ['CASE_LOAD'])))
    if os.environ.get('CASE_GUARD_FAIL'):
        import subprocess as _sp
        _popen = _sp.Popen
        class _Popen(_popen):
            def __init__(self, args, *a, **k):
                if isinstance(args, (list, tuple)) and 'guard' in args and any(str(x).endswith('fm-cpu-pass.py') for x in args):
                    raise OSError(35, 'injected: the guard cannot be started')
                super().__init__(args, *a, **k)
        _sp.Popen = _Popen
    if os.environ.get('CASE_NO_FCNTL'):
        sys.modules['fcntl'] = None
    if os.environ.get('CASE_FOREIGN_OWNER'):
        _uid = os.getuid()
        os.getuid = lambda: _uid + 1
    if os.environ.get('CASE_TOKEN_FAIL'):
        import tempfile as _tf
        _mkdtemp = _tf.mkdtemp
        def _fail_tokens(*a, **k):
            if str(k.get('prefix', '')).startswith('fm-cpu-tokens-'):
                raise PermissionError(13, 'injected: token storage is not writable')
            return _mkdtemp(*a, **k)
        _tf.mkdtemp = _fail_tokens
    if os.environ.get('CASE_GUARD_EXIT'):
        import subprocess as _sp2
        _popen2 = _sp2.Popen
        class _Popen2(_popen2):
            def __init__(self, args, *a, **k):
                if isinstance(args, (list, tuple)) and 'guard' in args and any(str(x).endswith('fm-cpu-pass.py') for x in args):
                    args = [real, '-c', 'import os; os._exit(3)']  # a guard that dies before it says it is ready
                super().__init__(args, *a, **k)
        _sp2.Popen = _Popen2
    sys.executable = __file__
    sys.argv = sys.argv[1:]
    runpy.run_path(sys.argv[0], run_name='__main__')
else:
    os.execv(real, [real] + sys.argv[1:])
''')
proxy.chmod(0o700)
pyshim = str(proxy)  # the interpreter every pool participant runs under, so its pool is the shrunk one

worker = root / 'worker.py'
worker.write_text('''import fcntl, os, sys, time
alive, group, seconds = sys.argv[1], sys.argv[2], float(sys.argv[3])
if os.environ.get('FM_CONC_CLOSE_FDS'):
    os.closerange(3, 1024)  # a command that closes every descriptor it inherited, including a guard's pipe
temporary = os.path.join(alive, '.tmp.%d' % os.getpid())
fd = os.open(temporary, os.O_CREAT | os.O_RDWR, 0o600)
fcntl.flock(fd, fcntl.LOCK_EX)
final = os.path.join(alive, '%s.%d' % (group, os.getpid()))
os.rename(temporary, final)
with open(os.path.join(alive, 'starts.log'), 'a') as log:
    log.write('%s %d %.6f\\n' % (group, os.getpid(), time.time()))
end = time.process_time() + seconds
while time.process_time() < end:
    pass
with open(os.path.join(alive, 'ends.log'), 'a') as log:
    log.write('%s %d %.6f\\n' % (group, os.getpid(), time.time()))
os.unlink(final)
''')

sampler = root / 'sampler.py'
sampler.write_text('''import fcntl, json, os, sys, time
alive, stop, out, pool, size = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4], int(sys.argv[5])
blind = float(sys.argv[6]) if len(sys.argv) > 6 else 0.0  # test-only: the miss control's margin in seconds (unseen_end)
blind_window = None
def records(name):
    rows = {}
    try:
        lines = open(os.path.join(alive, name)).read().splitlines()
    except OSError:
        return rows
    for line in lines:
        fields = line.split()
        try:
            rows[(fields[0], fields[1])] = float(fields[2])
        except (IndexError, ValueError):
            pass  # a line still being written
    return rows
def unseen_end(since):
    """True once a worker that recorded its start at SINCE or later has recorded its end: read from the workers' own
    records only, never from a marker, so the sampler stays blind while it waits."""
    begun, ended = records('starts.log'), records('ends.log')
    return any(stamp >= since and worker in ended for worker, stamp in begun.items())
def locked(path):
    try:
        fd = os.open(path, os.O_RDWR)
    except OSError:
        return False, ''
    try:
        try:
            fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
            fcntl.flock(fd, fcntl.LOCK_UN)
            return False, ''
        except OSError:
            return True, os.pread(fd, 400, 0).decode('utf-8', 'replace').strip()
    finally:
        os.close(fd)
peak_total, peak_group, peak_held, samples, poll_times, gaps, labels, sighted = 0, {}, 0, 0, [], [], set(), set()
last = time.monotonic()
while not os.path.exists(stop):
    now = time.monotonic()
    gaps.append(now - last)
    last = now
    groups = {}
    for name in os.listdir(alive):
        if name.startswith('.') or '.' not in name or name.endswith('.log'):
            continue
        if locked(os.path.join(alive, name))[0]:
            sighted.add(name)
            groups[name.split('.')[0]] = groups.get(name.split('.')[0], 0) + 1
    held = 0
    for index in range(size):
        is_held, text = locked(os.path.join(pool, 'slot-%d.lock' % index))
        if is_held:
            held += 1
            if ' label=' in text:
                labels.add(text.split(' label=', 1)[1])
    total = sum(groups.values())
    peak_total = max(peak_total, total)
    peak_held = max(peak_held, held)
    for group, count in groups.items():
        peak_group[group] = max(peak_group.get(group, 0), count)
    samples += 1
    poll_times.append(now)
    if blind and sighted and blind_window is None:
        # Stop looking from the first sighting until a worker that started at least BLIND seconds later has ended (or the
        # run stops), so whole workers live unseen however slow the host is, then stay blind BLIND seconds more, so the
        # worker that ended the wait has removed its marker before the sampler looks again. time.time() is the workers'
        # record clock.
        begin = time.time()
        while not unseen_end(begin + blind) and not os.path.exists(stop):
            time.sleep(0.05)
        time.sleep(blind)
        blind_window = [begin, time.time()]
    time.sleep(0.02)
gaps.sort()
json.dump(dict(peak_total=peak_total, peak_group=peak_group, peak_held=peak_held, samples=samples, poll_times=poll_times,
               gap_p99_ms=round(gaps[int(len(gaps) * 0.99) - 1] * 1000) if gaps else 0,
               gap_max_ms=round(gaps[-1] * 1000) if gaps else 0, labels=sorted(labels), workers_seen=sorted(sighted),
               blind_window=blind_window), open(out, 'w'))
''')

burner = root / 'burner.py'
burner.write_text('''import os, sys, time
os.nice(10)
end = time.time() + float(sys.argv[1])
while time.time() < end:  # fixed-wait: pacing - the burner spends N CPU seconds by design
    pass
''')

children = []
results = []


def tool(name):
    return str(repo / 'bin' / name)


def fake_tool_env(folder, tool_id, fake):
    """Registry and cache env that make lint resolve tool_id to a copy of fake.

    Lint never takes a pinned tool from PATH, so a fake reaches it only as a
    registry entry whose binary digest is the fake's; tests/fm-tool-fake-fixture.sh
    owns that registration.
    """
    registry, cache = folder / 'fm-tools.tsv', folder / 'tools'
    subprocess.run([str(repo / 'tests' / 'fm-tool-fake-fixture.sh'), str(repo / 'bin' / 'fm-tools.tsv'),
                    str(registry), str(cache), tool_id, str(fake)],
                   capture_output=True, text=True, check=True)
    return dict(FM_TOOLS_FILE=str(registry), FM_TOOLS_DIR=str(cache))


class World:
    """One case's private pool, slot directory and worker marker directory."""

    def __init__(self, name, cores=N, extra=None):
        self.name = name
        self.folder = root / name
        self.folder.mkdir()
        self.pool, self.slots, self.alive = self.folder / 'pool', self.folder / 'slots', self.folder / 'alive'
        self.slots.mkdir()
        self.alive.mkdir()
        self.cores = cores
        self.env = dict(os.environ, PATH=str(shim) + os.pathsep + os.environ['PATH'], CASE_CORES=str(cores),
                        FM_CPU_POOL_DIR=str(self.pool), FM_TEST_SLOT_DIR=str(self.slots), FM_DURATION_FILE='off',
                        FM_CONC_PYTHON=python, FM_CONC_WORKER=str(worker), FM_CONC_ALIVE=str(self.alive))
        for name_ in ('FM_CPU_PASS_HELD', 'FM_CPU_PASS_TOKENS', 'FM_TEST_SLOT_WAIT_SECONDS', 'FM_TEST_KEY_SLOTS', 'FM_TEST_SLOT_HELD', 'FM_TEST_SLOT_PIDS',
                      'FM_DURATION_HOME', 'FM_HOME', 'FM_DATA_OVERRIDE'):
            self.env.pop(name_, None)
        self.env.update(extra or {})
        self.sampling = None

    def launch(self, label, command, extra=None):
        out = open(self.folder / (label + '.out'), 'w')
        err = open(self.folder / (label + '.err'), 'w')
        child = subprocess.Popen(command, env=dict(self.env, **(extra or {})), stdout=out, stderr=err, start_new_session=True)
        out.close()
        err.close()
        children.append(child)
        child.label = label
        child.world = self
        child.launched_at = time.monotonic()
        return child

    def text(self, label, stream='err'):
        path = self.folder / (label + '.' + stream)
        return path.read_text() if path.exists() else ''

    def work(self, group, seconds):
        return [python, str(worker), str(self.alive), group, str(seconds)]

    def sample_start(self, blind=0.0):
        stop = self.folder / 'sampler.stop'
        stop.unlink(missing_ok=True)
        self.sampling = subprocess.Popen([python, str(sampler), str(self.alive), str(stop), str(self.folder / 'sampler.json'),
                                          str(self.pool), str(self.cores), str(blind)])
        time.sleep(0.15)

    def sample_stop(self):
        (self.folder / 'sampler.stop').touch()
        self.sampling.wait()
        seen = json.loads((self.folder / 'sampler.json').read_text())
        mine = [child for child in children if getattr(child, 'world', None) is self]
        begin = min((child.launched_at for child in mine), default=math.inf)
        end = max((getattr(child, 'exited_at', None) or time.monotonic() for child in mine), default=-math.inf)
        seen['window_samples'] = polls_within(seen.pop('poll_times'), begin, end)
        return seen

    def status_labels(self):
        status = subprocess.run(['bash', tool('fm-cpu-pass.sh'), 'status'], env=self.env, capture_output=True, text=True)
        return status.stdout


def polls_within(poll_times, begin, end):
    """Sampler polls (monotonic stamps) taken while the command ran: after it launched and no later than its exit."""
    return sum(1 for stamp in poll_times if begin <= stamp <= end)


def wait_all(procs):
    """Each child's exit status, waiting only on its exit; the runner's no-progress guard owns a hang."""
    codes = []
    for child in procs:
        codes.append(child.wait())
        child.exited_at = time.monotonic()
    return codes


def pid_file_peer(path):
    """A peer for wait_until read from PATH: alive while the pid recorded there answers kill -0."""
    class Peer:
        def poll(self):
            try:
                os.kill(int(Path(path).read_text()), 0)
                return None
            except (OSError, ValueError):
                return 0
    return Peer()


def wait_until(predicate, *peers):
    """Poll PREDICATE until it holds, or until every PEER exited without it; no wall deadline."""
    while not predicate():
        if peers and all(peer.poll() is not None for peer in peers):
            return predicate()
        time.sleep(0.05)
    return True


def kill_group(child):
    try:
        os.killpg(child.pid, signal.SIGKILL)
    except (ProcessLookupError, PermissionError):
        pass
    child.wait()


def started_ids(world):
    """Marker names ('<group>.<pid>') for every worker that recorded its start."""
    return ['%s.%d' % (group, pid) for group, pid, _ in starts(world)]


def sampler_saw_every_worker(case, seen, started, label):
    """Harm-based sampler check: every started worker must have been seen locked by the sampler.

    STARTED names each worker that recorded its start ('<group>.<pid>', its marker name). The gaps are still printed,
    but no gap length decides: a long gap that missed no worker hid nothing, and one missed worker fails at any gap.
    """
    missed = sorted(set(started) - set(seen.get('workers_seen', ())))
    case.measure(**{'sampler_gap_p99_max_ms[%s]' % label: '%d/%d' % (seen['gap_p99_ms'], seen['gap_max_ms']),
                    'workers_started/seen_by_sampler[%s]' % label: '%d/%d' % (len(started), len(started) - len(missed))})
    case.check(seen.get('samples', 1) > 0, '%s: the sampler recorded no samples, so a cap that held proves nothing' % label)
    case.check(started, '%s: no worker recorded its start, so a sampler that missed none proves nothing' % label)
    case.check(not missed, '%s: the sampler never saw %d of %d workers while they lived: it missed a short-lived worker: %s'
               % (label, len(missed), len(started), ' '.join(missed)))


def logged_peaks(began, ended):
    """The most workers busy together, in total and per group, from each worker's own start and end records.

    A worker records its start after it locks its marker and its end before it removes it, so each logged span holds its
    whole busy loop and lies inside the time its marker is locked: a logged overlap is a real one, and this count does not
    depend on how often a sampler looked. A worker with no end record counts as busy to the end.
    """
    finish = {(group, pid): stamp for group, pid, stamp in ended}
    events = []
    for group, pid, stamp in began:
        events.append((stamp, 1, group))
        events.append((finish.get((group, pid), float('inf')), -1, group))
    total, peak, busy, peak_group = 0, 0, {}, {}
    for _, step, group in sorted(events, key=lambda event: (event[0], event[1])):  # at one stamp, an end counts first
        total += step
        busy[group] = busy.get(group, 0) + step
        peak, peak_group[group] = max(peak, total), max(peak_group.get(group, 0), busy[group])
    return peak, peak_group


def ends(world):
    log = world.alive / 'ends.log'
    rows = [line.split() for line in log.read_text().splitlines()] if log.exists() else []
    return [(group, int(pid), float(stamp)) for group, pid, stamp in rows]


# A case that sends kill signals or injects faults into a pass holder is CI-only: no host runs it (Main 1288, 1292).
ON_CI = bool(os.environ.get('CI') or os.environ.get('GITHUB_ACTIONS') or os.environ.get('FM_CONC_RUN_CI_ONLY'))


def ci_only(factory):
    factory.ci_only = True
    return factory


def starts(world):
    log = world.alive / 'starts.log'
    rows = [line.split() for line in log.read_text().splitlines()] if log.exists() else []
    return [(group, int(pid), float(stamp)) for group, pid, stamp in rows]


def logged_within(case, world, label, cap, group_cap=None):
    """Hold the cap against each worker's own start and end records, which a long sampler gap cannot hide an overlap from."""
    total, per_group = logged_peaks(starts(world), ends(world))
    case.check(total <= cap, '%s: the workers' % label + ' own records show %d busy together on a cap of %d' % (total, cap))
    if group_cap is not None:
        for group, peak in per_group.items():
            case.check(peak <= group_cap, '%s: the workers\' own records show %s with %d busy together on a cap of %d' % (label, group, peak, group_cap))


class Case:
    def __init__(self, ident, title):
        self.ident, self.title, self.measures, self.violations = ident, title, {}, []

    def measure(self, **values):
        self.measures.update(values)

    def check(self, condition, message):
        if not condition:
            self.violations.append(message)

    def report(self):
        print('CASE %s: %s' % (self.ident, self.title))
        for key, value in self.measures.items():
            print('  %s = %s' % (key, value))
        for message in self.violations:
            print('  VIOLATION: ' + message)
        print('  RESULT: %s' % ('FAIL' if self.violations else 'PASS'))
        sys.stdout.flush()


def runner_repo(world, scripts, seconds, group_env=None):
    """A fixture repository holding the real runner, whose scripts each run one synthetic worker."""
    path = world.folder / 'repo'
    (path / 'bin').mkdir(parents=True, exist_ok=True)
    (path / 'tests').mkdir(exist_ok=True)
    for name in ('fm-test-run.sh', 'fm-cpu-pass.sh', 'fm-cpu-pass.py', 'fm-timeout-lib.sh', 'fm-duration.py'):
        shutil.copy(repo / 'bin' / name, path / 'bin' / name)
    shutil.copy(repo / 'tests' / 'git-config-helpers.sh', path / 'tests')
    for name in scripts:
        (path / 'tests' / name).write_text('#!/usr/bin/env bash\nexec "$FM_CONC_PYTHON" "$FM_CONC_WORKER" "$FM_CONC_ALIVE" "${FM_CONC_GROUP:-script}" %s\n' % seconds)
    return path


def isolated_scripts(count):
    listing = subprocess.run(['bash', tool('fm-test-isolation-proof.sh'), '--list'], capture_output=True, text=True, check=True).stdout.split()
    names = [os.path.basename(item) for item in listing if item.endswith('.test.sh')]
    assert count is None or len(names) >= count, names
    return names if count is None else names[:count]


def nested_repo(world, outer, inner, seconds):
    """A fixture repository whose OUTER scripts each run the real runner over the INNER worker scripts: two levels of runner."""
    path = runner_repo(world, inner, seconds)
    for name in outer:
        (path / 'tests' / name).write_text('#!/usr/bin/env bash\ncd "$(dirname "$0")/.." || exit 1\n'
                                           'exec bin/fm-test-run.sh --jobs 2 %s\n' % ' '.join('tests/' + item for item in inner))
    return path


# --------------------------------------------------------------------------------------
def nested_run(name, blind=0.0):
    """H3 a-c's scenario: K outer runners holding p passes each, each running an inner runner that asks for more.

    BLIND > 0 blinds the real sampler once, from its first sighting until a worker that started BLIND seconds later has ended
    (the miss control)."""
    world = World(name)
    p, K = N // 2, 3
    names = isolated_scripts(8)
    path = runner_repo(world, names, 0.35)
    world.sample_start(blind)
    outers = [world.launch('outer%d' % i, ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', str(p), '--label', 'outer%d' % i, '--',
                                          'bash', '-c', 'cd "$1" && shift && exec bin/fm-test-run.sh --jobs 6 "$@"', '_', str(path)]
                           + ['tests/' + name_ for name_ in names], extra=dict(FM_CONC_GROUP='outer%d' % i)) for i in range(K)]
    codes = wait_all(outers)
    seen = world.sample_stop()
    return dict(world=world, p=p, K=K, names=names, codes=codes, seen=seen, began=starts(world), ended=ends(world))


def judge_nested(case, run, label):
    """H3abc's verdict on one nested run."""
    world, p, K, names, codes, seen, began = (run[key] for key in ('world', 'p', 'K', 'names', 'codes', 'seen', 'began'))
    logged_total, logged_per_outer = logged_peaks(began, run['ended'])
    case.measure(outer_runners=K, passes_each=p, pool_size=N, inner_jobs_requested=6, scripts_each=len(names),
                 sampled_max_workers_total=seen['peak_total'], sampled_max_per_outer=seen['peak_group'],
                 sampled_max_passes_held=seen['peak_held'], samples=seen['samples'], sampler_gap_p99_ms=seen['gap_p99_ms'],
                 sampler_gap_max_ms=seen['gap_max_ms'], logged_max_workers_total=logged_total, logged_max_per_outer=logged_per_outer)
    case.check(codes == [0] * K, 'an outer runner failed: %s %s' % (codes, [world.text('outer%d' % i) for i in range(K)]))
    # This case judges the sampler on the harm itself, not on sampling_valid's 50 ms gap limit, which a healthy sampler crossed
    # on a CI runner (p99 20 ms, max 55 ms) while every worker it watches lives at least 350 ms: a worker it never saw fails
    # at any gap, and the worker cap is also counted from the workers' own records, so no gap length decides whether an
    # overlap of their busy loops is seen. The H3abc miss control runs this verdict on a really blinded sampler.
    case.check(len(began) == K * len(names), 'only %d of %d workers recorded their start' % (len(began), K * len(names)))
    sampler_saw_every_worker(case, seen, ['%s.%d' % (group, pid) for group, pid, _ in began], label)
    case.check(logged_total <= N, 'workers busy together by their own records %d exceed the pool size %d' % (logged_total, N))
    for group, peak in logged_per_outer.items():
        case.check(peak <= p, '%s ran %d workers together inside %d passes by their own records' % (group, peak, p))
    case.check(seen['peak_total'] <= N, 'workers alive together %d exceed the pool size %d' % (seen['peak_total'], N))
    case.check(seen['peak_total'] > 0 and sum(1 for g in seen['peak_group'] if g.startswith('outer')) == K, 'a sampler that saw no worker of some outer runner proves nothing: %s' % seen)
    for group, peak in seen['peak_group'].items():
        case.check(peak <= p, '%s ran %d workers together inside %d passes' % (group, peak, p))
    case.check(seen['peak_held'] <= N, 'passes held together %d exceed the pool size %d' % (seen['peak_held'], N))
    case.check(K * p > N, 'the case must ask for more passes than the pool holds')
    for i in range(K):
        reduced = world.text('outer%d' % i).count('reducing --jobs 6 to inherited FM_CPU_PASS_HELD=%d' % p)
        case.check(reduced == 1, 'outer%d printed %d reduction notices instead of 1' % (i, reduced))
        case.check(world.text('outer%d' % i, 'out').count('exit=0') == len(names), 'outer%d did not finish every script' % i)


def case_nested():
    """H3 a-c: K outer runners holding p passes each, each running an inner runner that asks for more."""
    case = Case('H3abc', 'nested runners: K outer runners x p passes, inner --jobs 6 over 8 scripts, pool size %d' % N)
    run = nested_run('nested')
    judge_nested(case, run, 'nested')
    case.check(run['seen'].get('blind_window') is None, 'nested: the healthy run\'s sampler reported a blind window %s' % run['seen'].get('blind_window'))
    return case


# The sampler marks a worker seen when it finds its marker locked. A worker locks its marker a moment before it records its
# start and removes it a moment after it records its end, so one whose start record falls within this margin after the
# sampler stopped looking, or whose end record falls within it before the sampler looks again, may still have been seen;
# a worker whose start and end records both fall inside the margins was never seen.
MISS_MARGIN_SECONDS = 0.25


def case_nested_miss_control():
    """H3abc control: a real nested run whose real sampler stops looking fails H3abc's verdict, which names the unseen
    workers. The sampler stays blind until a worker that started MISS_MARGIN_SECONDS or more into the blindness has ended,
    and MISS_MARGIN_SECONDS more, so the run is short on a fast host and still holds on a slow one."""
    case = Case('H3abc miss control', 'the nested run with its sampler blinded from its first sighting until %g s after a worker that started %g s later has ended: H3abc must name every worker that lived wholly unseen and name no worker the sampler could see' % (MISS_MARGIN_SECONDS, MISS_MARGIN_SECONDS))
    run = nested_run('nested-blinded', MISS_MARGIN_SECONDS)
    verdict = Case('H3abc', 'blinded')
    judge_nested(verdict, run, 'blinded')
    prefix = 'blinded: the sampler never saw '
    named = sorted(set(' '.join(message.split(': ')[-1] for message in verdict.violations if message.startswith(prefix)).split()))
    window = run['seen'].get('blind_window')
    life = {'%s.%d' % (group, pid): [stamp, None] for group, pid, stamp in run['began']}
    for group, pid, stamp in run['ended']:
        life.setdefault('%s.%d' % (group, pid), [None, None])[1] = stamp
    unseen = sorted(worker for worker, (begun, done) in life.items()
                    if window and begun is not None and done is not None and begun >= window[0] + MISS_MARGIN_SECONDS and done <= window[1] - MISS_MARGIN_SECONDS)
    touching = sorted(worker for worker, (begun, done) in life.items() if window and begun is not None and begun <= window[1] and (done is None or done >= window[0]))
    case.measure(blind_window_s=round(window[1] - window[0], 3) if window else None, workers=len(life),
                 lived_wholly_unseen=unseen, named_missed=named, verdict=verdict.violations)
    case.check(window, 'blinded: the sampler never stopped looking')
    case.check(unseen, 'blinded: no worker recorded both its start and its end inside the blind window\'s margins, so the control proves nothing')
    case.check(set(unseen) <= set(named), 'blinded: H3abc did not name every worker that lived wholly unseen: missing %s' % sorted(set(unseen) - set(named)))
    case.check(set(named) <= set(touching), 'blinded: H3abc named a worker that lived only while the sampler was looking: %s' % sorted(set(named) - set(touching)))
    return case


def case_nested_two_level():
    """H3 a-c, two levels: suites that each launch an inner runner share, not duplicate, the inherited passes."""
    case = Case('H3 two-level', 'outer runner inside p passes -> suites that each run an inner runner --jobs 2 -> workers')
    rows = {}
    for label, cores, K, p in (('pool2-one-outer-2-passes', 2, 1, 2), ('pool%d-two-outers-%d-passes' % (N, N // 2), N, 2, N // 2)):
        world = World('two-level-' + label, cores=cores)
        names = isolated_scripts(4)
        path = nested_repo(world, names[:2], names[2:], 0.5)
        world.sample_start()
        outers = [world.launch('outer%d' % i, ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', str(p), '--label', 'outer%d' % i, '--',
                                              'bash', '-c', 'cd "$1" && shift && exec bin/fm-test-run.sh --jobs 2 "$@"', '_', str(path)]
                               + ['tests/' + name for name in names[:2]], extra=dict(FM_CONC_GROUP='outer%d' % i)) for i in range(K)]
        codes = wait_all(outers)
        seen = world.sample_stop()
        began = len(starts(world))
        rows[label] = dict(outer_runners=K, passes_each=p, pool_size=cores, workers_started=began, sampled_max_workers_total=seen['peak_total'],
                           sampled_max_per_outer=seen['peak_group'], sampled_max_passes_held=seen['peak_held'], samples=seen['samples'])
        case.check(codes == [0] * K, '%s: an outer runner failed: %s %s' % (label, codes, [world.text('outer%d' % i) for i in range(K)]))
        sampler_saw_every_worker(case, seen, started_ids(world), label)
        logged_within(case, world, label, cores, p)
        case.check(began == 4 * K, '%s: only %d of %d workers started' % (label, began, 4 * K))
        case.check(seen['peak_total'] <= cores, '%s: %d workers alive together on a pool of %d' % (label, seen['peak_total'], cores))
        for group, peak in seen['peak_group'].items():
            case.check(peak <= p, '%s: %s ran %d workers together inside %d passes' % (label, group, peak, p))
        case.check(seen['peak_held'] <= cores, '%s: %d passes held together on a pool of %d' % (label, seen['peak_held'], cores))
    case.measure(**rows)
    return case


def case_padded_marker():
    """H3 d / nested-marker protocol: a valid decimal marker with leading zeros means the same count as its canonical form."""
    case = Case('H3 padded marker', 'FM_CPU_PASS_HELD=001 inside one genuinely held pass limits every participant to one worker')
    world = World('padded', cores=2)
    holder = ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '1', '--label', 'outer', '--', 'env', 'FM_CPU_PASS_HELD=001']
    # The isolation proof.
    family = proof_family_repo(world, ['fm-fam-%d.test.sh' % index for index in range(4)])
    world.sample_start()
    proof = world.launch('proof', holder + ['bash', str(family / 'bin' / 'fm-test-isolation-proof.sh'), '--pool', 'fam', '--jobs', '4'])
    code = wait_all([proof])
    seen = world.sample_stop()
    case.measure(proof_markers=proof_markers(world.text('proof', 'out')), proof_sampled_max_workers=seen['peak_total'])
    case.check(code == [0], 'the proof failed: %s %s' % (code, world.text('proof')[-300:]))
    case.check(seen['peak_total'] == 1, 'the proof ran %d workers together inside one pass (marker 001)' % seen['peak_total'])
    case.check(proof_markers(world.text('proof', 'out')) == ['FM_ISOLATION_BEGIN planned=1', 'FM_ISOLATION_SUMMARY concurrency=1'],
               'the proof did not record the one worker it ran: %s' % proof_markers(world.text('proof', 'out')))
    # Lint.
    lint = World('padded-lint', cores=2)
    fakebin = lint.folder / 'fakebin'
    fakebin.mkdir()
    (fakebin / 'shellcheck').write_text('#!/bin/sh\nexec "$FM_CONC_PYTHON" "$FM_CONC_WORKER" "$FM_CONC_ALIVE" lint 0.4\n')
    (fakebin / 'shellcheck').chmod(0o755)
    fake_env = fake_tool_env(lint.folder, 'shellcheck', fakebin / 'shellcheck')
    roots = []
    for index in range(4):
        script = lint.folder / ('root%d.sh' % index)
        script.write_text('#!/usr/bin/env bash\nexit 0\n')
        roots.append(str(script))
    lint.sample_start()
    run = lint.launch('lint', holder + ['bash', tool('fm-lint.sh'), '--jobs', '2'] + roots,
                      extra=dict(fake_env, FM_LINT_CACHE_DIR='off', FM_LINT_SLOT_DIR='off', FM_LINT_JOBS='2'))
    lint_code = wait_all([run])
    lint_seen = lint.sample_stop()
    case.measure(lint_sampled_max_shellchecks=lint_seen['peak_total'])
    case.check(lint_code == [0], 'lint failed: %s' % lint.text('lint')[-300:])
    case.check(lint_seen['peak_total'] == 1, 'lint ran %d ShellChecks together inside one pass (marker 001)' % lint_seen['peak_total'])
    # The runner.
    runner = World('padded-runner', cores=2)
    names = isolated_scripts(4)
    path = runner_repo(runner, names, 0.4)
    runner.sample_start()
    job = runner.launch('runner', holder + ['bash', str(path / 'bin' / 'fm-test-run.sh'), '--jobs', '4'] + ['tests/' + name for name in names],
                        extra=dict(FM_CONC_GROUP='runner'))
    runner_code = wait_all([job])
    runner_seen = runner.sample_stop()
    case.measure(runner_sampled_max_workers=runner_seen['peak_total'])
    case.check(runner_code == [0], 'runner failed: %s' % runner.text('runner')[-300:])
    case.check(runner_seen['peak_total'] == 1, 'the runner ran %d workers together inside one pass (marker 001)' % runner_seen['peak_total'])
    return case


def case_key_guard():
    """H8 guard widening: a claimed marker never skips the per-key slot, and degraded or genuine work still waits for it."""
    case = Case('H8 key guard', 'an unverified FM_CPU_PASS_HELD, or an isolation proof that holds no pass, still waits for a held key slot')
    world = World('key-guard')
    only_one = dict(FM_TEST_KEY_SLOTS='1')
    for mode, claim in (('gate', '3'), ('run', '3'), ('gate-padded', '003')):
        ready = world.folder / (mode + '.ready')
        done = world.folder / (mode + '.done')
        holder = world.launch(mode + '-holder', [pyshim, tool('fm-duration.py'), 'gate', 'test.claim.' + mode, '--', 'bash', '-c', 'touch "$1"; sleep 4; touch "$2"', '_', str(ready), str(done)], extra=only_one)
        wait_until(lambda: ready.exists(), holder)
        marker = world.folder / (mode + '.ran')
        action = 'run' if mode == 'run' else 'gate'
        waiter = world.launch(mode + '-waiter', [pyshim, tool('fm-duration.py'), action, 'test.claim.' + mode, '--', 'touch', str(marker)],
                              extra=dict(only_one, FM_CPU_PASS_HELD=claim))
        holder.wait()
        # The holder's command stamps its own end; a reap delay after it must not make a correct waiter look early.
        ended = done.stat().st_mtime if done.exists() else time.time()
        wait_all([waiter])
        ran = marker.stat().st_mtime if marker.exists() else None
        case.measure(**{mode + '_waiter_ran_after_holder_end_s': None if ran is None else round(ran - ended, 2)})
        case.check(ran is not None and ran >= ended - 0.05, '%s: a claimed FM_CPU_PASS_HELD=%s ran %.2f s before the key slot holder ended' % (mode, claim, ended - (ran or 0)))
    # An isolation proof that holds no pass (pool unusable) or a real one: a candidate's nested gate waits for the held key.
    blocker = world.folder / 'not-a-directory'
    blocker.write_text('x')
    for mode, extra in (('degraded-proof', dict(FM_CPU_POOL_DIR=str(blocker))), ('genuine-proof', {})):
        probe = world.folder / (mode + '-probe')
        probe.mkdir()
        body = ('printf "%s\\n" "${FM_CPU_PASS_HELD-unset}" >"$FM_CONC_PROBE/marker"\n'
                '"$FM_CONC_SHIM" "$FM_CONC_DURATION" gate test.proofkey.' + mode + ' -- touch "$FM_CONC_PROBE/ran"\n')
        family = proof_family_repo(world, ['fm-fam-%d.test.sh' % index for index in range(2)], body=body, folder=mode + '-repo')
        ready = world.folder / (mode + '.ready')
        done = world.folder / (mode + '.done')
        holder = world.launch(mode + '-holder', [pyshim, tool('fm-duration.py'), 'gate', 'test.proofkey.' + mode, '--', 'bash', '-c', 'touch "$1"; sleep 4; touch "$2"', '_', str(ready), str(done)], extra=only_one)
        wait_until(lambda: ready.exists(), holder)
        proof = world.launch(mode, ['bash', str(family / 'bin' / 'fm-test-isolation-proof.sh'), '--pool', 'fam', '--jobs', '2'],
                             extra=dict(only_one, **extra, FM_CONC_PROBE=str(probe), FM_CONC_SHIM=pyshim, FM_CONC_DURATION=tool('fm-duration.py')))
        holder.wait()
        # The holder's command stamps its own end; a reap delay after it must not make a correct waiter look early.
        ended = done.stat().st_mtime if done.exists() else time.time()
        code = wait_all([proof])
        ran = (probe / 'ran').stat().st_mtime if (probe / 'ran').exists() else None
        seen_marker = (probe / 'marker').read_text().strip() if (probe / 'marker').exists() else None
        case.measure(**{mode + '_candidate_marker': seen_marker, mode + '_ran_after_holder_end_s': None if ran is None else round(ran - ended, 2)})
        case.check(code == [0], '%s: the proof failed: %s' % (mode, world.text(mode)[-300:]))
        case.check(ran is not None and ran >= ended - 0.05, '%s: a candidate gate ran %.2f s before the key slot holder ended' % (mode, ended - (ran or 0)))
        case.check(seen_marker == ('0' if mode == 'degraded-proof' else '1'),
                   '%s: the candidate saw FM_CPU_PASS_HELD=%s, but the proof holds %s' % (mode, seen_marker, 'no pass' if mode == 'degraded-proof' else 'one pass per worker'))
    return case


def case_cross_key():
    """H4/H5: two gates that each hold one key and nest the other finish without any timeout, in every pass mode."""
    case = Case('H4/H5 cross-key', 'gate A nests gate B while gate B nests gate A, one slot per key: neither waits for the other forever')
    blocker_world = World('cross-blocker')
    blocker = blocker_world.folder / 'not-a-directory'
    blocker.write_text('x')
    script = 'touch "$1"; while [ ! -e "$2" ]; do sleep 0.05; done; exec "$3" "$4" gate "$5" -- touch "$6"'
    for mode, wrap, extra in (('no-pass-marker', [], {}), ('degraded-marker-0', ['bash', tool('fm-cpu-pass.sh'), 'run', '--'], dict(FM_CPU_POOL_DIR=str(blocker))),
                              ('genuine-marker-1', ['bash', tool('fm-cpu-pass.sh'), 'run', '--'], {})):
        world = World('cross-' + mode)
        env = dict(FM_TEST_KEY_SLOTS='1', **extra)
        a_ready, b_ready, a_done, b_done = (world.folder / name for name in ('a.ready', 'b.ready', 'a.done', 'b.done'))
        gate_a = world.launch('a', wrap + [pyshim, tool('fm-duration.py'), 'gate', 'test.cross.a', '--', 'bash', '-c', script, '_',
                                           str(a_ready), str(b_ready), pyshim, tool('fm-duration.py'), 'test.cross.b', str(a_done)], extra=env)
        gate_b = world.launch('b', wrap + [pyshim, tool('fm-duration.py'), 'gate', 'test.cross.b', '--', 'bash', '-c', script, '_',
                                           str(b_ready), str(a_ready), pyshim, tool('fm-duration.py'), 'test.cross.a', str(b_done)], extra=env)
        began = time.monotonic()
        codes = wait_all([gate_a, gate_b])
        case.measure(**{mode + '_exit_codes': codes, mode + '_seconds': round(time.monotonic() - began, 1)})
        case.check(codes == [0, 0] and a_done.exists() and b_done.exists(),
                   '%s: the two gates did not both finish: %s %s %s' % (mode, codes, world.text('a')[-200:], world.text('b')[-200:]))
    return case


def case_malformed():
    """H3 d: a malformed FM_CPU_PASS_HELD is refused by every participant."""
    case = Case('H3d', 'a malformed FM_CPU_PASS_HELD fails the participant that finds it')
    world = World('malformed')
    scripts = runner_repo(world, ['a.test.sh'], 0.1)
    rows = {
        'fm-cpu-pass.sh run': ['bash', tool('fm-cpu-pass.sh'), 'run', '--', 'true'],
        'fm-test-run.sh': ['bash', str(scripts / 'bin' / 'fm-test-run.sh'), 'tests/a.test.sh'],
        'fm-duration.py gate': [pyshim, tool('fm-duration.py'), 'gate', 'test.malformed', '--', 'true'],
        'fm-duration.py run': [pyshim, tool('fm-duration.py'), 'run', 'test.malformed', '--', 'true'],
        'fm-lint.sh': ['bash', tool('fm-lint.sh'), '--list-files'],
        'fm-test-run.sh --check-coverage': ['bash', tool('fm-test-run.sh'), '--check-coverage'],
    }
    codes = {}
    for name, command in rows.items():
        for value in ('many', ''):
            run = subprocess.run(command, env=dict(world.env, FM_CPU_PASS_HELD=value), capture_output=True, text=True, cwd=repo)
            codes['%s [%s]' % (name, value or 'empty')] = run.returncode
            case.check(run.returncode == 125 and 'FM_CPU_PASS_HELD' in run.stderr + run.stdout,
                       '%s with FM_CPU_PASS_HELD=%r exited %d: %s' % (name, value, run.returncode, (run.stderr + run.stdout)[-200:]))
    case.measure(exit_codes=codes)
    return case


def case_brief_route():
    """H2/H3: different suites started the way the generated worker brief starts them share the pool."""
    case = Case('H2/H3 brief route', '3 x pool size different suites started as fm-duration.py run test.<suite> -- <command>, pool size %d' % N)
    world = World('brief-route')
    count = 3 * N
    world.sample_start()
    jobs = [world.launch('suite%d' % i, [pyshim, tool('fm-duration.py'), 'run', 'test.suite%d' % i, '--'] + world.work('suite%d' % i, 0.4))
            for i in range(count)]
    codes = wait_all(jobs)
    seen = world.sample_stop()
    case.measure(requests=count, pool_size=N, sampled_max_workers_total=seen['peak_total'], sampled_max_passes_held=seen['peak_held'],
                 holder_labels=seen['labels'])
    case.check(codes == [0] * count, 'a request failed: %s' % codes)
    case.check(seen['peak_total'] <= N, 'different suites ran %d workers together on a pool of %d' % (seen['peak_total'], N))
    case.check(any(label.startswith('fm-duration run test.suite') for label in seen['labels']),
               'the limiter holder list never named fm-duration run: %s' % seen['labels'])
    return case


def case_runner_holder():
    """H2: bin/fm-test-run.sh, unnested, shows up in the holder list while its script runs."""
    case = Case('H2 runner', 'an unnested fm-test-run.sh script takes a pass named in the holder list')
    world = World('runner-holder')
    names = isolated_scripts(2)
    path = runner_repo(world, names, 1.2)
    world.sample_start()
    run = world.launch('runner', ['bash', str(path / 'bin' / 'fm-test-run.sh'), '--jobs', '2'] + ['tests/' + name for name in names],
                       extra=dict(FM_CONC_GROUP='runner'))
    codes = wait_all([run])
    seen = world.sample_stop()
    case.measure(sampled_max_workers_total=seen['peak_total'], sampled_max_passes_held=seen['peak_held'], holder_labels=seen['labels'])
    case.check(codes == [0], 'runner failed: %s' % world.text('runner'))
    case.check(any(label.startswith('fm-test-run tests/') for label in seen['labels']), 'holder list never named fm-test-run: %s' % seen['labels'])
    slot_dirs = sorted(path_.name for path_ in world.slots.iterdir())
    case.measure(per_key_slot_directories_created=len(slot_dirs))
    case.check(len(slot_dirs) == len(names), 'the runner did not take its passes through the joint gate --cpu-pass route (per-key slot directories: %s)' % slot_dirs)
    return case


def case_lint():
    """H2: cold ShellCheck roots of two lint runs share the pool, and the holder list names fm-lint."""
    case = Case('H2 lint', 'two lint runs (--jobs 2) of 4 cold roots each, ShellCheck stub is a busy loop, pool size 2')
    world = World('lint', cores=2)
    fakebin = world.folder / 'fakebin'
    fakebin.mkdir()
    (fakebin / 'shellcheck').write_text('#!/bin/sh\nexec "$FM_CONC_PYTHON" "$FM_CONC_WORKER" "$FM_CONC_ALIVE" lint 0.5\n')
    (fakebin / 'shellcheck').chmod(0o755)
    roots = []
    for run in range(2):
        for index in range(4):
            script = world.folder / ('root%d-%d.sh' % (run, index))
            script.write_text('#!/usr/bin/env bash\nexit 0\n')
            roots.append(script)
    extra = dict(fake_tool_env(world.folder, 'shellcheck', fakebin / 'shellcheck'),
                 FM_LINT_CACHE_DIR='off', FM_LINT_SLOT_DIR='off', FM_LINT_JOBS='2')
    world.sample_start()
    runs = [world.launch('lint%d' % i, ['bash', tool('fm-lint.sh'), '--jobs', '2', '--telemetry', str(world.folder / ('t%d.tsv' % i))]
                         + [str(path) for path in roots[i * 4:(i + 1) * 4]], extra=extra) for i in range(2)]
    codes = wait_all(runs)
    seen = world.sample_stop()
    case.measure(lint_runs=2, jobs_each=2, pool_size=2, sampled_max_workers_total=seen['peak_total'],
                 sampled_max_passes_held=seen['peak_held'], holder_labels=seen['labels'])
    case.check(codes == [0, 0], 'a lint run failed: %s %s' % (codes, [world.text('lint%d' % i) + world.text('lint%d' % i, 'out') for i in range(2)]))
    case.check(seen['peak_total'] <= 2, 'cold ShellChecks ran %d together on a pool of 2' % seen['peak_total'])
    case.check(any(label.startswith('fm-lint ') for label in seen['labels']), 'holder list never named fm-lint: %s' % seen['labels'])
    # A lint run inside a pass takes none and runs at most that many ShellChecks.
    inner = World('lint-nested', cores=2)
    inner.sample_start()
    nested = inner.launch('nested', ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '1', '--', 'bash', tool('fm-lint.sh'), '--jobs', '2'] + [str(p) for p in roots[:4]],
                          extra=dict(extra, **fake_tool_env(inner.folder, 'shellcheck', fakebin / 'shellcheck')))
    nested_code = wait_all([nested])
    nested_seen = inner.sample_stop()
    case.measure(nested_lint_inside_one_pass_max_workers=nested_seen['peak_total'])
    case.check(nested_code == [0] and nested_seen['peak_total'] <= 1, 'a lint run inside one pass ran %d ShellChecks together: %s' % (nested_seen['peak_total'], inner.text('nested')))
    case.check('reducing --jobs 2 to inherited FM_CPU_PASS_HELD=1' in inner.text('nested'), 'lint did not say it reduced its jobs')
    return case


def proof_family_repo(world, scripts, body=None, folder='family-repo'):
    """A fixture repository whose stub runner names one concurrent-safe family of SCRIPTS, jobs max 4.

    Each candidate runs BODY when given, else it checks it holds one pass and runs one synthetic worker."""
    path = world.folder / folder
    (path / 'bin').mkdir(parents=True)
    (path / 'tests').mkdir()
    for name in ('fm-test-isolation-proof.sh', 'fm-cpu-pass.sh', 'fm-cpu-pass.py'):
        shutil.copy(repo / 'bin' / name, path / 'bin' / name)
    (path / 'bin' / 'fm-test-run.sh').write_text('#!/usr/bin/env bash\n'
                                                 'case "$1:${2:-}:${3:-}" in\n'
                                                 '  --list-scheduled:--family:fam) printf "tests/%s\\n" ' + ' '.join(scripts) + ' ;;\n'
                                                 '  --list-concurrent-safe-families::) echo fam ;;\n'
                                                 '  --concurrent-safe-family-jobs-max:fam:) echo 4 ;;\n'
                                                 '  *) exit 2 ;;\n'
                                                 'esac\n')
    (path / 'bin' / 'fm-test-run.sh').chmod(0o755)
    for name in scripts:
        (path / 'tests' / name).write_text('#!/usr/bin/env bash\n' + (body if body is not None else
                                           '[ "$FM_CPU_PASS_HELD" = 1 ] || exit 3\n'
                                           'exec "$FM_CONC_PYTHON" "$FM_CONC_WORKER" "$FM_CONC_ALIVE" proof 0.2\n'))
    return path


def proof_markers(text):
    """The BEGIN line's planned word and the SUMMARY line's concurrency word."""
    out = []
    for line in text.splitlines():
        words = line.split()
        if line.startswith('FM_ISOLATION_BEGIN '):
            out.append('FM_ISOLATION_BEGIN ' + next((w for w in words if w.startswith('planned=')), '?'))
        elif line.startswith('FM_ISOLATION_SUMMARY '):
            out.append('FM_ISOLATION_SUMMARY ' + next((w for w in words if w.startswith('concurrency=')), '?'))
    return out


def case_isolation_proof():
    """H2: the isolation proof holds min(--jobs, pool size) passes and records only the concurrency it ran."""
    case = Case('H2 proof', 'bin/fm-test-isolation-proof.sh --jobs 4 over its candidate set, pool size 2')
    world = World('proof', cores=2)
    names = isolated_scripts(None)
    path = runner_repo(world, names, 0.2)
    shutil.copy(repo / 'bin' / 'fm-test-isolation-proof.sh', path / 'bin' / 'fm-test-isolation-proof.sh')
    world.sample_start()
    run = world.launch('proof', ['bash', str(path / 'bin' / 'fm-test-isolation-proof.sh'), '--jobs', '4'], extra=dict(FM_CONC_GROUP='proof'))
    codes = wait_all([run])
    seen = world.sample_stop()
    case.measure(proof_jobs_requested=4, pool_size=2, candidates=len(names), sampled_max_workers_total=seen['peak_total'],
                 sampled_max_passes_held=seen['peak_held'], holder_labels=seen['labels'][:2])
    case.check(codes == [0], 'the proof failed: %s %s' % (codes, world.text('proof')[-300:]))
    case.check(seen['peak_total'] <= 2, 'the proof ran %d workers together on a pool of 2' % seen['peak_total'])
    case.check(any(label.startswith('fm-test-isolation-proof ') for label in seen['labels']), 'holder list never named the proof: %s' % seen['labels'][:3])
    case.check(proof_markers(world.text('proof', 'out')) == ['FM_ISOLATION_BEGIN planned=2', 'FM_ISOLATION_SUMMARY concurrency=2'],
               'the proof did not record the concurrency it ran: %s' % proof_markers(world.text('proof', 'out')))
    # A family proof enables runner jobs only when it ran the --jobs it was asked for.
    family = proof_family_repo(world, ['fm-fam-%d.test.sh' % index for index in range(4)])
    for jobs, enabled in (('4', False), ('2', True)):
        label = 'family%s' % jobs
        artifact = world.folder / (label + '.json')
        code = wait_all([world.launch(label, ['bash', str(family / 'bin' / 'fm-test-isolation-proof.sh'), '--pool', 'fam',
                                              '--jobs', jobs, '--json', str(artifact)])])
        recorded = json.loads(artifact.read_text()) if artifact.exists() else {}
        case.measure(**{'family_jobs_%s_markers' % jobs: proof_markers(world.text(label, 'out')),
                        'family_jobs_%s_jobs_enabled' % jobs: recorded.get('fm_test_run_jobs_enabled')})
        case.check(code == [0], 'family proof --jobs %s failed: %s %s' % (jobs, code, world.text(label)[-300:]))
        case.check(proof_markers(world.text(label, 'out')) == ['FM_ISOLATION_BEGIN planned=2', 'FM_ISOLATION_SUMMARY concurrency=2'],
                   'family proof --jobs %s did not record concurrency=2: %s' % (jobs, world.text(label, 'out')[-300:]))
        case.check(recorded.get('concurrency') == 2 and recorded.get('fm_test_run_jobs_enabled') is enabled,
                   'family proof --jobs %s on a pool of 2 recorded %s' % (jobs, recorded))
    # Fewer candidates than the default --jobs 4: all three seen running together enable runner jobs.
    together = World('proof-three', cores=4)
    barrier = together.folder / 'barrier'
    barrier.mkdir()
    three = proof_family_repo(together, ['fm-fam-%d.test.sh' % index for index in range(3)], body=
                              ': > "$FM_CONC_BARRIER/$$"\n'
                              'waited=0\n'
                              'while [ "$(ls "$FM_CONC_BARRIER" | wc -l)" -lt 3 ] && [ "$waited" -lt 600 ]; do sleep 0.05; waited=$((waited + 1)); done\n'
                              'sleep 0.3\n')
    artifact = together.folder / 'three.json'
    code = wait_all([together.launch('three', ['bash', str(three / 'bin' / 'fm-test-isolation-proof.sh'), '--pool', 'fam', '--json', str(artifact)],
                                     extra=dict(FM_CONC_BARRIER=str(barrier)))])
    recorded = json.loads(artifact.read_text()) if artifact.exists() else {}
    case.measure(three_candidates_default_jobs_markers=proof_markers(together.text('three', 'out')),
                 three_candidates_default_jobs_enabled=recorded.get('fm_test_run_jobs_enabled'))
    case.check(code == [0], 'three-candidate family proof failed: %s %s' % (code, together.text('three')[-300:]))
    case.check(recorded.get('concurrency') == 3 and recorded.get('fm_test_run_jobs_enabled') is True,
               'three candidates seen together under the default --jobs 4 recorded %s' % recorded)
    return case


# --------------------------------------------------------------------------------------
FAKE_CLOCK = '''
import importlib.util, os, sys, types, fcntl
spec = importlib.util.spec_from_file_location('duration', sys.argv[1])
d = importlib.util.module_from_spec(spec)
spec.loader.exec_module(d)
directory = d.slot_directory('test.fake')
holder = os.open(directory / 'slot-0.lock', os.O_RDWR | os.O_CREAT, 0o600)
fcntl.flock(holder, fcntl.LOCK_EX | fcntl.LOCK_NB)
clock, sleeps = [0.0], [0]
def fake_sleep(seconds):
    sleeps[0] += 1
    clock[0] += 600.0
    if sleeps[0] == 60:
        os.close(holder)
d.time = types.SimpleNamespace(monotonic=lambda: clock[0], sleep=fake_sleep, time=__import__('time').time)
fd = d.acquire_slot('test.fake', 2)
print('admitted=%s sleeps=%d fake_hours=%.1f' % (fd is not None, sleeps[0], clock[0] / 3600))
'''


def case_waiting():
    """H4: waiting is by capacity, never by elapsed time; a broken limiter does not stop work."""
    case = Case('H4', 'a waiter starts when a holder ends, not when time passes; an unusable pool runs the command and says so')
    world = World('waiting')
    only_one = dict(FM_TEST_KEY_SLOTS='1')
    # (a) The wait variable set to one second, the holder running for six: the waiter starts at release.
    ready = world.folder / 'holder.ready'
    holder = world.launch('holder', [pyshim, tool('fm-duration.py'), 'gate', 'test.waiting', '--', 'bash', '-c', 'touch "$1"; sleep 6', '_', str(ready)], extra=only_one)
    wait_until(lambda: ready.exists(), holder)
    waiter_started = time.time()
    marker = world.folder / 'waiter.ran'
    waiter = world.launch('waiter', [pyshim, tool('fm-duration.py'), 'gate', 'test.waiting', '--', 'touch', str(marker)],
                          extra=dict(only_one, FM_TEST_SLOT_WAIT_SECONDS='1'))
    holder.wait()
    holder_ended = time.time()
    wait_all([waiter])
    ran_at = marker.stat().st_mtime if marker.exists() else None
    case.measure(wait_variable_seconds=1, holder_seconds=6, waiter_ran_after_start_s=None if ran_at is None else round(ran_at - waiter_started, 2),
                 waiter_ran_after_holder_end_s=None if ran_at is None else round(ran_at - holder_ended, 2))
    case.check(ran_at is not None and ran_at >= holder_ended - 0.05, 'the waiter was admitted %.2f s before its holder ended' % ((holder_ended - (ran_at or 0))))
    # (b) The default setting, with a faked clock: ten hours pass and the waiter is still waiting for the holder.
    clock = subprocess.run([python, '-c', FAKE_CLOCK, tool('fm-duration.py')], env=dict(world.env, FM_TEST_KEY_SLOTS='1', FM_TEST_SLOT_DIR=str(world.folder / 'clock-slots')),
                           capture_output=True, text=True)
    case.measure(fake_clock_default_setting=clock.stdout.strip() or clock.stderr.strip()[-200:])
    case.check('admitted=True' in clock.stdout and 'sleeps=60' in clock.stdout and 'fake_hours=10.0' in clock.stdout,
               'a waiter was admitted by elapsed time under the default setting: %s' % (clock.stdout + clock.stderr)[-300:])
    # (c) An unusable pool directory: the command runs, with one notice, through each pool participant.
    blocker = world.folder / 'not-a-directory'
    blocker.write_text('x')
    bad = dict(FM_CPU_POOL_DIR=str(blocker))
    runs = {
        'fm-cpu-pass.sh run': ['bash', tool('fm-cpu-pass.sh'), 'run', '--', 'bash', '-c', 'echo held=$FM_CPU_PASS_HELD'],
        'fm-duration.py run': [pyshim, tool('fm-duration.py'), 'run', 'test.unusable', '--', 'bash', '-c', 'echo held=$FM_CPU_PASS_HELD'],
        'fm-duration.py gate --cpu-pass': [pyshim, tool('fm-duration.py'), 'gate', '--cpu-pass', 'unusable-gate', 'test.unusable', '--', 'bash', '-c', 'echo held=$FM_CPU_PASS_HELD'],
    }
    notices = {}
    for name, command in runs.items():
        run = subprocess.run(command, env=dict(world.env, **bad), capture_output=True, text=True)
        notices[name] = (run.returncode, run.stdout.strip(), (run.stderr + run.stdout).count('without a CPU pass'))
        case.check(run.returncode == 0 and 'held=0' in run.stdout and (run.stderr + run.stdout).count('without a CPU pass') == 1,
                   '%s with an unusable pool: rc=%d out=%r notices=%d' % (name, run.returncode, run.stdout.strip(), (run.stderr + run.stdout).count('without a CPU pass')))
    case.measure(unusable_pool=notices)
    # (d) The off switch keeps its meaning: it turns the per-key slots off, and the pool (here of 4 passes, so three copies fit)
    # still bounds the workers; with one slot the same three copies take turns.
    off_world = World('waiting-off', cores=4)
    off_world.sample_start()
    copies = [off_world.launch('off%d' % i, [pyshim, tool('fm-duration.py'), 'gate', 'test.off', '--'] + off_world.work('off', 1.0), extra=dict(FM_TEST_KEY_SLOTS='0')) for i in range(OFF_SWITCH_COPIES)]
    wait_all(copies)
    off_seen = off_world.sample_stop()
    case.measure(off_switch_copies_alive_together=off_seen['peak_group'].get('off'))
    case.check(off_seen['peak_group'].get('off') == OFF_SWITCH_COPIES, 'FM_TEST_KEY_SLOTS=0 must leave the key ungated: %s' % off_seen)
    on_world = World('waiting-on', cores=4)
    on_world.sample_start()
    taking_turns = [on_world.launch('on%d' % i, [pyshim, tool('fm-duration.py'), 'gate', 'test.on', '--'] + on_world.work('on', 0.6), extra=dict(FM_TEST_KEY_SLOTS='1')) for i in range(3)]
    wait_all(taking_turns)
    on_seen = on_world.sample_stop()
    case.measure(one_slot_copies_alive_together=on_seen['peak_group'].get('on'))
    case.check(on_seen['peak_group'].get('on') == 1, 'one slot must keep three copies of the key to one at a time (the control for the off switch): %s' % on_seen)
    # (e) A pass holder never waits behind a slot whose holder waits for the pass: no timeout is needed to break the cycle.
    cycle = World('waiting-cycle', cores=1)
    flag = cycle.folder / 'go'
    done = cycle.folder / 'nested.done'
    holder_pass = cycle.launch('holder', ['bash', tool('fm-cpu-pass.sh'), 'run', '--label', 'pass-holder', '--', 'bash', '-c',
                                          'while [ ! -e "$1" ]; do sleep 0.05; done; exec "$2" "$3" gate test.cycle -- touch "$4"', '_',
                                          str(flag), pyshim, tool('fm-duration.py'), str(done)], extra=dict(only_one, FM_TEST_SLOT_WAIT_SECONDS='30'))
    wait_until(lambda: cycle.status_labels().count('pass-holder'), holder_pass)
    queued = cycle.launch('queued', [pyshim, tool('fm-duration.py'), 'run', 'test.cycle', '--', 'true'], extra=dict(only_one, FM_TEST_SLOT_WAIT_SECONDS='30'))
    wait_until(lambda: 'waiting' in cycle.text('queued'), queued)  # the queued run is parked on its pass wait
    time.sleep(0.5)
    flag.touch()
    started = time.monotonic()
    codes = wait_all([holder_pass, queued])
    case.measure(slot_pass_cycle_exit_codes=codes, slot_pass_cycle_seconds=round(time.monotonic() - started, 1))
    case.check(codes == [0, 0] and done.exists(), 'a pass holder waited behind a slot whose holder waits for the pass: %s %s' % (codes, cycle.text('holder')))
    case.check('waiting' not in cycle.text('holder'), 'the pass holder queued for a slot: %s' % cycle.text('holder'))
    return case


def case_burst_drain():
    """H5: a burst three or more times the pool, submitted together, drains by itself and leaves the burst's own pool empty."""
    case = Case('H5 burst', 'burst of 3 x pool size + 2 one-pass requests submitted at one barrier drains; the pool that ran it ends with nothing held or queued')
    world = World('burst')
    burst = 3 * N + 2
    world.sample_start()
    go = world.folder / 'go'
    order = []
    jobs = []
    for i in range(burst):
        name = 'q%02d' % i
        jobs.append(world.launch(name, ['bash', '-c', 'while [ ! -e "$1" ]; do :; done; shift; exec "$@"', '_', str(go), 'bash', tool('fm-cpu-pass.sh'), 'run', '--label', name, '--'] + world.work(name, 0.3)))
        order.append(name)
    time.sleep(1.0)  # every submitter is spinning at the barrier
    go.touch()
    codes = wait_all(jobs)
    seen = world.sample_stop()
    started = [group for group, _, _ in sorted(starts(world), key=lambda row: row[2])]
    status = subprocess.run(['bash', tool('fm-cpu-pass.sh'), 'status', '--json'], env=world.env, capture_output=True, text=True)
    state = json.loads(status.stdout or '{}')
    sampler_saw_every_worker(case, seen, started_ids(world), 'burst')
    logged_within(case, world, 'burst', N)
    case.measure(requests=burst, pool_size=N, sampled_max_workers_total=seen['peak_total'], sampled_max_passes_held=seen['peak_held'],
                 start_order=' '.join(started), completed=sum(1 for code in codes if code == 0), final_status=status.stdout.strip()[-120:])
    case.check(codes == [0] * burst, 'a burst request did not complete: %s' % codes)
    case.check(seen['peak_total'] <= N, 'burst ran %d workers together on a pool of %d' % (seen['peak_total'], N))
    case.check(sorted(started) == sorted(order), 'some burst request never started: %s' % started)
    case.check(state.get('held') == 0 and state.get('free') == N, 'the burst pool did not end empty: %s' % status.stdout.strip()[-200:])
    return case


@ci_only
def case_drain():
    """H5: a killed holder or waiter leaves nothing stuck (kill signals, so CI-only)."""
    case = Case('H5 kill', 'SIGKILLed holder and waiters free the queue')
    # A holder killed with SIGKILL frees its pass at once and the next waiter starts.
    kill_world = World('drain-kill', cores=2)
    held = [kill_world.launch('hold%d' % i, ['bash', tool('fm-cpu-pass.sh'), 'run', '--label', 'hold%d' % i, '--'] + kill_world.work('hold%d' % i, 30)) for i in range(2)]
    wait_until(lambda: len(starts(kill_world)) == 2, *held)
    waiting = kill_world.launch('waiting', ['bash', tool('fm-cpu-pass.sh'), 'run', '--label', 'waiting', '--'] + kill_world.work('waiting', 0.2))
    time.sleep(0.6)
    case.check(waiting.poll() is None and not any(group == 'waiting' for group, _, _ in starts(kill_world)), 'the waiter ran while both passes were held')
    killed_at = time.time()
    kill_group(held[0])
    waiting_code = wait_all([waiting])
    surviving_holder_alive = held[1].poll() is None
    latency = None
    for group, _, stamp in starts(kill_world):
        if group == 'waiting':
            latency = stamp - killed_at
    case.measure(sigkill_holder_to_next_start_s=None if latency is None else round(latency, 2),
                 surviving_holder_still_alive=surviving_holder_alive, waiting_exit=waiting_code)
    case.check(waiting_code == [0], 'the waiting job did not finish after the holder was killed: %s' % waiting_code)
    case.check(surviving_holder_alive, 'the surviving 30s holder ended before the waiter finished; takeover of the killed pass was not proven')
    case.check(latency is not None and latency < 15, 'the next waiter did not start promptly after the holder was killed: %s' % latency)
    # A collector killed while it holds the turnstile and one slot does not block the request behind it.
    collector = kill_world.launch('collector', ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '2', '--label', 'collector', '--', 'true'])
    time.sleep(0.5)
    behind = kill_world.launch('behind', ['bash', tool('fm-cpu-pass.sh'), 'run', '--label', 'behind', '--'] + kill_world.work('behind', 0.2))
    time.sleep(0.5)
    case.check(behind.poll() is None, 'the request behind a collector ran before the collector was killed')
    kill_group(collector)
    kill_group(held[1])
    behind_code = wait_all([behind])
    case.measure(behind_killed_collector_exit=behind_code)
    case.check(behind_code == [0], 'the request behind a killed collector never finished: %s' % kill_world.text('behind'))
    # Nothing is left: no pass held, no waiter entry, and every pass can be collected at once.
    status = subprocess.run(['bash', tool('fm-cpu-pass.sh'), 'status', '--json'], env=kill_world.env, capture_output=True, text=True)
    final = json.loads(status.stdout)
    everything = subprocess.run(['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '2', '--', 'true'], env=kill_world.env, capture_output=True, text=True)
    case.measure(final_status='held=%d free=%d size=%d' % (final['held'], final['free'], final['size']),
                 all_passes_collectable_at_once=everything.returncode == 0)
    case.check(final['held'] == 0 and everything.returncode == 0, 'the pool was not empty at the end: %s' % final)
    return case


def case_soak():
    """H7 a: lanes repeatedly submit heavy and brief-route requests while pass-less burners keep the sandbox busy."""
    case = Case('H7a', 'sandbox soak: %d lanes x %d rounds, pool size %d, %d pass-less burners, forced load 500' % (LANES, ROUNDS, N, BURNERS))
    world = World('soak')
    p = N // 2
    names = isolated_scripts(4)
    path = runner_repo(world, names, WORK)
    (world.folder / 'load.json').write_text(json.dumps([500, 500, 500]))
    world.env.update(CASE_LOAD=str(world.folder / 'load.json'))
    burners = [subprocess.Popen([python, str(burner), str(60 + ROUNDS * 20)]) for _ in range(BURNERS)]
    completed = {'heavy': 0, 'brief': 0}
    failures = []
    lock = threading.Lock()

    def run(command, extra=None, label=''):
        done = subprocess.run(command, env=dict(world.env, **(extra or {})), capture_output=True, text=True, start_new_session=True)
        return done

    def lane(index):
        for round_ in range(ROUNDS):
            # One heavy nested request and two brief-route requests of different suites, submitted together.
            with concurrent.futures.ThreadPoolExecutor(max_workers=3) as requests:
                heavy_future = requests.submit(
                    run, ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', str(p), '--label', 'soak-lane%d-r%d' % (index, round_), '--', 'bash', '-c',
                          'cd "$1" && shift && exec bin/fm-test-run.sh --jobs 4 "$@"', '_', str(path)] + ['tests/' + name for name in names],
                    dict(FM_CONC_GROUP='heavy%d' % index))
                brief_futures = [requests.submit(
                    run, [pyshim, tool('fm-duration.py'), 'run', 'test.soak.lane%d.r%d.%d' % (index, round_, which), '--'] + world.work('brief%d' % index, WORK))
                    for which in range(2)]
                heavy, briefs = heavy_future.result(), [future.result() for future in brief_futures]
            with lock:
                for kind, done in [('heavy', heavy)] + [('brief', done) for done in briefs]:
                    if done.returncode == 0:
                        completed[kind] += 1
                    else:
                        ends = [line[line.find('tests/'):][:60] for line in done.stdout.splitlines() if line.startswith('FM_TEST_END') and 'exit=0' not in line]
                        failures.append((kind, index, round_, done.returncode, done.stderr[-500:], ends[:3]))

    world.sample_start()
    began = time.monotonic()
    with concurrent.futures.ThreadPoolExecutor(max_workers=LANES) as pool:
        for future in [pool.submit(lane, index) for index in range(LANES)]:
            future.result()
    elapsed = time.monotonic() - began
    seen = world.sample_stop()
    for burn in burners:
        burn.kill()
        burn.wait()
    expected = LANES * ROUNDS
    workers_began, workers_ended = starts(world), ends(world)
    logged_total, _ = logged_peaks(workers_began, workers_ended)
    status = json.loads(subprocess.run(['bash', tool('fm-cpu-pass.sh'), 'status', '--json'], env=world.env, capture_output=True, text=True).stdout)
    case.measure(lanes=LANES, rounds_per_lane=ROUNDS, pool_size=N, background_burners_without_passes=BURNERS, forced_load_average=500,
                 window_seconds=round(elapsed, 1), sampled_max_workers_total=seen['peak_total'], sampled_max_passes_held=seen['peak_held'],
                 samples=seen['samples'], sampler_gap_p99_ms=seen['gap_p99_ms'], sampler_gap_max_ms=seen['gap_max_ms'], logged_max_workers_total=logged_total,
                 heavy_completed='%d of %d' % (completed['heavy'], expected), brief_route_completed='%d of %d' % (completed['brief'], 2 * expected),
                 final_status='held=%d free=%d' % (status['held'], status['free']))
    case.check(not failures, 'requests failed: %s' % failures[:3])
    case.check(seen['peak_total'] <= N, 'the soak ran %d workers together on a pool of %d' % (seen['peak_total'], N))
    case.check(completed == dict(heavy=expected, brief=2 * expected), 'not every request completed: %s' % completed)
    # Judged on the harm, as H3abc is (judge_nested): sampling_valid's 50 ms gap limit failed a soak whose every other check
    # held when the host ran at load 95 on 18 CPUs (max gap 51 ms at base, 59 ms at the head of that day), while each soak
    # worker lives at least FM_CONC_WORK CPU seconds. A worker the sampler never saw fails at any gap, and the cap is also
    # counted from the workers' own start and end records.
    workers_expected = expected * (len(names) + 2)
    case.check(len(workers_began) == workers_expected, 'only %d of %d workers recorded their start' % (len(workers_began), workers_expected))
    sampler_saw_every_worker(case, seen, ['%s.%d' % (group, pid) for group, pid, _ in workers_began], 'soak')
    case.check(logged_total <= N, 'the soak ran %d workers together on a pool of %d by their own records' % (logged_total, N))
    case.check(status['held'] == 0, 'the pool was not empty at the end: %s' % status)
    case.check(LANES >= 2 * N and ROUNDS >= 5, 'the soak must have at least 2 x N lanes and 5 rounds per lane for H7(a); this run is reduced')
    return case


def case_sampler_control():
    """Controls for the validators the other cases rely on: each one must reject the input it exists to reject."""
    case = Case('validator controls', 'sampler_saw_every_worker and sampling_valid_or_idle reject blind, dead, or worker-missing samplers without rejecting host scheduler gaps')
    # H3abc's record from CI run 45443474914: p99 gap 20 ms, max gap 55 ms, and every one of its 24 workers lived 350 ms or more.
    workers = ['outer%d.%d' % (outer, 100 * outer + script) for outer in range(3) for script in range(8)]
    ci_run = Case('x', 'x')
    sampler_saw_every_worker(ci_run, dict(samples=50, gap_p99_ms=20, gap_max_ms=55, workers_seen=workers), workers, 'ci-55ms')
    jitter_run = Case('x', 'x')
    sampler_saw_every_worker(jitter_run, dict(samples=40, gap_p99_ms=80, gap_max_ms=120, workers_seen=workers), workers, 'ci-120ms')
    missed = Case('x', 'x')
    sampler_saw_every_worker(missed, dict(samples=50, gap_p99_ms=20, gap_max_ms=20, workers_seen=workers[:-1]), workers, 'missed')
    no_samples = Case('x', 'x')
    sampler_saw_every_worker(no_samples, dict(samples=0, gap_p99_ms=0, gap_max_ms=0, workers_seen=workers), workers, 'zero-samples')
    idle = Case('x', 'x')
    sampler_saw_every_worker(idle, dict(samples=10, gap_p99_ms=20, gap_max_ms=20, workers_seen=[]), [], 'none-started')
    idle_ok = Case('x', 'x')
    sampling_valid_or_idle(idle_ok, dict(samples=5, window_samples=4, gap_p99_ms=80, gap_max_ms=120, blind_window=None, workers_seen=[]), [], 'idle-ok', 0)
    idle_dead = Case('x', 'x')
    sampling_valid_or_idle(idle_dead, dict(samples=1, window_samples=1, gap_p99_ms=20, gap_max_ms=20, blind_window=None, workers_seen=[]), [], 'idle-dead', 0)
    idle_warmup = Case('x', 'x')
    sampling_valid_or_idle(idle_warmup, dict(samples=5, window_samples=0, gap_p99_ms=20, gap_max_ms=20, blind_window=None, workers_seen=[]), [], 'idle-warmup-only', 0)
    outside_window = polls_within([0.1, 0.2, 2.1, 2.2], 1.0, 2.0)
    inside_window = polls_within([0.1, 1.0, 1.5, 2.0, 2.1], 1.0, 2.0)
    idle_blind = Case('x', 'x')
    sampling_valid_or_idle(idle_blind, dict(samples=5, window_samples=4, gap_p99_ms=20, gap_max_ms=20, blind_window=[1.0, 2.0], workers_seen=[]), [], 'idle-blind', 0)
    overlap = logged_peaks([('a', 1, 0.0), ('a', 2, 0.5), ('b', 3, 0.9)], [('a', 1, 1.0), ('a', 2, 1.0), ('b', 3, 1.0)])
    back_to_back = logged_peaks([('a', 1, 0.0), ('a', 2, 1.0)], [('a', 1, 1.0), ('a', 2, 2.0)])
    unended = logged_peaks([('a', 1, 0.0), ('a', 2, 5.0)], [])
    case.measure(ci_55ms_record_violations=len(ci_run.violations), ci_120ms_record_violations=len(jitter_run.violations),
                 missed_worker_violations=missed.violations, zero_sample_violations=no_samples.violations,
                 idle_ok_violations=idle_ok.violations, idle_dead_violations=idle_dead.violations, idle_warmup_violations=idle_warmup.violations, polls_outside_inside_window=[outside_window, inside_window],
                 idle_blind_violations=idle_blind.violations,
                 logged_peaks_overlap_back_to_back_unended=[overlap, back_to_back, unended])
    case.check(not ci_run.violations, 'H3abc rejected the healthy CI record whose only fault was a 55 ms gap: %s' % ci_run.violations)
    case.check(not jitter_run.violations, 'sampler_saw_every_worker rejected a healthy run with 120 ms scheduler jitter: %s' % jitter_run.violations)
    case.check(len(missed.violations) == 1 and workers[-1] in missed.violations[0], 'a sampler that missed a worker at a 20 ms cadence was accepted: %s' % missed.violations)
    case.check(len(no_samples.violations) == 1, 'a sampler that recorded zero samples was accepted: %s' % no_samples.violations)
    case.check(len(idle.violations) == 1, 'a run in which no worker started was accepted as missing none')
    case.check(not idle_ok.violations, 'sampling_valid_or_idle rejected an active unblinded idle sampler: %s' % idle_ok.violations)
    case.check(len(idle_dead.violations) == 1, 'sampling_valid_or_idle accepted a stalled idle sampler: %s' % idle_dead.violations)
    case.check(len(idle_warmup.violations) == 1, 'sampling_valid_or_idle accepted an idle sampler whose only polls were the warm-up before the command: %s' % idle_warmup.violations)
    case.check(outside_window == 0 and inside_window == 3, 'polls outside the command lifetime were counted: outside=%d inside=%d' % (outside_window, inside_window))
    case.check(len(idle_blind.violations) == 1, 'sampling_valid_or_idle accepted a blinded idle sampler: %s' % idle_blind.violations)
    case.check(overlap == (3, {'a': 2, 'b': 1}), 'three overlapping records were counted as %s' % (overlap,))
    case.check(back_to_back == (1, {'a': 1}), 'a record that starts as another ends was counted as an overlap: %s' % (back_to_back,))
    case.check(unended == (2, {'a': 2}), 'a record with no end was not counted as busy to the end: %s' % (unended,))
    return case


def case_nested_other_key():
    """F1: a key requested under another key's slot still waits for an unnested holder of that key; only its own holder's chain is exempt."""
    case = Case('F1 nested key', 'gate test.K under fm-duration.py run test.other waits for an unnested test.K holder; under its own holder it runs at once')
    world = World('nested-other-key')
    only_one = dict(FM_TEST_KEY_SLOTS='1')
    ready = world.folder / 'holder.ready'
    holder = world.launch('holder', [pyshim, tool('fm-duration.py'), 'gate', 'test.K', '--', 'bash', '-c', 'touch "$1"; sleep 4', '_', str(ready)], extra=only_one)
    wait_until(lambda: ready.exists(), holder)
    marker = world.folder / 'nested.ran'
    probe = world.launch('probe', [pyshim, tool('fm-duration.py'), 'run', 'test.other', '--', pyshim, tool('fm-duration.py'), 'gate', 'test.K', '--', 'touch', str(marker)], extra=only_one)
    holder.wait()
    ended = time.time()
    codes = wait_all([probe])
    ran = marker.stat().st_mtime if marker.exists() else None
    case.measure(probe_exit=codes, nested_ran_after_holder_end_s=None if ran is None else round(ran - ended, 2))
    case.check(codes == [0], 'the nested request never completed: %s' % world.text('probe')[-200:])
    case.check(ran is not None and ran >= ended - 0.05, 'a key requested under another key ran %.2f s before the unnested holder of that key ended' % (ended - (ran or 0)))
    # Control: the same key nested under its own holder takes no second slot and runs at once.
    own = world.folder / 'own.ran'
    began = time.monotonic()
    own_run = world.launch('own', [pyshim, tool('fm-duration.py'), 'gate', 'test.own', '--', pyshim, tool('fm-duration.py'), 'gate', 'test.own', '--', 'touch', str(own)], extra=only_one)
    own_code = wait_all([own_run])
    case.measure(own_ancestry_exit=own_code, own_ancestry_seconds=round(time.monotonic() - began, 1))
    case.check(own_code == [0] and own.exists(), 'a key nested under its own holder did not finish (it must take no second slot)')
    return case


def case_sibling_runners():
    """F2: independent sibling runners that inherit one reservation together run no more workers than the passes held."""
    case = Case('F2 siblings', 'an outer suite under p passes starts several nested fm-test-run.sh at once; workers alive together never exceed p')
    rows = {}
    for label, cores, p, siblings in (('one-pass-two-siblings', 1, 1, 2), ('two-passes-three-siblings', 2, 2, 3)):
        world = World('siblings-' + label, cores=cores)
        names = isolated_scripts(siblings)
        path = runner_repo(world, names, 0.8)
        world.sample_start()
        script = 'cd "$1" || exit 1; shift; for s in "$@"; do bin/fm-test-run.sh --jobs %d "tests/$s" & done; wait' % p
        outer = world.launch('outer', ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', str(p), '--label', 'outer', '--', 'bash', '-c', script, '_', str(path)] + names,
                             extra=dict(FM_CONC_GROUP='outer'))
        codes = wait_all([outer])
        seen = world.sample_stop()
        began = len(starts(world))
        rows[label] = dict(passes=p, sibling_runners=siblings, workers_started=began, sampled_max_workers_total=seen['peak_total'], sampled_max_passes_held=seen['peak_held'])
        sampler_saw_every_worker(case, seen, started_ids(world), label)
        logged_within(case, world, label, p)
        case.check(codes == [0], '%s: the outer suite failed: %s' % (label, world.text('outer')[-300:]))
        case.check(began == siblings, '%s: %d of %d sibling workers started' % (label, began, siblings))
        case.check(seen['peak_total'] <= p, '%s: %d workers alive together under %d pass(es)' % (label, seen['peak_total'], p))
    case.measure(**rows)
    return case


def case_mixed_cycle():
    """F3: a plain gate holder that calls run test.B and a pass holder that calls gate test.A both finish."""
    case = Case('F3 mixed cycle', 'gate test.A (holder) -> run test.B, while a pass holder calls gate test.A, pool of 1')
    world = World('mixed-cycle', cores=1)
    only_one = dict(FM_TEST_KEY_SLOTS='1')
    b_ready, a_done, b_done = (world.folder / name for name in ('b.ready', 'a.done', 'b.done'))
    pass_holder = world.launch('b', ['bash', tool('fm-cpu-pass.sh'), 'run', '--label', 'pass-holder', '--', 'bash', '-c',
                                     'touch "$1"; sleep 2; exec "$2" "$3" gate test.A -- touch "$4"', '_', str(b_ready), pyshim, tool('fm-duration.py'), str(b_done)], extra=only_one)
    wait_until(lambda: b_ready.exists(), pass_holder)
    plain = world.launch('a', [pyshim, tool('fm-duration.py'), 'gate', 'test.A', '--', pyshim, tool('fm-duration.py'), 'run', 'test.B', '--', 'touch', str(a_done)], extra=only_one)
    began = time.monotonic()
    codes = wait_all([pass_holder, plain])
    case.measure(exit_codes=codes, seconds=round(time.monotonic() - began, 1))
    case.check(codes == [0, 0] and a_done.exists() and b_done.exists(), 'the plain slot holder and the pass holder did not both finish: %s a=%s b=%s' % (codes, world.text('a')[-200:], world.text('b')[-200:]))
    return case


def case_lease_slot_cycle():
    """F3 one level down: a nested gate holder that calls a nested run, and a leaseholder that calls the gate's key, both finish."""
    case = Case('F3 lease cycle', 'under one pass: gate test.A -> fm-cpu-pass.sh run, while a sibling leaseholder calls gate test.A, pool of 1')
    world = World('lease-cycle', cores=1)
    only_one = dict(FM_TEST_KEY_SLOTS='1')
    b_ready, a_done, b_done = (world.folder / name for name in ('b.ready', 'a.done', 'b.done'))
    script = ('cd "$1" || exit 1\n'
              'bash "$2" run -- bash -c \'touch "$1"; sleep 2; exec "$2" "$3" gate test.A -- touch "$4"\' _ "$3" "$4" "$5" "$6" &\n'
              'while [ ! -e "$3" ]; do sleep 0.05; done\n'
              '"$4" "$5" gate test.A -- bash "$2" run -- touch "$8" &\n'
              'wait\n')
    outer = world.launch('outer', ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '1', '--label', 'outer', '--', 'bash', '-c', script, '_',
                                   str(repo), tool('fm-cpu-pass.sh'), str(b_ready), pyshim, tool('fm-duration.py'), str(b_done), 'unused', str(a_done)], extra=only_one)
    began = time.monotonic()
    codes = wait_all([outer])
    case.measure(exit_codes=codes, seconds=round(time.monotonic() - began, 1))
    case.check(codes == [0] and a_done.exists() and b_done.exists(), 'the nested slot holder and the leaseholder did not both finish: %s %s' % (codes, world.text('outer')[-300:]))
    return case


@ci_only
def case_holder_killed():
    """F6: a pass stays held until its command ends, so killing only the holder frees nothing for a second worker."""
    case = Case('F6 holder kill', 'SIGKILL of only the gate / pass-holder process: a queued request does not start until the worker ends')
    rows = {}
    for label, make in (('gate --cpu-pass', lambda w: [pyshim, tool('fm-duration.py'), 'gate', '--cpu-pass', 'killed-gate', 'test.killed'] + ['--'] + w.work('first', 5)),
                        ('fm-cpu-pass.sh run', lambda w: ['bash', tool('fm-cpu-pass.sh'), 'run', '--label', 'killed-run', '--'] + w.work('first', 5))):
        world = World('holder-killed-' + label.split()[0].replace('.', ''), cores=1)
        world.sample_start()
        first = world.launch('first', make(world), extra=dict(FM_TEST_KEY_SLOTS='1'))
        wait_until(lambda: any(group == 'first' for group, _, _ in starts(world)), first)
        queued = world.launch('queued', ['bash', tool('fm-cpu-pass.sh'), 'run', '--label', 'queued', '--'] + world.work('queued', 0.3))
        time.sleep(0.6)
        try:
            os.kill(first.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        time.sleep(1.5)
        queued_early = any(group == 'queued' for group, _, _ in starts(world))
        codes = wait_all([queued])
        seen = world.sample_stop()
        queued_start = [stamp for group, _, stamp in starts(world) if group == 'queued']
        first_end = [stamp for group, _, stamp in ends(world) if group == 'first']
        rows[label] = dict(queued_started_before_the_worker_ended=queued_early, sampled_max_workers_total=seen['peak_total'], queued_exit=codes)
        case.check(codes == [0], '%s: the queued request never ran: %s' % (label, world.text('queued')[-200:]))
        case.check(not queued_early and seen['peak_total'] <= 1, '%s: killing only the holder let %d workers run under one pass (queued started early: %s)' % (label, seen['peak_total'], queued_early))
        case.check(queued_start and first_end and queued_start[0] >= first_end[0], '%s: the queued worker started (%s) before the first worker actually ended (%s)' % (label, queued_start[:1], first_end[:1]))
    case.measure(**rows)
    return case


def case_one_candidate_proof():
    """F7: a proof of one candidate records the one worker it ran, not the --jobs it was asked for."""
    case = Case('F7 one candidate', 'bin/fm-test-isolation-proof.sh --pool fam --jobs 2 over a single candidate, pool of 2')
    world = World('one-candidate', cores=2)
    family = proof_family_repo(world, ['fm-fam-0.test.sh'])
    artifact = world.folder / 'proof.json'
    run = world.launch('proof', ['bash', str(family / 'bin' / 'fm-test-isolation-proof.sh'), '--pool', 'fam', '--jobs', '2', '--json', str(artifact)])
    code = wait_all([run])
    recorded = json.loads(artifact.read_text()) if artifact.exists() else {}
    case.measure(markers=proof_markers(world.text('proof', 'out')), recorded_concurrency=recorded.get('concurrency'), jobs_enabled=recorded.get('fm_test_run_jobs_enabled'))
    case.check(code == [0], 'the proof failed: %s' % world.text('proof')[-300:])
    case.check(proof_markers(world.text('proof', 'out')) == ['FM_ISOLATION_BEGIN planned=1', 'FM_ISOLATION_SUMMARY concurrency=1'], 'the proof did not record the one worker it ran: %s' % proof_markers(world.text('proof', 'out')))
    case.check(recorded.get('concurrency') == 1 and recorded.get('fm_test_run_jobs_enabled') is False, 'the artifact overstated what ran: %s' % recorded)
    return case


ASYNC_INNER = r"""set -eu
if [ -e "$1/$2.end" ] || [ -e "$1/$3.end" ]; then echo after > "$1/$2.inner"; else echo before > "$1/$2.inner"; fi"""
ASYNC_OUTER = r"""set -eu
d=$1 self=$2 peer=$3 py=$4 dur=$5 mode=$6 inner=$7
: > "$d/$self.ready"
while [ ! -e "$d/$peer.ready" ]; do sleep 0.05; done
if [ "$mode" = async ]; then
  "$py" "$dur" gate "test.$peer" -- /bin/bash -c "$inner" _ "$d" "$self" "$peer" > "$d/$self.child.out" 2> "$d/$self.child.err" &
  echo "$!" > "$d/$self.child.pid"
  sleep 6
  : > "$d/$self.end"
elif [ "$mode" = timer ]; then
  exec 9<> "$d/fifo.$self"
  "$py" "$dur" gate "test.$peer" -- /bin/bash -c "$inner" _ "$d" "$self" "$peer" > "$d/$self.child.out" 2> "$d/$self.child.err" &
  echo "$!" > "$d/$self.child.pid"
  IFS= read -r -t 8 unused <&9 || :  # fixed-wait: pacing - the outer holds its gate on a builtin timer by design
  : > "$d/$self.end"
else
  "$py" "$dur" gate "test.$peer" -- /bin/bash -c "$inner" _ "$d" "$self" "$peer" > "$d/$self.child.out" 2> "$d/$self.child.err"
  : > "$d/$self.end"
fi"""


def case_async_cycle():
    """R1: a request registered by a background descendant, while its holder keeps running, is not a wait cycle."""
    case = Case('R1 async cycle', 'two outer gates each start the other key in the background and wait on a sleep or a builtin timer: no extra copy while either outer runs')
    for label, modes in (('both-async', ('async', 'async')), ('one-sync-one-async', ('sync', 'async')), ('builtin-timer', ('timer', 'timer'))):
        world = World('async-cycle-' + label, cores=2)
        for name in 'AB':
            os.mkfifo(world.folder / ('fifo.' + name))
        procs = []
        for (name, peer), mode in zip((('A', 'B'), ('B', 'A')), modes):
            procs.append(world.launch(name, [pyshim, tool('fm-duration.py'), 'gate', 'test.' + name, '--', '/bin/bash', '-c', ASYNC_OUTER, '_',
                                             str(world.folder), name, peer, pyshim, tool('fm-duration.py'), mode, ASYNC_INNER], extra=dict(FM_TEST_KEY_SLOTS='1')))
        codes = wait_all(procs)
        wait_until(lambda: all((world.folder / (name + '.inner')).exists() for name in 'AB'), *(pid_file_peer(world.folder / (name + '.child.pid')) for name in 'AB'))
        inner = {name: (world.folder / (name + '.inner')).read_text().strip() if (world.folder / (name + '.inner')).exists() else 'missing' for name in 'AB'}
        notices = {name: 'beside its limit' in (world.folder / (name + '.child.err')).read_text() if (world.folder / (name + '.child.err')).exists() else False for name in 'AB'}
        case.measure(**{label + '_outer_exit': codes, label + '_inner_started': inner, label + '_cycle_notices': notices})
        case.check(codes == [0, 0], '%s: an outer gate failed: %s' % (label, codes))
        case.check(inner == {'A': 'after', 'B': 'after'}, '%s: a request ran beside its limit while the other outer gate was still running: %s' % (label, inner))
        case.check(not any(notices.values()), '%s: a wait cycle was declared for requests that are not a cycle: %s' % (label, notices))
    return case


def reservation_env(world, tmp, group=None, **more):
    home = world.folder / 'home'
    home.mkdir(exist_ok=True)
    settings = dict(FM_TEST_KEY_SLOTS='1', FM_CONC_GROUP=group or 'one')
    settings.update(more)
    world.env = dict(world.env, HOME=str(home), TMPDIR=str(tmp), **settings)


def case_one_reservation():
    """R2: every nested admit draws on the one real reservation, whatever its key, and never asks for more than it holds."""
    case = Case('R2 one reservation', 'same-key sibling runners, sibling isolation proofs and an oversized gate request under one held pass')
    tmp = root / 'r2-tmp'
    tmp.mkdir(exist_ok=True)
    name = 'fm-arm-pretool-check.test.sh'
    other = 'fm-backend-herdr.test.sh'
    for label, selected, key in (('same-key', [name, name], 'test.tests/' + name), ('different-key-control', [name, other], 'test.other')):
        world = World('r2-siblings-' + label, cores=1)
        sandbox = runner_repo(world, sorted(set(selected)), 1.2)
        reservation_env(world, tmp, 'siblings')
        script = 'cd "$1" || exit 1; bin/fm-test-run.sh --jobs 1 "$2" >"$4/a.log" 2>&1 & bin/fm-test-run.sh --jobs 1 "$3" >"$4/b.log" 2>&1 & wait'
        world.sample_start()
        outer = world.launch('outer', [pyshim, tool('fm-duration.py'), 'gate', '--cpu-pass', 'r2-outer', key, '--', '/bin/bash', '-c', script, '_',
                                       str(sandbox), 'tests/' + selected[0], 'tests/' + selected[1], str(world.folder)])
        codes = wait_all([outer])
        seen = world.sample_stop()
        began = len(starts(world))
        sampler_saw_every_worker(case, seen, started_ids(world), label)
        logged_within(case, world, label, 1)
        case.measure(**{label + '_exit': codes, label + '_workers_started': began, label + '_peak_workers': seen['peak_total'], label + '_peak_passes': seen['peak_held']})
        case.check(codes == [0], '%s: the outer gate failed: %s' % (label, world.text('outer')[-300:]))
        case.check(began == 2, '%s: %d of 2 sibling workers started' % (label, began))
        case.check(seen['peak_total'] <= 1, '%s: %d workers alive together under one held pass' % (label, seen['peak_total']))
    world = World('r2-sibling-proofs', cores=1)
    family = proof_family_repo(world, ['fm-fam-0.test.sh'], body='exec "$FM_CONC_PYTHON" "$FM_CONC_WORKER" "$FM_CONC_ALIVE" proofs 1.2\n')
    reservation_env(world, tmp, 'proofs')
    script = 'cd "$1" || exit 1; bin/fm-test-isolation-proof.sh --pool fam --jobs 1 >"$2/a.log" 2>&1 & bin/fm-test-isolation-proof.sh --pool fam --jobs 1 >"$2/b.log" 2>&1 & wait'
    world.sample_start()
    outer = world.launch('outer', ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '1', '--', '/bin/bash', '-c', script, '_', str(family), str(world.folder)])
    codes = wait_all([outer])
    seen = world.sample_stop()
    began = len(starts(world))
    sampler_saw_every_worker(case, seen, started_ids(world), 'sibling proofs')
    logged_within(case, world, 'sibling proofs', 1)
    case.measure(proofs_exit=codes, proofs_workers_started=began, proofs_peak_workers=seen['peak_total'], proofs_peak_passes=seen['peak_held'])
    case.check(codes == [0], 'sibling proofs: the outer holder failed: %s' % world.text('outer')[-300:])
    case.check(began == 2, 'sibling proofs: %d of 2 candidate workers started' % began)
    case.check(seen['peak_total'] <= 1, 'sibling proofs: %d candidate workers alive together under one held pass' % seen['peak_total'])
    for requested, expect_ran in (('1', True), ('2', False)):
        world = World('r2-gate-passes-' + requested, cores=1)
        reservation_env(world, tmp)
        marker = world.folder / 'ran'
        boundary = world.launch('boundary', ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '1', '--', pyshim, tool('fm-duration.py'), 'gate', '--passes', requested,
                                             'test.boundary', '--', '/usr/bin/touch', str(marker)])
        code = wait_all([boundary])
        case.measure(**{'gate_passes_%s_exit' % requested: code, 'gate_passes_%s_command_started' % requested: marker.exists()})
        case.check(code == ([0] if expect_ran else [125]), 'gate --passes %s inside one held pass exited %s: %s' % (requested, code, world.text('boundary')[-200:]))
        case.check(marker.exists() is expect_ran, 'gate --passes %s inside one held pass: command started = %s' % (requested, marker.exists()))
    # Single same-key nesting keeps working: the inner gate leases the one token of the reservation its ancestor holds.
    world = World('r2-single-nesting', cores=1)
    reservation_env(world, tmp)
    marker = world.folder / 'ran'
    nest = world.launch('nest', [pyshim, tool('fm-duration.py'), 'gate', 'test.same', '--', pyshim, tool('fm-duration.py'), 'gate', 'test.same', '--', '/usr/bin/touch', str(marker)])
    code = wait_all([nest])
    case.measure(single_nesting_exit=code)
    case.check(code == [0] and marker.exists(), 'a key nested under its own holder did not finish: %s' % world.text('nest')[-200:])
    return case


def case_jobs_clamp():
    """R3: the proof runs, prints and records no more workers than it has candidates and passes, for a --jobs value of any length."""
    case = Case('R3 jobs clamp', 'bin/fm-test-isolation-proof.sh --jobs of any length over one candidate, and over two candidates inside one held pass')
    tmp = root / 'r3-tmp'
    tmp.mkdir(exist_ok=True)
    for index, jobs in enumerate(('2', '1000000', '0001000000', '99999999999999999999999999')):
        world = World('r3-one-%d' % index, cores=2)
        family = proof_family_repo(world, ['fm-fam-0.test.sh'])
        artifact = world.folder / 'proof.json'
        run = world.launch('proof', ['bash', str(family / 'bin' / 'fm-test-isolation-proof.sh'), '--pool', 'fam', '--jobs', jobs, '--json', str(artifact)])
        code = wait_all([run])
        recorded = json.loads(artifact.read_text()) if artifact.exists() else {}
        markers = proof_markers(world.text('proof', 'out'))
        case.measure(**{'jobs_%d_markers' % index: markers, 'jobs_%d_recorded' % index: recorded.get('concurrency')})
        case.check(code == [0], '--jobs %s over one candidate failed: %s' % (jobs, world.text('proof')[-300:]))
        case.check(markers == ['FM_ISOLATION_BEGIN planned=1', 'FM_ISOLATION_SUMMARY concurrency=1'], '--jobs %s: the printed line is not the one worker that ran: %s' % (jobs, markers))
        case.check(recorded.get('concurrency') == 1 and recorded.get('fm_test_run_jobs_enabled') is False, '--jobs %s: the record is not the one worker that ran: %s' % (jobs, recorded))
    world = World('r3-held', cores=2)
    family = proof_family_repo(world, ['fm-fam-0.test.sh', 'fm-fam-1.test.sh'])
    reservation_env(world, tmp)
    artifact = world.folder / 'proof.json'
    world.sample_start()
    outer = world.launch('proof', ['bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '1', '--', 'bash', str(family / 'bin' / 'fm-test-isolation-proof.sh'), '--pool', 'fam',
                                   '--jobs', '1000000', '--json', str(artifact)])
    code = wait_all([outer])
    seen = world.sample_stop()
    recorded = json.loads(artifact.read_text()) if artifact.exists() else {}
    markers = proof_markers(world.text('proof', 'out'))
    sampler_saw_every_worker(case, seen, started_ids(world), 'proof inside one held pass')
    logged_within(case, world, 'proof inside one held pass', 1)
    case.measure(held_markers=markers, held_recorded=recorded.get('concurrency'), held_peak_workers=seen['peak_total'])
    case.check(code == [0], 'the proof inside one held pass failed: %s' % world.text('proof')[-300:])
    case.check(markers == ['FM_ISOLATION_BEGIN planned=1', 'FM_ISOLATION_SUMMARY concurrency=1'], 'inside one held pass the printed line is not the one worker that ran: %s' % markers)
    case.check(recorded.get('concurrency') == 1, 'inside one held pass the record is not the one worker that ran: %s' % recorded)
    case.check(seen['peak_total'] <= 1, 'inside one held pass %d candidate workers ran together' % seen['peak_total'])
    return case


def case_duration_sample():
    """R5: the test.<script> sample measures execution only: slot wait and pass wait are both left out, with the key slots on and off; FM_TEST_END keeps the pass wait."""
    case = Case('R5 duration sample', 'a script that waited about 4 s for the one pass records a sample near its own time (FM_TEST_KEY_SLOTS 1 and 0); FM_TEST_END still counts the wait')
    tmp = root / 'r5-tmp'
    tmp.mkdir(exist_ok=True)
    for slots in ('1', '0'):
        world = World('r5-sample-slots' + slots, cores=1)
        name = 'fm-arm-pretool-check.test.sh'
        sandbox = runner_repo(world, [name], 0.2)
        shutil.copy(repo / 'bin' / 'fm-duration-lib.sh', sandbox / 'bin' / 'fm-duration-lib.sh')
        ledger = world.folder / 'durations.jsonl'
        reservation_env(world, tmp, 'duration', FM_DURATION_FILE=str(ledger), FM_TEST_KEY_SLOTS=slots)
        ready = world.folder / 'holder.ready'
        holder = world.launch('holder', ['bash', tool('fm-cpu-pass.sh'), 'run', '--', 'bash', '-c', ': > "$1"; sleep 4', '_', str(ready)])
        wait_until(lambda: ready.exists(), holder)
        case.check(ready.exists(), 'slots %s: the pass holder never started' % slots)
        held_from = time.monotonic()
        runner = world.launch('runner', ['bash', '-c', 'cd "$1" && exec bin/fm-test-run.sh --jobs 1 "$2"', '_', str(sandbox), 'tests/' + name])
        codes = wait_all([holder, runner])
        waited_ms = round((time.monotonic() - held_from) * 1000)
        rows = [json.loads(line) for line in ledger.read_text().splitlines()] if ledger.exists() else []
        samples = [row.get('duration_ms') for row in rows if row.get('key') == 'test.tests/' + name]
        ended = [int(word.split('=')[1]) for line in world.text('runner', 'out').splitlines() if line.startswith('FM_TEST_END ') for word in line.split() if word.startswith('duration_ms=')]
        case.measure(**{'slots%s_exit_codes' % slots: codes, 'slots%s_ledger_samples_ms' % slots: samples, 'slots%s_fm_test_end_ms' % slots: ended, 'slots%s_run_time_ms' % slots: waited_ms})
        case.check(codes == [0, 0], 'slots %s: the holder or the runner failed: %s %s' % (slots, codes, world.text('runner')[-300:]))
        case.check(len(samples) == 1 and len(ended) == 1, 'slots %s: expected one ledger sample and one FM_TEST_END line: %s %s' % (slots, samples, ended))
        if len(samples) == 1 and len(ended) == 1:
            case.check(ended[0] - samples[0] >= 2000, 'slots %s: the sample still counts the pass wait: sample %d ms, FM_TEST_END %d ms' % (slots, samples[0], ended[0]))
            case.check(samples[0] < waited_ms - 2000, 'slots %s: the sample %d ms is not near the script time (the run took %d ms with a 4 s holder)' % (slots, samples[0], waited_ms))
            case.check(ended[0] >= 2000, 'slots %s: FM_TEST_END %d ms left the pass wait out' % (slots, ended[0]))
    return case

@ci_only
def case_guard_unavailable():
    """R6a/b: a guard that cannot be started, or token storage that cannot be created, degrades and says so once; the work still runs."""
    case = Case('R6 guard and token faults', 'injected: the guard cannot start / the token directory cannot be created: the command runs without a pass, once-said, and the pass is free')
    notice = 'without a CPU pass: cannot'
    # The faults are injected at the process boundary (a TMPDIR that is not a directory would be skipped by Python's temporary directory search),
    # and every row names its cause, so a fault that was never injected cannot pass as a degrade.
    for label, extra, cause in (('guard-fork', dict(CASE_GUARD_FAIL='1'), 'injected'), ('guard-exits', dict(CASE_GUARD_EXIT='1'), 'exited before it was ready'),
                                ('token-storage', dict(CASE_TOKEN_FAIL='1'), 'injected')):
        for route, make in (('gate', lambda w, m: [pyshim, tool('fm-duration.py'), 'gate', 'test.r6.' + label, '--', 'bash', '-c', 'printf "%s\\n" "${FM_CPU_PASS_HELD-unset}" > "$1"', '_', str(m)]),
                            ('run', lambda w, m: ['bash', tool('fm-cpu-pass.sh'), 'run', '--', 'bash', '-c', 'printf "%s\\n" "${FM_CPU_PASS_HELD-unset}" > "$1"', '_', str(m)])):
            world = World('r6-%s-%s' % (label, route), cores=1)
            marker = world.folder / 'marker'
            codes = wait_all([world.launch('probe', make(world, marker), extra=extra)])
            text = world.text('probe')
            held = marker.read_text().strip() if marker.exists() else None
            status = subprocess.run(['bash', tool('fm-cpu-pass.sh'), 'status', '--json'], env=world.env, capture_output=True, text=True)
            case.measure(**{'%s_%s_exit' % (label, route): codes, '%s_%s_marker' % (label, route): held})
            case.check(codes == [0], '%s %s: the command did not run to the end: %s' % (label, route, text[-300:]))
            case.check(held == '0', '%s %s: the command saw FM_CPU_PASS_HELD=%s, but it holds no pass' % (label, route, held))
            case.check(cause in text, '%s %s: the injected cause %r is not named, so the fault may never have happened: %s' % (label, route, cause, text[-300:]))
            case.check(text.count(notice) == 1, '%s %s: the degrade notice (%r) was said %d times: %s' % (label, route, notice, text.count(notice), text[-300:]))
            case.check(json.loads(status.stdout or '{}').get('held') == 0, '%s %s: a pass is still held after the command ended: %s' % (label, route, status.stdout[-200:]))
    return case


def case_unusable_modes():
    """H4: a gate or pool that cannot be used (no POSIX locks, a foreign-owned directory, no python3) still runs the command, once-said."""
    case = Case('H4 unusable modes', 'no POSIX locks, a foreign-owned slot and pool directory, and no python3: the command runs without a slot or pass and the cause is named')
    show = 'printf "%s\\n" "${FM_CPU_PASS_HELD-unset}" > "$1"'
    for label, extra, notices in (('no-flock', dict(CASE_NO_FCNTL='1'), ['POSIX file locks', 'without a CPU pass']),
                                  ('foreign-owner', dict(CASE_FOREIGN_OWNER='1'), ['without a slot', 'without a CPU pass', 'owned by another user'])):
        world = World('unusable-' + label, cores=1)
        marker = world.folder / 'marker'
        codes = wait_all([world.launch('probe', [pyshim, tool('fm-duration.py'), 'gate', 'test.unusable.' + label, '--', 'bash', '-c', show, '_', str(marker)], extra=extra)])
        text = world.text('probe')
        held = marker.read_text().strip() if marker.exists() else None
        case.measure(**{label + '_exit': codes, label + '_marker': held})
        case.check(codes == [0], '%s: the command did not run to the end: %s' % (label, text[-300:]))
        case.check(held == '0', '%s: the command saw FM_CPU_PASS_HELD=%s, but it holds no pass' % (label, held))
        for notice in notices:
            case.check(notice in text, '%s: the notice %r is missing: %s' % (label, notice, text[-300:]))
    world = World('unusable-no-python', cores=1)
    nopython = world.folder / 'no-python-bin'
    nopython.mkdir()
    for directory in ('/usr/bin', '/bin', '/usr/sbin', '/sbin'):
        for name in os.listdir(directory):
            if not name.startswith(('python', 'pip')) and not os.path.lexists(nopython / name):
                os.symlink(os.path.join(directory, name), nopython / name)
    marker = world.folder / 'marker'
    codes = wait_all([world.launch('pool', ['bash', tool('fm-cpu-pass.sh'), 'run', '--', 'bash', '-c', show, '_', str(marker)], extra=dict(PATH=str(nopython)))])
    held = marker.read_text().strip() if marker.exists() else None
    case.measure(no_python_run_exit=codes, no_python_run_marker=held)
    case.check(codes == [0] and held == '0' and 'python3 not found' in world.text('pool'), 'no python3: the pass tool did not run the command once-said with no pass: %s %s' % (codes, world.text('pool')[-300:]))
    sandbox = runner_repo(world, ['fm-arm-pretool-check.test.sh'], 0.2)
    codes = wait_all([world.launch('runner', ['bash', '-c', 'cd "$1" && exec bin/fm-test-run.sh --jobs 1 tests/fm-arm-pretool-check.test.sh', '_', str(sandbox)], extra=dict(PATH=str(nopython), FM_CONC_GROUP='nopython'))])
    ended = [line for line in world.text('runner', 'out').splitlines() if line.startswith('FM_TEST_END ')]
    case.measure(no_python_runner_exit=codes, no_python_runner_end=ended[:1])
    case.check(codes == [0] and len(ended) == 1 and ' exit=0 ' in ended[0], 'no python3: the runner did not run its script without a slot: %s %s' % (codes, world.text('runner')[-300:]))
    return case


@ci_only
def case_guard_pipe_window():
    """R6a: the holder killed right after its command started, with a command that closed every descriptor it inherited: the pass stays held until the worker ends."""
    case = Case('R6 guard pipe window', 'SIGKILL of the holder after the worker started, the worker having closed all inherited descriptors: a queued request starts only after the worker ended')
    rows = {}
    for label, make in (('gate', lambda w: [pyshim, tool('fm-duration.py'), 'gate', '--cpu-pass', 'pipe-gate', 'test.pipe', '--'] + w.work('first', 3)),
                        ('fm-cpu-pass.sh run', lambda w: ['bash', tool('fm-cpu-pass.sh'), 'run', '--label', 'pipe-run', '--'] + w.work('first', 3))):
        world = World('pipe-' + label.split()[0].replace('.', ''), cores=1)
        first = world.launch('first', make(world), extra=dict(FM_CONC_CLOSE_FDS='1', FM_TEST_KEY_SLOTS='1'))
        wait_until(lambda: any(group == 'first' for group, _, _ in starts(world)), first)
        queued = world.launch('queued', ['bash', tool('fm-cpu-pass.sh'), 'run', '--label', 'queued', '--'] + world.work('queued', 0.3))
        time.sleep(0.5)
        try:
            os.kill(first.pid, signal.SIGKILL)
        except ProcessLookupError:
            pass
        codes = wait_all([queued])
        first_end = [stamp for group, _, stamp in ends(world) if group == 'first']
        queued_start = [stamp for group, _, stamp in starts(world) if group == 'queued']
        rows[label] = dict(queued_exit=codes, first_end=first_end[:1], queued_start=queued_start[:1])
        case.check(codes == [0], '%s: the queued request never ran: %s' % (label, world.text('queued')[-200:]))
        case.check(first_end and queued_start and queued_start[0] >= first_end[0], '%s: the queued worker started (%s) before the worker whose holder was killed ended (%s)' % (label, queued_start[:1], first_end[:1]))
    case.measure(**rows)
    return case


def nopython_path(world):
    fake = world.folder / 'no-python-bin'
    fake.mkdir(exist_ok=True)
    for name, path in (('dirname', '/usr/bin/dirname'), ('sysctl', '/usr/sbin/sysctl'), ('getconf', '/usr/bin/getconf')):
        if os.path.exists(path) and not (fake / name).exists():
            os.symlink(path, fake / name)
    return fake


def case_degrade_nested():
    """R4 (F4): a nested request degrades like a top-level one: no flock or no python3 runs the command and says so once, never an AttributeError or a silent run."""
    case = Case('F4 nested degrade', 'no POSIX locks and no python3, fresh and inside a held pass with tokens: the command runs and the notice is said once')
    for fault in ('no-flock', 'no-python'):
        for nested in (False, True):
            label = fault + ('-nested' if nested else '-fresh')
            world = World('degrade-' + label, cores=1)
            marker = world.folder / 'ran'
            if fault == 'no-flock':
                inner = ['/usr/bin/env', 'CASE_NO_FCNTL=1', pyshim, tool('fm-cpu-pass.py'), 'run', '--passes', '1', '--', '/usr/bin/touch', str(marker)]
            else:
                inner = ['/usr/bin/env', 'PATH=' + str(nopython_path(world)), '/bin/bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '1', '--', '/usr/bin/touch', str(marker)]
            command = (['/bin/bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '1', '--'] + inner) if nested else inner
            code = wait_all([world.launch('run', command)])
            text = world.text('run')
            notices = text.count('without a CPU pass') + text.count('without leasing')
            case.measure(**{label + '_exit': code, label + '_started': marker.exists(), label + '_notices': notices})
            case.check(code == [0] and marker.exists(), '%s: the command did not run: exit %s %s' % (label, code, text[-300:]))
            case.check(notices == 1, '%s: the degrade notice was said %d times (it must be said once): %s' % (label, notices, text[-300:]))
            case.check('AttributeError' not in text and 'Traceback' not in text, '%s: a traceback escaped: %s' % (label, text[-300:]))
    return case


def case_pass_count_bounds():
    """R2 (F2): a pass count below one, above the inherited count or above the pool size is a usage error that runs nothing; valid nested siblings share the real reservation."""
    case = Case('F2 pass counts', 'nested gate --passes 0 and -1, fresh --passes above the pool: exit 125, no command; the compliant controls run')
    tmp = root / 'f2-tmp'
    tmp.mkdir(exist_ok=True)
    script = ('py=$1 dur=$2 worker=$3 alive=$4 count=$5 folder=$6\n'
              '"$py" "$dur" gate --passes "$count" test.same -- "$py" "$worker" "$alive" sibling 1.2 > "$folder/a.child" 2>&1 & a=$!\n'
              '"$py" "$dur" gate --passes "$count" test.same -- "$py" "$worker" "$alive" sibling 1.2 > "$folder/b.child" 2>&1 & b=$!\n'
              'wait "$a"; ra=$?; wait "$b"; rb=$?\n'
              'printf "%s %s\\n" "$ra" "$rb" > "$folder/codes"\n')
    for count, expected_codes, expected_started in (('1', '0 0', 2), ('0', '125 125', 0), ('-1', '125 125', 0)):
        world = World('f2-nested-' + count.replace('-', 'm'), cores=1)
        reservation_env(world, tmp)
        world.sample_start()
        outer = world.launch('outer', [pyshim, tool('fm-duration.py'), 'gate', 'test.same', '--', '/bin/bash', '-c', script, '_', pyshim, tool('fm-duration.py'),
                                       str(worker), str(world.alive), count, str(world.folder)])
        code = wait_all([outer])
        seen = world.sample_stop()
        codes = (world.folder / 'codes').read_text().strip() if (world.folder / 'codes').exists() else 'missing'
        began = len(starts(world))
        sampling_valid_or_idle(case, seen, started_ids(world), 'nested --passes ' + count, expected_started)
        logged_within(case, world, 'nested --passes ' + count, 1)
        case.measure(**{'nested_%s_outer' % count: code, 'nested_%s_child_exits' % count: codes, 'nested_%s_workers_started' % count: began, 'nested_%s_peak' % count: seen['peak_total']})
        case.check(code == [0], 'nested --passes %s: the outer gate failed: %s' % (count, world.text('outer')[-200:]))
        case.check(codes == expected_codes, 'nested --passes %s: the child exits were %s, expected %s' % (count, codes, expected_codes))
        case.check(began == expected_started, 'nested --passes %s: %d workers started, expected %d' % (count, began, expected_started))
        case.check(seen['peak_total'] <= 1, 'nested --passes %s: %d workers alive together under one held pass' % (count, seen['peak_total']))
    for cores, requested, expected_code, expected_ran, expected_held in ((1, '2', 125, False, 0), (1, '1', 0, True, 1), (2, '2', 0, True, 2)):
        world = World('f2-fresh-%s-in-%d' % (requested, cores), cores=cores)
        reservation_env(world, tmp)
        marker = world.folder / 'ran'
        world.sample_start()
        probe = world.launch('fresh', [pyshim, tool('fm-duration.py'), 'gate', '--passes', requested, 'test.fresh', '--', 'bash', '-c', 'touch "$1"; sleep 1', '_', str(marker)])
        code = wait_all([probe])
        seen = world.sample_stop()
        case.measure(**{'fresh_%s_in_%d_exit' % (requested, cores): code, 'fresh_%s_in_%d_peak_held' % (requested, cores): seen['peak_held']})
        case.check(code == [expected_code], 'fresh --passes %s in a pool of %d exited %s: %s' % (requested, cores, code, world.text('fresh')[-200:]))
        case.check(marker.exists() is expected_ran, 'fresh --passes %s in a pool of %d: command started = %s' % (requested, cores, marker.exists()))
        case.check(seen['peak_held'] == expected_held, 'fresh --passes %s in a pool of %d held %d passes, expected %d' % (requested, cores, seen['peak_held'], expected_held))
    return case


def case_missing_helper_counts():
    """Main 1750 item 1: with the pool helper missing, fm-duration.py gate refuses invalid pass counts exactly as with it; valid counts still run."""
    case = Case('R6-1 missing-helper counts', 'fm-duration.py alone (no fm-cpu-pass.py beside it): nested --passes 2 in a one-pass reservation and fresh --passes above the CPU count exit 125 and run nothing; --passes 1 runs')
    world = World('missing-helper-counts', cores=2)
    lone = world.folder / 'lone' / 'bin'
    lone.mkdir(parents=True)
    shutil.copy(repo / 'bin' / 'fm-duration.py', lone / 'fm-duration.py')
    rows = (('nested-over-inherited', True, '2', 125), ('nested-valid', True, '1', 0), ('fresh-over-pool', False, '3', 125), ('fresh-valid', False, '2', 0))
    for label, nested, count, expected in rows:
        marker = world.folder / (label + '.ran')
        command = [pyshim, str(lone / 'fm-duration.py'), 'gate', '--passes', count, 'test.lone.' + label, '--', '/usr/bin/touch', str(marker)]
        if nested:
            command = ['/bin/bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '1', '--'] + command
        code = wait_all([world.launch(label, command)])
        case.measure(**{label + '_exit': code, label + '_ran': marker.exists()})
        case.check(code == [expected], '%s: exit %s, expected %d: %s' % (label, code, expected, world.text(label)[-200:]))
        case.check(marker.exists() is (expected == 0), '%s: command started = %s' % (label, marker.exists()))
    return case


def round6_proof_repo(world, bodies):
    """A family repository with the real proof and pool, two candidates with the given bodies, and the stub runner."""
    path = proof_family_repo(world, ['fm-fam-0.test.sh', 'fm-fam-1.test.sh'], body='true\n')
    for index, body in enumerate(bodies):
        (path / 'tests' / ('fm-fam-%d.test.sh' % index)).write_text('#!/bin/bash\n' + body)
    return path


def case_proof_own_interval():
    """Main 1750 items 2-4: the proof's concurrency is measured over each candidate's own run, a lease notice never hides a skip, and an unusable lease is said."""
    case = Case('R6-2/3/4 proof', 'serialized launch records 1 (concurrent control 2); a contended skip fails like an uncontended one; a nested proof without python3 says it cannot lease')
    # Item 2: a bash launcher that holds candidate 1 back until candidate 0 has exited (a lock it holds), after the proof's own start.
    launcher = ('#!' + python + '\nimport fcntl, os, sys, time\nfrom pathlib import Path\n'
                'd = Path(os.environ["R6_SHARED"])\n'
                'if os.environ.get("R6_MODE") == "serial" and sys.argv[1:2] == ["tests/fm-fam-1.test.sh"]:\n'
                '    while not (d / "first-ready").exists(): time.sleep(.01)\n'
                '    with open(d / "first.lock", "a+") as lock: fcntl.flock(lock, fcntl.LOCK_EX)\n'
                'os.execv("/bin/bash", ["/bin/bash"] + sys.argv[1:])\n')
    first = ('exec "$FM_CONC_PYTHON" -c \'import fcntl, os, sys, time\nd = os.environ["R6_SHARED"]\n'
             'if os.environ["R6_MODE"] == "serial":\n    lock = open(d + "/first.lock", "a+"); fcntl.flock(lock, fcntl.LOCK_EX)\n'
             'open(d + "/first-ready", "w").close()\n'
             'if os.environ["R6_MODE"] != "serial":\n    while not os.path.exists(d + "/second-ready"): time.sleep(.01)\n'
             'time.sleep(.35)\nos._exit(0)\'\n')
    second = ': > "$R6_SHARED/second-ready"; while [ ! -e "$R6_SHARED/first-ready" ]; do sleep .01; done; sleep .35\n'
    for mode, expected in (('concurrent', 2), ('serial', 1)):
        world = World('r6-interval-' + mode, cores=2)
        family = round6_proof_repo(world, [first, second])
        bindir = world.folder / 'launcher'
        bindir.mkdir()
        (bindir / 'bash').write_text(launcher)
        (bindir / 'bash').chmod(0o755)
        shared = world.folder / 'shared'
        shared.mkdir()
        env = dict(PATH=str(bindir) + os.pathsep + world.env['PATH'], R6_SHARED=str(shared), R6_MODE=mode)
        proof = world.launch('proof', ['/bin/bash', str(family / 'bin' / 'fm-test-isolation-proof.sh'), '--pool', 'fam', '--jobs', '2', '--json', str(world.folder / 'proof.json')], extra=env)
        code = wait_all([proof])
        artifact = json.loads((world.folder / 'proof.json').read_text()) if (world.folder / 'proof.json').exists() else {}
        case.measure(**{mode + '_exit': code, mode + '_recorded': artifact.get('concurrency'), mode + '_jobs_enabled': artifact.get('fm_test_run_jobs_enabled')})
        case.check(code == [0], '%s: the proof failed: %s' % (mode, world.text('proof')[-300:]))
        case.check(artifact.get('concurrency') == expected, '%s: recorded concurrency %s, expected %d' % (mode, artifact.get('concurrency'), expected))
        case.check(artifact.get('fm_test_run_jobs_enabled') is (expected == 2), '%s: jobs enabled = %s' % (mode, artifact.get('fm_test_run_jobs_enabled')))
    # Item 2, shell launcher: a bash on PATH that is itself a bash script and holds candidate 1 back until candidate 0 has ended.
    world = World('r6-interval-shell-launcher', cores=2)
    family = round6_proof_repo(world, [': > "$R6_SHARED/first-ready"; sleep .35; : > "$R6_SHARED/first-done"\n', 'sleep .35\n'])
    bindir = world.folder / 'launcher'
    bindir.mkdir()
    (bindir / 'bash').write_text('#!/bin/bash\nif [ "${1:-}" = tests/fm-fam-1.test.sh ]; then\n'
                                 '  while [ ! -e "$R6_SHARED/first-done" ]; do /bin/sleep .01; done; /bin/sleep .1\nfi\nexec /bin/bash "$@"\n')
    (bindir / 'bash').chmod(0o755)
    shared = world.folder / 'shared'
    shared.mkdir()
    proof = world.launch('proof', ['/bin/bash', str(family / 'bin' / 'fm-test-isolation-proof.sh'), '--pool', 'fam', '--jobs', '2', '--json', str(world.folder / 'proof.json')],
                         extra=dict(PATH=str(bindir) + os.pathsep + world.env['PATH'], R6_SHARED=str(shared)))
    code = wait_all([proof])
    artifact = json.loads((world.folder / 'proof.json').read_text()) if (world.folder / 'proof.json').exists() else {}
    case.measure(shell_launcher_exit=code, shell_launcher_recorded=artifact.get('concurrency'), shell_launcher_jobs_enabled=artifact.get('fm_test_run_jobs_enabled'))
    case.check(code == [0], 'shell launcher: the proof failed: %s' % world.text('proof')[-300:])
    case.check(artifact.get('concurrency') == 1 and artifact.get('fm_test_run_jobs_enabled') is False, 'shell launcher: a serial run behind a waiting bash launcher script was recorded as concurrency %s, jobs enabled %s' % (artifact.get('concurrency'), artifact.get('fm_test_run_jobs_enabled')))
    # Item 2, inherited descriptor: candidate 0 leaves a background child and exits; candidate 1 can lease only after candidate 0
    # has exited (one of two tokens is held by a blocker for the whole proof), so the candidates never ran together.
    outer_bg = ('set -u\npass=$1 family=$2 shared=$3\n'
                '"$pass" run --passes 1 -- /bin/bash -c \': > "$1/blocker-ready"; while [ ! -e "$1/release" ]; do sleep .05; done\' _ "$shared" & blocker=$!\n'
                'while [ ! -e "$shared/blocker-ready" ]; do sleep .05; done\n'
                'cd "$family" || exit 1\n'
                '/bin/bash bin/fm-test-isolation-proof.sh --pool fam --jobs 2 --json "$shared/proof.json" > "$shared/proof.out" 2> "$shared/proof.err"\n'
                'rc=$?\n: > "$shared/release"; wait "$blocker"; exit "$rc"\n')
    world = World('r6-interval-background-child', cores=2)
    family = round6_proof_repo(world, ['sleep 3 > /dev/null 2>&1 &\nsleep .3\n', 'sleep .3\n'])
    shared = world.folder / 'shared'
    shared.mkdir()
    code = wait_all([world.launch('outer', ['/bin/bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '2', '--', '/bin/bash', '-c', outer_bg, '_', tool('fm-cpu-pass.sh'), str(family), str(shared)])])
    artifact = json.loads((shared / 'proof.json').read_text()) if (shared / 'proof.json').exists() else {}
    case.measure(background_child_exit=code, background_child_recorded=artifact.get('concurrency'), background_child_jobs_enabled=artifact.get('fm_test_run_jobs_enabled'))
    case.check(code == [0], 'background child: the proof failed: %s' % ((shared / 'proof.err').read_text()[-300:] if (shared / 'proof.err').exists() else ''))
    case.check(artifact.get('concurrency') == 1 and artifact.get('fm_test_run_jobs_enabled') is False, 'background child: a serial run whose first candidate left a background child was recorded as concurrency %s, jobs enabled %s' % (artifact.get('concurrency'), artifact.get('fm_test_run_jobs_enabled')))
    # Item 3: a skipped candidate whose lease waited first still fails the proof, contended exactly as uncontended.
    outer = ('set -u\npass=$1 family=$2 shared=$3 mode=$4\n'
             'if [ "$mode" = contended ]; then\n'
             '  "$pass" run --passes 1 -- /bin/bash -c \': > "$1/blocker-ready"; sleep 4.5\' _ "$shared" & blocker=$!\n'
             '  while [ ! -e "$shared/blocker-ready" ]; do sleep .05; done\nfi\n'
             'cd "$family" || exit 1\n'
             '/bin/bash bin/fm-test-isolation-proof.sh --pool fam --jobs 2 --json "$shared/proof.json" > "$shared/proof.out" 2> "$shared/proof.err"\n'
             'rc=$?\nif [ "$mode" = contended ]; then wait "$blocker"; fi\nexit "$rc"\n')
    # The skipped candidate's lease starts only once the other candidate runs, so with the blocker it must wait for the last token.
    hold = ('#!' + python + '\nimport os, sys, time\n'
            'if os.environ.get("R6_MODE") == "contended" and any("candidate 2" in a for a in sys.argv[1:]):\n'
            '    while not os.path.exists(os.environ["R6_SHARED"] + "/first-started"): time.sleep(.01)\n'
            'os.execv("/bin/bash", ["/bin/bash"] + sys.argv[1:])\n')
    for mode in ('uncontended', 'contended'):
        world = World('r6-skip-' + mode, cores=2)
        family = round6_proof_repo(world, [': > "$R6_SHARED/first-started"; sleep 7\n',
                                           'echo "skip: required synthetic dependency unavailable"\nsleep 1\n'])
        shared = world.folder / 'shared'
        shared.mkdir()
        bindir = world.folder / 'launcher'
        bindir.mkdir()
        (bindir / 'bash').write_text(hold)
        (bindir / 'bash').chmod(0o755)
        run = world.launch('outer', ['/bin/bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '2', '--', '/bin/bash', '-c', outer, '_', tool('fm-cpu-pass.sh'), str(family), str(shared), mode],
                           extra=dict(R6_SHARED=str(shared), R6_MODE=mode, PATH=str(bindir) + os.pathsep + world.env['PATH']))
        code = wait_all([run])
        artifact = json.loads((shared / 'proof.json').read_text()) if (shared / 'proof.json').exists() else {}
        err = (shared / 'proof.err').read_text() if (shared / 'proof.err').exists() else ''
        case.measure(**{'skip_' + mode + '_exit': code, 'skip_' + mode + '_jobs_enabled': artifact.get('fm_test_run_jobs_enabled'), 'skip_' + mode + '_lease_notice_relayed': 'lease: fm-cpu-pass: waiting' in err})
        case.check(code == [1], 'skip %s: the proof exited %s, expected 1 for a skipped candidate: %s' % (mode, code, err[-300:]))
        case.check(artifact.get('fm_test_run_jobs_enabled') is False, 'skip %s: jobs were enabled for a proof with a skipped candidate' % mode)
        case.check('gate-skipped without proving concurrency' in err, 'skip %s: the skip was not named: %s' % (mode, err[-300:]))
        if mode == 'contended':
            case.check('lease: fm-cpu-pass: waiting' in err, 'contended: the lease wait notice was not relayed to the proof stderr: %s' % err[-300:])
    # Item 4: a nested proof that cannot lease (no python3) says so once instead of running silently.
    world = World('r6-nopython-proof', cores=1)
    family = round6_proof_repo(world, ['true\n', 'true\n'])
    restricted = world.folder / 'restricted'
    restricted.mkdir()
    for name in ('bash', 'dirname', 'basename', 'date', 'awk', 'grep', 'sort', 'mktemp', 'chmod', 'find', 'stat', 'cat', 'seq', 'sleep', 'rm', 'mkdir', 'touch', 'wc', 'sed', 'head', 'tail', 'cut', 'id'):
        found = shutil.which(name, path='/usr/bin:/bin:/usr/sbin:/sbin')
        if found:
            (restricted / name).symlink_to(found)
    run = world.launch('outer', ['/bin/bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '1', '--', '/usr/bin/env', 'PATH=' + str(restricted), '/bin/bash', str(family / 'bin' / 'fm-test-isolation-proof.sh'), '--pool', 'fam', '--jobs', '1'])
    code = wait_all([run])
    err = world.text('outer')
    notices = err.count('without leasing from its reservation')
    case.measure(nopython_exit=code, nopython_notices=notices)
    case.check(code == [0], 'no python3: the nested proof failed: %s' % err[-300:])
    case.check(notices == 1, 'no python3: the cannot-lease notice was said %d times (once expected): %s' % (notices, err[-300:]))
    return case


def case_gate_chain_cycle():
    """A-4 (Main 1723): a wait cycle whose every link is a gate, reached through exec, is proven from the gates' own registrations and drains."""
    case = Case('A-4 gate chain cycle', 'gate A -> (exec) gate mid.A -> gate B while gate B -> (exec) gate mid.B -> gate A: both finish, each link being a gate that waits only for its command')
    world = World('gate-chain-cycle', cores=4)
    only_one = dict(FM_TEST_KEY_SLOTS='1')
    script = 'touch "$1"; while [ ! -e "$2" ]; do sleep 0.05; done; exec "$3" "$4" gate "$5" -- "$3" "$4" gate "$6" -- touch "$7"'
    a_ready, b_ready, a_done, b_done = (world.folder / name for name in ('a.ready', 'b.ready', 'a.done', 'b.done'))
    gate_a = world.launch('a', [pyshim, tool('fm-duration.py'), 'gate', 'test.chain.a', '--', 'bash', '-c', script, '_', str(a_ready), str(b_ready), pyshim, tool('fm-duration.py'), 'test.chain.mid.a', 'test.chain.b', str(a_done)], extra=only_one)
    gate_b = world.launch('b', [pyshim, tool('fm-duration.py'), 'gate', 'test.chain.b', '--', 'bash', '-c', script, '_', str(b_ready), str(a_ready), pyshim, tool('fm-duration.py'), 'test.chain.mid.b', 'test.chain.a', str(b_done)], extra=only_one)
    began = time.monotonic()
    codes = wait_all([gate_a, gate_b])
    case.measure(exit_codes=codes, seconds=round(time.monotonic() - began, 1))
    case.check(codes == [0, 0] and a_done.exists() and b_done.exists(), 'the two gate chains did not both finish: %s %s %s' % (codes, world.text('a')[-200:], world.text('b')[-200:]))
    return case


def case_cycle_tail():
    """Main 1750 item 5, control: a waiter that only waits on a proven cycle (a tail) is never the one admitted; the cycle's own earliest member is."""
    case = Case('A-4 cycle tail', 'election over registered records: W3 holds test.C and waits for test.A while gates of test.A and test.B wait on each other; W3 (and a second tail behind it) queued first: only the A/B member is elected')
    script = (r"""import importlib.util, sys
spec = importlib.util.spec_from_file_location('d', sys.argv[1]); d = importlib.util.module_from_spec(spec)
sys.dont_write_bytecode = True; spec.loader.exec_module(d)
holders = {'test.A': {100}, 'test.B': {200}, 'test.C': {300}, 'test.D': {400}}
d.key_holders = lambda key, limit: holders[key]
base = [dict(pid=1300, key='test.A', limit=1, chain=[300], queued_ns=1), dict(pid=1100, key='test.B', limit=1, chain=[100], queued_ns=2),
        dict(pid=1200, key='test.A', limit=1, chain=[200], queued_ns=3)]
for label, records in (('tail', base), ('two-level-tail', base + [dict(pid=1400, key='test.C', limit=1, chain=[400], queued_ns=0)]),
                       ('cycle-only', base[1:])):
    print(label, [r['pid'] for r in records if d.cycle_victim(records, r)])
""")
    result = subprocess.run([python, '-c', script, tool('fm-duration.py')], capture_output=True, text=True)
    rows = dict(line.split(' ', 1) for line in result.stdout.splitlines() if ' ' in line)
    case.measure(exit=result.returncode, elected=rows)
    case.check(result.returncode == 0, 'the election model failed: %s' % result.stderr[-300:])
    for label in ('tail', 'two-level-tail', 'cycle-only'):
        case.check(rows.get(label) == '[1100]', '%s: elected %s, expected only the cycle member 1100' % (label, rows.get(label)))
    return case


def case_mixed_version_records():
    """U6 (Main 1927), fact level: an older participant's holder record next to a new one in one pool is counted, never dropped.

    In process, no child: the older participant is simulated by holding a slot's flock and writing the record line in the
    format of the base revision's acquire (9d516486d: "pid=%d passes=%d since=%d label=%s"); the new code then takes a pass
    with its own acquire and reads the pool with its own probe_slots and status. It proves counting only: an older
    participant does not know the token reservation (rule 6) and cannot lease from it, which this case does not test."""
    import contextlib, fcntl, importlib.util, io, types
    case = Case('U6 mixed-version records', 'an old-format holder record and a new holder share a pool of 2: the new code counts both, drops neither while held, and frees the old one only when its lock ends')
    spec = importlib.util.spec_from_file_location('fm_cpu_pass_u6', tool('fm-cpu-pass.py'))
    pool_mod = importlib.util.module_from_spec(spec)
    sys.dont_write_bytecode = True
    spec.loader.exec_module(pool_mod)
    directory = str(root / 'mixed-version-pool')
    pool_mod.ensure_pool_dir(directory)
    old_format = 'pid=%d passes=%d since=%d label=%s\n'  # the base revision's record line, byte for byte
    old_fd = os.open(pool_mod.slot_path(directory, 0), os.O_RDWR | os.O_CREAT, 0o600)
    fcntl.flock(old_fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
    os.ftruncate(old_fd, 0)
    os.pwrite(old_fd, (old_format % (os.getpid(), 1, int(time.time()), 'old-code holder')).encode(), 0)
    devnull = os.open(os.devnull, os.O_WRONLY)
    new_fds = []
    try:
        new_fds = pool_mod.acquire(directory, 2, 1, 'new-code holder', devnull)
        slots = pool_mod.probe_slots(directory, 2)
        saved = (os.environ.get('FM_CPU_POOL_DIR'), pool_mod.pool_size)
        os.environ['FM_CPU_POOL_DIR'] = directory
        pool_mod.pool_size = lambda: 2
        out = io.StringIO()
        with contextlib.redirect_stdout(out):
            pool_mod.cmd_status(types.SimpleNamespace(json=True))
        status = json.loads(out.getvalue())
        os.close(old_fd)
        old_fd = None
        after = pool_mod.probe_slots(directory, 2)
    finally:
        if old_fd is not None:
            os.close(old_fd)
        pool_mod.release_fds(new_fds)
        os.close(devnull)
        if 'saved' in locals():
            if saved[0] is None:
                os.environ.pop('FM_CPU_POOL_DIR', None)
            else:
                os.environ['FM_CPU_POOL_DIR'] = saved[0]
            pool_mod.pool_size = saved[1]
    labels = sorted(holder['holder'].split('label=', 1)[-1] for holder in status['holders'])
    case.measure(new_passes_taken=len(new_fds), status_held=status['held'], status_free=status['free'], holder_labels=labels,
                 held_after_old_ends=[index for index, held, _ in after if held])
    case.check(len(new_fds) == 1, 'the new code did not take the one free pass next to the old holder: %d' % len(new_fds))
    case.check([held for _, held, _ in slots] == [True, True], 'probe_slots must count the old holder and the new one: %s' % slots)
    case.check(status['held'] == 2 and status['free'] == 0, 'status must count both holders: %s' % status)
    case.check(labels == ['new-code holder', 'old-code holder'], 'status must name both holders: %s' % labels)
    case.check([index for index, held, _ in after if held] == [1], 'the old holder is freed only when its lock ends, and the new one stays: %s' % after)
    return case


def case_multiholder_cycle():
    """A-4 (Main 1750 item 5): with two slots per key, four gate chains A1, A2 -> B and B1, B2 -> A are one proven cycle and drain, with exactly one copy admitted beside the limit; one A holder running free is no cycle, and everything waits for it."""
    case = Case('A-4 multi-holder cycle', 'FM_TEST_KEY_SLOTS=2: gates A1, A2 each (exec) gate mid -> gate B while B1, B2 each (exec) gate mid -> gate A: all four finish and one waiter is admitted; control: A2 runs free, nobody is admitted until it ends')
    two = dict(FM_TEST_KEY_SLOTS='2')
    chain = ('touch "$1/$2"; while [ "$(ls "$1" | wc -l)" -lt "$3" ]; do sleep 0.05; done; '
             'exec "$4" "$5" gate "$6" -- "$4" "$5" gate "$7" -- touch "$8"')
    for shape in ('cycle', 'free-holder-control'):
        world = World('multiholder-' + shape, cores=8)
        ready = world.folder / 'ready'
        ready.mkdir()
        procs, done = [], []
        names = [('A1', 'a', 'b'), ('A2', 'a', 'b'), ('B1', 'b', 'a'), ('B2', 'b', 'a')]
        for name, own, peer in names:
            target = world.folder / (name + '.done')
            done.append(target)
            if shape == 'free-holder-control' and name == 'A2':
                # A2 holds a slot of test.mh.a, waits for the others, then runs free for a while without waiting on anything.
                command = ['bash', '-c', 'touch "$1/A2"; while [ "$(ls "$1" | wc -l)" -lt 4 ]; do sleep 0.05; done; sleep 4; : > "$2"; touch "$3"', '_', str(ready), str(world.folder / 'A2.end'), str(target)]
            else:
                command = ['bash', '-c', chain, '_', str(ready), name, '4', pyshim, tool('fm-duration.py'), 'test.mh.mid.' + name, 'test.mh.' + peer, str(target)]
            procs.append(world.launch(name, [pyshim, tool('fm-duration.py'), 'gate', 'test.mh.' + own, '--'] + command, extra=two))
        began = time.monotonic()
        codes = wait_all(procs)
        seconds = round(time.monotonic() - began, 1)
        texts = {name: world.text(name) for name, _, _ in names}
        admitted = sorted(name for name, text in texts.items() if 'beside its limit' in text)
        case.measure(**{shape + '_exit_codes': codes, shape + '_seconds': seconds, shape + '_admitted_beside_limit': admitted})
        case.check(codes == [0, 0, 0, 0] and all(path.exists() for path in done), '%s: the four chains did not all finish: %s %s' % (shape, codes, {k: v[-160:] for k, v in texts.items()}))
        if shape == 'cycle':
            case.check(len(admitted) == 1, 'cycle: %d waiters were admitted beside the limit, expected exactly one: %s' % (len(admitted), admitted))
        else:
            case.check(admitted == [], 'free-holder control: a waiter was admitted beside the limit while A2 could still end: %s' % admitted)
            ends = world.folder / 'A2.end'
            later = [path for path in done if path.name != 'A2.done' and path.exists() and ends.exists() and path.stat().st_mtime_ns < ends.stat().st_mtime_ns]
            case.check(later == [], 'free-holder control: a chain finished before A2 ended: %s' % [path.name for path in later])
    return case


@ci_only
def case_shell_between_waits():
    """A-4 (Main 1723): a real cycle with a user shell between the gates gets no exception: it waits until a holder ends, which here nobody does."""
    case = Case('A-4 shell between gates', 'two outer gates whose foreground gates run from a bash script that also has a live background helper: no inner starts while both outers are alive (cleanup kills the stuck outers)')
    world = World('shell-between', cores=2)
    outer = ('d=$1 self=$2 peer=$3 py=$4 dur=$5\n: > "$d/$self.ready"\nwhile [ ! -e "$d/$peer.ready" ]; do sleep 0.05; done\n'
             '/bin/bash -c \'while [ ! -e "$1/release-helper" ]; do sleep 0.2; done\' _ "$d" &\n'
             '"$py" "$dur" gate "test.$peer" -- /bin/bash -c \': > "$1/$2.inner"\' _ "$d" "$self"\n: > "$d/$self.end"\n')
    procs = [world.launch(name, [pyshim, tool('fm-duration.py'), 'gate', 'test.' + name, '--', '/bin/bash', '-c', outer, '_', str(world.folder), name, peer, pyshim, tool('fm-duration.py')], extra=dict(FM_TEST_KEY_SLOTS='1'))
             for name, peer in (('A', 'B'), ('B', 'A'))]
    waiters = world.slots / 'waiters'
    wait_until(lambda: waiters.exists() and len(list(waiters.glob('w-*.lock'))) >= 2, *procs)
    time.sleep(6)
    alive = [process.poll() is None for process in procs]
    started = {name: (world.folder / (name + '.inner')).exists() for name in 'AB'}
    case.measure(outers_alive_after_6s=alive, inner_started=started)
    case.check(all(alive) and not any(started.values()), 'a real cycle with a shell between the gates was given an exception: alive=%s started=%s' % (alive, started))
    (world.folder / 'release-helper').touch()
    for process in procs:
        kill_group(process)
    return case


def sampling_valid_or_idle(case, seen, started, label, expected_started):
    """A run expected to start no worker proves the sampler stayed active and unblinded; every other run proves no worker was missed."""
    if expected_started == 0:
        case.measure(**{'sampler_gap_p99_max_ms[%s]' % label: '%d/%d' % (seen['gap_p99_ms'], seen['gap_max_ms']),
                        'sampler_window_samples[%s]' % label: seen.get('window_samples', 0)})
        case.check(seen.get('window_samples', 0) >= 2, '%s: the sampler did not poll at least twice while the idle command ran (window samples=%d of %d)'
                   % (label, seen.get('window_samples', 0), seen.get('samples', 0)))
        case.check(seen.get('blind_window') is None, '%s: the sampler was blinded during the idle run: %s' % (label, seen.get('blind_window')))
        if started:
            sampler_saw_every_worker(case, seen, started, label)
    else:
        sampler_saw_every_worker(case, seen, started, label)


def case_proof_contention():
    """R3 (F3): the proof prints and records the concurrency its candidates actually reached, and enables runner jobs only for a real overlap."""
    case = Case('F3 proof contention', 'two candidates, --jobs 2, one of two tokens held by a sibling until the proof ends: concurrency is 1 and jobs stay disabled; uncontended it is 2 and enabled')
    tmp = root / 'f3-tmp'
    tmp.mkdir(exist_ok=True)
    outer_script = ('set -u\nfamily=$1 folder=$2 pass=$3 mode=$4\n'
                    'if [ "$mode" = contention ]; then\n'
                    '  "$pass" run --passes 1 -- /bin/bash -c \': > "$1/ready"; while [ ! -e "$1/release" ]; do /bin/sleep .1; done\' _ "$folder" > "$folder/blocker.out" 2> "$folder/blocker.err" &\n'
                    '  blocker=$!\n  while [ ! -e "$folder/ready" ]; do /bin/sleep .05; done\nfi\n'
                    'cd "$family" || exit 1\n'
                    '/bin/bash bin/fm-test-isolation-proof.sh --pool fam --jobs 2 --json "$folder/proof.json" > "$folder/proof.out" 2> "$folder/proof.err"\n'
                    'code=$?\n'
                    'if [ "$mode" = contention ]; then : > "$folder/release"; wait "$blocker"; fi\nexit "$code"\n')
    for mode, expect_peak, expect_enabled in (('uncontended-control', 2, True), ('contention', 1, False)):
        world = World('f3-' + mode, cores=2)
        family = proof_family_repo(world, ['fm-fam-0.test.sh', 'fm-fam-1.test.sh'], body='exec "$FM_CONC_PYTHON" "$FM_CONC_WORKER" "$FM_CONC_ALIVE" proof 1.2\n')
        reservation_env(world, tmp)
        world.sample_start()
        outer = world.launch('outer', ['/bin/bash', tool('fm-cpu-pass.sh'), 'run', '--passes', '2', '--', '/bin/bash', '-c', outer_script, '_', str(family), str(world.folder), tool('fm-cpu-pass.sh'), mode])
        code = wait_all([outer])
        seen = world.sample_stop()
        artifact = json.loads((world.folder / 'proof.json').read_text()) if (world.folder / 'proof.json').exists() else {}
        markers = proof_markers((world.folder / 'proof.out').read_text() if (world.folder / 'proof.out').exists() else '')
        sampler_saw_every_worker(case, seen, started_ids(world), mode)
        logged_within(case, world, mode, expect_peak)
        case.measure(**{mode + '_exit': code, mode + '_sampled_peak': seen['peak_total'], mode + '_markers': markers, mode + '_recorded': artifact.get('concurrency'), mode + '_jobs_enabled': artifact.get('fm_test_run_jobs_enabled')})
        case.check(code == [0], '%s: the proof failed: %s' % (mode, world.text('outer')[-200:]))
        case.check(seen['peak_total'] == expect_peak, '%s: the sampled candidate peak was %d, expected %d' % (mode, seen['peak_total'], expect_peak))
        case.check(artifact.get('concurrency') == seen['peak_total'], '%s: the record says concurrency %s but the candidates reached %d' % (mode, artifact.get('concurrency'), seen['peak_total']))
        case.check(markers and markers[-1] == 'FM_ISOLATION_SUMMARY concurrency=%d' % seen['peak_total'], '%s: the printed summary %s is not the concurrency reached (%d)' % (mode, markers, seen['peak_total']))
        case.check(artifact.get('fm_test_run_jobs_enabled') is expect_enabled, '%s: fm_test_run_jobs_enabled is %s, expected %s' % (mode, artifact.get('fm_test_run_jobs_enabled'), expect_enabled))
    return case


CASES = [case_nested, case_nested_miss_control, case_nested_two_level, case_nested_other_key, case_sibling_runners, case_mixed_cycle, case_lease_slot_cycle, case_holder_killed, case_one_candidate_proof, case_unusable_modes, case_guard_unavailable, case_guard_pipe_window, case_degrade_nested, case_pass_count_bounds, case_missing_helper_counts, case_proof_contention, case_proof_own_interval, case_async_cycle, case_gate_chain_cycle, case_multiholder_cycle, case_cycle_tail, case_mixed_version_records, case_shell_between_waits, case_one_reservation, case_jobs_clamp, case_duration_sample, case_padded_marker, case_key_guard, case_cross_key, case_malformed, case_brief_route, case_runner_holder, case_lint, case_isolation_proof, case_waiting, case_burst_drain, case_drain, case_sampler_control, case_soak]


def main():
    failed = []
    skipped = []
    selected = [name for name in sys.argv[4:]]
    for factory in CASES:
        if selected and factory.__name__ not in selected:
            continue
        if getattr(factory, 'ci_only', False) and not ON_CI:
            print('CASE %s: SKIPPED - CI-only: it sends kill signals or injects faults, which no host runs (set CI, GITHUB_ACTIONS or FM_CONC_RUN_CI_ONLY to run it)' % factory.__name__)
            skipped.append(factory.__name__)
            continue
        try:
            case = factory()
        except Exception as error:  # a case that cannot run is a failure, reported with the others
            case = Case(factory.__name__, 'raised')
            case.violations.append('%s: %s' % (type(error).__name__, error))
        case.report()
        results.append(case)
        if case.violations:
            failed.append(case.ident)
    for child in children:
        if child.poll() is None:
            kill_group(child)
    print('SUMMARY: %d cases, %d failed%s%s' % (len(results), len(failed), (': ' + ', '.join(failed)) if failed else '', ', %d CI-only skipped (%s)' % (len(skipped), ', '.join(skipped)) if skipped else ''))
    return 1 if failed else 0


if __name__ == '__main__':
    sys.exit(main())
