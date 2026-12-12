#!/usr/bin/env bash
# Open-work action recording, drain/ack boundaries, parked rows, and stale detection.
# Split from tests/fm-open-loops.test.sh.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
fm_git_identity fmtest fmtest@example.invalid
TMP_ROOT=$(fm_test_tmproot fm-open-loops-drain)
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
# Explicit dependency receipts through the collector, drain and generation-bound acknowledgement.
import datetime as dt, json, os, re, shutil, subprocess, sys, time
from pathlib import Path
root, world = map(Path, sys.argv[1:])
code, home = world / 'wait-code', world / 'wait-home'
shutil.copytree(root / 'bin', code / 'bin')
for name in ('state', 'data', 'config', 'projects'):
    (home / name).mkdir(parents=True)
now = int(time.time())
iso = lambda stamp: dt.datetime.fromtimestamp(stamp, dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
env = dict(os.environ, FM_HOME=str(home), FM_ROOT_OVERRIDE=str(home), FM_TEST_SEAM='1',
           FM_TEST_HARNESS='codex', FM_SUPERVISION_ACTOR='main', FM_OPEN_LOOPS_NOW=str(now),
           NM_HOME=str(world / 'wait-nm'))
for key in ('FM_STATE_OVERRIDE', 'FM_DATA_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_PROJECTS_OVERRIDE'):
    env.pop(key, None)
def call(*args):
    return subprocess.run([str(x) for x in args], env=env, text=True, capture_output=True)
def ok(*args):
    result = call(*args)
    assert result.returncode == 0, (args, result.stdout, result.stderr)
    return result

def executable(path, text):
    path.write_text(text); path.chmod(0o755)
fake = world / 'wait-fakebin'
fake.mkdir()
env['PATH'] = str(fake) + os.pathsep + env['PATH']
executable(fake / 'tmux', '''#!/usr/bin/env bash
case "$1" in
  list-windows) printf 'fm-repair-owner\\n' ;;
  display-message) printf '%%1\\n' ;;
  capture-pane) printf 'all quiet\\n' ;;
  *) exit 1 ;;
esac
''')
executable(fake / 'no-mistakes', '''#!/usr/bin/env python3
import os, sys
from pathlib import Path
args=sys.argv[1:]
if args in (['axi'], ['axi','status'], ['axi','status','--run','01WAIT']):
    path=Path(os.environ['FM_HOME'])/'run.toon'
    if path.exists(): print(path.read_text())
elif args[:2] == ['daemon','status']:
    pass
elif args[:1] == ['runs']:
    path=Path(os.environ['FM_HOME'])/'runs.txt'
    if path.exists(): print(path.read_text())
else:
    raise AssertionError(args)
''')
# Only worker observation and the forge are doubled; holds use the real canonical backlog parser.
shutil.copy2(code / 'bin/fm-fleet-snapshot.sh', code / 'bin/real-fleet-snapshot.sh')
executable(code / 'bin/fm-fleet-snapshot.sh', '''#!/usr/bin/env python3
import json, os, subprocess, sys
from pathlib import Path
p=Path(__file__).parent
if sys.argv[1]=='--contribution-input':
    os.execv(str(p/'real-fleet-snapshot.sh'),[str(p/'real-fleet-snapshot.sh'),*sys.argv[1:]])
assert sys.argv[1]=='--home-input'
snap=json.loads(subprocess.check_output([str(p/'real-fleet-snapshot.sh'),'--contribution-input']))
for task in snap['tasks']:
    task.update(current_state={'state':'paused' if task['id']=='held-job' else 'working','source':'status-log'},
                endpoint={'exists':True,'agent_alive':'alive'},paths={'worktree':{'path':None}},hints={})
snap['schema']='fm-fleet-home-input.v1'
print(json.dumps(snap))
''')
executable(code / 'bin/fm-gh-rest.sh', '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
p=json.loads((Path(os.environ['FM_HOME'])/'forge.json').read_text())
url=sys.argv[2]
if '/pulls?' in url: value=[p]
elif '/check-runs' in url: value={'check_runs':[{'status':'completed','conclusion':'success'}]}
elif '/statuses?' in url: value=[]
else: raise AssertionError(url)
print(json.dumps([value]))
''')
pr='https://github.com/test/project/pull/140'
forge=dict(html_url=pr,number=140,state='open',draft=False,head={'sha':'a'*40},updated_at=iso(now-7200))
(home / 'forge.json').write_text(json.dumps(forge))
meta=home / 'state/held-job.meta'
meta.write_text('kind=ship\nspawn_gen=s-held\npr='+pr+'\n')
status=home / 'state/held-job.status'
original=f'blocked [at={now-7200}] [key=ci-control]: supported recovery control is missing\npaused [at={now}]: awaiting the recorded recovery decision\n'
status.write_text(original)
backlog=home / 'data/backlog.md'
held='## In flight\n- [ ] held-job - Recover the run (repo: firstmate) (kind: ship) (hold: exact run recovery) (hold-kind: captain)\n  Captain hold set: '+iso(now-7200)+'\n\n## Queued\n\n## Done\n'
backlog.write_text(held)
ledger=home / 'state/open-loops.json'
loops=code / 'bin/fm-open-loops.sh'
def publish():
    # Keep real file mtimes on the fixture clock, so freshly written workers are not future-dated.
    stamp=int(env['FM_OPEN_LOOPS_NOW'])
    for path in (home/'state').glob('*.status'):
        os.utime(path,(stamp,stamp))
    return json.loads(ok(loops,'--heartbeat','--json').stdout)
def row(report,subject):
    return next(r for r in report['rows'] if r['subject']==subject)
def action(ident,kind,evidence,*extra):
    return ok(loops,'action',ident,kind,'--evidence',evidence,*extra)
def drain():
    ok('bash','-c','. "$1"; fm_wake_append check report "check: dependency followup"','_',code/'bin/fm-wake-lib.sh')
    if env['FM_SUPERVISION_ACTOR'] == 'branch':
        (home/'config/supervision-host').write_text('claude\n')
        ok(code/'bin/fm-wake-grant.sh','activate',os.getpid(),'wait-turn')
        sequences=[line.split('\t')[1] for line in (home/'state/.wake-queue').read_text().splitlines()]
        ok(code/'bin/fm-wake-grant.sh','publish','wait-turn',*sequences)
    result=ok(code/'bin/fm-wake-drain.sh')
    boundary=re.search(r'--ack-through (\d+) --recovery-generation ([A-Za-z0-9._-]+)',result.stderr)
    assert boundary,(result.stdout,result.stderr)
    return boundary.groups()
def ack(boundary):
    return call(code/'bin/fm-wake-drain.sh','--ack-through',boundary[0],'--recovery-generation',boundary[1])
report=publish()
assert report['complete'],report
p=row(report,pr); question=row(report,'held-job:ci-control'); hold=row(report,'held-job:captain-hold')
boundary=drain()
assert ack(boundary).returncode==1
action(hold['id'],'escalated','asked the captain')
for obligation in (p,question):
    action(obligation['id'],'waiting','this exact obligation awaits the recorded recovery question',
           '--prerequisite',hold['id'],'--recheck',iso(now+600))
assert ack(boundary).returncode==0
assert row(json.loads(ledger.read_text()),pr)['owner']=='firstmate'
assert row(json.loads(ledger.read_text()),'held-job:ci-control')['owner']=='firstmate'
assert status.read_text()==original and backlog.read_text()==held
boundary=drain()
assert ack(boundary).returncode==0,'unchanged bound PR/status waits must not need a fictitious second action'
assert p['id'] in ok(loops,'--report').stdout,'a standing wait must remain visible'
# A quota-stale ledger records no provenance wait and lets none stand, even though every source is otherwise current.
fresh_ledger=ledger.read_text(); stale_ledger=json.loads(fresh_ledger)
stale_ledger.update(stale=True,stale_reason='quota low (500 of 5000)',complete=False)
ledger.write_text(json.dumps(stale_ledger))
refused=call(loops,'action',question['id'],'waiting','--evidence','stale ledger','--prerequisite',hold['id'],'--recheck',iso(now+1200))
assert refused.returncode==1 and 'requires a current ledger' in refused.stdout,refused
assert call(loops,'--check-actions').returncode==1,'a stale ledger must not let a provenance wait stand'
ledger.write_text(fresh_ledger)
assert call(loops,'--check-actions').returncode==0
refused=call(loops,'action',question['id'],'waiting','--evidence','self-loop','--prerequisite',question['id'],'--recheck',iso(now+600))
assert refused.returncode==1 and 'distinct current unanswered question' in refused.stdout,refused
# Exercise the published row protocol's protected reviewed-green transition.
saved_ledger=ledger.read_text(); reviewed=json.loads(saved_ledger)
next(r for r in reviewed['rows'] if r['id']==p['id'])['category']='review_pass_not_merged'
ledger.write_text(json.dumps(reviewed))
refused=call(loops,'action',p['id'],'waiting','--evidence','must not park a reviewed green PR','--prerequisite',hold['id'],'--recheck',iso(now+600))
assert refused.returncode==1 and 'cannot have a standing dependency wait' in refused.stdout,refused
assert call(loops,'--check-actions').returncode==1
ledger.write_text(saved_ledger)
# Immediate source transitions invalidate the wait even before another collection or presentation.
for text in (held.replace('exact run recovery','different recovery'),held.replace(' (hold-kind: captain)',''),
             held.replace('- [ ] held-job','- [x] held-job').replace('## In flight','## Done')):
    backlog.write_text(text)
    assert call(loops,'--check-actions').returncode==1,'changed/released/answered hold must reopen followup'
    backlog.write_text(held)
status.write_text(original+f'resolved [at={now}] [key=ci-control]: answered elsewhere\n')
assert call(loops,'--check-actions').returncode==1,'an answered source key cannot retain its wait'
status.write_text(original)
backlog.unlink(); backlog.symlink_to(home/'missing-backlog')
assert call(loops,'--check-actions').returncode==1,'unreadable binding must not buy acknowledgement'
backlog.unlink(); backlog.write_text(held)
# A changed observed PR head or full evidence beyond the 400-character display bound reactivates the row.
forge['head']['sha']='b'*40; (home/'forge.json').write_text(json.dumps(forge)); publish()
assert call(loops,'--check-actions').returncode==1,'a new head must not inherit the old standing receipt'
forge['head']['sha']='a'*40; (home/'forge.json').write_text(json.dumps(forge)); publish()
status.write_text(original+f'blocked [at={now-7200}] [key=unrelated]: another same-task subject\n')
report=publish(); unrelated=row(report,'held-job:unrelated')
# Presenting an unrelated question must not inherit the task's other binding.
boundary=drain(); assert ack(boundary).returncode==1
assert unrelated['id'] in call(loops,'--check-actions').stdout
status.write_text(original); publish()
env['FM_OPEN_LOOPS_NOW']=str(now+600)
assert call(loops,'--check-actions').returncode==1,'concrete recheck must restore followup'
refused=call(loops,'action',question['id'],'waiting','--evidence','renew unchanged wait','--prerequisite',hold['id'],
             '--recheck',iso(now+1200))
assert refused.returncode==1 and 'cannot be renewed' in refused.stdout,refused
env['FM_OPEN_LOOPS_NOW']=str(now)
# A Main-owned dependency wait must prove a new, exact routed delivery to a distinct assigned worker.
# A pause alone is deliberately insufficient; the prerequisite must actually report working.
ledger.unlink(); backlog.write_text('## In flight\n\n## Queued\n\n## Done\n')
meta.write_text('kind=ship\nspawn_gen=s-held\n')
(home/'forge.json').write_text(json.dumps(dict(forge,html_url=pr)))
long_note='preserve original work; '+('evidence '*70)
status.write_text(f'blocked [at={now-7200}] [key=archive-prerequisite]: {long_note}A\npaused [at={now}]: awaiting custody-owner repair\n')
repair_tree=world/'wait-repair-tree'
ok('git','init','-q','-b','fm/repair-owner',repair_tree)
ok('git','-C',repair_tree,'commit','-q','--allow-empty','-m','fixture')
repair_head=ok('git','-C',repair_tree,'rev-parse','HEAD').stdout.strip()
repair_meta=f'kind=scout\nspawn_gen=s-repair\nworktree={repair_tree}\nharness=claude\nwindow=fm:fm-repair-owner\n'
repair=home/'state/repair-owner.meta'; repair.write_text(repair_meta)
ok(code/'bin/fm-busy-event.sh','arm',home/'state','repair-owner')
def repair_activity(state):
    ok(code/'bin/fm-busy-event.sh','apply',home/'state','repair-owner',state,
       '--current-gen','--source','claude-hook','--event','fixture')
repair_status=home/'state/repair-owner.status'; working=f'working [at={now}]: repairing the admitted custody prerequisite\n'
repair_status.write_text(working)
report=publish(); obligation=row(report,'held-job:archive-prerequisite')
boundary=drain()
inbox=home/'state/repair-owner.inbox'; inbox.mkdir()
message=inbox/'001.msg'
message.write_text('schema=fm-task-inbox.v1\nat='+iso(now)+'\n--\nUnrelated instruction without an obligation marker.\n')
refused=call(loops,'action',obligation['id'],'waiting','--evidence','001.msg','--prerequisite-task','repair-owner','--recheck',iso(now+600))
assert refused.returncode==1 and 'explicitly name open-loop-row' in refused.stdout,refused
message.write_text('schema=fm-task-inbox.v1\nat='+iso(now)+'\n--\nopen-loop-row: '+obligation['id']+'\nRepair only this routed prerequisite.\n')
blocked=f'blocked [at={now}] [key=credentials]: credentials missing\n'+working
repair_activity('idle')
for inactive in (f'paused [at={now}]: another subject is held\n', blocked, working):
    repair_status.write_text(inactive)
    refused=call(loops,'action',obligation['id'],'waiting','--evidence','001.msg',
                 '--prerequisite-task','repair-owner','--recheck',iso(now+600))
    assert refused.returncode==1,refused
    assert obligation['id'] not in json.loads(ledger.read_text())['handling']['actions']
repair_status.write_text(working)
repair_activity('busy')
action(obligation['id'],'waiting','001.msg','--prerequisite-task','repair-owner','--recheck',iso(now+600))
assert ack(boundary).returncode==0
boundary=drain(); assert ack(boundary).returncode==0
assert status.read_text().startswith('blocked') and row(json.loads(ledger.read_text()),obligation['subject'])['owner']=='firstmate'
for changed in (f'paused [at={now}]: waiting on somebody else\n',f'done [at={now}]: delivered repair\n',f'working [at={now}]: scope or evidence changed\n'):
    repair_status.write_text(changed)
    assert call(loops,'--check-actions').returncode==1,'changed prerequisite must reopen followup'
repair_status.write_text(working)
repair_activity('idle'); repair_status.write_text(blocked)
assert call(loops,'--check-actions').returncode==1,'an unresolved blocker survives unrelated working events'
repair_status.write_text(working); repair_activity('busy')
repair.write_text(repair_meta.replace('s-repair','s-replacement'))
assert call(loops,'--check-actions').returncode==1,'replacement worker cannot inherit the routed binding'
repair.write_text(repair_meta)
status.write_text(f'blocked [at={now-7200}] [key=archive-prerequisite]: {long_note}B\npaused [at={now}]: awaiting custody-owner repair\n')
assert call(loops,'--check-actions').returncode==1,'full evidence identity must survive display truncation'
# Pending original correlations remain actionable even with another valid wait in the same stream.
status.write_text(f'blocked [at={now-7200}] [key=pending-reply-0123456789abcdef]: pending-reply-missed: task=held-job pending-reply-id=0123456789abcdef request=original reply not received\n')
report=publish(); pending=row(report,'held-job:pending-reply-0123456789abcdef'); boundary=drain()
message.write_text('schema=fm-task-inbox.v1\nat='+iso(now)+'\n--\nopen-loop-row: '+pending['id']+'\n')
refused=call(loops,'action',pending['id'],'waiting','--evidence','001.msg','--prerequisite-task','repair-owner','--recheck',iso(now+600))
assert refused.returncode==1 and 'correlated replies' in refused.stdout,refused
assert ack(boundary).returncode==1 and 'original reply not received' in ok(loops,'--report').stdout

ledger.unlink(); status.write_text(original); repair_status.write_text(working)
repair.write_text(repair_meta.replace('kind=scout','kind=ship'))
run_file=home/'run.toon'

gerrit='https://gerrit.example/c/test/project/+/140'
gerrit_meta=repair_meta.replace('kind=scout','kind=ship')+'mode=direct-PR\n'
forge_calls=home/'gerrit-requests.jsonl'
executable(fake/'gerrit-axi', '''#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
home=Path(os.environ['FM_HOME'])
with (home/'gerrit-requests.jsonl').open('a') as log:
    log.write(json.dumps(sys.argv[1:])+'\\n')
assert sys.argv[1:]==['show','140','--host','gerrit.example','--json'],sys.argv
print((home/'gerrit.json').read_text())
''')
(home/'gerrit.json').write_text(json.dumps({'ok':True,'changes':[{'change':140,'revision':repair_head}]}))
for route in ('status-log',):
    ledger.unlink(missing_ok=True)
    repair.write_text(gerrit_meta)
    repair_activity('idle')
    if run_file.exists():
        run_file.unlink()
    completed=f'done [at={now}]: PR {gerrit} published for review\n'
    repair_status.write_text(completed)
    report=publish(); obligation=row(report,'held-job:ci-control'); boundary=drain()
    message.write_text('schema=fm-task-inbox.v1\nat='+iso(now)+'\n--\nopen-loop-row: '+obligation['id']+'\n')
    forge_calls.write_text('')
    env['FM_CREW_STATE_NO_FORGE']='1'
    state=ok(code/'bin/fm-crew-state.sh','repair-owner').stdout
    assert state.startswith('state: blocked '),(route,state)
    assert forge_calls.read_text()=='',(route,'local completion queried the forge')
    env.pop('FM_CREW_STATE_NO_FORGE')
    refused=call(loops,'action',obligation['id'],'waiting','--evidence','001.msg',
                 '--prerequisite-task','repair-owner','--recheck',iso(now+600))
    assert refused.returncode==1 and obligation['id'] not in json.loads(ledger.read_text())['handling']['actions'],(route,refused)
    assert forge_calls.read_text()=='',(route,'receipt admission queried the forge')
    state=ok(code/'bin/fm-crew-state.sh','repair-owner').stdout
    assert state.startswith('state: done '),(route,state)
    assert [json.loads(line) for line in forge_calls.read_text().splitlines()]==[
        ['show','140','--host','gerrit.example','--json']],route
    forge_calls.write_text('')
    repair.write_text(gerrit_meta+'pr='+gerrit+'\n')
    env['FM_CREW_STATE_NO_FORGE']='1'
    state=ok(code/'bin/fm-crew-state.sh','repair-owner').stdout
    assert state.startswith('state: done '),(route,state)
    assert forge_calls.read_text()=='',(route,'recorded completion queried the forge')
    env.pop('FM_CREW_STATE_NO_FORGE')
    repair.write_text(gerrit_meta)
    repair_status.write_text(working); repair_activity('busy')
    state=ok(code/'bin/fm-crew-state.sh','repair-owner').stdout
    expected_source='pane' if route=='status-log' else 'run-step'
    assert state.startswith(f'state: working · source: {expected_source} ·'),(route,state)
    action(obligation['id'],'waiting','001.msg','--prerequisite-task','repair-owner','--recheck',iso(now+600))
    assert ack(boundary).returncode==0,route
    boundary=drain(); assert ack(boundary).returncode==0,route
    boundary=drain()
    repair_status.write_text(completed); repair_activity('idle')
    queued=(home/'state/.wake-queue').read_bytes()
    refused=ack(boundary)
    assert refused.returncode==1 and obligation['id'] in refused.stdout,(route,refused)
    assert (home/'state/.wake-queue').read_bytes()==queued,route
    presented=ok(loops,'--present-overdue').stdout
    assert obligation['id'] in presented and 'STANDING' not in presented,(route,presented)
    assert forge_calls.read_text()=='',(route,'standing receipt revalidation queried the forge')
    current=row(json.loads(ledger.read_text()),obligation['subject'])
    assert current['owner']=='firstmate' and current['overdue'] and not current.get('informational'),current
    action(obligation['id'],'escalated','asked the captain')
    assert ack(boundary).returncode==0,route
print('PASS: local-only Gerrit completion keeps unproved prerequisites actionable without forge reads across receipt paths and completion callers')

for producer, consumer in (('main','branch'),('branch','main')):
    for dependency in ('question','task'):
        for transition in ('changed','answered','due'):
            home=world/f'wait-{producer}-{dependency}-{transition}'
            for name in ('state','data','config','projects'):
                (home/name).mkdir(parents=True)
            env.update(FM_HOME=str(home),FM_ROOT_OVERRIDE=str(home),
                       FM_SUPERVISION_ACTOR=producer,FM_OPEN_LOOPS_NOW=str(now))
            ledger=home/'state/open-loops.json'
            (home/'data/backlog.md').write_text('## In flight\n\n## Queued\n\n## Done\n')
            (home/'state/held-job.meta').write_text('kind=ship\nspawn_gen=s-held\n')
            target_status=home/'state/held-job.status'
            target_text=f'blocked [at={now-7200}] [key=obligation]: original obligation\n'
            dependency_line=f'blocked [at={now-7200}] [key=dependency]: prerequisite answer needed\n'
            target_status.write_text(target_text+(dependency_line if dependency=='question' else ''))
            if dependency=='task':
                (home/'state/repair-owner.meta').write_text(repair_meta)
                (home/'state/repair-owner.status').write_text(working)
                ok(code/'bin/fm-busy-event.sh','arm',home/'state','repair-owner')
            report=publish(); obligation=row(report,'held-job:obligation')
            boundary=drain()
            if dependency=='question':
                prerequisite=row(report,'held-job:dependency')
                action(prerequisite['id'],'escalated','asked the captain')
                options=('--prerequisite',prerequisite['id'])
                evidence='explicit prerequisite question'
            else:
                delivery=home/'state/repair-owner.inbox/001.msg'
                delivery.parent.mkdir()
                delivery.write_text('schema=fm-task-inbox.v1\nat='+iso(now)+
                                    '\n--\nopen-loop-row: '+obligation['id']+'\n')
                options=('--prerequisite-task','repair-owner')
                evidence='001.msg'
            action(obligation['id'],'waiting',evidence,*options,'--recheck',iso(now+600))
            assert ack(boundary).returncode==0
            if producer=='branch':
                ok(code/'bin/fm-wake-grant.sh','deactivate',os.getpid(),'wait-turn')
            env['FM_SUPERVISION_ACTOR']=consumer
            boundary=drain()
            if dependency=='question':
                action(prerequisite['id'],'escalated','asked the captain')
            assert call(loops,'--check-actions').returncode==0
            if transition=='due':
                env['FM_OPEN_LOOPS_NOW']=str(now+600)
            elif dependency=='question':
                event=(f'blocked [at={now}] [key=dependency]: changed prerequisite\n' if transition=='changed'
                       else f'resolved [at={now}] [key=dependency]: answered\n')
                target_status.write_text(target_text+dependency_line+event)
            else:
                event=(f'working [at={now}]: changed prerequisite scope\n' if transition=='changed'
                       else f'done [at={now}]: delivered prerequisite\n')
                (home/'state/repair-owner.status').write_text(event)
            assert ack(boundary).returncode==0,(producer,dependency,transition,'an unpresented lapsed wait gated the ack')
            if consumer=='branch':
                ok(code/'bin/fm-wake-grant.sh','deactivate',os.getpid(),'wait-turn')
            boundary=drain()
            queued=(home/'state/.wake-queue').read_bytes()
            refused=ack(boundary)
            assert refused.returncode==1 and obligation['id'] in refused.stdout,(producer,dependency,transition,refused)
            assert (home/'state/.wake-queue').read_bytes()==queued
            action(obligation['id'],'escalated','asked the captain')
            assert ack(boundary).returncode==0
            current=row(json.loads(ledger.read_text()),obligation['subject'])
            assert current['owner']=='firstmate' and current['overdue'] and not current.get('informational'),current
print('PASS: bound PR/status and Main-owned routed waits survive unchanged presentations; real obligations remain visible; changed, answered, released, unreadable, due and unanswered-reply boundaries reactivate followup')
PY
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
# A firstmate-owned row parked behind a captain hold: its escalation waits on the captain, and the end of that hold needs a new action.
import datetime as dt, json, os, re, shutil, subprocess, sys, time
from pathlib import Path
root, world = map(Path, sys.argv[1:])
code = world / 'park-code'
shutil.copytree(root / 'bin', code / 'bin')
now = int(time.time())
iso = lambda stamp: dt.datetime.fromtimestamp(stamp, dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%SZ')
loops = code / 'bin/fm-open-loops.sh'
STAMP = '  Captain hold set: ' + iso(now - 7200) + '\n'
HELD = ('## In flight\n- [ ] held-job - Recover the run (repo: firstmate) (kind: ship) '
        '(hold: exact run recovery) (hold-kind: captain)\n' + STAMP + '\n## Queued\n\n## Done\n')
RELEASED = HELD.replace(' (hold-kind: captain)', '')
ANSWERED = HELD.replace('- [ ] held-job', '- [x] held-job').replace('## In flight', '## Done')
DEFERRED = HELD.replace('(hold-kind: captain)', '(hold-kind: captain) (hold-until: 2999-01-01)')
BLOCKED = HELD.replace('(hold-kind: captain)', '(hold-kind: captain) (blocked-by: unfinished-prerequisite)')
REHELD = HELD.replace(iso(now - 7200), iso(now - 3600))
# The resolution block bin/fm-captain-hold.sh writes first in the task body when it records the captain's answer.
ANSWERED_WORDS = ANSWERED.replace(STAMP, ''.join('  ' + line + '\n' for line in (
    'Resolution recorded by fm-captain-hold.', 'Decision digest: test-decision', 'Resolution mode: answered',
    'Resolves hold set: ' + iso(now - 7200), 'Resolved at: ' + iso(now), 'Answered by: main', 'Captain decision:',
    'Merge it.')))
WAITING = 'escalated, waiting on the captain'
NO_PROOF = 'escalated, no proof it reached the captain'
PR = 'https://github.com/test/project/pull/9'

def park(name, **fields):
    home = world / ('park-' + name)
    for directory in ('state', 'config', 'data', 'projects'):
        (home / directory).mkdir(parents=True)
    backlog = home / 'data/backlog.md'
    backlog.write_text(HELD)
    clock = dict(now=now)
    env = dict(os.environ, FM_HOME=str(home), FM_ROOT_OVERRIDE=str(home), FM_SUPERVISION_ACTOR='main',
               FM_TEST_SEAM='1', FM_TEST_HARNESS='codex')
    for key in ('FM_STATE_OVERRIDE', 'FM_CONFIG_OVERRIDE', 'FM_DATA_OVERRIDE', 'FM_PROJECTS_OVERRIDE'):
        env.pop(key, None)
    row = dict(id='row-' + name, category='unanswered_question', subject='held-job:ci-control', owner='firstmate',
               next_action='answer or close this question, or record why it no longer applies',
               age_seconds=7200, limit_seconds=1800, overdue=True, evidence='blocked: supported recovery control is missing',
               source=dict(kind='status', task='held-job', key='ci-control'))
    row.update(fields)
    ledger = home / 'state/open-loops.json'
    def publish(rows):
        ledger.write_text(json.dumps(dict(schema='fm-open-loops.v1', generated_epoch=now, complete=True,
                                          home=str(home.resolve()), rows=rows)))
    publish([row])
    def call(*args):
        run_env = dict(env, FM_OPEN_LOOPS_NOW=str(clock['now']))
        return subprocess.run([str(a) for a in args], env=run_env, text=True, capture_output=True)
    def ok(*args):
        result = call(*args)
        assert result.returncode == 0, (args, result.stdout, result.stderr)
        return result
    def wake(label):
        ok('bash', '-c', '. "$1"; fm_wake_append check report "check: $2"', '_', code / 'bin/fm-wake-lib.sh', label)
    def drain(label='turn'):
        wake(label)
        result = ok(code / 'bin/fm-wake-drain.sh')
        match = re.search(r'--ack-through (\d+) --recovery-generation ([A-Za-z0-9._-]+)', result.stderr)
        assert match, (result.stdout, result.stderr)
        return result, match.groups()
    def ack(boundary):
        return call(code / 'bin/fm-wake-drain.sh', '--ack-through', boundary[0], '--recovery-generation', boundary[1])
    def act(kind, evidence, *extra):
        return call(loops, 'action', row['id'], kind, '--evidence', evidence, *extra)
    def stored():
        return json.loads(ledger.read_text())
    return home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored

def status_of(ok, ident):
    listed = [line for line in ok(loops, '--digest').stdout.splitlines() if line.startswith('  ' + json.dumps(ident) + ',')]
    assert len(listed) == 1, listed
    return WAITING if WAITING in listed[0] else listed[0]

# (a) One escalation covers the parked row on unchanged evidence: later drains neither present it nor refuse acknowledgement,
# and it is listed as waiting on the captain because nothing proves it reached the captain.
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('covers')
result, boundary = drain('first')
assert result.stdout.startswith('OVERDUE:') and row['id'] in result.stdout, result
assert ack(boundary).returncode == 1, 'an unreceipted overdue row refuses acknowledgement'
recorded = act('escalated', 'asked the captain about the recovery control')
assert recorded.returncode == 0 and 'standing: captain hold held-job' in recorded.stdout, recorded
assert stored()['handling']['actions'][row['id']]['hold']['task'] == 'held-job'
assert ack(boundary).returncode == 0
for label, later in (('same-day', 0), ('two-days', 2 * 86400)):
    clock['now'] = now + later
    result, boundary = drain(label)
    assert 'OVERDUE' not in result.stdout and row['id'] not in result.stdout, (label, result.stdout)
    assert ack(boundary).returncode == 0, (label, 'an unchanged parked row needs no second receipt')
assert status_of(ok, row['id']) == WAITING, 'an escalation is listed as waiting on the captain'
assert row['id'] in ok(loops, '--report').stdout, 'a receipt never resolves the obligation'
assert call(loops, '--check-actions').returncode == 0
# With no queued wake the same covered row opens no handling episode and demands nothing.
(home / 'state/.wake-queue').write_text('')
idle = ok(code / 'bin/fm-wake-drain.sh')
assert 'OVERDUE' not in idle.stdout and 'WAKE_ACK_REQUIRED' not in idle.stderr, idle
# A change wake presents only the fresh row; a periodic wake includes the covered row.
record_ = stored()
record_['rows'].append(dict(row, id='row-fresh', subject='other-worker', category='stalled_worker',
                            owner='worker:other-worker', source=None))
ledger.write_text(json.dumps(record_))
mixed, boundary = drain('mixed')
assert 'row-fresh' in mixed.stdout and 'STANDING' not in mixed.stdout and row['id'] not in mixed.stdout, mixed
assert ack(boundary).returncode == 1, 'the fresh row still needs its own action'

# One receipt binds exactly one held task: the explicit --hold, else the first held of the row's key, its legacy
# <task>-decision-<key> task and its own task. Task ids written in the evidence never bind.
KEY, ORIGIN = 'd1-expired-preservation-ledger', 'vernant-d1-intake'
LEGACY = ORIGIN + '-decision-' + KEY
KEYED = dict(subject=ORIGIN + ':' + KEY, source=dict(kind='status', task=ORIGIN, key=KEY))
ENTRY = HELD.split('## In flight\n')[1].split('\n\n## Queued')[0]
def held(*tasks, answered=()):
    entries = [ENTRY.replace('held-job', task) for task in tasks]
    done = [ANSWERED_WORDS.split('## Done\n')[1].split('\n\n## Queued')[0].replace('held-job', task) for task in answered]
    return '## In flight\n' + '\n'.join(entries) + '\n\n## Queued\n\n## Done\n' + ''.join(line + '\n' for line in done)
def bound_to(label, tasks, expected):
    home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park(label, **KEYED)
    backlog.write_text(held(*tasks))
    _, boundary = drain()
    recorded = act('escalated', 'asked the captain about ' + ' and '.join(tasks))
    assert recorded.returncode == 0 and 'standing: captain hold ' + expected + ';' in recorded.stdout, (label, recorded)
    action = stored()['handling']['actions'][row['id']]
    assert action['hold']['task'] == expected and 'holds' not in action, (label, action)
    assert ack(boundary).returncode == 0
    result, boundary = drain(label + '-later')
    assert row['id'] not in result.stdout and ack(boundary).returncode == 0, (label, result.stdout)
    return home, backlog, row, ok, drain, ack, stored
bound_to('key-named', [KEY], KEY)
bound_to('origin-task', [ORIGIN], ORIGIN)
bound_to('legacy-name', [LEGACY], LEGACY)
bound_to('order-legacy-first', [ORIGIN, LEGACY], LEGACY)
home, backlog, row, ok, drain, ack, stored = bound_to('order-key-first', [ORIGIN, LEGACY, KEY], KEY)
backlog.write_text(held(KEY, answered=[ORIGIN, LEGACY]))
result, boundary = drain('other-candidates-ended')
assert row['id'] not in result.stdout and ack(boundary).returncode == 0, 'only the bound hold ends the cover'
assert status_of(ok, row['id']) == WAITING
backlog.write_text(held(ORIGIN, LEGACY, answered=[KEY]))
result, boundary = drain('bound-answered')
assert row['id'] in result.stdout and ack(boundary).returncode == 1, 'the captain answer to the bound keyed hold re-presents the row'

home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('explicit', **KEYED)
backlog.write_text(held(KEY, ORIGIN, 'elsewhere'))
_, boundary = drain()
mentioned = act('escalated', 'asked the captain', '--hold', 'not-held')
assert mentioned.returncode == 1 and 'still held for the captain' in mentioned.stdout, mentioned
assert row['id'] not in stored()['handling']['actions'], 'a refused --hold records no receipt'
named = act('escalated', 'asked the captain', '--hold', ORIGIN)
assert named.returncode == 0 and 'standing: captain hold ' + ORIGIN + ';' in named.stdout, named
assert stored()['handling']['actions'][row['id']]['hold']['task'] == ORIGIN, 'an explicit --hold outranks the row key'
wrong_kind = act('deferred', 'still waiting', '--hold', ORIGIN, '--recheck', iso(now + 600))
assert wrong_kind.returncode == 1 and 'only valid for escalated' in wrong_kind.stdout, wrong_kind
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('evidence-only', **KEYED)
backlog.write_text(held('elsewhere'))
_, boundary = drain()
mentioned = act('escalated', 'asked the captain about held task elsewhere')
assert mentioned.returncode == 0 and 'no task held for the captain was named' in mentioned.stdout, mentioned
assert 'hold' not in stored()['handling']['actions'][row['id']], 'a task id written in the evidence must not bind a hold'
backlog.write_text(held(answered=['elsewhere']))
result, boundary = drain('unbound-later')
assert row['id'] not in result.stdout and ack(boundary).returncode == 0, 'unchanged work after an unbound escalation was gated'
assert status_of(ok, row['id']) != WAITING and NO_PROOF in status_of(ok, row['id']), 'an unbound escalation was captain waiting'

# (b) A changed row, or a bound hold that is answered, released, blocked on an unresolved task, or re-held, needs a new
# firstmate action; an unchanged pending hold keeps covering the row.
def changed_row(record):
    record['rows'][0]['evidence'] = 'blocked: the captain asked for a revised plan'
    return record
transitions = (('changed', None), ('released', RELEASED), ('answered', ANSWERED), ('answered-words', ANSWERED_WORDS),
               ('blocked', BLOCKED), ('reheld', REHELD))
for label, text in transitions:
    home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('hold-' + label)
    _, boundary = drain()
    assert 'standing: captain hold held-job' in act('escalated', 'asked the captain').stdout
    assert ack(boundary).returncode == 0
    result, boundary = drain('quiet')
    assert row['id'] not in result.stdout and ack(boundary).returncode == 0, (label, 'an unchanged pending hold covers the row')
    assert status_of(ok, row['id']) == WAITING
    if text is None:
        ledger.write_text(json.dumps(changed_row(stored())))
    else:
        backlog.write_text(text)
    result, boundary = drain('after-' + label)
    assert row['id'] in result.stdout and result.stdout.startswith('OVERDUE:'), (label, result.stdout)
    assert 'STANDING' not in result.stdout, (label, result.stdout)
    refused = ack(boundary)
    assert refused.returncode == 1 and row['id'] in refused.stdout, (label, refused)
    assert row['id'] not in ok(loops, '--digest').stdout, (label, 'a row needing an action belongs in the gate, not the list')
    renewed = act('escalated', 'asked the captain again')
    assert renewed.returncode == 0, (label, renewed)
    if text in (None, REHELD):
        # A changed row or a fresh hold lifecycle is bound again by the new escalation.
        assert 'standing: captain hold held-job' in renewed.stdout, renewed
    else:
        assert 'hold' not in stored()['handling']['actions'][row['id']]
    assert ack(boundary).returncode == 0
    if text not in (None, REHELD):
        result, boundary = drain('next-' + label)
        assert row['id'] not in result.stdout and ack(boundary).returncode == 0, (label, 'unchanged work was gated again')
        assert status_of(ok, row['id']) != WAITING and NO_PROOF in status_of(ok, row['id']), (label, 'an answered row was captain waiting')
# A hold the captain defers to a date is still held for the captain: the escalation keeps covering until the hold ends.
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('dated')
_, boundary = drain()
assert 'standing: captain hold held-job' in act('escalated', 'asked the captain').stdout
assert ack(boundary).returncode == 0
backlog.write_text(DEFERRED)
for label in ('deferred', 'next-turn'):
    result, boundary = drain(label)
    assert row['id'] not in result.stdout and ack(boundary).returncode == 0, (label, result.stdout)
assert status_of(ok, row['id']) == WAITING
backlog.write_text(RELEASED)
result, boundary = drain('released-after-dated')
assert row['id'] in result.stdout and ack(boundary).returncode == 1, 'a deferred hold that is then released needs a new action'
# An escalation recorded while the hold is already deferred to a date binds it as well.
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('dated-record')
backlog.write_text(DEFERRED)
_, boundary = drain()
recorded = act('escalated', 'asked the captain')
assert recorded.returncode == 0 and 'standing: captain hold held-job' in recorded.stdout, recorded
assert stored()['handling']['actions'][row['id']]['hold']['task'] == 'held-job'
assert ack(boundary).returncode == 0
result, boundary = drain('after-dated-record')
assert row['id'] not in result.stdout and ack(boundary).returncode == 0, result.stdout
# An unreadable backlog cannot show the bound hold still waits, so the row needs a new action.
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('unreadable')
_, boundary = drain()
assert 'standing: captain hold' in act('escalated', 'asked the captain').stdout
assert ack(boundary).returncode == 0
backlog.unlink(); backlog.symlink_to(home / 'missing-backlog')
result, boundary = drain('unreadable')
assert row['id'] in result.stdout and ack(boundary).returncode == 1, result

# Other categories cannot bind captain holds; their escalation is never captain waiting, and their unchanged row stays listed.
for category, fields in (('red_check', dict(subject=PR, next_action='diagnose: code or test', limit_seconds=0)),
                         ('stalled_worker', dict(subject='held-job', owner='worker:held-job',
                                                 source=dict(kind='task', task='held-job')))):
    home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('cat-' + category,
                                                                                         category=category, **fields)
    _, boundary = drain()
    recorded = act('escalated', 'asked the captain about held-job')
    assert recorded.returncode == 0 and 'hold' not in stored()['handling']['actions'][row['id']], recorded
    assert ack(boundary).returncode == 0
    result, boundary = drain('again')
    assert row['id'] not in result.stdout and ack(boundary).returncode == 0, (category, result.stdout)
    refused = act('escalated', 'asked the captain', '--hold', 'held-job')
    assert refused.returncode == 1 and 'only a firstmate-owned' in refused.stdout, (category, refused)
    assert status_of(ok, row['id']) != WAITING and NO_PROOF in status_of(ok, row['id']), category

# (c) A reviewed green PR has no standing receipt of any kind, however it is held.
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park(
    'review', category='review_pass_not_merged', subject=PR, next_action='merge with existing authority or escalate for approval',
    evidence='independent review PASS at live head', limit_seconds=600, source=dict(kind='pr', task='held-job'))
_, boundary = drain()
refused = act('escalated', 'asked the captain', '--hold', 'held-job')
assert refused.returncode == 1 and 'only a firstmate-owned' in refused.stdout, refused
recorded = act('escalated', 'asked the captain to approve held-job')
assert recorded.returncode == 0 and 'standing:' not in recorded.stdout, recorded
assert ack(boundary).returncode == 0
result, boundary = drain('again')
assert row['id'] in result.stdout and ack(boundary).returncode == 1, 'an escalation cannot silence a mergeable reviewed PR'
assert 'hold' not in stored()['handling']['actions'][row['id']]
# Even a forged binding to an answered hold on the stored receipt cannot make it stand.
record_ = stored()
record_['handling']['actions'][row['id']]['hold'] = dict(task='held-job', marker=iso(now - 7200))
ledger.write_text(json.dumps(record_))
backlog.write_text(ANSWERED_WORDS)
result, boundary = drain('forged')
assert row['id'] in result.stdout and ack(boundary).returncode == 1, result

# (d) The first deferral still stands to its recheck, the second is refused and captain-visible, and escalation clears it.
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('deferral')
_, boundary = drain()
recheck = iso(now + 600)
deferred = act('deferred', 'waiting on a verification run', '--recheck', recheck)
assert deferred.returncode == 0 and 'standing:' not in deferred.stdout, deferred
assert ack(boundary).returncode == 0
result, boundary = drain('during-deferral')
assert row['id'] not in result.stdout and ack(boundary).returncode == 0, 'a first deferral stands until its recheck'
clock['now'] = now + 700
result, boundary = drain('after-recheck')
assert row['id'] in result.stdout and ack(boundary).returncode == 1, 'a lapsed deferral needs a new action'
second = act('deferred', 'still waiting', '--recheck', iso(now + 1300))
assert second.returncode == 1 and 'second deferral refused' in second.stdout, second
assert stored()['handling']['actions'][row['id']]['captain_visible'] is True
assert [r for r in stored()['rows'] if r['id'] == row['id']][0]['captain_visible'] is True
assert call(loops, '--check-actions').returncode == 1
escalated = act('escalated', 'asked the captain')
assert escalated.returncode == 0 and 'standing: captain hold held-job' in escalated.stdout, escalated
assert ack(boundary).returncode == 0
result, boundary = drain('settled')
assert row['id'] not in result.stdout and ack(boundary).returncode == 0
# (e) The hold check reads only the local backlog and the row, so a quota-stale ledger neither voids it nor blocks recording it.
def go_stale(ledger):
    record_ = json.loads(ledger.read_text())
    record_.update(stale=True, stale_reason='quota low (500 of 5000); resets in an hour', complete=False)
    for each in record_['rows']:
        each['stale'] = True
    ledger.write_text(json.dumps(record_))

home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('stale-covers')
_, boundary = drain()
assert 'standing: captain hold held-job' in act('escalated', 'asked the captain').stdout
assert ack(boundary).returncode == 0
go_stale(ledger)
result, boundary = drain('stale')
assert row['id'] not in result.stdout and ack(boundary).returncode == 0, ('a pending escalation covers a stale ledger', result)
assert status_of(ok, row['id']) == WAITING
backlog.write_text(ANSWERED_WORDS)
result, boundary = drain('stale-answered')
assert row['id'] in result.stdout and result.stdout.startswith('OVERDUE:'), result
assert ack(boundary).returncode == 1, 'a hold that ended is presented again on a stale ledger'
for label, hold_args in (('explicit', ('--hold', 'held-job')), ('automatic', ())):
    home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('stale-record-' + label)
    _, boundary = drain()
    go_stale(ledger)
    recorded = act('escalated', 'asked the captain', *hold_args)
    assert recorded.returncode == 0 and 'standing: captain hold held-job' in recorded.stdout, (label, recorded)
    assert stored()['handling']['actions'][row['id']]['hold']['task'] == 'held-job', label
    assert ack(boundary).returncode == 0
    result, boundary = drain('stale-after')
    assert row['id'] not in result.stdout and ack(boundary).returncode == 0, (label, result.stdout)
    renewed = act('escalated', 'asked the captain again', *hold_args)
    assert renewed.returncode == 0 and 'standing: captain hold held-job' in renewed.stdout, (label, renewed)
    assert stored()['handling']['actions'][row['id']]['hold']['task'] == 'held-job', label

# An unreadable backlog is reported as an unverifiable hold, never as a hold that nobody named.
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('unverified')
_, boundary = drain()
backlog.unlink(); backlog.symlink_to(home / 'missing-backlog')
recorded = act('escalated', 'asked the captain')
assert recorded.returncode == 0, recorded
assert 'could not be verified' in recorded.stdout and 'no task held for the captain was named' not in recorded.stdout, recorded
assert 'hold' not in stored()['handling']['actions'][row['id']]
refused = act('escalated', 'asked the captain', '--hold', 'held-job')
assert refused.returncode == 1 and 'still held for the captain' in refused.stdout, refused
assert ack(boundary).returncode == 0, 'an unverified escalation answers the turn it followed'
result, boundary = drain('unverified-after')
assert row['id'] in result.stdout and ack(boundary).returncode == 1, 'an unverified escalation never covers the next presentation'

# (f) Only firstmate-owned rows may bind a captain hold.
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('marker')
_, boundary = drain()
assert 'standing: captain hold held-job' in act('escalated', 'asked the captain').stdout
marker = stored()['handling']['actions'][row['id']]['hold']['marker']
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park(
    'reviewer', category='open_pr', subject=PR, owner='alice', next_action='complete the requested PR review',
    evidence='', limit_seconds=600, source=dict(kind='pr', task='held-job'))
_, boundary = drain()
recorded = act('escalated', 'asked the captain')
assert recorded.returncode == 0 and 'standing:' not in recorded.stdout, recorded
assert ack(boundary).returncode == 0
result, boundary = drain('again')
assert row['id'] not in result.stdout and ack(boundary).returncode == 0, 'unchanged reviewer evidence was gated again'
assert NO_PROOF in status_of(ok, row['id']), 'a reviewer row escalation was captain waiting'
refused = act('escalated', 'asked the captain', '--hold', 'held-job')
assert refused.returncode == 1 and 'only a firstmate-owned' in refused.stdout, refused
# Even a receipt carrying a live, matching hold binding cannot make a reviewer-owned row wait on that hold.
record_ = stored()
assert 'hold' not in record_['handling']['actions'][row['id']]
record_['handling']['actions'][row['id']]['hold'] = dict(task='held-job', marker=marker)
ledger.write_text(json.dumps(record_))
result, boundary = drain('forged')
assert row['id'] in result.stdout and ack(boundary).returncode == 1, result
# (g) One presentation reads the backlog at most once, however many covered rows depend on it, and a failed read fails closed.
shutil.copy2(code / 'bin/fm-fleet-snapshot.sh', code / 'bin/real-fleet-snapshot.sh')
counting = code / 'bin/fm-fleet-snapshot.sh'
counting.write_text('#!/usr/bin/env bash\nprintf "%s\\n" "$*" >> "$FM_HOME/snapshot-runs"\n'
                    'exec "$(dirname "$0")/real-fleet-snapshot.sh" "$@"\n')
counting.chmod(0o755)
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('read-once')
covered = [row] + [dict(row, id=f'row-read-once-{n}', subject=f'held-job:ci-control-{n}',
                        source=dict(kind='status', task='held-job', key=f'ci-control-{n}')) for n in (2, 3)]
publish(covered)
runs = home / 'snapshot-runs'
snapshot_runs = lambda: len(runs.read_text().splitlines()) if runs.exists() else 0
_, boundary = drain()
for each in covered:
    recorded = call(loops, 'action', each['id'], 'escalated', '--evidence', 'asked the captain')
    assert recorded.returncode == 0 and 'standing: captain hold held-job' in recorded.stdout, recorded
assert ack(boundary).returncode == 0
runs.unlink(missing_ok=True)
healthy = ok(loops, '--present-overdue')
assert not any(each['id'] in healthy.stdout for each in covered) and snapshot_runs() == 1, (healthy, snapshot_runs())
runs.unlink()
backlog.unlink(); backlog.symlink_to(home / 'missing-backlog')
broken = ok(loops, '--present-overdue')
assert all(each['id'] in broken.stdout for each in covered) and 'STANDING' not in broken.stdout, broken
assert snapshot_runs() == 1, ('an unreadable backlog was read again for each covered row', snapshot_runs())
# With fm-fleet-snapshot timing out, an escalation of a parkable row answers only the turn it followed.
counting.write_text('#!/usr/bin/env bash\n[ ! -e "$FM_HOME/hang-snapshot" ] || exec sleep 30\n'
                    'exec "$(dirname "$0")/real-fleet-snapshot.sh" "$@"\n')
home, backlog, row, ledger, clock, publish, call, ok, drain, ack, act, stored = park('snapshot-timeout')
(home / 'config/open-loops.json').write_text(json.dumps(dict(command_timeout_seconds=1)))
_, boundary = drain()
(home / 'hang-snapshot').touch()
recorded = act('escalated', 'asked the captain')
assert recorded.returncode == 0 and 'could not be verified' in recorded.stdout, recorded
assert 'answers only the turn it followed' in recorded.stdout, recorded
assert 'hold' not in stored()['handling']['actions'][row['id']]
assert ack(boundary).returncode == 0, 'the timed-out escalation is accepted for the turn it followed'
(home / 'hang-snapshot').unlink()
result, boundary = drain('after-timeout')
assert row['id'] in result.stdout and ack(boundary).returncode == 1, 'the row needs an action at its next presentation'
print('PASS: a parked firstmate-owned row escalation covers unchanged evidence and is listed as waiting on the captain,'
      ' also on a quota-stale ledger; a changed row or an answered, released, blocked, re-held or unreadable bound hold'
      ' needs a new action while a hold deferred to a date keeps covering; evidence text, other owners, reviewed PRs and'
      ' other categories cannot bind holds, so their escalations are never captain waiting; the deferral limit remains enforced; one presentation reads the backlog once;'
      ' an unverifiable escalation answers only the turn it followed')
PY
