#!/usr/bin/env bash
# Open-work snapshot timeout escalation, batch publishing, and stored ledger persistence.
# Split from tests/fm-open-loops.test.sh.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid
TMP_ROOT=$(fm_test_tmproot fm-open-loops-batch)
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
# A real status append and collector refresh reactivate an unchanged paused obligation.
import datetime as dt, json, os, shutil, subprocess, sys, time
from pathlib import Path
root, world = map(Path, sys.argv[1:])
code, home = world / 'unpause-code', world / 'unpause-home'
shutil.copytree(root / 'bin', code / 'bin')
for name in ('state', 'data', 'config', 'projects'):
    (home / name).mkdir(parents=True)
now = int(time.time())
env = dict(os.environ, FM_HOME=str(home), FM_ROOT_OVERRIDE=str(home), FM_OPEN_LOOPS_NOW=str(now),
           FM_TEST_SEAM='1', FM_TEST_HARNESS='codex', FM_SUPERVISION_ACTOR='main')
for key in ('FM_STATE_OVERRIDE', 'FM_DATA_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_PROJECTS_OVERRIDE'):
    env.pop(key, None)
snapshot = dict(schema='fm-fleet-home-input.v1', backlog=dict(present=True, records=[]), tasks=[
    dict(id='paused-worker', kind='ship', project=None, branch=None, backend='tmux',
         current_state=dict(state='paused', source='status-log'), endpoint=dict(exists=True, agent_alive='alive'),
         pr=dict(url=None), paths=dict(worktree=dict(path=None)), hints={})])
(home / 'snapshot.json').write_text(json.dumps(snapshot))
script = code / 'bin/fm-fleet-snapshot.sh'
script.write_text('#!/usr/bin/env bash\ncat "$FM_HOME/snapshot.json"\n'); script.chmod(0o755)
status = home / 'state/paused-worker.status'
status.write_text(f'paused [at={now-72000}]: awaiting external dependency\n')
loops = code / 'bin/fm-open-loops.sh'
def call(*args):
    return subprocess.run([str(x) for x in args], env=env, text=True, capture_output=True)
def ok(*args):
    result = call(*args)
    assert result.returncode == 0, (args, result.stdout, result.stderr)
    return result.stdout
report = json.loads(ok(loops, '--heartbeat', '--json'))
row = next(r for r in report['rows'] if r['category'] == 'silent_report')
assert row['overdue'], report
ok(loops, '--present-overdue')
inbox = home / 'state/paused-worker.inbox/handled'; inbox.mkdir(parents=True)
(inbox / '001.msg').write_text('at=' + dt.datetime.fromtimestamp(now, dt.timezone.utc).isoformat() + '\n--\ncheck in\n')
ok(loops, 'action', row['id'], 'steered', '--evidence', '001.msg')
# Preserve unchanged acknowledgement state: no collector refresh has happened yet.
assert row['id'] not in call(loops, '--check-actions').stdout
# Resume with a real current status; normal age limits still apply, without a manual revert.
with status.open('a') as stream:
    stream.write(f'working [at={now}]: resumed the lane\n')
# No inbox acknowledgement mtime may mask the status-derived overdue age.
shutil.rmtree(inbox.parent)
report = json.loads(ok(loops, '--heartbeat', '--json'))
resumed = next(r for r in report['rows'] if r['id'] == row['id'])
assert resumed['evidence'] != row['evidence'] and not resumed['overdue'], resumed
env['FM_OPEN_LOOPS_NOW'] = str(now + resumed['limit_seconds'])
report = json.loads(ok(loops, '--heartbeat', '--json'))
resumed = next(r for r in report['rows'] if r['id'] == row['id'])
assert resumed['overdue'], resumed
missing = call(loops, '--check-actions')
assert missing.returncode == 1 and row['id'] in missing.stdout, missing
assert row['id'] not in ok(loops, '--digest'), 'changed evidence belongs in the gate, not the waiting list'
print('PASS: a paused worker status append changes its collected row and gates acknowledgement again')
PY
# Batched receipts and read-stable, bounded handling through the real CLI.
python3 - "$ROOT" <<'PY'
import datetime as dt
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import sys
import tempfile
import time

root = Path(sys.argv[1]).resolve()
world = Path(tempfile.mkdtemp(prefix='ledger-receipts-')).resolve()
code = world / 'code'
shutil.copytree(root / 'bin', code / 'bin')
# Count the actual local snapshot reader, not a fabricated snapshot.
shutil.copy2(code / 'bin/fm-fleet-snapshot.sh', code / 'bin/real-fleet-snapshot.sh')
snapshot = code / 'bin/fm-fleet-snapshot.sh'
snapshot.write_text('#!/usr/bin/env bash\nprintf "snapshot\\n" >> "$FM_HOME/snapshot-runs"\nexec "$(dirname "$0")/real-fleet-snapshot.sh" "$@"\n')
snapshot.chmod(0o755)
now = int(time.time())
clock = now
home = world / 'home'
for directory in ('state', 'config', 'data', 'projects'):
    (home / directory).mkdir(parents=True)
(home / 'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')
rows = [dict(id=f'row-{i}', category='unanswered_question', subject=f'job:question-{i}',
             owner='firstmate', next_action='obtain decision', evidence='decision pending',
             age_seconds=7200, limit_seconds=1800, overdue=True) for i in range(50)]
ledger = home / 'state/open-loops.json'
loops = code / 'bin/fm-open-loops.sh'
drain_cli = code / 'bin/fm-wake-drain.sh'
def publish(items):
    ledger.write_text(json.dumps(dict(schema='fm-open-loops.v1', generated_epoch=now,
                                     home=str(home), complete=True, rows=items)))
def environment():
    env = dict(os.environ, FM_HOME=str(home), FM_ROOT_OVERRIDE=str(home),
               FM_OPEN_LOOPS_NOW=str(clock), FM_TEST_SEAM='1', FM_TEST_HARNESS='codex',
               FM_SUPERVISION_ACTOR='main', FM_DURATION_FILE='off')
    for key in ('FM_STATE_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_DATA_OVERRIDE', 'FM_PROJECTS_OVERRIDE'):
        env.pop(key, None)
    return env
def call(binary, *args, good=True, input_text=None):
    result = subprocess.run([str(binary), *map(str,args)], env=environment(), text=True, capture_output=True,
                            input=input_text)
    if good:
        assert result.returncode == 0, (args, result.stdout, result.stderr)
    return result

def drain():
    result = call(drain_cli)
    match = re.search(r'--ack-through (\d+) --recovery-generation ([A-Za-z0-9._-]+)', result.stderr)
    assert match, result
    return result, match.groups()
def ack(boundary, good=True):
    return call(drain_cli, '--ack-through', boundary[0], '--recovery-generation', boundary[1], good=good)
def act(ident, kind='escalated', evidence='reported decision'):
    return call(loops, 'action', ident, kind, '--evidence', evidence)
def stored():
    return json.loads(ledger.read_text())
def batch(items):
    path = home / 'actions.jsonl'
    path.write_text(''.join(json.dumps(item) + '\n' for item in items))
    return call(loops, 'action', '--batch', path, good=False)

try:
    publish(rows)
    presented, boundary = drain()
    assert 'action --batch' in presented.stdout, 'the overdue help names the batch form'
    # Each failed batch row reports its own result without rolling back valid actions.
    runs = home / 'snapshot-runs'
    runs.unlink(missing_ok=True)
    result = batch([dict(row_id=row['id'], kind='escalated', evidence='reported decision') for row in rows]
                   + [dict(row_id='absent', kind='escalated', evidence='not a row'),
                      dict(row_id='row-0', kind='unknown', evidence='invalid kind')])
    assert result.returncode == 1, result
    assert runs.is_file(), (result.stdout, result.stderr)
    assert len(runs.read_text().splitlines()) == 1, 'a 50-row batch must read one snapshot'
    assert len(stored()['handling']['actions']) == 50, result
    assert not any(action.get('unverified') for action in stored()['handling']['actions'].values()), result
    assert 'absent' in result.stdout and 'unknown' in result.stdout, result
    assert len(result.stdout.splitlines()) == 53, result.stdout
    call(loops, '--check-actions')
    ack(boundary)
    print('PASS: batch validates per row, preserves valid actions and uses one real snapshot', flush=True)

    # Reads and a refused ack cannot throw away another row's completed work.
    publish([dict(rows[0], owner='worker:job'), rows[1]])
    _, boundary = drain()
    act('row-0')
    prior = stored()['handling']['presented_at']['main']['row-0']
    clock += 1
    drain()
    assert ack(boundary, good=False).returncode == 1
    assert stored()['handling']['presented_at']['main']['row-0'] == prior
    act('row-1')
    call(loops, '--check-actions')
    ack(boundary)
    print('PASS: drain and refused acknowledgement preserve unchanged recorded work', flush=True)

    # Malformed stdin rows do not prevent a later valid action from being recorded.
    publish([rows[0]])
    _, boundary = drain()
    result = call(loops, 'action', '--batch', '-', good=False,
                  input_text='not-json\n' + json.dumps(dict(row_id='row-0', kind='escalated', evidence='followed up')) + '\n')
    assert result.returncode == 1 and len(result.stdout.splitlines()) == 3, result
    assert stored()['handling']['actions']['row-0']['kind'] == 'escalated'
    ack(boundary)

    # A partial acknowledgement must not restart action requirements for the remaining queue.
    publish([dict(rows[0], owner='worker:job')])
    for label in ('first', 'second'):
        call('bash', '-c', '. "$1"; fm_wake_append check "$2" "check: $2"', '_', code / 'bin/fm-wake-lib.sh', label)
    _, boundary = drain()
    act('row-0')
    ack((str(int(boundary[0]) - 1), boundary[1]))
    drain()
    call(loops, '--check-actions')
    ack(boundary)
    print('PASS: stdin batch recovery and partial acknowledgements preserve completed actions', flush=True)

    # All five identity fields invalidate a receipt even before another presentation.
    for field in ('category', 'subject', 'owner', 'next_action', 'evidence'):
        publish([rows[0]])
        _, boundary = drain()
        act('row-0')
        record = stored()
        record['rows'][0][field] += '-changed'
        ledger.write_text(json.dumps(record))
        assert call(loops, '--check-actions', good=False).returncode == 1, field
        assert ack(boundary, good=False).returncode == 1, field
    print('PASS: every obligation identity change requires new evidence', flush=True)

    # Escalations retain their unchanged-work behavior; steers require result follow-up after their row limit.
    for kind in ('escalated', 'steered'):
        publish([rows[0]])
        _, boundary = drain()
        if kind == 'steered':
            delivery = home / 'state/job.inbox/001.msg'
            delivery.parent.mkdir(exist_ok=True)
            delivery.write_text(f'schema=fm-task-inbox.v1\nat={dt.datetime.fromtimestamp(clock, dt.timezone.utc).isoformat()}\n--\nfollow up\n')
        act('row-0', kind, '001.msg' if kind == 'steered' else 'reported decision')
        ack(boundary)
        receipt_time = clock
        for clock in (receipt_time + 14399, receipt_time + 14400, receipt_time + 3 * 14400):
            result = call(drain_cli)
            if kind == 'steered':
                assert 'row-0' in result.stdout and 'WAKE_ACK_REQUIRED' in result.stderr, (kind, result)
                assert call(loops, '--check-actions', good=False).returncode == 1
            else:
                assert 'row-0' not in result.stdout and 'WAKE_ACK_REQUIRED' not in result.stderr, (kind, result)
        record = stored()
        record['rows'][0]['evidence'] += '-changed'
        ledger.write_text(json.dumps(record))
        _, boundary = drain()
        assert ack(boundary, good=False).returncode == 1, kind
        act('row-0')
        ack(boundary)
    print('PASS: unchanged escalations retain their behavior while delivered steers require bounded result follow-up', flush=True)

    # Free-text escalation is not proof it reached the captain, even after its turn closes.
    # Exercise the exact receipt text the away daemon used to emit through the real CLI.
    publish([rows[0]])
    _, boundary = drain()
    act('row-0', evidence='away supervisor escalation digest')
    receipt_time = clock
    for clock in (receipt_time + 14399, receipt_time + 14400):
        call(loops, '--check-actions')
        listed = call(loops, '--digest').stdout
        assert 'escalated, no proof it reached the captain' in listed and 'waiting on the captain' not in listed, listed
    ack(boundary)
    print('PASS: a free-text escalation stays listed without proof it reached the captain, not re-gated by time', flush=True)

    # A heartbeat that changes only a stalled worker's elapsed-time counters changes no obligation.
    stalled = dict(rows[0], category='stalled_worker', subject='job', owner='worker:job',
                   next_action='follow up on the recorded wait and recover the worker')
    def heartbeat(seconds, wait='lint still producing output'):
        record = stored()
        record['rows'][0]['evidence'] = (f'{wait}; {seconds}s without progress; step age {seconds}s;'
                                         f' declaration age {seconds}s')
        ledger.write_text(json.dumps(record))
    recheck_at = lambda seconds: dt.datetime.fromtimestamp(clock + seconds, dt.timezone.utc).isoformat()
    for kind in ('escalated', 'steered', 'deferred'):
        publish([stalled])
        heartbeat(3600)
        _, boundary = drain()
        if kind == 'steered':
            delivery = home / 'state/job.inbox/001.msg'
            delivery.parent.mkdir(exist_ok=True)
            delivery.write_text(f'schema=fm-task-inbox.v1\nat={dt.datetime.fromtimestamp(clock, dt.timezone.utc).isoformat()}\n--\nfollow up\n')
        if kind == 'deferred':
            call(loops, 'action', 'row-0', 'deferred', '--evidence', 'lint still producing output',
                 '--recheck', recheck_at(3600))
        else:
            act('row-0', kind, '001.msg' if kind == 'steered' else 'reported decision')
        clock += 600
        heartbeat(4200)
        call(loops, '--check-actions')
        if kind == 'escalated':
            heartbeat(4200, wait='lint failed: 3 errors')
            assert call(loops, '--check-actions', good=False).returncode == 1, 'a changed wait is a changed obligation'
            heartbeat(4200)
            call(loops, '--check-actions')
        ack(boundary)
        if kind == 'deferred':
            clock += 600
            heartbeat(4800)
            result = call(drain_cli)
            assert 'row-0' not in result.stdout and 'WAKE_ACK_REQUIRED' not in result.stderr, result
            call(loops, '--check-actions')
            heartbeat(4800, wait='lint failed: 3 errors')
            result, boundary = drain()
            assert 'row-0' in result.stdout and ack(boundary, good=False).returncode == 1
    print('PASS: display counters do not change an obligation; current bounded steers, deferrals and escalations remain valid', flush=True)

    # A timer the worker's own pane paints, in any unit and shape, is elapsed time too.
    def retime(timer, work='Running lint…'):
        record = stored()
        record['rows'][0]['evidence'] = f'{work} ({timer} · esc to interrupt); 3600s without progress'
        ledger.write_text(json.dumps(record))
    for kind in ('escalated', 'deferred'):
        for first, second in (('45s', '46s'), ('3m 12s', '3m 13s'), ('1h 2m', '1h 3m'), ('59m 59s', '1h 0m 0s')):
            publish([stalled])
            retime(first)
            _, boundary = drain()
            if kind == 'deferred':
                call(loops, 'action', 'row-0', 'deferred', '--evidence', 'lint still producing output',
                     '--recheck', recheck_at(3600))
            else:
                act('row-0')
            stamped = stored()['handling']['presented_at']['main']['row-0']
            clock += 60
            retime(second)
            call(loops, '--check-actions')
            drain()
            assert stored()['handling']['presented_at']['main']['row-0'] == stamped, (kind, first, second)
            call(loops, '--check-actions')
            retime(second, work='Running tests…')
            assert call(loops, '--check-actions', good=False).returncode == 1, (kind, first, 'a changed task is a change')
            retime(second)
            ack(boundary)
    print('PASS: a pane timer in any unit changes no obligation; a different task still does', flush=True)

    # A malformed or unsupported config file never blocks a presentation, a check or an acknowledgement.
    for text in ('{"age_limits_seconds": {', json.dumps(dict(receipt_interval_seconds=120))):
        (home / 'config/open-loops.json').write_text(text)
        publish([rows[0]])
        presented = call(loops, '--present-overdue')
        assert 'row-0' in presented.stdout, presented
        result, boundary = drain()
        assert 'row-0' in result.stdout and 'error' not in result.stderr, result
        assert call(loops, '--check-actions', good=False).returncode == 1
        act('row-0')
        call(loops, '--check-actions')
        call(loops, '--report')
        ack(boundary)
    (home / 'config/open-loops.json').unlink()
    print('PASS: an unreadable config file never blocks the receipt gate', flush=True)

    # The repeated-deferral refusal cannot be covered by an earlier standing escalation.
    publish([rows[0]])
    _, boundary = drain()
    recheck = dt.datetime.fromtimestamp(clock + 60, dt.timezone.utc).isoformat()
    call(loops, 'action', 'row-0', 'deferred', '--evidence', 'short wait', '--recheck', recheck)
    ack(boundary)
    act('row-0')
    refused = call(loops, 'action', 'row-0', 'deferred', '--evidence', 'another wait',
                   '--recheck', recheck, good=False)
    assert refused.returncode == 1
    assert call(loops, '--check-actions', good=False).returncode == 1
    assert ack(boundary, good=False).returncode == 1
    act('row-0')
    call(loops, '--check-actions')
    print('PASS: second deferral requires new follow-up even after a standing escalation', flush=True)

    publish([dict(rows[0], category='review_pass_not_merged')])
    _, boundary = drain()
    act('row-0')
    # A repeated read within this turn still preserves the action.
    drain()
    call(loops, '--check-actions')
    ack(boundary)
    _, boundary = drain()
    assert ack(boundary, good=False).returncode == 1
    print('PASS: reviewed PRs keep their next-turn action requirement', flush=True)

    # A refused batch line leaves no presentation change behind for a valid sibling to persist.
    publish([rows[0], rows[1]])
    _, boundary = drain()
    prior = stored()['handling']['presented_at']['main']['row-0']
    clock += 60
    result = batch([dict(row_id='row-0', kind='deferred', evidence='short wait', hold='job',
                         recheck=dt.datetime.fromtimestamp(clock + 600, dt.timezone.utc).isoformat()),
                    dict(row_id='row-1', kind='escalated', evidence='reported decision')])
    assert result.returncode == 1 and '"refused"' in result.stdout and '"recorded"' in result.stdout, result
    assert stored()['handling']['presented_at']['main']['row-0'] == prior, 'a refused line must not restamp its row'
    assert 'row-0' not in stored()['handling']['actions']
    act('row-0')
    ack(boundary)
    print('PASS: a refused batch line leaks no state into its siblings', flush=True)

    # A hold answer or unreadable proof ends its receipt even before acknowledgement.
    backlog = home / 'data/backlog.md'
    held = ('## In flight\n- [ ] job - Recover the run (repo: firstmate) (kind: ship) (hold: exact run recovery)'
            ' (hold-kind: captain)\n  Captain hold set: '
            + dt.datetime.fromtimestamp(clock - 7200, dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
            + '\n\n## Queued\n\n## Done\n')
    empty = backlog.read_text()
    for label, change in (('answered', lambda: backlog.write_text(
                               held.replace('- [ ] job', '- [x] job').replace('## In flight', '## Done', 1))),
                          ('unreadable', lambda: (backlog.unlink(), backlog.symlink_to(home / 'missing-backlog')))):
        backlog.write_text(held)
        publish([rows[0]])
        _, boundary = drain()
        recorded = act('row-0')
        assert 'standing: captain hold job' in recorded.stdout, (label, recorded)
        change()
        clock += 60
        result, boundary = drain()
        assert 'row-0' in result.stdout, (label, result.stdout)
        assert call(loops, '--check-actions', good=False).returncode == 1, label
        assert ack(boundary, good=False).returncode == 1, label
        act('row-0')
        ack(boundary)
        backlog.unlink()
        backlog.write_text(empty)
    print('PASS: a hold ending or becoming unreadable restores the same-turn action requirement', flush=True)

    # A home with no ledger acknowledges its wakes without starting the ledger receipt command.
    home = world / 'ledgerless'
    for directory in ('state', 'config', 'data', 'projects'):
        (home / directory).mkdir(parents=True)
    (home / 'data/backlog.md').write_text(empty)
    call('bash', '-c', '. "$1"; fm_wake_append check "$2" "check: $2"', '_', code / 'bin/fm-wake-lib.sh', 'plain')
    _, boundary = drain()
    ack(boundary)
    assert not (home / 'state/.open-loops.lock').exists(), 'acknowledgement without a ledger must not touch it'
    print('PASS: a home without a ledger acknowledges without the receipt command', flush=True)

    # A batch waiting on a slow producer holds no ledger lock: --report can feed the very batch it is piped into.
    home = world / 'home'
    fifo = home / 'actions.fifo'
    os.mkfifo(fifo)
    for source in ('stdin', 'file'):
        publish(rows[:3])
        _, boundary = drain()
        command = [str(loops), 'action', '--batch', '-' if source == 'stdin' else str(fifo)]
        with subprocess.Popen(command, env=environment(), text=True, stdin=subprocess.PIPE if source == 'stdin'
                              else subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE) as batcher:
            time.sleep(1.5)
            # A batch waiting on its input must not hold the ledger lock, or this report never returns.
            report = subprocess.run([str(loops), '--report'], env=environment(), text=True, capture_output=True)
            ids = re.findall(r'^  "(row-\d+)"', report.stdout, re.M)
            assert ids == ['row-0', 'row-1', 'row-2'], report
            lines = ''.join(json.dumps(dict(row_id=ident, kind='escalated', evidence='reported decision')) + '\n'
                            for ident in ids[:2])
            if source == 'stdin':
                out, err = batcher.communicate(lines)
            else:
                with open(fifo, 'w') as sink:
                    sink.write(lines)
                out, err = batcher.communicate()
        assert batcher.returncode == 0 and out.count('"recorded"') == 2, (source, out, err)
        assert set(stored()['handling']['actions']) == {'row-0', 'row-1'}, source
        missing = call(loops, '--check-actions', good=False)
        assert missing.returncode == 1 and 'row-2' in missing.stdout, (source, 'an unactioned row stays gated')
        assert ack(boundary, good=False).returncode == 1, source
        act('row-2')
        call(loops, '--check-actions')
        ack(boundary)
    print('PASS: a slow batch producer holds no ledger lock and unactioned rows stay gated', flush=True)
finally:
    shutil.rmtree(world)
PY
