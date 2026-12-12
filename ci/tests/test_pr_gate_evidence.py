"""Project evidence at the installed CLI, with disposable GitHub responses."""
from __future__ import annotations

import contextlib
import hashlib
import io
import json
import os
from pathlib import Path
import sys
import tempfile
import unittest
from unittest.mock import patch
import zipfile

sys.path.insert(0, str(Path(__file__).resolve().parents[2] / 'bin'))
import fm_pr_gate as gate


class Candidate:
    def __init__(self, head='a' * 40, base='b' * 40, target='main', number=9):
        repo = {'id': 1380859068}
        self.pr = {'number': number, 'base': {'ref': target, 'sha': base, 'repo': repo},
                   'head': {'sha': head}, 'state': 'open', 'draft': False, 'mergeable': True}
        self.events = []
        self.run = {'id': 42, 'event': 'pull_request', 'path': '.github/workflows/pr-gate.yml',
                    'repository': repo, 'head_sha': head, 'created_at': '2026-12-12T01:00:00Z',
                    'check_suite_id': 37, 'run_attempt': 2, 'status': 'completed', 'conclusion': 'success',
                    'pull_requests': [{'number': number, 'head': {'sha': head}, 'base': dict(self.pr['base'])}]}
        self.runs = [self.run]
        self.job = {'id': 27, 'name': 'PR Gate', 'run_id': 42, 'run_attempt': 2, 'head_sha': head,
                    'status': 'completed', 'conclusion': 'success'}
        self.check = dict(self.job, check_suite={'id': 37}, app={'id': 15368})
        self.artifact = {'id': 12, 'name': 'fm-gate-verdict-final-a2', 'expired': False,
                         'workflow_run': {'id': 42, 'repository_id': repo['id'], 'head_sha': head}}
        self.receipt = {'schema': 'fm-ci-verdict.v1', 'lane': 'pr-gate', 'class': 'PASS', 'exit_code': 0,
                        'merge_eligible': True, 'event_name': 'pull_request', 'pr_number': number,
                        'base_ref': target, 'repository_id': repo['id'], 'run_id': 42, 'run_attempt': 2,
                        'git': {'base_sha': base, 'pr_head_sha': head, 'head_commit': 'c' * 40,
                                'tested_tree': 'd' * 40}}
        self.commit = {'sha': 'c' * 40, 'tree': {'sha': 'd' * 40}, 'parents': [{'sha': base}, {'sha': head}]}
        self.args = ['fm_pr_gate.py', str(number), head, target]
        self.workflow = f'actions/workflows/pr-gate.yml/runs?event=pull_request&head_sha={head}&per_page=100'

    def retarget(self, when):
        self.events.append({'id': 'retarget', 'createdAt': when, 'previousRefName': 'repair/parent',
                            'currentRefName': 'main'})

    def responses(self):
        buf = io.BytesIO()
        with zipfile.ZipFile(buf, 'w') as archive:
            archive.writestr('verdict-final.json', json.dumps(self.receipt))
        self.download = buf.getvalue()
        digest = 'sha256:' + hashlib.sha256(self.download).hexdigest()
        def page(key, rows):
            return [{'total_count': len(rows), key: rows}]
        return {
            'graphql': {'data': {'repository': {'pullRequest': {'timelineItems': {'nodes': self.events}}}}},
            gate.endpoint('pulls/' + self.args[1]): self.pr,
            gate.endpoint(self.workflow): page('workflow_runs', self.runs),
            gate.endpoint('actions/runs/42/attempts/2/jobs?per_page=100'): page('jobs', [self.job]),
            gate.endpoint('check-runs/27'): self.check,
            gate.endpoint('actions/runs/42/artifacts?name=fm-gate-verdict-final-a2&per_page=100'):
                page('artifacts', [{'digest': digest, **self.artifact}]),
            gate.endpoint('git/commits/' + 'c' * 40): self.commit,
        }

    def with_policy(self, home):
        from test_pr_gate_policy import build_positive_fixture, approved_review, ordinary_file
        fixture = build_positive_fixture(home, base=self.args[3], files=[ordinary_file('ci/pr-gate.py')])
        fixture.head = self.args[2]
        fixture.base_sha = self.pr['base']['sha']
        fixture.set_reviews([approved_review(head=fixture.head)])
        self.pr.update(fixture.pr, number=int(self.args[1]))
        self.args.extend(['--policy-dir', str(fixture.config_dir)])
        (fixture.config_dir / 'fm-pr-policy-gh').mkdir(mode=0o700, exist_ok=True)
        return {prefix + gate.endpoint(k.replace('pulls/9/', 'pulls/' + self.args[1] + '/')): v
                for prefix, reader in [('', fixture.api), ('inspect:', fixture.inspector)]
                for k, v in reader.responses.items()}


class GateEvidence(unittest.TestCase):
    def evaluate(self, case, accepted, extra=None, on_read=None):
        responses = case.responses()
        responses.update(extra or {})
        calls = []
        def read(path, *args, allow_404=False, env=None):
            if env is not None:
                self.assertEqual(env['GH_CONFIG_DIR'], str((Path(case.args[-1]) / 'fm-pr-policy-gh').resolve()))
                self.assertFalse({'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN'} & env.keys())
                self.assertNotIn('/pulls/', path)
                self.assertNotIn('/contents/', path)
                self.assertNotIn('/collaborators/', path)
                path = 'inspect:' + path
            calls.append(path)
            if on_read:
                on_read(path, responses, calls.count(path))
            if path == gate.endpoint('actions/artifacts/12/zip'):
                return case.download
            if allow_404 and responses.get(path) is None:
                return None
            self.assertIn(path, responses)
            return json.dumps(responses[path]).encode()
        output = io.StringIO()
        with patch.object(gate, 'gh', side_effect=read), patch.object(sys, 'argv', case.args), \
                contextlib.redirect_stdout(output), contextlib.redirect_stderr(output):
            self.assertEqual(gate.main(), 0 if accepted else 1, output.getvalue())
        return calls

    def test_review_evidence_is_independent_of_destination_and_main_tip(self):
        self.evaluate(Candidate(target='repair/parent'), True)
        case = Candidate()
        case.pr['base']['sha'] = 'e' * 40
        self.evaluate(case, True)
        case.retarget('2026-12-12T00:59:59Z')
        self.evaluate(case, True)
        case.events[0]['createdAt'] = case.run['created_at']
        self.evaluate(case, False)
        case.receipt['previous_base_ref'] = 'repair/parent'
        self.evaluate(case, True)
        case.events[0]['createdAt'] = '2026-12-12T01:00:01Z'
        self.evaluate(case, False)
        self.evaluate(Candidate(target='integration/component/child'), True)

    def test_mandatory_evidence(self):
        for part, key, value in [
            ('pr', 'mergeable', False), ('pr', 'mergeable', None), ('pr', 'draft', True),
            ('run', 'event', 'workflow_dispatch'), ('run', 'path', 'other.yml'), ('run', 'pull_requests', []),
            ('run', 'head_sha', 'e' * 40), ('run', 'run_attempt', False), ('check', 'app', {'id': 99}),
            ('check', 'check_suite', {'id': 12}), ('job', 'run_attempt', 1), ('job', 'name', 'Socket'),
            ('artifact', 'expired', True), ('artifact', 'name', 'fm-gate-verdict-final-a1'),
            ('artifact', 'digest', 'sha256:bad'), ('receipt', 'merge_eligible', False), ('receipt', 'exit_code', False),
            ('receipt', 'run_attempt', 1), ('receipt', 'pr_number', 8), ('receipt', 'repository_id', 1),
            ('receipt', 'base_ref', 'fm/old'), ('receipt', 'event_name', 'merge_group'), ('receipt', 'class', 'CI_OUTAGE'),
            ('commit', 'parents', [{'sha': 'e' * 40}, {'sha': 'a' * 40}]), ('commit', 'tree', {'sha': '0' * 40}),
        ]:
            with self.subTest(part=part, key=key, value=value):
                case = Candidate()
                getattr(case, part)[key] = value
                self.evaluate(case, False)
        for result in ('skipped', 'neutral', 'cancelled', 'failure', None):
            case = Candidate()
            case.check['conclusion'] = result
            self.evaluate(case, False)
            case = Candidate()
            case.runs.insert(0, dict(case.run, id=43, conclusion=result))
            self.evaluate(case, False)
        case = Candidate()
        case.runs.clear()
        self.evaluate(case, False)

    def test_ruleset_public_summary_and_private_detail(self):
        # GitHub's list endpoint returns IDs, not the rules or bypass lists.
        # The two callers see the same detail except for the redacted list.
        with tempfile.TemporaryDirectory() as temp:
            case = Candidate()
            policy = case.with_policy(Path(temp))
            for prefix in ('', 'inspect:'):
                inventory = prefix + gate.endpoint('rulesets?targets=branch&per_page=100')
                summaries = []
                for page in policy[inventory]:
                    for rule in page:
                        detail = dict(rule)
                        if not prefix:
                            del detail['bypass_actors']
                        policy[prefix + gate.endpoint(f"rulesets/{rule['id']}")] = detail
                        summaries.append({k: rule[k] for k in ('id', 'target', 'name', 'enforcement')})
                policy[inventory] = [summaries]
            calls = self.evaluate(case, True, policy)
            path = gate.endpoint('rulesets/101')
            self.assertIn(path, calls)
            self.assertIn('inspect:' + path, calls)
            del policy['inspect:' + path]['bypass_actors']
            self.evaluate(case, False, policy)

    def test_inspection_cannot_replace_the_merge_identity(self):
        with tempfile.TemporaryDirectory() as temp, patch.dict(os.environ, {'GH_TOKEN': 'fixture'}):
            case = Candidate()
            policy = case.with_policy(Path(temp))
            calls = self.evaluate(case, True, policy)
            self.assertIn('inspect:user', calls)
            self.assertIn('user', calls)
            self.assertIn(gate.endpoint('pulls/9/reviews?per_page=100'), calls)
            self.assertIn('inspect:' + gate.endpoint('branches/main/protection'), calls)
            self.assertNotIn(gate.endpoint('branches/main/protection'), calls)
            self.assertEqual(os.environ['GH_TOKEN'], 'fixture')
            owner = policy['inspect:user']
            policy['inspect:user'] = policy['user']
            self.evaluate(case, False, policy)
            policy['inspect:user'] = owner
            profile = Path(case.args[-1]) / 'fm-pr-policy-gh'
            profile.chmod(0o770)
            self.evaluate(case, False, policy)
            profile.rename(profile.with_suffix('.disabled'))
            self.evaluate(case, False, policy)

    def test_policy_and_final_reread(self):
        with tempfile.TemporaryDirectory() as temp:
            for target in ('main', 'integration/direct', 'integration/nested/child'):
                case = Candidate(target=target)
                policy = case.with_policy(Path(temp))
                self.evaluate(case, True, policy)
                for missing in ('non_fast_forward', 'deletion'):
                    def remove_rule(path, responses, count):
                        if 'rulesets?' in path:
                            for page in responses[path]:
                                for ruleset in page:
                                    ruleset['rules'] = [r for r in ruleset['rules'] if r['type'] != missing]
                    self.evaluate(case, False, case.with_policy(Path(temp)), remove_rule)
            for field in ('target', 'attempt', 'head', 'conflict', 'retarget'):
                case = Candidate()
                def race(path, responses, count):
                    if count != 2:
                        return
                    if path == gate.endpoint('pulls/9'):
                        if field == 'target':
                            case.pr['base']['ref'] = 'fm/other'
                        if field == 'head':
                            case.pr['head']['sha'] = 'e' * 40
                        if field == 'conflict':
                            case.pr['mergeable'] = False
                    if field == 'retarget' and path == 'graphql':
                        case.retarget('2026-12-12T02:00:00Z')
                    if field == 'attempt' and path == gate.endpoint(case.workflow):
                        case.runs[0] = dict(case.run, run_attempt=3)
                with self.subTest(field=field):
                    self.evaluate(case, False, case.with_policy(Path(temp)), race)


if __name__ == '__main__':
    # The merge-shell test serves this same candidate from its disposable gh.
    root = Path(sys.argv[1])
    candidate = Candidate((root / 'github-head').read_text().strip(), (root / 'github-base').read_text().strip(), number=303)
    policy = candidate.with_policy(root / 'wt')
    (root / 'api.json').write_text(json.dumps({**candidate.responses(), **policy}))
    (root / 'verdict.zip').write_bytes(candidate.download)
