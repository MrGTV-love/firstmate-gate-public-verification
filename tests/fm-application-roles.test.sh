#!/usr/bin/env bash
# Invariant: a review profile never authorizes application calls. A fresh,
# complete panel can run when each exact route has capacity.
# Authority: docs/configuration.md Application model roles. Boundary: CLI
# admission of both judges before any launch, not a test of skill prose.
set -eu
cd "$(dirname "$0")/.."
python3 - <<'PY'
import json
import os
from pathlib import Path
import subprocess
import tempfile

resolver = Path('bin/fm-application-roles.py').resolve()
with tempfile.TemporaryDirectory() as tmp:
    home = Path(tmp)
    env = dict(os.environ, FM_HOME=tmp, FM_CONFIG_OVERRIDE=tmp + '/config', FM_MODEL_CATALOG_DIR=tmp,
               PATH=tmp + ':' + os.environ['PATH'])
    env.pop('TC_ACCT', None)
    def tool(name, script):
        path = home / name
        path.write_text('#!/bin/sh\n' + script + '\n')
        path.chmod(0o700)

    tool('tc', 'test "$1" = status || exit 3; cat "$FM_HOME/pool"')
    tool('quota-axi', '''if [ "$1" = --version ]; then echo "quota-axi ${TEST_VERSION:-99.0.0}"; exit; fi
echo "${1:-default}" >> "$FM_HOME/calls"
case "$1" in --json) cat "$FM_HOME/fallback";; '') cat "$FM_HOME/toon";; *) exit 2;; esac''')
    def catalog(name, *ids):
        (home / (name + '.json')).write_text(json.dumps({'models':[{'id':x} for x in ids]}))

    def check(request, error=None):
        proc = subprocess.run([str(resolver)], input=json.dumps(request), capture_output=True, text=True, env=env)
        if error:
            assert proc.returncode and not proc.stdout and error in proc.stderr, (error,proc)
            return
        assert proc.returncode == 0, proc.stderr
        receipt = json.loads(proc.stdout)
        assert receipt['roles'] == request['roles']
        return receipt

    panel = {'first':{'agent':'claude','model':'claude-sonnet-8-1[1m]','effort':'high'},
             'second':{'agent':'agy','model':'gemini-8-neon-xhigh','effort':'xhigh'}}
    profiles = [{'harness':s['agent'],'model':s['model'],'effort':s['effort']} for s in panel.values()]
    (home / 'config').mkdir()
    rules = home / 'config/crew-dispatch.json'
    rules.write_text(json.dumps({'rules':[{'when':'Isolated independent quality review','use':profiles}]}))
    check({'roles':dict(zip(panel, profiles))}, 'dispatch profile')
    check({'roles':panel}, 'application intake')
    rules.unlink()
    roles = {k:dict(v,reasoning='powerful',effortSource='explicit') for k,v in panel.items()}
    request = {'roles': roles}
    catalog('teamclaude','claude-sonnet-8-1','claude-opus-9')
    catalog('agy','gemini-8-neon-xhigh')
    pool = {'accounts':[{'type':'oauth','provider':'anthropic','status':'active','disabled':False,
                         'quota':{'unifiedStatus':'allowed','unified7d':0.4}}], 'blockedModels':[]}
    (home / 'pool').write_text(json.dumps(pool))
    toon = '''bin: quota-axi
generatedAt: now
quota[3]{provider,accountKey,scope,effectivePercentRemaining,spendPriority,runway,confidence,limitedBy,resetsAt}:
  agy,default,gemini,45,1.1,through_reset,established,weekly,later
  agy,default,claude_gpt,100,1,through_reset,established,weekly,later
  claude,default,all_models,90,1,through_reset,established,weekly,later
exhaustion[0]:
attention[0]:
'''
    quota = home / 'toon'
    quota.write_text(toon)
    receipt = check(request)
    assert (home / 'calls').read_text().splitlines() == ['default']
    facts = receipt['evidence']['roles']
    assert facts['first']['capacity']['provider'] == 'teamclaude'
    assert facts['second']['capacity']['bounds'][0]['spendPriority'] == 1.1
    check(receipt, 'saved proof')
    env['TEST_VERSION']='0.0.1'
    check(request, 'version')
    del env['TEST_VERSION']
    check({'roles':{'second':dict(roles['second'],effort='high')}},'Gemini effort')
    check({'roles':{'first':dict(roles['first'],effort='')}},'incomplete')
    check({'roles':{'first':dict(roles['first'],model='openrouter/other')}},'unsupported')
    quota.write_text(toon.replace('gemini,45','gemini,0'))
    check(request,'exhausted')
    quota.write_text('malformed')
    check(request,'fm-quota-choose.sh failed')
    quota.unlink()
    check(request,'quota-axi failed')
    quota.write_text(toon.replace('gemini,45,1.1,through_reset','gemini,45,unknown,unknown'))
    row = {'scope':'gemini','status':'known','effectivePercentRemaining':45,
           'runway':{'status':'projected_exhaustion','projectionConfidence':'established','usableRunwaySeconds':60},
           'selection':{'spendPriority':1.1}}
    provider = {'provider':'agy','accountKey':'other','quotaSemantics':{'status':'known','effectiveAvailability':[row]}}
    def fallback():
        (home / 'fallback').write_text(json.dumps({'schemaVersion':6,'providers':[provider]}))
    fallback()
    check(request,'missing Gemini quota')
    provider['accountKey']='default'
    fallback()
    check(request,'runway')
    check(dict(request,horizonSeconds=61),'runway')
    check(dict(request,horizonSeconds=60))
    assert (home / 'calls').read_text().splitlines()[-2:] == ['default','--json']
    scope = 'model:' + panel['second']['model']
    attention = f'''attention[1]{{provider,accountKey,scope,kind,detail,remedy}}:
  agy,default,{scope},headroom_unknown,unmeasurable,check'''
    quota.write_text(toon.replace('attention[0]:', attention))
    row['runway'] = {'status':'through_reset'}
    fallback()
    check(request,'previously reported scope')
    provider['quotaSemantics']['effectiveAvailability'].append({'scope':scope,'status':'unknown'})
    fallback()
    check(request,'runway')
    provider['quotaSemantics']['effectiveAvailability'][1] = dict(row,scope=scope)
    fallback()
    assert len(check(request)['evidence']['roles']['second']['capacity']['bounds']) == 2
    quota.write_text(toon)
    pool['accounts'][0]['quota']['unified7d']=1
    (home / 'pool').write_text(json.dumps(pool))
    check(request,'TeamClaude subscription quota')
    catalog('agy','gemini-8-neon-xhigh','gemini-9-neon-high')
    check(request,'superseded')
    catalog('agy','gemini-8-neon-xhigh')
    (home / 'config/model-index.json').write_text(json.dumps({'version':1,'roles':{},'retired':[panel['second']['model']]}))
    check(request,'fm-model-index.sh failed')
    print('ok - direct review profiles, fresh application intake, scoped runway, pool, catalog, retirement and replay')
PY
