#!/usr/bin/env bash
# Open-work inbox records, actor visibility, and daemon acknowledgement handling.
# Split from tests/fm-open-loops.test.sh.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid
TMP_ROOT=$(fm_test_tmproot fm-open-loops-inbox)
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
import datetime as dt, json, os, re, shutil, subprocess, sys, time
from pathlib import Path
root, world = map(Path, sys.argv[1:])
code = world / 'action-code'
shutil.copytree(root / 'bin', code / 'bin')
now = int(time.time())
clock = dict(now=now)
PR = 'https://github.com/test/project/pull/9'

def inbox(home, record, handled=False, offset=0):
    path = home / 'state/worker.inbox' / ('handled' if handled else '') / record
    path.parent.mkdir(parents=True, exist_ok=True)
    sent = dt.datetime.fromtimestamp(clock['now'] + offset, dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
    path.write_text(f'schema=fm-task-inbox.v1\nat={sent}\n--\nfollow up\n')
    return path

def loops_as(home, actor, *args):
    actor_env = dict(os.environ, FM_HOME=str(home), FM_ROOT_OVERRIDE=str(home),
                     FM_OPEN_LOOPS_NOW=str(clock['now']), FM_SUPERVISION_ACTOR=actor)
    for key in ('FM_STATE_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_DATA_OVERRIDE', 'FM_PROJECTS_OVERRIDE'):
        actor_env.pop(key, None)
    return subprocess.run([str(code / 'bin/fm-open-loops.sh'), *args], env=actor_env, text=True, capture_output=True)

def case(name, actor='main', empty=False, **fields):
    home = world / ('action-' + name)
    for directory in ('state', 'config', 'data'):
        (home / directory).mkdir(parents=True)
    env = dict(os.environ, FM_HOME=str(home), FM_ROOT_OVERRIDE=str(home),
               FM_OPEN_LOOPS_NOW=str(now), FM_SUPERVISION_ACTOR=actor,
               FM_TEST_SEAM='1', FM_TEST_HARNESS='codex')
    for key in ('FM_STATE_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_DATA_OVERRIDE', 'FM_PROJECTS_OVERRIDE'):
        env.pop(key, None)
    row = dict(id='row-' + name, category='stalled_worker', subject='worker', owner='worker:worker',
               next_action='follow up on lint.full.whole', age_seconds=7200, limit_seconds=3600,
               overdue=True, evidence='waiting for lint.full.whole; declaration age 7200s')
    row.update(fields)
    ledger = home / 'state/open-loops.json'
    ledger.write_text(json.dumps(dict(schema='fm-open-loops.v1', generated_epoch=now, complete=True,
                                     rows=[] if empty else [row])))
    def call(*args):
        return subprocess.run([str(a) for a in args], env=dict(env, FM_OPEN_LOOPS_NOW=str(clock['now'])),
                              text=True, capture_output=True)
    def ok(*args):
        result = call(*args)
        assert result.returncode == 0, (args, result.stdout, result.stderr)
        return result
    ok('bash', '-c', '. "$1"; fm_wake_append check report "check: board report"',
       '_', code / 'bin/fm-wake-lib.sh')
    if actor == 'branch':
        (home / 'config/supervision-host').write_text('claude\n')
        ok(code / 'bin/fm-wake-grant.sh', 'activate', os.getpid(), 'engine-turn')
        ok(code / 'bin/fm-wake-grant.sh', 'publish', 'engine-turn', '1')
    def drain():
        result = ok(code / 'bin/fm-wake-drain.sh')
        match = re.search(r'--ack-through (\d+) --recovery-generation ([A-Za-z0-9._-]+)', result.stderr)
        assert match, (result.stdout, result.stderr)
        return result, match.groups()
    def ack(boundary):
        return call(code / 'bin/fm-wake-drain.sh', '--ack-through', boundary[0],
                    '--recovery-generation', boundary[1])
    return home, ledger, row, call, ok, drain, ack

# New rows gate; an unchanged captain-owned row remains listed without unproved captain-delivery status.
home, ledger, row, call, ok, drain, ack = case('change-gating', owner='captain')
_, boundary = drain()
assert ack(boundary).returncode == 1
assert ok(code / 'bin/fm-open-loops.sh', '--digest').stdout == '', 'an empty waiting list printed a header'
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain about the stalled lint')
assert ack(boundary).returncode == 0
ok('bash', '-c', '. "$1"; fm_wake_append check open-loop-ledger "check: open-loop-ledger (1 overdue)"',
   '_', code / 'bin/fm-wake-lib.sh')
change_wake, boundary = drain()
assert ack(boundary).returncode == 0, 'an unchanged unproved escalation needs no new action'
assert 'WAITING OPEN WORK' not in change_wake.stdout, 'a change wake printed the full waiting list'
ok('bash', '-c', '. "$1"; fm_wake_append check open-loop-ledger-resurface "check: open-loop-ledger-resurface (1 overdue)"',
   '_', code / 'bin/fm-wake-lib.sh')
unchanged, boundary = drain()
assert ack(boundary).returncode == 0, 'an unchanged unproved escalation needs no new action'
assert 'WAITING OPEN WORK' in unchanged.stdout and row['id'] in unchanged.stdout, unchanged.stdout
assert '7200' in unchanged.stdout and 'escalated, no proof it reached the captain' in unchanged.stdout, unchanged.stdout
assert 'escalated, waiting on the captain' not in unchanged.stdout, unchanged.stdout
clock['now'] = now + 30
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 0
record = json.loads(ledger.read_text())
record['rows'][0]['evidence'] = 'working [at=200]: resumed the paused lane'
ledger.write_text(json.dumps(record))
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 1
changed, boundary = drain()
assert row['id'] in changed.stdout
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain about the resumed lane')
assert ack(boundary).returncode == 0
record = json.loads(ledger.read_text())
record['rows'].append(dict(row, id='new-row', subject='new-worker'))
ledger.write_text(json.dumps(record))
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 0, 'an unpresented new row gated the ack'
ok(code / 'bin/fm-open-loops.sh', '--present-overdue')
missing = call(code / 'bin/fm-open-loops.sh', '--check-actions')
digest = ok(code / 'bin/fm-open-loops.sh', '--digest')
assert missing.returncode == 1 and 'new-row' in missing.stdout
assert row['id'] in digest.stdout and 'new-row' not in digest.stdout
clock['now'] = now
print('PASS: new/changed gate, unchanged acknowledgement, no unproved captain-delivery label, and gate/digest coverage')

# A stamped escalation with no captain hold binding is never captain waiting: its unchanged row needs no new action
# and stays in the periodic waiting list without that label, and a change gates it again.
home, ledger, row, call, ok, drain, ack = case('stamped-escalation')
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'escalated')
assert ack(boundary).returncode == 0, 'an escalation is the action on new work'
ok('bash', '-c', '. "$1"; fm_wake_append check open-loop-ledger-resurface "check: open-loop-ledger-resurface (1 overdue)"',
   '_', code / 'bin/fm-wake-lib.sh')
stamped, boundary = drain()
assert 'OVERDUE' not in stamped.stdout, 'unchanged previously acted-on work was gated again'
assert ack(boundary).returncode == 0, 'unchanged previously acted-on work refused acknowledgement'
listed = [line for line in stamped.stdout.splitlines() if line.startswith('  ' + json.dumps(row['id']) + ',')]
assert len(listed) == 1 and 'escalated, no proof it reached the captain' in listed[0], stamped.stdout
assert 'waiting on the captain' not in stamped.stdout, 'a stamped escalation was listed as waiting on the captain'
record = json.loads(ledger.read_text())
record['rows'][0]['evidence'] = 'working [at=200]: resumed the paused lane'
ledger.write_text(json.dumps(record))
changed, boundary = drain()
assert changed.stdout.startswith('OVERDUE:') and row['id'] in changed.stdout, changed.stdout
assert ack(boundary).returncode == 1, 'changed work after a stamped escalation was not gated'
assert row['id'] not in ok(code / 'bin/fm-open-loops.sh', '--digest').stdout, 'changed work stayed in the waiting list'
print('PASS: a stamped escalation is never captain waiting; unchanged work stays listed and changed work gates')

# A row whose age clock restarted after its action is changed work, even when its text returns to the old value.
home, ledger, row, call, ok, drain, ack = case('clock-restart', owner='captain')
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain about the stalled lint')
assert ack(boundary).returncode == 0
clock['now'] = now + 8000
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 0, 'an unchanged clock stays covered'
record = json.loads(ledger.read_text())
record['generated_epoch'] = now + 8000
ledger.write_text(json.dumps(record))
restarted = call(code / 'bin/fm-open-loops.sh', '--check-actions')
assert restarted.returncode == 1 and row['id'] in restarted.stdout, restarted
assert row['id'] not in ok(code / 'bin/fm-open-loops.sh', '--digest').stdout, 'a restarted row belongs in the gate'
clock['now'] = now
# A steer delivered in an earlier overdue episode cannot answer a row whose age clock restarted with unchanged text:
# the episode follows the row's obligation clock as well as its digest.
home, ledger, row, call, ok, drain, ack = case('clock-restart-steer', owner='worker:worker', age_seconds=3660)
_, boundary = drain()
inbox(home, '001.msg')
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '001.msg')
assert ack(boundary).returncode == 0
clock['now'] = now + 120
ok(code / 'bin/fm-open-loops.sh', '--check-actions')  # the delivery is still within its row limit
record = json.loads(ledger.read_text())
record['generated_epoch'] = now + 120
ledger.write_text(json.dumps(record))
restarted = call(code / 'bin/fm-open-loops.sh', '--check-actions')
assert restarted.returncode == 1 and row['id'] in restarted.stdout, ('a restarted clock is changed work', restarted)
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: after the restart"', '_', code / 'bin/fm-wake-lib.sh')
_, boundary = drain()
old = call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '001.msg')
assert old.returncode == 1 and 'new delivery' in old.stdout + old.stderr, (
    'a delivery from before the restarted obligation clock must be refused', old.stdout, old.stderr)
assert ack(boundary).returncode == 1, 'the refused delivery must leave the restarted row gated'
inbox(home, '002.msg')
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '002.msg')
assert ack(boundary).returncode == 0, 'a delivery sent after the restarted overdue boundary answers it'
clock['now'] = now
# Control: re-presenting an unchanged row, with no restart, still reuses its valid delivery.
home, ledger, row, call, ok, drain, ack = case('clock-steady-steer', category='review_pass_not_merged', subject=PR,
                                               owner='firstmate', source=dict(task='worker'), limit_seconds=600)
_, boundary = drain()
inbox(home, '001.msg')
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '001.msg')
assert ack(boundary).returncode == 0
clock['now'] = now + 120
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: next turn"', '_', code / 'bin/fm-wake-lib.sh')
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '001.msg')
clock['now'] = now
# The unpause case: a new head is pushed after the presented ledger was generated (G) but before the action (T).
home, ledger, row, call, ok, drain, ack = case('restart-before-record', owner='captain')
_, boundary = drain()
clock['now'] = now + 300
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain about the stalled lint')
recorded = json.loads(ledger.read_text())['handling']['actions'][row['id']]
assert recorded['clock_start'] == now - 7200, recorded
assert ack(boundary).returncode == 0
pushed = now + 100
clock['now'] = pushed + 7200
record = json.loads(ledger.read_text())
record['generated_epoch'] = pushed + 7200
ledger.write_text(json.dumps(record))
restarted = call(code / 'bin/fm-open-loops.sh', '--check-actions')
assert restarted.returncode == 1 and row['id'] in restarted.stdout, ('a head pushed between G and T stayed covered', restarted)
home, ledger, row, call, ok, drain, ack = case('unchanged-clock', owner='captain')
_, boundary = drain()
clock['now'] = now + 300
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain about the stalled lint')
assert ack(boundary).returncode == 0
clock['now'] = now + 9000
record = json.loads(ledger.read_text())
record['generated_epoch'] = now + 8000
record['rows'][0]['age_seconds'] = 7200 + 8000
ledger.write_text(json.dumps(record))
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 0, 'a republished unchanged clock stays covered'
# An action recorded before the clock start was stored keeps comparing against its action time.
record = json.loads(ledger.read_text())
del record['handling']['actions'][row['id']]['clock_start']
ledger.write_text(json.dumps(record))
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 0, 'a legacy action lost its cover'
clock['now'] = now
# A ledger published after the action read its clock (while it waited for the receipt lock) keeps the action's cover.
home, ledger, row, call, ok, drain, ack = case('ledger-after-clock', owner='captain')
_, boundary = drain()
record = json.loads(ledger.read_text())
record['generated_epoch'] = now + 60
record['rows'][0]['age_seconds'] = 7200 + 60
ledger.write_text(json.dumps(record))
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain about the stalled lint')
recorded = json.loads(ledger.read_text())['handling']['actions'][row['id']]
assert recorded['clock_start'] == now - 7200, recorded
clock['now'] = now + 120
assert ack(boundary).returncode == 0, 'an action recorded before its ledger was generated lost its cover'
record = json.loads(ledger.read_text())
record['rows'][0]['evidence'] = 'working [at=200]: resumed the paused lane'
ledger.write_text(json.dumps(record))
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 1, 'changed evidence stayed covered'
record['rows'][0]['evidence'] = row['evidence']
ledger.write_text(json.dumps(record))
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 0, 'unchanged work lost its cover'
record['generated_epoch'] = now + 8000
ledger.write_text(json.dumps(record))
clock['now'] = now + 8000
restarted = call(code / 'bin/fm-open-loops.sh', '--check-actions')
assert restarted.returncode == 1 and row['id'] in restarted.stdout, ('a restarted clock stayed covered', restarted)
clock['now'] = now
# One actor's acknowledgement is never gated by a row only the other actor's later drain presented.
home, ledger, row, call, ok, drain, ack = case('cross-actor-gate', empty=True)
assert loops_as(home, 'branch', '--present-overdue').stdout == ''
record = json.loads(ledger.read_text())
record['rows'].append(row)
ledger.write_text(json.dumps(record))
assert row['id'] in loops_as(home, 'main', '--present-overdue').stdout
assert loops_as(home, 'branch', '--check-actions').returncode == 0, "another actor's presentation gated the branch ack"
assert loops_as(home, 'main', '--check-actions').returncode == 1
assert row['id'] in loops_as(home, 'branch', '--present-overdue').stdout
assert loops_as(home, 'branch', '--check-actions').returncode == 1, "the branch actor's next drain did not gate the row"
home, ledger, row, call, ok, drain, ack = case('cross-actor-changed')
assert row['id'] in loops_as(home, 'main', '--present-overdue').stdout
inbox(home, '001.msg')
assert loops_as(home, 'main', 'action', row['id'], 'steered', '--evidence', '001.msg').returncode == 0
assert loops_as(home, 'main', '--check-actions').returncode == 0
assert row['id'] not in loops_as(home, 'branch', '--present-overdue').stdout
assert row['id'] not in json.loads(ledger.read_text())['handling']['presentations'].get('branch', {})
record = json.loads(ledger.read_text())
record['rows'][0]['evidence'] = 'working [at=200]: resumed the paused lane'
ledger.write_text(json.dumps(record))
assert loops_as(home, 'branch', '--check-actions').returncode == 0, 'a row changed after the branch drain gated its ack'
assert row['id'] in loops_as(home, 'branch', '--present-overdue').stdout
assert loops_as(home, 'branch', '--check-actions').returncode == 1, 'the next branch drain did not gate the changed row'
inbox(home, '002.msg')
assert loops_as(home, 'branch', 'action', row['id'], 'steered', '--evidence', '002.msg').returncode == 0
assert loops_as(home, 'branch', '--check-actions').returncode == 0
print('PASS: each actor gates only the rows its own drain presented')

# A resurface wake reserved by a live branch grant belongs to that branch's drain, not to main's.
home, ledger, row, call, ok, drain, ack = case('resurface-reserved', owner='captain')
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain about the stalled lint')
assert ack(boundary).returncode == 0
ok('bash', '-c', '. "$1"; fm_wake_append check open-loop-ledger-resurface "check: open-loop-ledger-resurface (1 overdue)"'
   ' && fm_wake_append check report "check: main work"', '_', code / 'bin/fm-wake-lib.sh')
resurface_seq = next(line.split('\t')[1] for line in (home / 'state/.wake-queue').read_text().splitlines()
                     if line.split('\t')[3] == 'open-loop-ledger-resurface')
(home / 'config/supervision-host').write_text('claude\n')
ok(code / 'bin/fm-wake-grant.sh', 'activate', os.getpid(), 'engine-turn')
ok(code / 'bin/fm-wake-grant.sh', 'publish', 'engine-turn', resurface_seq)
main_view = ok(code / 'bin/fm-wake-drain.sh')
assert 'check: main work' in main_view.stdout and 'WAITING OPEN WORK' not in main_view.stdout, main_view.stdout
branch_view = ok('env', 'FM_SUPERVISION_ACTOR=branch', code / 'bin/fm-wake-drain.sh')
assert 'WAITING OPEN WORK' in branch_view.stdout and row['id'] in branch_view.stdout, branch_view.stdout
ok(code / 'bin/fm-wake-grant.sh', 'deactivate', os.getpid(), 'engine-turn')

# The away supervise daemon acknowledges the wakes it handled without the ledger gate; firstmate's own acknowledgement stays gated.
home, ledger, row, call, ok, drain, ack = case('away-daemon-ack')
_, boundary = drain()
def daemon_ack():
    return call('env', 'FM_WAKE_ACK_AWAY_DAEMON=1', code / 'bin/fm-wake-drain.sh', '--ack-through', boundary[0],
                '--recovery-generation', boundary[1])
assert daemon_ack().returncode == 1, 'outside away mode the daemon marker is no bypass'
(home / 'state/.afk').write_text(str(now) + '\n')
assert daemon_ack().returncode == 0, 'an unactioned overdue row retained the away daemon wake'
assert not (home / 'state/.wake-queue').read_text(), 'the away daemon did not consume the wake it handled'
assert json.loads(ledger.read_text())['handling']['actions'] == {}, 'the away daemon acknowledgement wrote a receipt'
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 1, 'the obligation stays gated for firstmate'
_, boundary = drain()
assert ack(boundary).returncode == 1, "firstmate's own acknowledgement keeps the change-gated check"

for kind in ('steered', 'merged', 'escalated', 'deferred'):
    pr_row = dict(category='review_pass_not_merged', subject=PR, owner='firstmate', limit_seconds=600)
    home, ledger, row, call, ok, drain, ack = case(kind, **(pr_row if kind == 'merged' else {}))
    os.utime(ledger, (now - 7200, now - 7200))
    publication_mtime = ledger.stat().st_mtime_ns
    result, boundary = drain()
    assert ledger.stat().st_mtime_ns == publication_mtime, 'presentation cannot conceal a stopped collector'
    assert result.stdout.startswith('OVERDUE:'), result.stdout
    assert 'lint.full.whole' in result.stdout and '7200' in result.stdout and row['owner'] in result.stdout
    queue = (home / 'state/.wake-queue').read_bytes()
    refused = ack(boundary)
    assert refused.returncode == 1 and 'no action recorded' in refused.stdout, refused
    assert (home / 'state/.wake-queue').read_bytes() == queue, 'refusal must preserve queued work'
    evidence = {'steered': '001.msg', 'merged': 'https://github.com/test/project/pull/9',
                'escalated': 'asked the captain about the stalled lint', 'deferred': 'lint still producing output'}[kind]
    args = [code / 'bin/fm-open-loops.sh', 'action', row['id'], kind, '--evidence', evidence]
    if kind == 'deferred':
        args += ['--recheck', dt.datetime.fromtimestamp(now + 600, dt.timezone.utc).isoformat()]
    if kind == 'steered':
        unverified = call(*args)
        assert unverified.returncode == 1 and "task inbox" in unverified.stdout, unverified
        inbox(home, evidence)
    if kind == 'merged':
        other = call(*args[:-1], PR[:-1] + '8')
        assert other.returncode == 1 and "this row's PR URL" in other.stdout, other
        unrecorded = call(*args)
        assert unrecorded.returncode == 1 and 'merge recorded' in unrecorded.stdout, unrecorded
        marker = home / 'state/worker.pr-poll-merge-notified'
        marker.write_text('fm-pr-poll-merge-notified-v1\ngithub\ngithub.com\ntest/project\n9\n')
    ok(*args)
    assert ledger.stat().st_mtime_ns == publication_mtime, 'action receipts cannot refresh ledger publication age'
    assert ack(boundary).returncode == 0
    assert not (home / 'state/.wake-queue').read_text(), 'recorded action must permit consumption'
    if kind == 'deferred':
        refused = call(*args)
        assert refused.returncode == 1 and 'second deferral refused' in refused.stdout, refused
        assert json.loads(ledger.read_text())['rows'][0]['captain_visible'] is True
        assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 1
        ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain')
        ok(code / 'bin/fm-open-loops.sh', '--check-actions')

# The actual supervision-host actor and secondmate home use the same executable gate.
for name, actor in (('host', 'branch'), ('secondmate', 'main')):
    home, ledger, row, call, ok, drain, ack = case(name, actor)
    if name == 'secondmate':
        (home / '.fm-secondmate-home').write_text('mate\n')
    result, boundary = drain()
    assert ack(boundary).returncode == 1
    inbox(home, '002.msg', handled=True)
    ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '002.msg')
    assert ack(boundary).returncode == 0
    report = ok(code / 'bin/fm-open-loops.sh', '--report').stdout
    assert row['id'] in report and '7200' in report and 'COMPLETIONS' not in report, report

# Re-presentation is idempotent; unchanged overdue evidence remains covered by its prior action.
home, ledger, row, call, ok, drain, ack = case('repeat', owner='captain')
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain')
assert ack(boundary).returncode == 0
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: followup"', '_', code / 'bin/fm-wake-lib.sh')
_, boundary = drain()
_, again = drain()
assert boundary == again
assert ack(boundary).returncode == 0, 'unchanged evidence is covered by the prior escalation'
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain')
assert ack(boundary).returncode == 0

# A steer must be a delivery sent after the row's overdue episode began; the unchanged steered row stays covered.
home, ledger, row, call, ok, drain, ack = case('steer-fresh')
_, boundary = drain()
inbox(home, '003.msg', handled=True, offset=-3700)
stale = call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '003.msg')
assert stale.returncode == 1 and 'new delivery' in stale.stdout, stale
inbox(home, '004.msg')
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '004.msg')
assert ack(boundary).returncode == 0
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: next turn"', '_', code / 'bin/fm-wake-lib.sh')
_, boundary = drain()
assert ack(boundary).returncode == 0, 'unchanged evidence is covered by the prior steer'
# A reviewed green PR is re-presented after a steer; re-presenting the unchanged row accepts the same delivery again.
home, ledger, row, call, ok, drain, ack = case('steer-represent', category='review_pass_not_merged', subject=PR,
                                               owner='firstmate', source=dict(task='worker'), limit_seconds=600)
_, boundary = drain()
inbox(home, '004.msg')
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '004.msg')
assert ack(boundary).returncode == 0
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: next turn"', '_', code / 'bin/fm-wake-lib.sh')
_, boundary = drain()
assert ack(boundary).returncode == 1, 'a steer on a reviewed green PR answers only the presentation it followed'
reused = call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '004.msg')
assert reused.returncode == 0, ('the same unchanged row needs no newer message', reused)
assert ack(boundary).returncode == 0
# A steer on a reviewed green PR answers its presentation for four hours from its delivery, not from the action.
home, ledger, row, call, ok, drain, ack = case('steer-remaining', category='review_pass_not_merged', subject=PR,
                                               owner='firstmate', source=dict(task='worker'),
                                               age_seconds=93600, limit_seconds=86400)
_, boundary = drain()
inbox(home, '005.msg', offset=-600)
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '005.msg')
clock['now'] = now + 13799
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 0, 'the steer stands until four hours'
clock['now'] = now + 13800
expired = call(code / 'bin/fm-open-loops.sh', '--check-actions')
assert expired.returncode == 1 and row['id'] in expired.stdout, ('four hours from the delivery have passed', expired)
clock['now'] = now

# PR URLs do not encode the owning task; provenance selects its inbox in both delivery locations.
for handled in (False, True):
    home, ledger, row, call, ok, drain, ack = case(
        'pr-steer-' + str(handled), category='open_pr', subject=PR, owner='firstmate',
        source=dict(task='worker'))
    _, boundary = drain()
    args = [code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence']
    foreign = home / 'state/another-task.inbox/001.msg'
    foreign.parent.mkdir()
    foreign.write_text(inbox(home, '001.msg').read_text())
    (home / 'state/worker.inbox/001.msg').unlink()
    refused = call(*args, '001.msg')
    assert refused.returncode == 1 and 'task inbox' in refused.stdout, refused
    inbox(home, '002.msg', handled=handled, offset=-3700)
    refused = call(*args, '002.msg')
    assert refused.returncode == 1 and 'new delivery' in refused.stdout, refused
    inbox(home, '003.msg', handled=handled)
    ok(*args, '003.msg')
    action = json.loads(ledger.read_text())['handling']['actions'][row['id']]
    assert action['kind'] == 'steered' and action['evidence'] == '003.msg', action
    assert ack(boundary).returncode == 0
    reused = call(*args, '003.msg')
    assert reused.returncode == 0, ('the same unchanged row accepts its earlier delivery', reused)
print('PASS: PR provenance steers use own inbox or handled records, reject foreign and old evidence, and permit acknowledgement', flush=True)

# A damaged ledger row whose source is not an object still steers through its owner.
for index, damaged in enumerate(('a string', None, ['worker'], 7)):
    home, ledger, row, call, ok, drain, ack = case('damaged-source-' + str(index), source=damaged)
    _, boundary = drain()
    inbox(home, '001.msg', offset=0)
    ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '001.msg')
    action = json.loads(ledger.read_text())['handling']['actions'][row['id']]
    assert action['kind'] == 'steered' and action['evidence'] == '001.msg', (damaged, action)
    assert ack(boundary).returncode == 0
print('PASS: a steer on a row with a non-object source falls back to its owner inbox', flush=True)

# Steering evidence is judged against the acting actor's own presentation, not another actor's later one.
home, ledger, row, call, ok, drain, ack = case('actors')
assert loops_as(home, 'main', '--present-overdue').returncode == 0
clock['now'] = now + 10
inbox(home, '010.msg')
clock['now'] = now + 20
assert loops_as(home, 'branch', '--present-overdue').returncode == 0
accepted = loops_as(home, 'main', 'action', row['id'], 'steered', '--evidence', '010.msg')
assert accepted.returncode == 0, ('a later presentation by another actor refused main steer', accepted.stdout)
clock['now'] = now

# A message sent before a deferral cannot answer the row when that deferral lapses.
home, ledger, row, call, ok, drain, ack = case('deferral-boundary')
assert loops_as(home, 'main', '--present-overdue').returncode == 0
inbox(home, '020.msg')
clock['now'] = now + 100
recheck = dt.datetime.fromtimestamp(now + 700, dt.timezone.utc).isoformat()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'lint active', '--recheck', recheck)
clock['now'] = now + 800
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 1
old_message = call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '020.msg')
assert old_message.returncode == 1 and 'new delivery' in old_message.stdout, old_message
inbox(home, '021.msg')
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '021.msg')
clock['now'] = now

# A reviewed green PR is firstmate's to merge: an escalation never stands on it, so each presentation needs an action.
home, ledger, row, call, ok, drain, ack = case('approval', category='review_pass_not_merged', subject=PR,
                                               next_action='merge with existing authority or escalate for approval',
                                               evidence='independent review PASS at live head', limit_seconds=600)
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain to approve')
assert ack(boundary).returncode == 0
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: approval pending"', '_', code / 'bin/fm-wake-lib.sh')
_, boundary = drain()
assert ack(boundary).returncode == 1, 'an escalation cannot silence a mergeable reviewed PR'
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain again')
assert ack(boundary).returncode == 0

home, ledger, row, call, ok, drain, ack = case('approval-deferred', category='review_pass_not_merged', subject=PR,
                                               next_action='merge with existing authority or escalate for approval',
                                               evidence='independent review PASS at live head', limit_seconds=600)
_, boundary = drain()
future = dt.datetime.fromtimestamp(now + 600, dt.timezone.utc).isoformat()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'waiting', '--recheck', future)
assert ack(boundary).returncode == 0
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: deferred approval row"', '_', code / 'bin/fm-wake-lib.sh')
result, boundary = drain()
assert row['id'] in result.stdout and 'STANDING' not in result.stdout, result
assert ack(boundary).returncode == 1, 'a deferral cannot hold a mergeable reviewed PR across turns'
shown = next(l for l in result.stdout.splitlines() if row['id'] in l and l.startswith('  ')).rsplit(',', 1)[1]
assert shown == 'true', ('a deferral that never stands leaves the printed row captain-visible', shown)
again = call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'still waiting', '--recheck', future)
assert again.returncode == 1 and 'second deferral refused' in again.stdout, again
record = json.loads(ledger.read_text())
assert record['handling']['actions'][row['id']]['captain_visible'] is True, record['handling']['actions']
assert record['handling']['actions'][row['id']]['requires_followup'] is True, record['handling']['actions']
assert next(r for r in record['rows'] if r['id'] == row['id'])['captain_visible'] is True, record['rows']
# An action marked for follow-up never lets its deferral stand, whatever its stored visibility mark says.
home, ledger, row, call, ok, drain, ack = case('followup-deferred')
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'lint active', '--recheck', future)
record = json.loads(ledger.read_text())
record['handling']['actions'][row['id']].update(requires_followup=True, captain_visible=False)
ledger.write_text(json.dumps(record))
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: followup deferral"', '_', code / 'bin/fm-wake-lib.sh')
result, boundary = drain()
shown = next(l for l in result.stdout.splitlines() if row['id'] in l and l.startswith('  ')).rsplit(',', 1)[1]
assert shown == 'true', ('a deferral marked for follow-up does not stand, so the row prints captain-visible', shown)
again = call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'lint active', '--recheck', future)
assert again.returncode == 1 and 'second deferral refused' in again.stdout, again
record = json.loads(ledger.read_text())
record['handling']['actions'][row['id']]['captain_visible'] = False
record['rows'][0].pop('captain_visible', None)
ledger.write_text(json.dumps(record))
ok(code / 'bin/fm-open-loops.sh', '--heartbeat', '--json')
record = json.loads(ledger.read_text())
assert record['handling']['actions'][row['id']]['captain_visible'] is False, record['handling']['actions']
assert next(r for r in record['rows'] if r['id'] == row['id'])['captain_visible'] is True, record['rows']

# An unproved escalation of a captain-owned row needs no new action until its evidence changes.
home, ledger, row, call, ok, drain, ack = case('captain', category='unanswered_question', subject='hold:captain-hold',
                                               owner='captain', next_action='resolve the captain hold',
                                               evidence='awaiting budget approval', limit_seconds=1800)
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain')
assert ack(boundary).returncode == 0
clock['now'] = now + 2 * 86400
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: unchanged"', '_', code / 'bin/fm-wake-lib.sh')
_, boundary = drain()
assert ack(boundary).returncode == 0, 'an unchanged captain row needs no new escalation'
clock['now'] = now
record = json.loads(ledger.read_text())
record['rows'][0]['source'] = dict(kind='captain_hold', home=str(home), task='hold', decision='same hold')
ledger.write_text(json.dumps(record))
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: source provenance added"', '_', code / 'bin/fm-wake-lib.sh')
_, boundary = drain()
assert ack(boundary).returncode == 0, 'a collector schema addition must not require replaying an unchanged escalation'
record = json.loads(ledger.read_text())
record['rows'][0]['evidence'] = 'captain asked for a revised budget'
ledger.write_text(json.dumps(record))
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: changed"', '_', code / 'bin/fm-wake-lib.sh')
_, boundary = drain()
assert ack(boundary).returncode == 1, 'a changed captain row needs a new escalation'

# An idle drain whose only overdue rows stand opens no handling episode and demands no acknowledgement.
home, ledger, row, call, ok, drain, ack = case('idle-standing', category='unanswered_question', subject='hold:captain-hold',
                                               owner='captain', next_action='resolve the captain hold',
                                               evidence='awaiting budget approval', limit_seconds=1800)
(home / 'state/.wake-queue').write_text('')
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain')
assert ack(boundary).returncode == 0
idle = ok(code / 'bin/fm-wake-drain.sh')
assert 'OVERDUE' not in idle.stdout and 'STANDING' not in idle.stdout and 'WAKE_ACK_REQUIRED' not in idle.stderr, idle
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: standing beside new work"', '_', code / 'bin/fm-wake-lib.sh')
record = json.loads(ledger.read_text())
record['rows'].append(dict(row, id='row-fresh', subject='other-worker', category='stalled_worker', owner='worker:other-worker'))
ledger.write_text(json.dumps(record))
mixed = ok(code / 'bin/fm-wake-drain.sh')
assert 'row-fresh' in mixed.stdout and 'STANDING' not in mixed.stdout and row['id'] not in mixed.stdout, mixed
ok('bash', '-c', '. "$1"; fm_wake_append check open-loop-ledger-resurface "check: periodic waiting list"',
   '_', code / 'bin/fm-wake-lib.sh')
periodic = ok(code / 'bin/fm-wake-drain.sh')
assert 'STANDING' in periodic.stdout and row['id'] in periodic.stdout, periodic

# An unreadable ledger never blocks a drain or an acknowledgement; it names the exact repair command.
for label in ('corrupt', 'symlink'):
    home, ledger, row, call, ok, drain, ack = case('unreadable-' + label)
    if label == 'corrupt':
        ledger.write_text('{"schema": "fm-open-loops.v1", "rows": [')
    else:
        target = home / 'elsewhere.json'
        target.write_text(ledger.read_text())
        ledger.unlink()
        ledger.symlink_to(target)
    result, boundary = drain()
    assert 'ledger unreadable' in result.stderr and f'rm {ledger.parent.resolve() / ledger.name}' in result.stderr, result
    assert 'OVERDUE' not in result.stdout, result
    assert ack(boundary).returncode == 0, 'an unreadable ledger must not refuse an acknowledgement'
    assert not (home / 'state/.wake-queue').read_text(), 'the acknowledged wake was consumed'
    assert call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'unverified').returncode == 1
    if label == 'corrupt':
        rebuilt = json.loads(ok(code / 'bin/fm-open-loops.sh', '--heartbeat', '--json').stdout)
        assert rebuilt['schema'] == 'fm-open-loops.v1' and json.loads(ledger.read_text()) == rebuilt
    else:
        ledger.unlink()
        assert ok(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 0

# A collector's long-lived exclusion must not hold up the short publication/receipt boundary.
import fcntl
home, ledger, row, call, ok, drain, ack = case('collecting')
with (home / 'state/.open-loops.lock').open('a') as collecting:
    fcntl.lockf(collecting, fcntl.LOCK_EX, 1, 0)
    receipt_env = dict(os.environ, FM_HOME=str(home), FM_ROOT_OVERRIDE=str(home), FM_OPEN_LOOPS_NOW=str(now))
    for key in ('FM_STATE_OVERRIDE', 'FM_DATA_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_PROJECTS_OVERRIDE'):
        receipt_env.pop(key, None)
    presented = subprocess.run([str(code / 'bin/fm-open-loops.sh'), '--present-overdue'],
                               env=receipt_env, text=True, capture_output=True)
    assert presented.returncode == 0 and row['id'] in presented.stdout, presented

# A degraded refresh keeps an unseen presented row and its receipts, shown stale and not overdue.
home, ledger, row, call, ok, drain, ack = case('refresh')
_, boundary = drain()
inbox(home, '004.msg')
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '004.msg')
sequence = json.loads(ledger.read_text())['handling']['actions'][row['id']]['sequence']
refreshed = json.loads(ok(code / 'bin/fm-open-loops.sh', '--heartbeat', '--json').stdout)
kept = next(r for r in refreshed['rows'] if r['id'] == row['id'])
assert not refreshed['complete'] and kept['stale'] and not kept['overdue'], refreshed
assert refreshed['handling']['actions'][row['id']]['sequence'] == sequence, 'publication must retain action receipts'
# Coverage degradation first published after the drain does not block that drain's acknowledgement;
# the next drain presents it and gates it like any new row.
assert ack(boundary).returncode == 0, 'a row first published after the drain blocked its acknowledgement'
_, boundary = drain()
assert ack(boundary).returncode == 1, 'the next drain did not gate the newly published row'
for degraded in refreshed['rows']:
    if degraded['overdue']:
        ok(code / 'bin/fm-open-loops.sh', 'action', degraded['id'], 'escalated', '--evidence', 'asked the captain')
assert ack(boundary).returncode == 0

# A changed row is new work with a fresh deferral allowance; an unchanged row still allows one deferral.
home, ledger, row, call, ok, drain, ack = case('deferral-per-change')
_, boundary = drain()
recheck = dt.datetime.fromtimestamp(now + 600, dt.timezone.utc).isoformat()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'lint active', '--recheck', recheck)
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain about the paused lint')
assert ack(boundary).returncode == 0
record = json.loads(ledger.read_text())
record['rows'][0]['evidence'] = 'working [at=200]: resumed the paused lane'
ledger.write_text(json.dumps(record))
_, boundary = drain()
fresh = call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'waiting on the new CI run',
             '--recheck', recheck)
assert fresh.returncode == 0, ('a changed row inherited the old deferral', fresh.stdout)
assert ack(boundary).returncode == 0
second = call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'still waiting',
              '--recheck', recheck)
assert second.returncode == 1 and 'second deferral refused' in second.stdout, second

# A row once made captain-visible by a refused second deferral gets a working fresh deferral after it changes.
home, ledger, row, call, ok, drain, ack = case('deferral-visible-change')
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'lint active', '--recheck', recheck)
refused = call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'still lint', '--recheck', recheck)
assert refused.returncode == 1 and 'second deferral refused' in refused.stdout, refused
assert json.loads(ledger.read_text())['rows'][0]['captain_visible'] is True
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain about the paused lint')
assert ack(boundary).returncode == 0
record = json.loads(ledger.read_text())
record['rows'][0]['evidence'] = 'working [at=200]: resumed the paused lane'
ledger.write_text(json.dumps(record))
_, boundary = drain()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'waiting on the new CI run', '--recheck', recheck)
stored = json.loads(ledger.read_text())
assert stored['handling']['actions'][row['id']]['captain_visible'] is False, stored['handling']['actions'][row['id']]
assert not stored['rows'][0].get('captain_visible'), stored['rows'][0]
assert ack(boundary).returncode == 0, 'a fresh deferral on changed work did not cover the row'

# An unseen presented row is retained for 24 hours after it was last seen; then it and its receipts are dropped.
home, ledger, row, call, ok, drain, ack = case('retention')
_, boundary = drain()
assert row['id'] in json.loads(ledger.read_text())['handling']['episodes'], 'presentation opens the overdue episode'
inbox(home, '030.msg')
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '030.msg')
clock['now'] = now + 3600
first = json.loads(ok(code / 'bin/fm-open-loops.sh', '--heartbeat', '--json').stdout)
kept = next(r for r in first['rows'] if r['id'] == row['id'])
assert kept['stale'] and kept['last_seen'] == now and row['id'] in first['handling']['actions'], first
assert row['id'] in first['handling']['episodes'], 'a row an incomplete pass keeps stale keeps its episode'
clock['now'] = now + 86400
second = json.loads(ok(code / 'bin/fm-open-loops.sh', '--heartbeat', '--json').stdout)
assert row['id'] not in {r['id'] for r in second['rows']}, second
assert row['id'] not in second['handling']['actions'], 'a returning stall starts a fresh row history'
assert row['id'] not in second['handling']['presentations']['main'], second
clock['now'] = now

# A stale-retained row is unconfirmed, not no longer overdue: its episode survives the incomplete pass, so a steer
# sent before a deferral does not count again once a complete pass presents the same row.
home, ledger, row, call, ok, drain, ack = case('stale-episode')
_, boundary = drain()
inbox(home, '040.msg', offset=-60)
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'lint active', '--recheck',
   dt.datetime.fromtimestamp(now + 600, dt.timezone.utc).isoformat())
assert ack(boundary).returncode == 0
assert json.loads(ledger.read_text())['handling']['episodes'][row['id']]['start'] == now, 'a deferral restarts the episode'
clock['now'] = now + 60
incomplete = json.loads(ok(code / 'bin/fm-open-loops.sh', '--heartbeat', '--json').stdout)
assert not incomplete['complete'] and next(r for r in incomplete['rows'] if r['id'] == row['id'])['stale'], incomplete
assert incomplete['handling']['episodes'][row['id']]['start'] == now, 'a stale-retained row keeps its episode'
clock['now'] = now + 700
record = json.loads(ledger.read_text())
record.update(complete=True, generated_epoch=clock['now'], rows=[dict(row, age_seconds=row['age_seconds'] + 700)])
ledger.write_text(json.dumps(record))
ok('bash', '-c', '. "$1"; fm_wake_append check report "check: complete pass"', '_', code / 'bin/fm-wake-lib.sh')
drain()
again = call(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'steered', '--evidence', '040.msg')
assert again.returncode == 1 and 'became overdue' in again.stdout, ('a steer older than the deferral stays refused', again)
clock['now'] = now

home, ledger, row, call, ok, drain, ack = case('recheck')
_, boundary = drain()
future = dt.datetime.fromtimestamp(now + 600, dt.timezone.utc).isoformat()
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'deferred', '--evidence', 'lint active', '--recheck', future)
assert ack(boundary).returncode == 0
record = json.loads(ledger.read_text())
record['handling']['actions'][row['id']]['recheck_epoch'] = now
ledger.write_text(json.dumps(record))
assert call(code / 'bin/fm-open-loops.sh', '--check-actions').returncode == 1, 'a due deferral needs renewed followup'

# Empty queue still presents overdue work and requires its action; no overdue work is unchanged.
home, ledger, row, call, ok, drain, ack = case('no-wake')
(home / 'state/.wake-queue').write_text('')
_, boundary = drain()
assert boundary[0] == '0' and ack(boundary).returncode == 1
ok(code / 'bin/fm-open-loops.sh', 'action', row['id'], 'escalated', '--evidence', 'asked the captain')
assert ack(boundary).returncode == 0
home, ledger, row, call, ok, drain, ack = case('empty', empty=True)
result, boundary = drain()
assert 'OVERDUE:' not in result.stdout
assert ack(boundary).returncode == 0
assert 'handling' not in json.loads(ledger.read_text()), 'empty presentation need not mutate the ledger'
print('PASS: refused acknowledgement, four verified action kinds, second deferral escalation, host and secondmate gates,'
      ' repeat, fresh steers, standing captain receipts, and empty turns')
PY
