#!/usr/bin/env bash
# bin/fm-ci-ledger.py against a fake gh and a fixture repository: attempt-1
# accounting, log and timing-artifact parsing (a 404 log falls back to the
# artifact of its own attempt), a rerun at the same sha, the critical path,
# the selector replay with its top path and mapping arm, the under-selection
# estimate, and that the ledger sends GitHub only reads and leaves the source
# repository unchanged.
set -eu
# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-ci-ledger)
trap fm_test_cleanup EXIT
export LEDGER_ROOT="$ROOT" LEDGER_TMP="$TMP_ROOT" PYTHONDONTWRITEBYTECODE=1
python3 - <<'PY'
import csv
import datetime as dt
import io
import json
import os
from pathlib import Path
import subprocess
import zipfile

root = Path(os.environ['LEDGER_ROOT'])
tmp = Path(os.environ['LEDGER_TMP'])
ledger = root / 'bin/fm-ci-ledger.py'
fixtures = tmp / 'gh'
fixtures.mkdir()
routes = {}
R = 'repos/o/r'


def git(repo, *args, env=None):
    return subprocess.run(['git', '-C', str(repo), *args], check=True, capture_output=True, text=True, env=env).stdout.strip()


# --- fixture repository: a fake selector and three squash-merged PRs -------
repo = tmp / 'source'
repo.mkdir()
git(repo, 'init', '-q', '-b', 'main')
git(repo, 'config', 'user.name', 'fixture')
git(repo, 'config', 'user.email', 'fixture@example.invalid')
selector = r'''#!/usr/bin/env bash
set -eu
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT"
family_for_basename() {
  case "$1" in
    alpha.test.sh|beta.test.sh) printf '%s\n' bin-family ;;
    *) printf '%s\n' standalone ;;
  esac
}
families_for_changed_path() {
  local path=$1
  case "$path" in
    docs/*)
      ;;
    tests/*.test.sh)
      printf '%s\n' "__script__:$(basename "$path")"
      ;;
    bin/alpha.sh|\
    bin/beta.sh)
      printf '%s\n' bin-family
      ;;
    bin/*)
      grep -lF "$(basename "$path")" tests/*.test.sh | sed 's|^tests/|__script__:|' || true
      ;;
    *)
      printf '%s\n' "__unmapped__:$path"
      ;;
  esac
}
add_script() {
  SCRIPTS+=("$1")
}
add_inherited_script() {
  SCRIPTS+=("$1")
}
moved_cases_script() {
  case "$1" in
    alpha.test.sh) printf '%s\n' alpha-moved.test.sh ;;
    gamma.test.sh) printf '%s\n' gamma-moved.test.sh ;;
  esac
}
add_script_with_moved_cases() {  # <path>
  local moved
  add_script "$1"
  moved=$(moved_cases_script "$(basename "$1")")
  [ -n "$moved" ] && [ -f "tests/$moved" ] || return 0
  add_inherited_script "tests/$moved"
}
select_changed() {
  local base=$1 path entry f s
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      case "$entry" in
        __script__:*) add_script_with_moved_cases "tests/${entry#__script__:}" ;;
        __unmapped__:*)
          printf 'fm-test-run: no changed-test mapping for source path: %s\n' "${entry#__unmapped__:}" >&2
          exit 2 ;;
        *) FAMILIES+=("$entry") ;;
      esac
    done < <(families_for_changed_path "$path")
  done < <(git diff --name-only "$base...HEAD"; git diff --name-only HEAD; git ls-files --others --exclude-standard)
  for f in ${FAMILIES[@]+"${FAMILIES[@]}"}; do
    for s in tests/*.test.sh; do
      [ -n "$s" ] || continue
      if [ "$(family_for_basename "$(basename "$s")")" = "$f" ]; then
        add_script_with_moved_cases "$s"
      fi
    done
  done
}
SCRIPTS=()
FAMILIES=()
[ "$1" = --changed ] && [ "$2" = --base ] && [ "$4" = --list ] || exit 64
[ -z "${FIXTURE_SELECTOR_LOG:-}" ] || printf '%s\n' "$3" >> "$FIXTURE_SELECTOR_LOG"
select_changed "$3"
printf '%s\n' ${SCRIPTS[@]+"${SCRIPTS[@]}"} | sed '/^$/d' | LC_ALL=C sort -u
'''
files = {
    'bin/fm-test-run.sh': selector,
    'bin/alpha.sh': 'echo alpha\n',
    'bin/gamma.sh': 'echo gamma\n',
    'docs/x.md': 'x\n',
    'tests/alpha.test.sh': 'bin/alpha.sh\n',
    'tests/beta.test.sh': 'bin/alpha.sh bin/beta.sh\n',
    'tests/gamma.test.sh': 'bin/gamma.sh\n',
    'tests/delta.test.sh': 'nothing here\n',
    'tests/alpha-moved.test.sh': 'moved cases\n',
    'tests/gamma-moved.test.sh': 'moved cases\n',
}
for name, text in files.items():
    (repo / name).parent.mkdir(parents=True, exist_ok=True)
    (repo / name).write_text(text)
(repo / 'bin/fm-test-run.sh').chmod(0o755)
git(repo, 'add', '-A')
git(repo, 'commit', '-q', '-m', 'base')
c0 = git(repo, 'rev-parse', 'HEAD')


def squash(message, edits):
    for name, text in edits.items():
        (repo / name).write_text(text)
    git(repo, 'add', '-A')
    git(repo, 'commit', '-q', '-m', message)
    return git(repo, 'rev-parse', 'HEAD')


c1 = squash('feat: alpha and docs (#11)', {'bin/alpha.sh': 'echo alpha 2\n', 'docs/x.md': 'y\n'})
c2 = squash('fix: gamma (#12)', {'bin/gamma.sh': 'echo gamma 2\n'})
c3 = squash('docs: vision (#13)', {'bin/alpha.sh': 'echo alpha 3\n', 'VISION.md': 'v\n'})


def repo_state():
    return (git(repo, 'for-each-ref'), git(repo, 'rev-parse', 'HEAD'),
            git(repo, 'status', '--porcelain', '--ignored'), git(repo, 'count-objects', '-v'))


source_before = repo_state()


# --- fake GitHub -----------------------------------------------------------
def route(path, body):
    name = fixtures / f'{len(routes)}.body'
    name.write_bytes(body if isinstance(body, bytes) else json.dumps(body).encode())
    routes[path] = str(name)


T0 = dt.datetime(2026, 11, 20, tzinfo=dt.timezone.utc)


def at(day, seconds=0, hour=10):
    return (T0 + dt.timedelta(days=day, hours=hour, seconds=seconds)).strftime('%Y-%m-%dT%H:%M:%SZ')


def run(rid, event, sha, attempt, status, conclusion, day, hour=10, pr=None, started_hour=None):
    return {'id': rid, 'event': event, 'head_branch': 'main' if event == 'push' else f'pr-{pr}',
            'head_sha': sha, 'run_attempt': attempt, 'status': status, 'conclusion': conclusion,
            'created_at': at(day, hour=hour), 'run_started_at': at(day, hour=started_hour or hour),
            'pull_requests': [{'number': pr}] if pr else []}


def job(jid, name, conclusion, day, created, started, completed, hour=10, failed_step=None, lost_step=None):
    steps = [{'number': 1, 'name': 'Set up job', 'conclusion': 'success'}]
    if failed_step:
        steps.append({'number': 2, 'name': failed_step, 'conclusion': 'failure'})
    if lost_step:
        steps += [{'number': 2, 'name': lost_step, 'conclusion': None}, {'number': 3, 'name': 'Upload', 'conclusion': None}]
    return {'id': jid, 'name': name, 'status': 'completed', 'conclusion': conclusion,
            'created_at': at(day, created, hour), 'started_at': at(day, started, hour),
            'completed_at': at(day, completed, hour), 'steps': steps}


def jobs(rid, attempt, items):
    route(f'{R}/actions/runs/{rid}/attempts/{attempt}/jobs', {'total_count': len(items), 'jobs': items})


def log(jid, lines):
    route(f'{R}/actions/jobs/{jid}/logs', ''.join(f'2026-11-22T10:02:00.0000000Z {line}\n' for line in lines).encode())


def timing_zip(lane_file, selection, scripts):
    body = io.BytesIO()
    with zipfile.ZipFile(body, 'w') as archive:
        archive.writestr(lane_file, json.dumps({'selection': selection, 'scripts': [
            {'path': path, 'exit': code, 'family': 'standalone', 'duration_ms': 1} for path, code in scripts]}))
    return body.getvalue()


route(f'{R}/actions/workflows/ci.yml/runs?created=>=2026-11-20', {'total_count': 8, 'workflow_runs': [
    run(105, 'pull_request', 'p105', 1, 'in_progress', None, 4, pr=14),
    run(103, 'pull_request', 'p103', 2, 'completed', 'failure', 3, pr=13, started_hour=11),
    run(104, 'pull_request', 'p104', 1, 'completed', 'cancelled', 3, hour=9, pr=13),
    run(900, 'push', c2, 1, 'completed', 'failure', 2, hour=12),
    run(102, 'pull_request', 'p102', 2, 'completed', 'success', 2, pr=12, started_hour=11),
    run(101, 'pull_request', 'p101', 1, 'completed', 'success', 1, pr=11),
    run(899, 'push', c0, 1, 'completed', 'success', 0, hour=9),
]})

# Run 101: one clean attempt; the critical job is serial 1 (plan 130, queue 60, run 1800, tail 20).
jobs(101, 1, [
    job(1011, 'Plan PR gate', 'success', 1, 60, 70, 130),
    job(1012, 'Behavior portable serial 1', 'success', 1, 130, 190, 1990),
    job(1013, 'Behavior portable serial 2', 'success', 1, 130, 140, 1000),
    job(1014, 'Behavior tests (PR changed)', 'skipped', 1, 130, 130, 130),
    job(1015, 'Behavior timing aggregate', 'success', 1, 1990, 1995, 2005),
    job(1016, 'CI gate', 'success', 1, 2005, 2008, 2010),
])

# Run 102: attempt 1 fails one script at --jobs 3; the rerun at the same sha passes.
route(f'{R}/actions/runs/102/attempts/1', {'id': 102, 'run_attempt': 1, 'status': 'completed', 'conclusion': 'failure',
                                           'run_started_at': at(2), 'head_sha': 'p102'})
jobs(102, 1, [
    job(1021, 'Plan PR gate', 'success', 2, 0, 5, 60),
    job(1022, 'Behavior portable family-parallel 3', 'failure', 2, 60, 120, 900, failed_step='Run behavior tests'),
    job(1023, 'CI gate', 'failure', 2, 900, 901, 905),
])
log(1022, ['##[group]Run set -eu', 'set -eu',
           '\x1b[36;1mbin/fm-test-run.sh --lane "$FM_FAMILY_LANE" \\\x1b[0m',
           '\x1b[36;1m  --jobs 3 --json "$RUNNER_TEMP/x.json"\x1b[0m', '##[endgroup]',
           'FM_TEST_BEGIN 2026-11-22T10:02:01Z tests/flaky.test.sh family=standalone expected_gate_skip=none',
           'FM_TEST_END 2026-11-22T10:05:00Z tests/flaky.test.sh exit=1 duration_ms=179000 gate_skip=false',
           'FM_TEST_END 2026-11-22T10:05:00Z tests/steady.test.sh exit=0 duration_ms=1000 gate_skip=false',
           '##[error]Process completed with exit code 1.'])
log(1023, ['##[group]Run set -eu', 'set -eu', '##[endgroup]', '##[error]a required job failed'])
jobs(102, 2, [
    job(1024, 'Behavior portable family-parallel 3', 'success', 2, 0, 10, 700, hour=11),
    job(1025, 'CI gate', 'success', 2, 700, 701, 705, hour=11),
])

# Run 103: every log is gone (404). Each attempt's failure comes from that
# attempt's own timing artifact; a failed job with no artifact keeps its step.
route(f'{R}/actions/runs/103/attempts/1', {'id': 103, 'run_attempt': 1, 'status': 'completed', 'conclusion': 'failure',
                                           'run_started_at': at(3), 'head_sha': 'p103'})
jobs(103, 1, [
    job(1031, 'Behavior portable serial 6', 'failure', 3, 0, 10, 600, failed_step='Run behavior tests'),
    job(1032, 'Lint 1', 'failure', 3, 0, 20, 300, failed_step='Run lint partition'),
])
jobs(103, 2, [
    job(1033, 'Behavior portable serial 6', 'failure', 3, 0, 10, 600, hour=11, failed_step='Run behavior tests'),
    job(1034, 'Lint 1', 'success', 3, 0, 20, 300, hour=11),
])
route(f'{R}/actions/runs/103/artifacts', {'total_count': 3, 'artifacts': [
    {'id': 7002, 'name': 'fm-test-timing-portable-serial-6', 'expired': False, 'created_at': at(3, 599, 11)},
    {'id': 7003, 'name': 'fm-lint-telemetry-1', 'expired': False, 'created_at': at(3, 299)},
    {'id': 7001, 'name': 'fm-test-timing-portable-serial-6', 'expired': False, 'created_at': at(3, 599)},
]})
route(f'{R}/actions/artifacts/7001/zip', timing_zip('fm-test-timing-portable-serial-6.json', 'lane=portable-serial-6of19',
                                                    [('tests/slow.test.sh', 124), ('tests/ok.test.sh', 0)]))
route(f'{R}/actions/artifacts/7002/zip', timing_zip('fm-test-timing-portable-serial-6.json', 'lane=portable-serial-6of19',
                                                    [('tests/slow.test.sh', 0), ('tests/other.test.sh', 1)]))

jobs(104, 1, [
    job(1041, 'Plan PR gate', 'success', 3, 0, 5, 30, hour=9),
    job(1042, 'Behavior portable serial 1', 'cancelled', 3, 30, 40, 100, hour=9),
])
jobs(899, 1, [job(8991, 'Behavior portable serial 2', 'success', 0, 0, 30, 500, hour=9)])
jobs(900, 1, [job(9001, 'Behavior portable serial 2', 'failure', 2, 0, 30, 700, hour=12, failed_step='Run behavior tests'),
              job(9002, 'Behavior portable serial 9', 'failure', 2, 0, 30, 3300, hour=12, lost_step='Run serial shard 9')])
route(f'{R}/actions/runs/900/artifacts', {'total_count': 0, 'artifacts': []})
log(9001, ['##[group]Run set -eu', 'bin/fm-test-run.sh --lane "$FM_SERIAL_LANE" \\', '  --json x', '##[endgroup]',
           'FM_TEST_END 2026-11-22T12:05:00Z tests/beta.test.sh exit=1 duration_ms=1 gate_skip=false',
           'FM_TEST_END 2026-11-22T12:05:00Z tests/delta.test.sh exit=2 duration_ms=1 gate_skip=false'])

route(f'{R}/pulls?state=closed&base=main&sort=updated&direction=desc', [
    {'number': 13, 'merged_at': '2026-11-23T12:00:00Z', 'updated_at': '2026-11-23T12:00:00Z', 'merge_commit_sha': c3},
    {'number': 14, 'merged_at': None, 'updated_at': '2026-11-22T13:00:00Z', 'merge_commit_sha': None},
    {'number': 12, 'merged_at': '2026-11-22T12:00:00Z', 'updated_at': '2026-11-22T12:00:00Z', 'merge_commit_sha': c2},
    {'number': 11, 'merged_at': '2026-11-21T12:00:00Z', 'updated_at': '2026-11-21T12:00:00Z', 'merge_commit_sha': c1},
])

fake_bin = tmp / 'bin'
fake_bin.mkdir()
(fake_bin / 'gh').write_text(r'''#!/usr/bin/env python3
import hashlib, json, os, sys, urllib.parse
with open(os.environ['FAKE_GH_LOG'], 'a') as calls:
    calls.write(json.dumps(sys.argv[1:]) + '\n')
args = [a for a in sys.argv[1:] if a != '--allow-escape-sequences']
if len(args) != 2 or args[0] != 'api':
    sys.exit('fake gh: only "gh api <path>" is served')
path, _, query = args[1].lstrip('/').partition('?')
items = [(k, v) for k, v in urllib.parse.parse_qsl(query) if k not in ('per_page', 'page')]
if dict(urllib.parse.parse_qsl(query)).get('page', '1') != '1':
    sys.exit('fake gh: fixtures hold one page')
key = path + ('?' + '&'.join(f'{k}={v}' for k, v in sorted(items)) if items else '')
failures = json.loads(open(os.environ['FAKE_GH_FAILURES']).read())
if key in failures:
    seen = os.environ['FAKE_GH_FAILURES'] + '.' + hashlib.sha256(key.encode()).hexdigest()
    count = int(open(seen).read()) if os.path.exists(seen) else 0
    open(seen, 'w').write(str(count + 1))
    if failures[key] < 0 or count < failures[key]:
        sys.stderr.write('gh: Get "https://blob.example/log?sig=SECRET-CANARY": Gateway Timeout (HTTP 504)\n')
        sys.exit(1)
routes = json.loads(open(os.environ['FAKE_GH_ROUTES']).read())
normal = {}
for raw, body in routes.items():
    p, _, q = raw.partition('?')
    pairs = sorted(urllib.parse.parse_qsl(q))
    normal[p + ('?' + '&'.join(f'{k}={v}' for k, v in pairs) if pairs else '')] = body
if key not in normal:
    sys.stderr.write('gh: Not Found (HTTP 404)\n')
    sys.exit(1)
sys.stdout.buffer.write(open(normal[key], 'rb').read())
''')
(fake_bin / 'gh').chmod(0o755)
(fixtures / 'routes.json').write_text(json.dumps(routes))
calls_log = tmp / 'gh-calls.jsonl'
(fixtures / 'failures.json').write_text(json.dumps({f'{R}/actions/runs/101/attempts/1/jobs': 1}))
out = tmp / 'out'
env = dict(os.environ, PATH=f'{fake_bin}:{os.environ["PATH"]}', FAKE_GH_ROUTES=str(fixtures / 'routes.json'),
           FAKE_GH_LOG=str(calls_log), FAKE_GH_FAILURES=str(fixtures / 'failures.json'))
result = subprocess.run(['python3', str(ledger), '--repo', 'o/r', '--since', '2026-11-20', '--source', str(repo),
                         '--out', str(out), '--workers', '2'], env=env, capture_output=True, text=True, cwd=tmp)
assert result.returncode == 0, f'ledger failed: {result.returncode}\n{result.stdout}\n{result.stderr}'


def table(name):
    with open(out / f'{name}.tsv', newline='') as handle:
        return list(csv.DictReader(handle, delimiter='\t'))


summary = {row['key']: row['value'] for row in table('summary')}

# Attempt-1 accounting counts each PR run once by its first attempt.
assert (summary['pr_attempt1_success'], summary['pr_attempt1_failure'], summary['pr_attempt1_cancelled'],
        summary['pr_in_progress']) == ('1', '2', '1', '1'), summary
assert summary['pr_attempt1_failure_rerun_success'] == '1', summary
runs = {row['run_id']: row for row in table('runs')}
assert sorted(runs) == ['101', '102', '103', '104', '899', '900'], sorted(runs)
assert (runs['102']['attempt1_conclusion'], runs['102']['latest_attempt'], runs['102']['latest_conclusion']) == \
    ('failure', '2', 'success'), runs['102']
print('PASS attempt-1 accounting: a rerun run counts once by its first attempt; in-progress runs are counted apart')

# Critical path: the job that finishes last splits the attempt into plan, queue, run and tail.
r101 = runs['101']
assert (r101['critical_job'], r101['plan_s'], r101['queue_s'], r101['run_s'], r101['tail_s']) == \
    ('Behavior portable serial 1', '130', '60', '1800', '20'), r101
r102 = runs['102']
assert (r102['critical_job'], r102['plan_s'], r102['queue_s'], r102['run_s'], r102['tail_s']) == \
    ('Behavior portable family-parallel 3', '60', '60', '780', '5'), r102
print('PASS critical path: plan, queue, run and tail of the last-finishing job sum to the attempt wall time')

failures = {(row['run_id'], row['attempt'], row['job'], row['name']): row for row in table('failures')}
flaky = failures[('102', '1', 'Behavior portable family-parallel 3', 'tests/flaky.test.sh')]
assert (flaky['kind'], flaky['jobs'], flaky['source'], flaky['rerun_passed']) == ('script', '3', 'log', 'yes'), flaky
assert not any(key[3] == 'tests/steady.test.sh' for key in failures), 'a passing script is not a failure'
print('PASS log parsing: FM_TEST_END exit codes and the continued --jobs value; the rerun at the same sha passed')

slow = failures[('103', '1', 'Behavior portable serial 6', 'tests/slow.test.sh')]
assert (slow['kind'], slow['jobs'], slow['source'], slow['rerun_passed']) == ('script', '1', 'artifact', 'no'), slow
other = failures[('103', '2', 'Behavior portable serial 6', 'tests/other.test.sh')]
assert other['source'] == 'artifact', other
assert ('103', '1', 'Behavior portable serial 6', 'tests/other.test.sh') not in failures, \
    'an artifact of a later attempt must not be read as attempt 1'
lint = failures[('103', '1', 'Lint 1', 'Run lint partition')]
assert (lint['kind'], lint['source'], lint['rerun_passed']) == ('job', 'steps', 'yes'), lint
assert not any(key[0] == '104' for key in failures), 'a cancelled job is not a failure'
lost = failures[('900', '1', 'Behavior portable serial 9', 'Run serial shard 9')]
assert (lost['kind'], lost['source']) == ('job', 'steps'), lost
print('PASS 404 log: each attempt reads its own timing artifact; a job with neither keeps its failed or unfinished step')

main = failures[('900', '1', 'Behavior portable serial 2', 'tests/delta.test.sh')]
assert (main['event'], main['jobs']) == ('push', '1'), main
scripts = {row['script']: row for row in table('scripts')}
assert (scripts['tests/flaky.test.sh']['failures'], scripts['tests/flaky.test.sh']['rerun_passed'],
        scripts['tests/flaky.test.sh']['jobs']) == ('1', '1', '3'), scripts['tests/flaky.test.sh']
assert scripts['tests/beta.test.sh']['main_push'] == '1', scripts['tests/beta.test.sh']
print('PASS per-script failures: main-push failures and rerun passes aggregate per script')

replay = {row['pr']: row for row in table('replay')}
assert sorted(replay) == ['11', '12', '13'], 'an unmerged PR is not replayed'
assert (replay['11']['base_sha'], replay['11']['paths'], replay['11']['selected'], replay['11']['top_path'],
        replay['11']['top_selected'], replay['11']['top_arm']) == (c0, '2', '3', 'bin/alpha.sh', '3', 'bin/alpha.sh'), \
    replay['11']
assert (replay['12']['selected'], replay['12']['top_path'], replay['12']['top_selected'], replay['12']['top_arm']) == \
    ('2', 'bin/gamma.sh', '2', 'bin/*'), replay['12']
assert replay['13']['selected'] == '' and 'VISION.md' in replay['13']['status'], replay['13']
assert replay['13']['top_path'] == '', 'a refused selection names no top path'
assert summary['replay_selected_median'] == '2.5', summary
print('PASS replay: each PR selector runs at its merge base; its trace names the top path, with moved cases, and case arm; a refusal is kept')

under = {row['script']: row for row in table('under-selection')}
assert (under['tests/beta.test.sh']['candidates'], under['tests/beta.test.sh']['selected_by'],
        under['tests/beta.test.sh']['verdict']) == ('11,12', '11', 'selected'), under['tests/beta.test.sh']
assert (under['tests/delta.test.sh']['selected_by'], under['tests/delta.test.sh']['verdict']) == \
    ('', 'not-selected'), under['tests/delta.test.sh']
print('PASS under-selection: a main-push failure is checked against every PR merged since the last tested main run')

calls = [json.loads(line) for line in calls_log.read_text().splitlines()]
assert calls and all(call[0] == 'api' and set(call[1:-1]) <= {'--allow-escape-sequences'} for call in calls), calls
assert not any(call[-1].startswith(f'{R}/actions/runs/105/') for call in calls), 'an in-progress run is not read'
assert repo_state() == source_before, 'the source repository must be unchanged'
print(f'PASS read-only: {len(calls)} gh calls, all plain "gh api" reads; the source repository is unchanged')

assert sum(call[-1].startswith(f'{R}/actions/runs/101/attempts/1/jobs') for call in calls) == 2, \
    'a transient failure is retried'

selector_log = tmp / 'selector.log'
cached_env = dict(env, FIXTURE_SELECTOR_LOG=str(selector_log))
for n in (1, 2):
    subprocess.run(['python3', str(ledger), '--repo', 'o/r', '--since', '2026-11-20', '--source', str(repo),
                    '--cache', str(tmp / 'cache'), '--out', str(tmp / f'cached{n}')], env=cached_env, check=True,
                   capture_output=True)
    if n == 1:
        replays_run, calls_cold = len(selector_log.read_text().splitlines()), len(calls_log.read_text().splitlines())
assert replays_run == 3 and len(selector_log.read_text().splitlines()) == 3, 'a cached replay runs no selector'
assert len(calls_log.read_text().splitlines()) - calls_cold < calls_cold - len(calls), 'cached reads are not refetched'
for name in ('replay', 'failures', 'runs', 'under-selection'):
    assert (tmp / f'cached2/{name}.tsv').read_text() == (out / f'{name}.tsv').read_text(), name
print('PASS cache: a second run reuses each merge commit replay and immutable reads, with identical tables')
(fixtures / 'failures.json').write_text(json.dumps({f'{R}/actions/workflows/ci.yml/runs?created=>=2026-11-20': -1}))
broken = subprocess.run(['python3', str(ledger), '--repo', 'o/r', '--since', '2026-11-20', '--skip-replay',
                         '--source', str(repo), '--out', str(tmp / 'broken')], env=env, capture_output=True, text=True)
assert broken.returncode == 1 and 'Gateway Timeout' in broken.stderr, broken
assert 'SECRET-CANARY' not in broken.stderr + broken.stdout, 'a signed URL in a gh error must be redacted'
print('PASS transient errors: one 504 is retried; a persistent one fails the run without echoing the signed URL')
PY
