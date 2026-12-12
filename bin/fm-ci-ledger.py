#!/usr/bin/env python3
"""fm-ci-ledger.py - read-only CI ledger: selector replay, per-script failures, critical path.

Usage:
  fm-ci-ledger.py --repo OWNER/NAME --since DATE [--until DATE]
                  [--prs N] [--branch main] [--workflow ci.yml] [--source DIR]
                  [--out DIR] [--workers N] [--cache DIR] [--skip-replay]

GitHub is read through plain `gh api <path>` GETs and the source repository
(default: the checkout holding this script) through git reads. Nothing is
rerun, and nothing is written to GitHub or to the source repository. Merge
commits must already be present locally; a missing one is reported, never
fetched. The replay checks merge commits out in a scratch repository that
borrows the source objects through alternates and is removed on exit.
A failed request other than 404 or 410 is retried twice, and error text has
its URLs redacted, since log downloads redirect to signed links.
--cache DIR keeps what cannot change between runs: completed attempts, their
jobs, logs and artifacts, and each merge commit's replay. DATE is YYYY-MM-DD or
a UTC YYYY-MM-DDTHH:MM:SSZ. The CI reads overlap the replay, which dominates
the run time: one selector run per PR, CPU-bound, --workers at once.

Sections, one TSV each in --out (a new temporary directory by default):
  replay.tsv          the last --prs PRs merged into --branch: each merge
                      commit's own bin/fm-test-run.sh --changed --base <first
                      parent> --list, the selected count (blank when the
                      selector refused, its last stderr line in status), and the
                      changed path whose own mapping selects the most scripts,
                      with the families_for_changed_path case arm it matched.
  runs.tsv            each pull_request or push-to---branch run of --workflow
                      created in the window whose first attempt completed:
                      attempt-1 and latest conclusions and the attempt-1
                      critical path in seconds.
  failures.tsv        each failed script (kind=script), or failed job with no
                      script failure (kind=job, named by its failed step), in
                      every attempt of those runs: the --jobs value, the source
                      (log, artifact or steps) and whether the same job passed
                      in a later attempt or a later run at the same sha.
  scripts.tsv         script failures per script: total, attempt-1 PR, rerun
                      attempt, push, rerun-passed, and the --jobs values seen.
  under-selection.tsv each failed script in a failed first attempt of a push
                      run: the PRs merged since the previous completed push run,
                      those whose replayed selection held the script, whether
                      the job passed on a rerun at the same sha, and a verdict: selected, not-selected, carried (the previous
                      push run failed it too) or unknown (a candidate was not
                      replayed).
  summary.tsv         key/value totals and medians; also printed to stdout.

Definitions:
  Critical path: from the job that completes last, step back to the job that
  completed latest by the current job's creation, until none did. The link
  with the longest creation-to-completion span is the critical job: plan is
  its creation minus the attempt start, queue its start minus its creation,
  run its completion minus its start, and tail the attempt's last completion
  minus its completion, so the four sum to the attempt's wall time. Medians
  cover attempt-1 pull_request runs that concluded success or failure.
  Script failures: FM_TEST_END lines with a non-zero exit in the failed job's
  log. When the log is gone (HTTP 404 or 410), the job's timing artifact
  fm-test-timing-<lane> is read instead, taken from the attempt whose window
  holds its upload time; failing both, the jobs API names the failed step.
  Top path: each selector runs once, under xtrace. Its main-shell trace of
  select_changed gives the entries each changed path mapped to and the scripts
  each family expanded to, and its moved-case statements the script each
  added script pulls in; a path's count is the union of its entries'
  scripts and those they pull in. A selector without those statements, or one that refused, leaves
  the top-path columns blank.
  --jobs: the fm-test-run.sh invocation's --jobs in the log, or the timing
  artifact selection's jobs= field; 1 when absent, as fm-test-run.sh defaults.
"""
import argparse
import collections
import concurrent.futures as cf
import csv
import dataclasses
import datetime as dt
import fnmatch
import hashlib
import io
import json
import math
import os
from pathlib import Path
import queue
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import tempfile
import threading
import time
import urllib.parse
import zipfile

PER_PAGE = 100
SELECTOR = "bin/fm-test-run.sh"
HTTP_WORKERS = 16
REPLAY_VERSION = 2
TRACE_PS4 = "+\x1f${BASH_SOURCE##*/}\x1f${LINENO}\x1f "
GONE = re.compile(r"HTTP (404|410)")
URL = re.compile(r"https?://\S+")
ATTEMPTS = 3
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")
STAMP = re.compile(r"^\d{4}-\d\d-\d\dT[\d:.]+Z ?")
TEST_END = re.compile(r"^FM_TEST_END \S+ (\S+) exit=(\d+)")
JOBS_FLAG = re.compile(r"--jobs[= ](\d+)")
SELECTION_JOBS = re.compile(r"(?:^|;)jobs=(\d+)")
SUBJECT_PR = re.compile(r"\(#(\d+)\)$")
ARM = re.compile(r"^ {4}[^ #]")
TIMING_PREFIX = "fm-test-timing-"
FAILED = ("failure", "timed_out")


class LedgerError(RuntimeError):
    pass


def ts(value):
    return dt.datetime.fromisoformat(value.replace("Z", "+00:00")) if value else None


def clean(value):
    return re.sub(r"[\t\r\n]+", " ", str(value))


class Gh:
    def __init__(self, repo, cache):
        self.repo = repo
        self.cache = Path(cache) if cache else None
        if self.cache:
            self.cache.mkdir(parents=True, exist_ok=True)

    def get(self, path, *, log=False, immutable=False):
        """Bytes of GET repos/<repo>/<path>, or None when GitHub answers 404 or 410."""
        full = f"repos/{self.repo}/{path}"
        cached = self.cache / hashlib.sha256(full.encode()).hexdigest() if self.cache and immutable else None
        if cached and cached.exists():
            return cached.read_bytes()
        argv = ["gh", "api", *(["--allow-escape-sequences"] if log else []), full]
        for attempt in range(1, ATTEMPTS + 1):
            proc = subprocess.run(argv, capture_output=True, check=False)
            err = URL.sub("<url>", proc.stderr.decode(errors="replace").strip())
            if proc.returncode == 0 or GONE.search(err):
                break
            if attempt == ATTEMPTS:
                raise LedgerError(f"gh api {full}: {err.splitlines()[-1] if err else proc.returncode}")
            time.sleep(attempt)
        if proc.returncode != 0:
            return None
        if cached:
            part = cached.with_suffix(".part")
            part.write_bytes(proc.stdout)
            part.replace(cached)
        return proc.stdout

    def json(self, path, **kw):
        body = self.get(path, **kw)
        return None if body is None else json.loads(body)

    def pages(self, path, key, params, *, immutable=False, until=None):
        page = 1
        while True:
            query = urllib.parse.urlencode({**params, "per_page": PER_PAGE, "page": page})
            body = self.json(f"{path}?{query}", immutable=immutable)
            if body is None:
                raise LedgerError(f"gh api repos/{self.repo}/{path}: not found")
            items = body if key is None else body.get(key, [])
            yield from items
            if len(items) < PER_PAGE or (until and until(items)):
                return
            page += 1


@dataclasses.dataclass(frozen=True)
class Job:
    id: int
    name: str
    conclusion: str
    created: dt.datetime
    started: dt.datetime
    completed: dt.datetime
    failed_step: str

    @classmethod
    def parse(cls, raw):
        steps = raw.get("steps") or []
        # A runner lost mid-step leaves that step without a conclusion.
        step = next((s["name"] for s in steps if s.get("conclusion") in FAILED), "") or next(
            (s["name"] for s in steps if s.get("conclusion") in (None, "cancelled")), "")
        return cls(raw["id"], raw["name"], raw.get("conclusion") or "", ts(raw.get("created_at")),
                   ts(raw.get("started_at")), ts(raw.get("completed_at")), step)


@dataclasses.dataclass
class Attempt:
    run: dict
    number: int
    status: str
    conclusion: str
    started: dt.datetime
    jobs: list = dataclasses.field(default_factory=list)

    @property
    def run_id(self):
        return self.run["id"]

    @property
    def event(self):
        return self.run["event"]

    @property
    def sha(self):
        return self.run["head_sha"]

    @property
    def created(self):
        return ts(self.run["created_at"])

    @property
    def pr(self):
        prs = self.run.get("pull_requests") or []
        return str(prs[0]["number"]) if prs else ""


@dataclasses.dataclass
class Failure:
    attempt: Attempt
    job: Job
    kind: str
    name: str
    jobs: str
    source: str
    rerun_passed: bool = False


@dataclasses.dataclass
class Replay:
    pr: int
    merge_sha: str
    base_sha: str = ""
    paths: int = 0
    selected: frozenset = None
    status: str = "ok"
    top_path: str = ""
    top_selected: str = ""
    top_arm: str = ""


# --- CI runs, attempts and jobs ---------------------------------------------

def fetch_attempts(gh, args):
    created = f"{args.since}..{args.until}" if args.until else f">={args.since}"
    runs = [r for r in gh.pages(f"actions/workflows/{args.workflow}/runs", "workflow_runs", {"created": created})
            if r["event"] == "pull_request" or (r["event"] == "push" and r.get("head_branch") == args.branch)]

    def load(run):
        attempts = []
        for n in range(1, run["run_attempt"] + 1):
            info = run if n == run["run_attempt"] else gh.json(f"actions/runs/{run['id']}/attempts/{n}", immutable=True)
            attempt = Attempt(run, n, info["status"], info.get("conclusion") or "",
                              ts(info.get("run_started_at") or run["created_at"]))
            if attempt.status == "completed":
                attempt.jobs = [Job.parse(j) for j in gh.pages(f"actions/runs/{run['id']}/attempts/{n}/jobs", "jobs",
                                                               {}, immutable=True)]
            attempts.append(attempt)
        return attempts

    with cf.ThreadPoolExecutor(HTTP_WORKERS) as pool:
        return [a for attempts in pool.map(load, runs) for a in attempts]


def critical_path(attempt):
    done = [j for j in attempt.jobs if j.conclusion != "skipped" and j.created and j.started and j.completed]
    if not done:
        return None
    cur = max(done, key=lambda j: j.completed)
    end, chain = cur.completed, [cur]
    while True:
        preds = [j for j in done if j not in chain and j.completed <= cur.created]
        if not preds:
            break
        cur = max(preds, key=lambda j: j.completed)
        chain.append(cur)
    crit = max(chain, key=lambda j: j.completed - j.created)
    spans = (crit.created - attempt.started, crit.started - crit.created, crit.completed - crit.started,
             end - crit.completed)
    return crit.name, [round(s.total_seconds()) for s in spans]


# --- failures from logs and timing artifacts ---------------------------------

def parse_log(text):
    """Failed scripts and the fm-test-run.sh --jobs value from one job log."""
    scripts, jobs, command, in_group = [], "", "", False
    for raw in text.splitlines():
        line = STAMP.sub("", ANSI.sub("", raw), count=1)
        if line.startswith("##[group]Run "):
            in_group, command = True, ""
        elif in_group and line.startswith("##[endgroup]"):
            in_group = False
        elif in_group:
            command += line.strip()
            if command.endswith("\\"):
                command = command[:-1] + " "
                continue
            if "fm-test-run.sh" in command and not jobs:
                match = JOBS_FLAG.search(command)
                jobs = match.group(1) if match else "1"
            command = ""
        else:
            match = TEST_END.match(line)
            if match and match.group(2) != "0":
                scripts.append(match.group(1))
    return scripts, jobs


def parse_timing(body):
    """Failed scripts and the --jobs value from one timing-artifact zip."""
    with zipfile.ZipFile(io.BytesIO(body)) as archive:
        member = next(n for n in archive.namelist() if n.endswith(".json"))
        data = json.loads(archive.read(member))
    match = SELECTION_JOBS.search(data.get("selection") or "")
    return [s["path"] for s in data.get("scripts") or [] if s.get("exit") != 0], match.group(1) if match else "1"


def lane_matches(job_name, artifact_name):
    key = artifact_name[len(TIMING_PREFIX):]
    norm = re.sub(r"[^a-z0-9]+", "-", job_name.lower()).strip("-")
    return norm == key or norm.endswith("-" + key)


def collect_failures(gh, attempts):
    failed = [(a, j) for a in attempts for j in a.jobs if j.conclusion in FAILED]
    with cf.ThreadPoolExecutor(HTTP_WORKERS) as pool:
        logs = list(pool.map(lambda aj: gh.get(f"actions/jobs/{aj[1].id}/logs", log=True, immutable=True), failed))
    orphan_runs = sorted({a.run_id for (a, _), body in zip(failed, logs) if body is None})
    with cf.ThreadPoolExecutor(HTTP_WORKERS) as pool:
        listed = dict(zip(orphan_runs, pool.map(
            lambda rid: [x for x in gh.pages(f"actions/runs/{rid}/artifacts", "artifacts", {})
                         if x["name"].startswith(TIMING_PREFIX) and not x.get("expired")], orphan_runs)))
    starts = collections.defaultdict(list)
    for a in attempts:
        starts[a.run_id].append((a.started, a.number))
    failures = []
    for (attempt, job), body in zip(failed, logs):
        scripts, jobs, source = [], "", "log"
        if body is not None:
            scripts, jobs = parse_log(body.decode(errors="replace"))
        else:
            source = "steps"
            for art in sorted(listed.get(attempt.run_id, []), key=lambda x: x["created_at"], reverse=True):
                owner = max((s for s in starts[attempt.run_id] if s[0] <= ts(art["created_at"])), default=None)
                if owner and owner[1] == attempt.number and lane_matches(job.name, art["name"]):
                    zipped = gh.get(f"actions/artifacts/{art['id']}/zip", immutable=True)
                    if zipped is not None:
                        scripts, jobs = parse_timing(zipped)
                        source = "artifact"
                    break
        if scripts:
            failures.extend(Failure(attempt, job, "script", s, jobs, source) for s in scripts)
        else:
            failures.append(Failure(attempt, job, "job", job.failed_step, "", source))
    return failures


def later_success(attempts):
    """Predicate: did a later attempt or later run at the same sha conclude success (for the job, if named)?"""
    by_sha = collections.defaultdict(list)
    for a in attempts:
        by_sha[a.sha].append(a)

    def passed(attempt, job_name=None):
        for other in by_sha[attempt.sha]:
            later = other.number > attempt.number if other.run_id == attempt.run_id else other.created > attempt.created
            if not later:
                continue
            if job_name is None and other.conclusion == "success":
                return True
            if job_name is not None and any(j.name == job_name and j.conclusion == "success" for j in other.jobs):
                return True
        return False
    return passed


# --- selector replay ----------------------------------------------------------

def merged_prs(gh, branch, count):
    merged = []

    def enough(items):
        merged.sort(key=lambda p: p["merged_at"], reverse=True)
        return len(merged) >= count and min(i["updated_at"] for i in items) < merged[count - 1]["merged_at"]

    for pr in gh.pages("pulls", None, {"state": "closed", "base": branch, "sort": "updated", "direction": "desc"},
                       until=enough):
        if pr.get("merged_at") and pr.get("merge_commit_sha"):
            merged.append(pr)
    merged.sort(key=lambda p: p["merged_at"], reverse=True)
    return merged[:count]


def changed_path_arms(text):
    """Case patterns of families_for_changed_path in source order (first match wins)."""
    lines = text.splitlines()
    try:
        i = lines.index("families_for_changed_path() {") + 1
    except ValueError:
        return []
    patterns = []
    while i < len(lines) and lines[i] != "}":
        if ARM.match(lines[i]):
            head = lines[i].strip()
            while head.endswith("\\") and i + 1 < len(lines):
                i += 1
                head = head[:-1] + lines[i].strip()
            if head.endswith(")"):
                patterns.extend(p.strip("'\"") for p in head[:-1].split("|"))
        i += 1
    return patterns


def select_roles(text):
    """Line numbers of the selector statements whose trace the attribution reads, or None."""
    lines = text.splitlines()
    required = {'[ -n "$path" ] || continue': "path", '[ -n "$entry" ] || continue': "entry",
                '[ -n "$s" ] || continue': "script"}
    moved = {'add_script "$1"': "origin", 'add_inherited_script "tests/$moved"': "moved"}
    roles = {}
    for function, wanted in (("select_changed", required), ("add_script_with_moved_cases", moved)):
        start = next((i for i, line in enumerate(lines) if line.startswith(f"{function}() {{")), len(lines))
        for number in range(start + 1, len(lines)):
            line = lines[number].strip()
            if lines[number] == "}":
                break
            role = wanted.get(line)
            if function == "select_changed" and "family_for_basename" in line and '= "$f" ]' in line:
                role = "member"
            if role and role not in roles.values():
                roles[number + 1] = role
    return roles if {*required.values(), "member"} <= set(roles.values()) else None


def attribute(trace, roles, worktree):
    """Scripts each changed path selects, read from the selector's own main-shell trace."""
    prefix = TRACE_PS4[:TRACE_PS4.index("$")] + Path(SELECTOR).name + "\x1f"
    entries, members, path, script = {}, collections.defaultdict(set), None, None
    moved, origin = {}, None
    for line in trace.splitlines():
        if not line.startswith(prefix):
            continue
        number, _, command = line[len(prefix):].partition("\x1f ")
        role = roles.get(int(number)) if number.isdigit() else None
        if not role:
            continue
        try:
            words = shlex.split(command)
        except ValueError:
            continue
        if role == "path" and len(words) == 4:
            path = words[2]
            entries.setdefault(path, [])
        elif role == "entry" and path is not None and len(words) == 4:
            entries[path].append(words[2])
        elif role == "script" and len(words) == 4:
            script = words[2]
        elif role == "member" and len(words) == 5 and words[1] == words[3] and script:
            members[words[3]].add(script)
        elif role == "origin" and len(words) == 2:
            origin = words[1]
        elif role == "moved" and len(words) == 2:
            moved[origin] = words[1]
    counts = {}
    for changed, items in entries.items():
        chosen = set()
        for entry in items:
            if entry.startswith("__script__:"):
                name = "tests/" + entry[len("__script__:"):]
                if (worktree / name).is_file():
                    chosen.add(name)
            elif not entry.startswith("__"):
                chosen |= members[entry]
        counts[changed] = len(chosen | {moved[name] for name in chosen if name in moved})
    return counts


class Replayer:
    def __init__(self, source, scratch, workers):
        self.source = source
        self.repo = scratch / "repo"
        self.env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE")}
        self.env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        common = Path(source, self.git(source, "rev-parse", "--git-common-dir")).resolve()
        self.git(scratch, "init", "-q", str(self.repo))
        (self.repo / ".git/objects/info/alternates").write_text(f"{common / 'objects'}\n")
        self.slots = queue.Queue()
        for n in range(workers):
            self.slots.put(scratch / f"w{n}")
        self.adding = threading.Lock()

    def git(self, where, *args):
        proc = subprocess.run(["git", "-C", str(where), *args], capture_output=True, text=True, env=self.env,
                              check=False)
        if proc.returncode != 0:
            raise LedgerError(f"git {' '.join(args[:2])} failed in {where}: {proc.stderr.strip()}")
        return proc.stdout.strip()

    def select(self, worktree, base):
        """The selector's list (None when it refused), its status, and its xtrace."""
        try:
            proc = subprocess.run([str(worktree / SELECTOR), "--changed", "--base", base, "--list"], cwd=worktree,
                                  env=dict(self.env, SHELLOPTS="xtrace", PS4=TRACE_PS4), capture_output=True,
                                  text=True, errors="replace", check=False)
        except OSError as exc:
            return None, f"selector not runnable: {exc.strerror}", ""
        finally:
            self.git(worktree, "clean", "-fdq")
        if proc.returncode != 0:
            last = [line for line in proc.stderr.splitlines() if line.strip() and not line.startswith("+")]
            return None, f"exit {proc.returncode}: {last[-1] if last else ''}", proc.stderr
        return frozenset(line for line in proc.stdout.splitlines() if line.strip()), "ok", proc.stderr

    def replay(self, pr):
        row = Replay(pr["number"], pr["merge_commit_sha"])
        merge = row.merge_sha
        if subprocess.run(["git", "-C", str(self.source), "cat-file", "-e", f"{merge}^{{commit}}"], env=self.env,
                          capture_output=True, check=False).returncode != 0:
            row.status = "missing-commit"
            return row
        row.base_sha = self.git(self.source, "rev-parse", f"{merge}^1")
        row.paths = len([p for p in self.git(self.source, "diff", "--name-only", "-z", row.base_sha, merge).split("\0")
                         if p])
        worktree = self.slots.get()
        try:
            if worktree.exists():
                self.git(worktree, "checkout", "-q", "--detach", "-f", merge)
            else:
                with self.adding:
                    self.git(self.repo, "worktree", "add", "-q", "--detach", str(worktree), merge)
            row.selected, row.status, trace = self.select(worktree, row.base_sha)
            text = (worktree / SELECTOR).read_text(errors="replace") if (worktree / SELECTOR).is_file() else ""
            roles = select_roles(text)
            counts = attribute(trace, roles, worktree) if roles and row.selected is not None else {}
        finally:
            self.slots.put(worktree)
        if counts:
            top = max(counts, key=counts.get)
            row.top_path, row.top_selected = top, str(counts[top])
            row.top_arm = next((p for p in changed_path_arms(text) if fnmatch.fnmatchcase(top, p)), "-")
        return row


def run_replay(gh, args):
    prs = merged_prs(gh, args.branch, args.prs)
    scratch = Path(tempfile.mkdtemp(prefix="fm-ci-ledger."))
    try:
        replayer = Replayer(Path(args.source).resolve(), scratch, args.workers)

        def cached(pr):
            # A merge commit and the selector inside it never change, so its replay is reusable.
            store = Path(args.cache, f"replay-{REPLAY_VERSION}-{pr['merge_commit_sha']}.json") if args.cache else None
            if store and store.exists():
                row = Replay(**json.loads(store.read_text()))
                row.selected = None if row.selected is None else frozenset(row.selected)
                return row
            row = replayer.replay(pr)
            if store and row.status != "missing-commit":
                fields = dataclasses.asdict(row)
                fields["selected"] = None if row.selected is None else sorted(row.selected)
                store.with_suffix(".part").write_text(json.dumps(fields))
                store.with_suffix(".part").replace(store)
            return row

        with cf.ThreadPoolExecutor(args.workers) as pool:
            return prs, list(pool.map(cached, prs))
    finally:
        shutil.rmtree(scratch, ignore_errors=True)


# --- under-selection ------------------------------------------------------------

def under_selection(source, attempts, failures, prs, replays):
    pr_of = {p["merge_commit_sha"]: p["number"] for p in prs}
    by_pr = {r.pr: r for r in replays}
    failed_scripts = collections.defaultdict(set)
    flaky = set()
    for f in failures:
        if f.kind == "script" and f.attempt.number == 1:
            failed_scripts[f.attempt.run_id].add(f.name)
            if f.rerun_passed:
                flaky.add((f.attempt.run_id, f.name))
    tested = sorted((a for a in attempts if a.event == "push" and a.number == 1 and a.conclusion in ("success", "failure")),
                    key=lambda a: a.created)
    rows = []
    for prev, cur in zip([None, *tested], tested):
        if cur.conclusion != "failure":
            continue
        tokens = []
        if prev:
            log = subprocess.run(["git", "-C", str(source), "log", "--first-parent", "--format=%H%x09%s",
                                  f"{prev.sha}..{cur.sha}"], capture_output=True, text=True, check=False).stdout
            for line in log.splitlines():
                sha, _, subject = line.partition("\t")
                match = SUBJECT_PR.search(subject)
                tokens.append(pr_of.get(sha) or (int(match.group(1)) if match else sha[:9]))
        candidates = sorted({t for t in tokens if isinstance(t, int)}) + sorted({t for t in tokens if isinstance(t, str)})
        for script in sorted(failed_scripts[cur.run_id]):
            chosen = [n for n in candidates if n in by_pr and by_pr[n].selected and script in by_pr[n].selected]
            known = bool(candidates) and all(n in by_pr and by_pr[n].selected is not None for n in candidates)
            if prev and script in failed_scripts[prev.run_id]:
                verdict = "carried"
            elif chosen:
                verdict = "selected"
            else:
                verdict = "not-selected" if known else "unknown"
            rows.append([cur.run_id, cur.sha, script, ",".join(map(str, candidates)), ",".join(map(str, chosen)),
                         "yes" if (cur.run_id, script) in flaky else "no", verdict])
    return rows


# --- output -----------------------------------------------------------------------

def median_text(values, scale=1):
    return f"{statistics.median(values) / scale:.1f}" if values else ""


def write(out, name, header, rows):
    with open(out / f"{name}.tsv", "w", newline="") as handle:
        writer = csv.writer(handle, delimiter="\t", lineterminator="\n")
        writer.writerow(header)
        writer.writerows([clean(v) for v in row] for row in rows)


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--repo", required=True, help="OWNER/NAME of the forge repository")
    parser.add_argument("--since", required=True, help="first run creation, YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ")
    parser.add_argument("--until", help="last run creation, YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ")
    parser.add_argument("--prs", type=int, default=100, help="merged PRs to replay (default 100)")
    parser.add_argument("--branch", default="main")
    parser.add_argument("--workflow", default="ci.yml")
    parser.add_argument("--source", default=str(Path(__file__).resolve().parent.parent),
                        help="local repository holding the merge commits (default: this checkout)")
    parser.add_argument("--out", help="output directory (default: a new temporary directory)")
    parser.add_argument("--workers", type=int, default=os.cpu_count() or 1,
                        help="selector replays run at once (default: the CPU count)")
    parser.add_argument("--cache", help="directory for responses that cannot change")
    parser.add_argument("--skip-replay", action="store_true", help="skip the selector replay")
    args = parser.parse_args(argv)
    for value in (args.since, args.until):
        if value and not re.fullmatch(r"\d{4}-\d\d-\d\d(T\d\d:\d\d:\d\dZ)?", value):
            parser.error(f"expected YYYY-MM-DD or YYYY-MM-DDTHH:MM:SSZ, got {value!r}")
    out = Path(args.out) if args.out else Path(tempfile.mkdtemp(prefix="fm-ci-ledger-out."))
    out.mkdir(parents=True, exist_ok=True)
    gh = Gh(args.repo, args.cache)
    try:
        with cf.ThreadPoolExecutor(1) as side:
            replaying = None if args.skip_replay else side.submit(run_replay, gh, args)
            attempts = fetch_attempts(gh, args)
            failures = collect_failures(gh, attempts)
            prs, replays = replaying.result() if replaying else ([], [])
    except LedgerError as exc:
        print(f"fm-ci-ledger: {exc}", file=sys.stderr)
        return 1
    passed = later_success(attempts)
    for f in failures:
        f.rerun_passed = passed(f.attempt, f.job.name)

    summary = {"since": args.since, "until": args.until or ""}
    firsts = [a for a in attempts if a.number == 1]
    run_rows, spans = [], collections.defaultdict(list)
    latest = {a.run_id: a for a in sorted(attempts, key=lambda a: a.number)}
    for event, label in (("pull_request", "pr"), ("push", "push")):
        mine = [a for a in firsts if a.event == event]
        summary[f"{label}_in_progress"] = sum(a.status != "completed" for a in mine)
        counts = collections.Counter(a.conclusion for a in mine if a.status == "completed")
        for conclusion in sorted({"success", "failure", "cancelled", *counts}):
            summary[f"{label}_attempt1_{conclusion}"] = counts[conclusion]
    summary["pr_attempt1_failure_rerun_success"] = sum(
        a.event == "pull_request" and a.conclusion == "failure" and passed(a) for a in firsts)
    for a in sorted(firsts, key=lambda a: a.created):
        if a.status != "completed":
            continue
        path = critical_path(a)
        name, secs = path if path else ("", ["", "", "", ""])
        if path and a.event == "pull_request" and a.conclusion in ("success", "failure"):
            for key, value in zip(("plan", "queue", "run", "tail"), secs):
                spans[key].append(value)
        last = latest[a.run_id]
        run_rows.append([a.run_id, a.event, a.pr, a.sha, a.run["created_at"], a.conclusion, last.number,
                         last.conclusion, *secs, name])
    for key in ("plan", "queue", "run", "tail"):
        summary[f"critical_{key}_median_min"] = median_text(spans[key], 60)
    write(out, "runs", ["run_id", "event", "pr", "head_sha", "created_at", "attempt1_conclusion", "latest_attempt",
                        "latest_conclusion", "plan_s", "queue_s", "run_s", "tail_s", "critical_job"], run_rows)

    write(out, "failures", ["run_id", "attempt", "event", "head_sha", "job", "kind", "name", "jobs", "source",
                            "rerun_passed"],
          [[f.attempt.run_id, f.attempt.number, f.attempt.event, f.attempt.sha, f.job.name, f.kind, f.name, f.jobs,
            f.source, "yes" if f.rerun_passed else "no"] for f in failures])
    per_script = collections.defaultdict(lambda: collections.Counter())
    jobs_seen = collections.defaultdict(set)
    for f in (f for f in failures if f.kind == "script"):
        c = per_script[f.name]
        c["failures"] += 1
        c["pr_attempt1"] += f.attempt.event == "pull_request" and f.attempt.number == 1
        c["reruns"] += f.attempt.number > 1
        c["main_push"] += f.attempt.event == "push"
        c["rerun_passed"] += f.rerun_passed
        jobs_seen[f.name].add(f.jobs)
    keys = ("failures", "pr_attempt1", "reruns", "main_push", "rerun_passed")
    write(out, "scripts", ["script", *keys, "jobs"],
          [[s, *(per_script[s][k] for k in keys), ",".join(sorted(jobs_seen[s] - {""}, key=int))]
           for s in sorted(per_script, key=lambda s: (-per_script[s]["failures"], s))])
    summary["failure_script_rows"] = sum(f.kind == "script" for f in failures)
    summary["failure_job_rows"] = sum(f.kind == "job" for f in failures)
    summary["failure_source_unavailable"] = sum(f.source == "steps" for f in failures)

    write(out, "replay", ["pr", "merge_sha", "base_sha", "paths", "selected", "status", "top_path", "top_selected",
                          "top_arm"],
          [[r.pr, r.merge_sha, r.base_sha, r.paths, "" if r.selected is None else len(r.selected), r.status,
            r.top_path, r.top_selected, r.top_arm] for r in replays])
    counts = sorted(len(r.selected) for r in replays if r.selected is not None)
    summary["replay_prs"] = len(replays)
    summary["replay_refused"] = sum(r.selected is None for r in replays)
    summary["replay_selected_median"] = f"{statistics.median(counts):g}" if counts else ""
    summary["replay_selected_p90"] = counts[math.ceil(0.9 * len(counts)) - 1] if counts else ""
    summary["replay_selected_max"] = counts[-1] if counts else ""
    arms = collections.Counter(r.top_arm for r in replays if r.top_arm)
    summary["replay_top_arms"] = ";".join(f"{arm}:{n}" for arm, n in arms.most_common(5))

    under = under_selection(Path(args.source).resolve(), attempts, failures, prs, replays)
    write(out, "under-selection", ["run_id", "head_sha", "script", "candidates", "selected_by", "rerun_passed",
                                   "verdict"], under)
    for verdict in ("selected", "not-selected", "carried", "unknown"):
        summary[f"under_selection_{verdict}"] = sum(row[-1] == verdict for row in under)

    write(out, "summary", ["key", "value"], summary.items())
    for key, value in summary.items():
        print(f"{key}\t{value}")
    print(f"fm-ci-ledger: wrote {out}", file=sys.stderr)
    return 0


if __name__ == "__main__":
    sys.exit(main())
