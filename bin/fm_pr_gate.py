#!/usr/bin/env python3
"""Read PR Gate evidence from GitHub, independently of destination protection.

Both review and merge run this installed file, not the candidate's copy.
Only the merge command supplies --policy-dir and requests final authorization.
"""
from __future__ import annotations

import argparse
import hashlib
import io
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import zipfile

REPO = 'MrGTV-love/firstmate'
REPO_ID = 1380859068
WORKFLOW = '.github/workflows/pr-gate.yml'
SHA = re.compile('[0-9a-f]{40}')


def require(condition, reason):
    if not condition:
        raise ValueError(reason)


def positive(value):
    return type(value) is int and value > 0


def gh(*args, allow_404=False, env=None):
    proc = subprocess.run(['gh', 'api', '--hostname', 'github.com', *args], capture_output=True, env=env)
    if allow_404 and proc.returncode and b'HTTP 404' in proc.stderr:
        return None
    require(proc.returncode == 0, f'GitHub could not read {args[0]}; check access and retry')
    return proc.stdout


def endpoint(path):
    if path.startswith('/'):
        return path[1:]
    return f'repos/{REPO}' + (f'/{path}' if path else '')


def api(path, *, paginate=False, allow_404=False, env=None):
    raw = gh(endpoint(path), *(['--paginate', '--slurp'] if paginate else []), allow_404=allow_404, env=env)
    if raw is None:
        return None
    data = json.loads(raw)
    if not paginate:
        return data
    require(isinstance(data, list) and data and all(isinstance(page, list) for page in data),
            f'incomplete GitHub pages for {path}')
    return [item for page in data for item in page]


def policy_inspector(config_dir):
    """Use the owner's separate gh profile only for GETs of protection facts."""
    profile = config_dir / 'fm-pr-policy-gh'
    info = profile.lstat()
    require(profile.is_dir() and not profile.is_symlink() and info.st_uid == os.getuid()
            and not info.st_mode & 0o077, f'{profile} must be a private directory owned by the operator')
    # gh's environment credentials take precedence over its selected profile.
    # Never switch the parent process or pass this environment to a submission.
    env = {k: v for k, v in os.environ.items() if k not in {
        'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN',
    }}
    env.update(GH_CONFIG_DIR=str(profile.resolve()), GH_PROMPT_DISABLED='1')

    def inspect(path, *, paginate=False, allow_404=False):
        require(path in ('', '/user', 'rulesets?targets=branch&per_page=100')
                or re.fullmatch(r'rulesets/[1-9][0-9]*|branches/(?:main|integration%2F[^/?#]+)(?:/protection)?', path),
                'not a repository protection endpoint')
        return api(path, paginate=paginate, allow_404=allow_404, env=env)

    return inspect


def collection(path, key):
    pages = json.loads(gh(endpoint(path), '--paginate', '--slurp'))
    require(isinstance(pages, list) and pages and all(isinstance(p[key], list) for p in pages),
            f'invalid {key} response')
    rows = [row for page in pages for row in page[key]]
    require(all(type(p['total_count']) is int and p['total_count'] == len(rows) for p in pages)
            and all(positive(r['id']) for r in rows) and len({r['id'] for r in rows}) == len(rows),
            f'incomplete or changing {key}; retry')
    return rows


def target_change(number, target):
    # Unlike updated_at, this clock does not advance on title edits or comments.
    query = '''query($pr:Int!){repository(owner:"MrGTV-love",name:"firstmate"){
        pullRequest(number:$pr){timelineItems(last:1,itemTypes:[BASE_REF_CHANGED_EVENT]){
        nodes{... on BaseRefChangedEvent{id createdAt previousRefName currentRefName}}}}}}'''
    data = json.loads(gh('graphql', '-f', f'query={query}', '-F', f'pr={number}'))
    require(not data.get('errors'), 'could not determine retarget history')
    events = data['data']['repository']['pullRequest']['timelineItems']['nodes']
    require(isinstance(events, list) and len(events) <= 1, 'invalid retarget history')
    if not events:
        return None
    event = events[0]
    require(event['currentRefName'] == target and event['previousRefName'] and event['id']
            and event['createdAt'], 'target changed during verification; retry')
    return event


def candidate(number, head, target):
    pr = api(f'pulls/{number}')
    require(positive(pr['number']) and pr['number'] == number and pr['base']['repo']['id'] == REPO_ID
            and pr['base']['ref'] == target and pr['head']['sha'] == head,
            'PR head or destination changed; refresh the candidate')
    require(pr['state'] == 'open' and pr['draft'] is False and pr['mergeable'] is True,
            'PR must be open, non-draft and conflict-free')
    return pr


def latest_run(number, head, target, change):
    runs = collection(f'actions/workflows/pr-gate.yml/runs?event=pull_request&head_sha={head}&per_page=100',
                      'workflow_runs')
    applicable = []
    for run in runs:
        require(run['event'] == 'pull_request' and run['path'] == WORKFLOW
                and run['head_sha'] == head and run['repository']['id'] == REPO_ID,
                'unexpected workflow, repository or head')
        if change and run['created_at'] < change['createdAt']:
            continue
        links = run['pull_requests']
        require(isinstance(links, list) and links, 'run lacks a GitHub PR association')
        if any(link['number'] == number and link['base']['repo']['id'] == REPO_ID
               and link['base']['ref'] == target and link['head']['sha'] == head for link in links):
            applicable.append(run)
    require(applicable, 'no run for the current PR head and target; run PR Gate on this candidate')
    run = max(applicable, key=lambda row: (row['created_at'], row['id']))
    require(positive(run['run_attempt']) and run['status'] == 'completed' and run['conclusion'] == 'success',
            f"latest run {run['id']} attempt {run['run_attempt']} is not successful")
    return run


def terminal(run, head):
    rid, attempt = run['id'], run['run_attempt']
    jobs = collection(f'actions/runs/{rid}/attempts/{attempt}/jobs?per_page=100', 'jobs')
    matches = [j for j in jobs if j['name'] == 'PR Gate']
    require(len(matches) == 1, 'expected one PR Gate terminal job')
    job = matches[0]
    check = api(f"check-runs/{job['id']}")
    require(positive(job['run_id']) and positive(job['run_attempt']) and positive(run['check_suite_id'])
            and job['run_id'] == rid and job['run_attempt'] == attempt and check['id'] == job['id']
            and check['check_suite']['id'] == run['check_suite_id'] and check['app']['id'] == 15368
            and check['name'] == 'PR Gate' and all(item['head_sha'] == head and item['status'] == 'completed'
            and item['conclusion'] == 'success' for item in (job, check)),
            'terminal job must have succeeded in this GitHub Actions run and attempt')


def verdict_for(run, head):
    rid, attempt = run['id'], run['run_attempt']
    name = f'fm-gate-verdict-final-a{attempt}'
    artifacts = collection(f'actions/runs/{rid}/artifacts?name={name}&per_page=100', 'artifacts')
    require(len(artifacts) == 1, f'expected one {name} artifact')
    artifact = artifacts[0]
    source = artifact['workflow_run']
    require(artifact['name'] == name and artifact['expired'] is False and source['id'] == rid
            and source['repository_id'] == REPO_ID and source['head_sha'] == head,
            f'unavailable or unbound {name} artifact')
    data = gh(endpoint(f"actions/artifacts/{artifact['id']}/zip"))
    require(artifact['digest'] == 'sha256:' + hashlib.sha256(data).hexdigest(), 'artifact digest mismatch')
    with zipfile.ZipFile(io.BytesIO(data)) as archive:
        require(archive.namelist() == ['verdict-final.json'], 'unexpected final artifact contents')
        return json.loads(archive.read('verdict-final.json'))


def verify_gate(number, head, target, change):
    run = latest_run(number, head, target, change)
    terminal(run, head)
    receipt = verdict_for(run, head)
    # GitHub timestamps have second precision. An earlier run for the same
    # target must not win a tie with an away-and-back retarget.
    if change and run['created_at'] == change['createdAt']:
        require(receipt.get('previous_base_ref') == change['previousRefName'],
                'run cannot be distinguished from a pre-retarget result; require fresh PR Gate evidence')
    require(receipt['schema'] == 'fm-ci-verdict.v1' and receipt['lane'] == 'pr-gate'
            and receipt['class'] == 'PASS' and type(receipt['exit_code']) is int and receipt['exit_code'] == 0
            and receipt['merge_eligible'] is True and receipt['event_name'] == 'pull_request'
            and receipt['base_ref'] == target and receipt['repository_id'] == REPO_ID
            and positive(receipt['pr_number']) and receipt['pr_number'] == number
            and positive(receipt['run_id']) and receipt['run_id'] == run['id'] and positive(receipt['run_attempt'])
            and receipt['run_attempt'] == run['run_attempt'], 'invalid or stale final verdict')
    identity = receipt['git']
    base, commit = identity['base_sha'], identity['head_commit']
    require(identity['pr_head_sha'] == head and SHA.fullmatch(base) and SHA.fullmatch(commit)
            and SHA.fullmatch(identity['tested_tree']), 'invalid tested Git identity')
    tested = api(f'git/commits/{commit}')
    require(tested['sha'] == commit and tested['tree']['sha'] == identity['tested_tree']
            and [p['sha'] for p in tested['parents']] == [base, head]
            and any(link['number'] == number and link['base']['sha'] == base
                    and link['base']['ref'] == target and link['base']['repo']['id'] == REPO_ID
                    and link['head']['sha'] == head for link in run['pull_requests']),
            'tested tree or merge parents do not match the event base and head')
    return run


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('number', type=int)
    parser.add_argument('head')
    parser.add_argument('target')
    parser.add_argument('--policy-dir', type=Path)
    args = parser.parse_args()
    number, head, target = args.number, args.head, args.target
    label = f'{REPO}#{number} {head} -> {target}'
    try:
        require(SHA.fullmatch(head) and target, 'missing candidate identity')
        pr = candidate(number, head, target)
        change = target_change(number, target)
        run = verify_gate(number, head, target, change)
        label += f" run {run['id']} attempt {run['run_attempt']}"
        if args.policy_dir:
            from fm_pr_policy import verify_policy
            if change:
                from fm_pr_stack import verify_retarget
                verify_retarget(api, pr, change['previousRefName'])
            verify_policy(api, pr, change['createdAt'] if change else '', args.policy_dir,
                          inspector=policy_inspector(args.policy_dir))
            require(target_change(number, target) == change, 'retargeted during verification; retry')
            current = latest_run(number, head, target, change)
            require((current['id'], current['run_attempt']) == (run['id'], run['run_attempt']),
                    'latest attempt changed; retry')
            live = candidate(number, head, target)
            require(live['base']['sha'] == pr['base']['sha'], 'base moved during submission; retry with current policy')
    except (ValueError, KeyError, IndexError, TypeError, AttributeError, OSError, zipfile.BadZipFile) as exc:
        print(f'error: PR Gate {label}: {exc}; refresh missing evidence before merging', file=sys.stderr)
        return 1
    print(f'PR Gate verified: {label}')
    return 0


if __name__ == '__main__':
    sys.exit(main())
