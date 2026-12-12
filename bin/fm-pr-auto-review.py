#!/usr/bin/env python3
"""Request independent exact-head reads and merge only with both review and CI evidence.

Usage (FM_HOME names the absolute home; FM_STATE_OVERRIDE and FM_CONFIG_OVERRIDE select state and config):
  fm-pr-auto-review.py step TASK    one bounded pass for one registered ship task
  fm-pr-auto-review.py state TASK   print the task's current review-lane state on one line
  fm-pr-auto-review.py events TASK  print the task's review-lane events, oldest first, one `<epoch> <head> <text>` line each
  fm-pr-auto-review.py runner-check print why this home's registered ship PRs get no read and exit 1, or nothing and exit 0

The single caller is bin/fm-pr-ready-reconcile.sh, the watcher's bounded housekeeping pass, so no new
daemon, watcher check, schedule or poll exists. The merge poll (bin/fm-pr-poll.sh) is a static program
that prints only `merged`, so it cannot request anything. A pass takes at most one forward step per
head and never waits: a read runs detached and a later pass collects it.

A pass for a kind=ship task in mode no-mistakes or direct-PR that records a GitHub pr=:
  1. reads the PR once through `gh pr view`; a closed or merged PR ends the work, an unreadable forge
     changes nothing, and a new head starts a new sequence, so a PASS recorded for an older head counts
     only when bin/fm-review-record.py verify carries it across a clean base update (step 4);
  2. collects the reads it requested earlier for the live head: a finished report is recorded through
     `fm-review-record.py review` against every author group, because the reader read the whole diff, an
     INCOMPLETE report is held, a FAIL that cannot be recorded still ends the head at fail, and a crashed,
     unusable or nonzero-exit read burns that model for the head (a runner that exited nonzero is a failed
     read even when it left a PASS report; a reported FAIL still ends the head). The lane never judges
     coverage itself: after recording a PASS it asks `fm-review-record.py plan` again and burns the model
     only when the reads still owed did not shrink. A read of an
     older head never stops the live head from being read; once it ends it is marked returned and is
     never recorded, planned or reported;
  3. for MrGTV-love/firstmate, reviews open non-drafts in parallel with CI, then checks project
     evidence separately before requesting a merge. Other projects retain the green-before-read
     prefilter. Only fm-pr-merge.sh judges destination eligibility and final authorization;
  4. asks `fm-review-record.py verify --json`. A qualifying independent-review PASS, including one verify
     carried from an earlier head across a clean base update (its carried_from field), goes to
     bin/fm-pr-merge.sh <task> <url> with no other argument, never an override, waiver or captain word,
     and a captain-word basis is left to Main. A refused merge is called again on the next pass, with no back-off. Otherwise `fm-review-record.py plan` names the author
     families still uncovered and one read is requested for them. While the PR sits in a merge
     queue that fm-pr-merge.sh reported, nothing is called again while the forge reports it queued; once
     the forge reports it out of the queue and still open, the head is held for Main once with one wake and
     fm-pr-merge.sh is never called again for that head, and a merged PR still ends merged. A queued or
     merged event names a carried PASS only when fm-pr-merge.sh's own verify reported that carry; a merge
     the lane only observes after a queue names the carry as the basis the lane queued the head on, and
     a head the lane saw leave the queue still open names no carry when it is merged later.
Counting rule: for one head and one reader model there is at most one request, whether it is
outstanding, finished or failed, so a repeat pass, a restart or a second caller makes no duplicate; the one
exception is a single repeat that asks a reader again for a missing or malformed protected-class line.
While a read is outstanding no further read is requested for that head. A model whose read failed
without a usable report is never asked again for that head; the next eligible model is.

Reader models come from the single rule in config/crew-dispatch.json whose `when` starts with
"Isolated independent quality review": its `use` entries in order,
then its `fallback` entries. Which models can count toward an owed read comes only from the plan: a model
counts toward an owed known family when its family lies outside that family's `known_reader_outside` list
(the family itself on a PR one known family built, none on a mixed PR), and toward an unknown group when
it lies outside that group's `reader_outside` list. The reader is chosen in the plan's `prefer_outside`
order: first a model outside every author family, then one outside every ship family (so on a PR whose
other family only made pipeline fixes, that family reads the ship worker's code), then any covering
model; within one step the model that covers most is taken, rule order breaking a tie. So a PR built by
two or more known families gets one read from outside every author family when such a model is left,
and otherwise one read by an author family, which bin/fm-review-record.py counts for the whole PR. An
unrecorded pipeline family under the one-reader relief gets one read outside every ship family, and any
other unknown group gets reads from two different known families, one at a time. Only an unknown group no
known reader can count toward is held, once per head, as `author family unknown`.
The review runner is FM_REVIEW_RUNNER, else the first non-comment line of config/review-runner. Automatic
reads are a per-home opt-in, never a default: a home turns them on by naming a runner there, such as the
absolute path of the tracked bin/fm-review-runner.py. With neither set, a config line reading `off`, an
unreadable config file, or a relative or not executable path, a pass makes no request and records one
`review runner unavailable: <why>` line and check wake per head. `runner-check`, which bin/fm-bootstrap.sh
runs at every session start, prints a REVIEW_RUNNER diagnostic only while a runner a home names cannot run
and registered ship PRs exist; a home that never opted in, or wrote `off`, gets no startup diagnostic.

Everything durable is under <state>/.pr-auto-review/: <task>.json is the sidecar (request, outstanding
read, verdict, merge attempt, events, next due time) and <task>.d/ holds one directory per request with
the review pack the runner reads (contract.md, pr.diff, ci-evidence.md, target.md with the PR URL, head,
base, title and verbatim body the forge reports at the reviewed head, and records.md, a copy of
data/<task>/records.md when it exists), its lock and its report. The pack's diff is used only when the PR
head fm-review-diff.sh fetched is the head being read. When a new head follows a recorded FAIL on an
earlier head of the same PR without an intervening PASS or captain-word, the pack carries a scoped
closure-check header and the prior FAIL report at the top of contract.md plus the incremental fix diff
in closure-diff.patch (when the prior head is locally reachable), so re-reviews verify prior blockers
and fix-introduced regressions rather than re-auditing unchanged code. Consecutive failed heads never stop
the reads: once FM_PR_AUTO_REVIEW_MAX_FAIL_ROUNDS (default 3; 0 turns the notice off) distinct prior heads
failed in a row without an intervening PASS or captain-word, a newer head still gets its closure-scoped read
and Main gets one informational check wake for that head. The reader runs detached
under a flock the sidecar test can probe, so a restart neither loses a read nor repeats it. Outcomes are
sidecar events (read requested, verdict recorded, queued, merged with the full PR URL, fail, held with
its reason, no eligible reader, runner unavailable) and, for every lasting hold, one check wake per head
and reason; the merge itself also writes the merge outcome and fleet-ledger record that bin/fm-pr-merge.sh
owns.
`state` prints reading, waiting: <reason>, queued, merged, fail, held: <reason> or idle, and `events` prints the history. Nothing is written to the task's status log,
because a `note:` there would replace the worker's `done:` as the latest event.

A report is accepted only when its raw first line is exactly `VERDICT: <PASS|FAIL|INCOMPLETE> head=<head>`
(the rule `fm-review-record.py review` applies), its last line is `VERDICT: <same word>`, and the three
facts each stand on a line that names the fact followed by yes or no: `loosens a deny or allow list`,
`widens what a guard permits`, `touches customer data, billing or spend`. A PASS missing a fact is
unusable. A PASS must also grade every Definition Of Done item id of the read's contract exactly once, on a
line `DoD <id>: <grade>` with one of the assess-done-and-grade skill's grades (Passed, Failed, Unverified,
Blocked, or Planned for a part only a later stage can show). The contract decides what may be deferred: a
mandatory id due now must be Passed, a mandatory id the contract marks `Stage: after-merge` may be Passed or
Planned, and a supporting id may carry any grade; otherwise the PASS is unusable and the model is burned. A
recorded PASS names its Planned ids in its event and its sidecar attempt, as evidence still owed. That checks
the report's form against the contract, never its substance. The runner asks the reader for one line exactly
`Protected class: yes - <why>` or `Protected class: no - <why>`, the protected classes being destructive,
irreversible, and security-sensitive changes. A PASS whose line is missing or malformed is not recorded: the same reader is asked
once more for the line, with a note at the top of contract.md, and a second such read is unusable, so the
next model is asked. Yes holds the merge for Main, and only no lets a covering PASS merge; a `protected=<class>`
field in the task's meta naming a protected class also holds it.
The models that served a read are read only from runner stdout lines exactly `served-model: <model id>`, one per model
that served a reply. Each served model is recorded as its own review row. One served model counts toward the
groups the plan's rule gives it; a read several models served counts only toward groups of known authors that
no serving family shares. A read with no such line names no model, so it is unusable: a PASS burns that model
and the next one is asked, and a FAIL still ends the head at fail.
Before any reader is dispatched the contract must be complete: a non-empty brief.md, at least one
non-empty Definition Of Done (the brief's `## Definition Of Done (task)` section, the task contract its unfenced
in-section `contract=` line names under data/, or data/dod/<task>.md, all read through bin/fm-dod-lib.sh's section
reader) and that named contract; otherwise the head is held as `review pack not built: contract source missing: <names>` and nothing runs.
Those Definition Of Done sources must name at least one item id, read by bin/fm-dod-lib.sh's fm_dod_item_ids;
otherwise the head is held as `review pack not built: contract has no DoD item ids`, followed by `: <problem>` with the
first problem a read reported, such as a parse that did not finish, before any reader is asked,
no model is burned, and the merge is Main's. When they name ids, any source whose read reports a problem, because an
item in it is malformed or its parse did not finish, holds the head the same way as `review pack not built: Definition Of Done has a malformed item: <problem>`,
even when that source names no id and another names some, so a PASS is never checked against a subset of the items;
a repaired contract is read on the same head. The pack's dod-items.txt lists the ids, one `<tier> <stage> <id>`
line each with tier mandatory or supporting and stage now or after-merge, and the request records them for
the grade check.
The protected-class decision reads every review row recorded for the exact head, whoever recorded it
(for a PASS verify carried from an earlier head, the rows of that reviewed head, whose change is the same):
any yes, missing or malformed answer, any report that is gone or no longer matches its recorded digest,
and any unreadable history holds the merge, and a later `no` never clears an earlier answer. A recorded
routine PASS that verify accepts, with every report at the read head answering `no`, goes to the merge gate
whether or not this lane requested it. A wake that could not be appended is kept pending in the sidecar,
is not counted as emitted, and every pass retries it. A local-only task never reaches this script's merge
path, and an away record is left to bin/fm-pr-merge.sh's own away handling.
Exit status: 0 for every pass that ran, 2 for a usage error.
"""
import fcntl
import hashlib
import importlib.util
import json
import os
from pathlib import Path
import re
import secrets
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import urllib.parse

BIN = Path(__file__).resolve().parent
RULE_PREFIX = "Isolated independent quality review"
PR_URL = re.compile(r"https://github\.com/([A-Za-z0-9-]+)/([A-Za-z0-9._-]+)/pull/([1-9][0-9]*)")
SHA = re.compile(r"[0-9a-f]{40}|[0-9a-f]{64}")
GREEN_STATES = ("CLEAN", "HAS_HOOKS")
CLASSES = ("destructive", "irreversible", "security-sensitive")
FACTS = (("loosens_deny_allow_list", r"loosens\s+a\s+deny\s+or\s+allow[\s-]*list"),
         ("widens_guard", r"widens\s+what\s+a\s+guard\s+permits"),
         ("customer_data_billing_spend", r"touches\s+customer\s+data,?\s+billing\s+or\s+spend"))
# The assess-done-and-grade skill's criterion grades; Planned is its label for a later stage's part.
GRADES = ("Passed", "Failed", "Unverified", "Blocked", "Planned")
# A cadence, not a bound on any work: a head with nothing to do costs one forge read per interval.
INTERVAL = int(os.environ.get("FM_PR_AUTO_REVIEW_INTERVAL", "120") or 0)
# A notice threshold, never a stop: past it every read still runs and Main gets one informational wake per head.
MAX_FAIL_ROUNDS = int(os.environ.get("FM_PR_AUTO_REVIEW_MAX_FAIL_ROUNDS", "3") or 0)
PRIOR_REPORT_MAX_BYTES = 65536


_RECORD_MODULE = []
_REDESIGN_MODULE = []
_ENFORCEMENT_PLANE_MODULE = []


def load_enforcement_plane_module():
    if not _ENFORCEMENT_PLANE_MODULE:
        spec = importlib.util.spec_from_file_location("fm_enforcement_plane", BIN / "fm-enforcement-plane.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _ENFORCEMENT_PLANE_MODULE.append(module)
    return _ENFORCEMENT_PLANE_MODULE[0]


def load_record_module():
    if not _RECORD_MODULE:
        spec = importlib.util.spec_from_file_location("fm_review_record", BIN / "fm-review-record.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _RECORD_MODULE.append(module)
    return _RECORD_MODULE[0]


def load_redesign_module():
    if not _REDESIGN_MODULE:
        spec = importlib.util.spec_from_file_location("fm_premise_redesign", BIN / "fm-premise-redesign-check.py")
        module = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(module)
        _REDESIGN_MODULE.append(module)
    return _REDESIGN_MODULE[0]


def family(model_id):
    return load_record_module().model(model_id, "model")


class Home:
    def __init__(self):
        home = os.environ.get("FM_HOME", "")
        if not home or not os.path.isabs(home):
            raise SystemExit("error: FM_HOME must name the absolute home")
        self.home = Path(home)
        self.state = Path(os.environ.get("FM_STATE_OVERRIDE") or self.home / "state")
        self.config = Path(os.environ.get("FM_CONFIG_OVERRIDE") or self.home / "config")
        self.data = Path(os.environ.get("FM_DATA_OVERRIDE") or self.home / "data")
        self.root = self.state / ".pr-auto-review"

    def env(self):
        return {**os.environ, "FM_HOME": str(self.home), "FM_STATE_OVERRIDE": str(self.state),
                "FM_CONFIG_OVERRIDE": str(self.config)}


def run(command, home=None, **kwargs):
    try:
        return subprocess.run(command, capture_output=True, text=True, check=False,
                              env=home.env() if home else None, **kwargs)
    except OSError as exc:  # a missing tool is a failed read, never a crash of the pass
        return subprocess.CompletedProcess(command, 127, "", str(exc))


def read_meta(home, task):
    try:
        lines = (home.state / f"{task}.meta").read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError):
        return None
    return dict(line.split("=", 1) for line in lines if "=" in line)


def read_meta_scope(home, task):
    try:
        lines = (home.state / f"{task}.meta").read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError):
        return None, "task metadata unavailable"
    scopes = [line.split("=", 1)[1].strip().lower() for line in lines if line.startswith("guard_design_scope=")]
    if len(scopes) > 1:
        return None, "task metadata has duplicate or conflicting guard_design_scope entries"
    return (scopes[0] if scopes else ""), None


def read_meta_all_scopes(home, task):
    """Read guard_design_scope, eval_design_scope, and hook_design_scope from regular non-symlink state/<id>.meta."""
    meta_path = home.state / f"{task}.meta"
    try:
        st = os.lstat(str(meta_path))
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            return None, "task metadata must be a regular non-symlink file"
        lines = meta_path.read_text(encoding="utf-8").splitlines()
    except (OSError, UnicodeError):
        return None, "task metadata unavailable"
    out = {}
    for key in ("guard_design_scope", "eval_design_scope", "hook_design_scope"):
        vals = [line.split("=", 1)[1].strip().lower() for line in lines if line.startswith(f"{key}=")]
        if len(vals) > 1:
            return None, f"task metadata has duplicate or conflicting {key} entries"
        out[key] = vals[0] if vals else ""
    return out, None


def write_atomic(path, text):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_text(text, encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def slug(text):
    return re.sub(r"[^A-Za-z0-9._-]", "_", text)


class Sidecar:
    def __init__(self, home, task, url):
        self.path = home.root / f"{task}.json"
        self.data = {"v": 1, "pr": url, "heads": {}}
        try:
            loaded = json.loads(self.path.read_text(encoding="utf-8"))
            if isinstance(loaded, dict) and loaded.get("pr") == url and isinstance(loaded.get("heads"), dict):
                self.data = loaded
        except (OSError, ValueError):
            pass

    def head(self, sha):
        return self.data["heads"].setdefault(sha, {"attempts": {}, "emitted": [], "outcome": None, "seen": time.time()})

    def prune(self, current):
        """Keep the five most recently seen heads, the current and phase heads, and every head with a read out."""
        heads = self.data["heads"]
        keep = {current, self.data.get("phase", {}).get("head")}
        for old in sorted(heads, key=lambda sha: heads[sha].get("seen", 0), reverse=True)[5:]:
            if old not in keep and not any(a["state"] == "requested" for a in heads[old]["attempts"].values()):
                del heads[old]

    def save(self):
        write_atomic(self.path, json.dumps(self.data, sort_keys=True, indent=1) + "\n")


def phase(side, sha, name, detail=""):
    side.data["phase"] = {"head": sha, "state": name, "detail": detail}


def emit(home, task, side, sha, key, text, wake=None):
    """One durable event per distinct occurrence, plus one check wake when Main must act.

    Events live in the sidecar, never in the worker's own status log: a trailing `note:` there would
    replace the worker's `done:` as the latest event and change how bin/fm-crew-state.sh reads a ship
    whose PR is in review. An event whose wake could not be appended is pending, not emitted, until
    flush_wakes delivers it.
    """
    head = side.head(sha)
    if key in head["emitted"]:
        return
    pending = side.data.setdefault("pending", [])
    if wake:
        script = '. "$1/fm-wake-lib.sh" && fm_wake_append check "$2" "$3"'
        sent = run(["bash", "-c", script, "fm-pr-auto-review", str(BIN), f"pr-review:{task}:{sha[:12]}:{key}",
                    f"check: pr-review {task}: {wake}"], home)
        if sent.returncode != 0:
            # Not delivered, so not emitted: the event and its key wait in the sidecar and every pass retries them.
            if not any(item["sha"] == sha and item["key"] == key for item in pending):
                pending.append({"sha": sha, "key": key, "text": text, "wake": wake})
            side.save()
            return
    side.data["pending"] = [item for item in pending if not (item["sha"] == sha and item["key"] == key)]
    events = side.data.setdefault("events", [])
    events.append({"at": int(time.time()), "head": sha[:12], "text": text})
    del events[:-100]
    head["emitted"].append(key)
    side.save()


def flush_wakes(home, task, side):
    """Retry every wake that could not be appended, before any early return of the pass."""
    for item in list(side.data.get("pending", [])):
        emit(home, task, side, item["sha"], item["key"], item["text"], item["wake"])


def gh_view(url):
    fields = "state,isDraft,mergeable,mergeStateStatus,headRefOid,baseRefName,baseRefOid,statusCheckRollup,title,body,labels"
    gh_bin = os.environ.get("FM_PR_GH_BIN") or "gh"
    result = run([gh_bin, "pr", "view", url, "--json", fields])
    try:
        view = json.loads(result.stdout) if result.returncode == 0 else None
    except ValueError:
        view = None
    return view if isinstance(view, dict) and SHA.fullmatch(str(view.get("headRefOid", ""))) else None


def is_repair_lane(meta, view):
    if (meta or {}).get("mode") == "repair-lane":
        return True
    if str((meta or {}).get("repair_lane", "")).lower() in ("1", "true", "yes"):
        return True
    labels = (view or {}).get("labels") or []
    return any(isinstance(lbl, dict) and lbl.get("name") == "repair-lane" for lbl in labels)


def queue_state(url):
    """`open` only when the forge answers that the PR is open, unmerged and out of the merge queue; otherwise `wait`.

    The query is bin/fm-pr-merge.sh's. An unreadable answer, a PR still queued and a PR that has merged
    since the pass read it all wait: the next pass reads the forge again and finds the real state.
    """
    owner, repo, number = PR_URL.fullmatch(url).groups()
    result = run(["gh", "api", "graphql", "-f",
                  "query=query($owner:String!,$repo:String!,$number:Int!){repository(owner:$owner,name:$repo)"
                  "{pullRequest(number:$number){state merged isInMergeQueue baseRefName}}}",
                  "-F", f"owner={owner}", "-F", f"repo={repo}", "-F", f"number={number}", "--jq",
                  '.data.repository.pullRequest | "state=" + (.state // ""), "merged=" + (.merged | tostring), '
                  '"queued=" + (.isInMergeQueue | tostring), "base=" + (.baseRefName // "")'])
    answer = result.stdout.splitlines() if result.returncode == 0 else []
    return "open" if {"state=OPEN", "merged=false", "queued=false"} <= set(answer) else "wait"


def checks_not_green(rollup):
    """(state, name) for each check that is not green, judged as bin/fm-pr-merge.sh judges it; None when unreadable.

    A status context is green only as SUCCESS. A check run is green as SUCCESS, NEUTRAL or SKIPPED; a
    non-green run of a name stays red unless every such run is completed, dated to the whole second and
    started before a green run of the same name.
    """
    problems, runs = [], {}
    for index, entry in enumerate(rollup):
        if not isinstance(entry, dict):
            return None
        if entry.get("__typename") == "CheckRun":
            name = entry.get("name") or ""
            started = entry.get("startedAt")
            runs.setdefault((name, -1) if name else ("", index), []).append({
                "name": name or "(unnamed check)", "completed": entry.get("status") == "COMPLETED",
                "ok": entry.get("status") == "COMPLETED" and entry.get("conclusion") in ("SUCCESS", "NEUTRAL", "SKIPPED"),
                "at": started if isinstance(started, str) and re.fullmatch(r"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ", started) else None})
        elif entry.get("state") != "SUCCESS":
            problems.append(("pending" if entry.get("state") in ("PENDING", "EXPECTED") else "failed",
                             entry.get("context") or "(unnamed check)"))
    for group in runs.values():
        reds = [run_ for run_ in group if not run_["ok"]]
        greens = [run_["at"] for run_ in group if run_["ok"] and run_["at"]]
        if reds and (not greens or any(not r["completed"] or r["at"] is None for r in reds) or max(r["at"] for r in reds) >= max(greens)):
            problems.append(("pending" if any(not r["completed"] for r in reds) else "failed", reds[0]["name"]))
    return problems


def required_contexts(url, base):
    """(names, why): the contexts the base branch requires, from classic protection and active rulesets; why when unreadable."""
    owner, repo, _ = PR_URL.fullmatch(url).groups()
    segment = urllib.parse.quote(base, safe="")
    names, why = set(), ""

    def add(context):
        nonlocal why
        if isinstance(context, str) and context:
            names.add(context)
        else:
            why = "a required check name is unreadable"

    branch = run(["gh", "api", f"repos/{owner}/{repo}/branches/{segment}"])
    try:
        payload = json.loads(branch.stdout) if branch.returncode == 0 else None
    except ValueError:
        payload = None
    if not isinstance(payload, dict) or not isinstance(payload.get("protected"), bool):
        why = "the branch protection summary could not be read"
    elif payload["protected"]:
        required = (payload.get("protection") or {}).get("required_status_checks")
        if not isinstance(required, dict):
            why = "the branch protection summary could not be read"
        else:
            for item in required.get("checks") or []:
                add(item.get("context") if isinstance(item, dict) else None)
            for context in required.get("contexts") or []:
                add(context)
    rules = run(["gh", "api", "--paginate", f"repos/{owner}/{repo}/rules/branches/{segment}"])
    if rules.returncode != 0:
        if "Upgrade to GitHub Pro or make this repository public" not in rules.stderr:
            why = "the branch rules could not be read"
        return names, why
    decoder, text, index = json.JSONDecoder(), rules.stdout, 0
    try:
        while index < len(text):
            if text[index].isspace():
                index += 1
                continue
            page, index = decoder.raw_decode(text, index)
            for rule in page if isinstance(page, list) else [None]:
                if not isinstance(rule, dict):
                    raise ValueError("rules payload is unreadable")
                if rule.get("type") == "required_status_checks":
                    for item in (rule.get("parameters") or {}).get("required_status_checks") or []:
                        add(item.get("context") if isinstance(item, dict) else None)
    except ValueError:
        why = "the branch rules could not be read"
    return names, why


def uses_project_gate(url):
    return url.lower().startswith("https://github.com/mrgtv-love/firstmate/pull/")


def ready_reason(url, view):
    """Only review inputs are needed to begin a parallel review."""
    if str(view.get("state", "")).upper() != "OPEN":
        return "pull request is not open"
    if view.get("isDraft") is not False:
        return "pull request is a draft"
    if uses_project_gate(url):
        return None
    return ci_reason(url, view)


def ci_reason(url, view):
    if view.get("mergeable") != "MERGEABLE":
        return f"pull request is {view.get('mergeable') or 'not mergeable'}"
    if not uses_project_gate(url) and view.get("mergeStateStatus") not in GREEN_STATES:
        return f"forge merge state is {view.get('mergeStateStatus') or 'unreadable'}, not green"
    rollup = view.get("statusCheckRollup")
    problems = checks_not_green(rollup) if isinstance(rollup, list) else None
    if problems is None:
        return "check rollup unreadable"
    for state, name in problems:
        return f"a check is still pending: {name}" if state == "pending" else f"check {name} is not green"
    if uses_project_gate(url):
        # Protection and additional required contexts are checked by the merge
        # command. A working base need not advertise any required contexts.
        proof = run([sys.executable, str(BIN / "fm_pr_gate.py"), url.rsplit("/", 1)[1],
                     view["headRefOid"], view.get("baseRefName") or ""])
        if proof.returncode:
            return proof.stderr.strip()[:320] or "PR Gate evidence unavailable"
        return None
    required, why = required_contexts(url, view.get("baseRefName") or "main")
    if why:
        return f"required checks unreadable: {why}"
    reported = {entry.get("name") or entry.get("context") for entry in rollup if isinstance(entry, dict)}
    for context in sorted(required - reported):
        return f"required check {context} has not reported"
    return None


def runner_path(home):
    """(path, why not): FM_REVIEW_RUNNER, else config/review-runner's first non-comment line; unset is off."""
    path = os.environ.get("FM_REVIEW_RUNNER", "").strip()
    if not path:
        try:
            lines = (home.config / "review-runner").read_text(encoding="utf-8").splitlines()
        except FileNotFoundError:
            lines = []
        except (OSError, UnicodeError):
            return None, "config/review-runner is unreadable"
        path = next((line.strip() for line in lines if line.strip() and not line.lstrip().startswith("#")), "")
        if path == "off":
            return None, "config/review-runner is off"
    if not path:
        return None, "FM_REVIEW_RUNNER and config/review-runner are both unset"
    if not os.path.isabs(path):
        return None, f"{path} is not an absolute path"
    if not (os.path.isfile(path) and os.access(path, os.X_OK)):
        return None, f"{path} is not an executable file"
    return path, ""


def reviewable(meta):
    """Whether a pass acts on this task record: a ship in a PR mode that records a GitHub pr=."""
    return (meta is not None and meta.get("kind") == "ship" and meta.get("mode") in ("no-mistakes", "direct-PR")
            and bool(PR_URL.fullmatch(meta.get("pr", ""))))


def runner_check(home):
    """The session-start diagnostic for bin/fm-bootstrap.sh: None, or why this home's registered PRs get no read.

    Automatic review is a per-home opt-in, so a home with no runner setting, or one reading `off`, gets no
    diagnostic. A runner setting that cannot run (unreadable, relative, or not executable) while registered
    ship PRs exist is reported besides the per-head event and wake a pass records.
    """
    path, why = runner_path(home)
    if path or why in ("FM_REVIEW_RUNNER and config/review-runner are both unset", "config/review-runner is off"):
        return None
    tasks = sorted(path.stem for path in home.state.glob("*.meta") if reviewable(read_meta(home, path.stem)))
    if not tasks:
        return None
    named = ", ".join(tasks[:5]) + (f" and {len(tasks) - 5} more" if len(tasks) > 5 else "")
    return (f"review runner unavailable: {why}; {len(tasks)} registered ship PR(s) get no automatic review ({named}); "
            "name an absolute executable runner in FM_REVIEW_RUNNER or config/review-runner")


def candidate_models(home):
    try:
        rules = json.loads((home.config / "crew-dispatch.json").read_text(encoding="utf-8")).get("rules", [])
    except (OSError, ValueError, AttributeError):
        return None, "config/crew-dispatch.json is unreadable"
    matching = [r for r in rules if isinstance(r, dict) and str(r.get("when", "")).startswith(RULE_PREFIX)]
    if len(matching) != 1:
        return None, f"config/crew-dispatch.json has {len(matching)} rules for '{RULE_PREFIX}', not exactly one"
    tiers = []
    for tier in ("use", "fallback"):
        entries = matching[0].get(tier) or []
        tiers.append([e["model"] for e in entries if isinstance(e, dict) and isinstance(e.get("model"), str)])
    return tiers, ""


def choose_reader(tiers, tried, needs, prefer):
    """(model, needs it covers) for the next read; None when no untried known model covers any owed need.

    needs maps each owed need to the families its reader must lie outside. prefer lists family sets best
    first (the plan's prefer_outside): a model outside the first set is taken before one outside the next,
    and any covering model comes last. Within one step the first tier's model covering most is taken,
    rule order breaking a tie.
    """
    for outside in [*prefer, set()]:
        for models in tiers:
            best = None
            for model_id in models:
                fam = family(model_id)
                if model_id in tried or fam == "unknown" or fam in outside:
                    continue
                covers = sorted(need for need, excluded in needs.items() if fam not in excluded)
                if covers and (best is None or len(covers) > len(best[1])):
                    best = (model_id, covers)
            if best:
                return best
    return None


def owed(plan):
    """The (group, family, reader_outside) reads a plan still owes; a recorded read that removes none counted for nothing."""
    return {(item["group"], fam, tuple(item.get("reader_outside", ())) if fam == "unknown" else ())
            for item in plan["uncovered"] for fam in item["families"]}


def author_plan(home, task, url, sha, base):
    result = run([sys.executable, str(BIN / "fm-review-record.py"), "plan", "--pr", url, "--head", sha,
                  "--task", task, "--base", base], home)
    try:
        plan = json.loads(result.stdout)
    except ValueError:
        return None, "the review record owner returned no plan"
    if not isinstance(plan, dict) or plan.get("ok") is not True:
        message = (plan.get("error") or {}).get("message") if isinstance(plan, dict) else None
        return None, f"review plan unavailable: {str(message or result.stdout.strip())[:200]}"
    return plan, ""


def ensure_objects(meta, sha, base):
    worktree = meta.get("worktree", "")
    if not worktree or not os.path.isdir(worktree):
        return
    missing = [ref for ref in (base, sha)
               if run(["git", "-C", worktree, "cat-file", "-e", f"{ref}^{{commit}}"]).returncode]
    if missing:
        run(["git", "-C", worktree, "fetch", "--quiet", "origin", *missing])


def verify(home, task, url, sha, base):
    result = run([sys.executable, str(BIN / "fm-review-record.py"), "verify", "--pr", url, "--head", sha,
                  "--task", task, "--base", base, "--json"], home)
    try:
        return json.loads(result.stdout)
    except ValueError:
        return {"ok": False, "error": {"kind": "unavailable", "message": result.stdout.strip() or result.stderr.strip()}}


def latest_review(home, url):
    result = run([sys.executable, str(BIN / "fm-review-record.py"), "latest", "--pr", url], home)
    try:
        return (json.loads(result.stdout) or {}).get("review")
    except ValueError:
        return None


def parse_report(path, sha):
    """(verdict, facts, protected, problem): problem is None for a usable report.

    A report whose exact first line names this head keeps its verdict even when a later part is
    unusable, so a FAIL is never mistaken for a read that said nothing. protected is "no",
    "yes - <why>", "missing" or "malformed".
    """
    try:
        raw = Path(path).read_bytes()
    except OSError:
        return None, {}, None, "no readable report"
    first = re.fullmatch(rb"VERDICT: (PASS|FAIL|INCOMPLETE) head=([0-9a-f]{40}|[0-9a-f]{64})", raw.partition(b"\n")[0])
    if not first:
        return None, {}, None, "first line is not exactly 'VERDICT: <PASS|FAIL|INCOMPLETE> head=<head>'"
    verdict, named = first.group(1).decode(), first.group(2).decode()
    if named != sha:
        return None, {}, None, f"report names head {named}, not {sha}"
    try:
        lines = [line for line in raw.partition(b"\n")[2].decode("utf-8").splitlines() if line.strip()]
    except UnicodeError:
        return verdict, {}, None, "the report is not UTF-8"
    if not lines or lines[-1].strip() != f"VERDICT: {verdict}":
        return verdict, {}, None, "last line does not repeat the first line's verdict"
    facts = {}
    for key, phrase in FACTS:
        answers = set()
        for line in lines[:-1]:
            match = re.search(phrase + r"[\s:|*_`()=\-–—]*\b(yes|no)\b", line, re.IGNORECASE)
            if match:
                answers.add(match.group(1).lower())
        if len(answers) == 1:
            facts[key] = answers.pop()
    named_lines = [line.strip() for line in lines[:-1] if re.match(r"\W*protected class\b", line, re.IGNORECASE)]
    answer = re.fullmatch(r"Protected class: (yes|no) - (\S.*)", named_lines[0]) if len(named_lines) == 1 else None
    if answer:
        protected = "no" if answer.group(1) == "no" else f"yes - {answer.group(2)}"
    else:
        protected = "malformed" if named_lines else "missing"
    return verdict, facts, protected, None


def dod_item_ids(texts):
    """(ids, problem): ids maps each Definition Of Done item id in texts ((text, inline|file) pairs) to its {tier, stage}
    as fm_dod_item_ids reads them, and problem is None or why the contract cannot be read whole.

    Any source whose parse reports a problem (status 2, with or without ids of its own) makes a contract that names ids
    unreadable, named by the first problem reported, so a PASS is never checked against a subset of the items, even when
    another source supplies the ids. A contract that names no id at all is `contract has no DoD item ids`, followed by
    that first problem when a parse reported one, so a failed or malformed read is never taken for an empty contract.
    When two sources name one id, mandatory wins over supporting and a stage due now over after-merge.
    """
    ids, problem, script = {}, None, '. "$1/fm-dod-lib.sh" || exit 3; fm_dod_item_ids "$2" "$3"'
    for text, scope in texts:
        done = run(["bash", "-c", script, "fm-pr-auto-review", str(BIN), text, scope])
        if done.returncode == 2 and problem is None:
            problem = next((line.strip() for line in done.stderr.splitlines() if line.strip()), "a problem it did not name")[:200]
        if done.returncode not in (0, 1, 2):
            return ids, "the Definition Of Done reader (bin/fm-dod-lib.sh) failed"
        for line in done.stdout.splitlines():
            parts = line.split(" ", 2)
            if len(parts) != 3:
                continue
            tier, stage, ident = parts
            known = ids.setdefault(ident, {"tier": tier, "stage": stage})
            if tier == "mandatory":
                known["tier"] = tier
            if stage == "now":
                known["stage"] = stage
    if problem is None:
        return ids, None
    return ids, f"Definition Of Done has a malformed item: {problem}" if ids else f"contract has no DoD item ids: {problem}"


def dod_grades(path, ids):
    """(problem, planned): problem is None when the report grades every id once and every mandatory id as its stage allows.

    A grade is a line `DoD <id>: <grade>` with one of GRADES. A mandatory id due now must be Passed, a mandatory id
    the contract marks `Stage: after-merge` may also be Planned, and a supporting id may carry any grade. planned
    lists the ids graded Planned. This checks the report's form against the contract, not its substance.
    """
    if not ids:
        return "the read has no recorded Definition Of Done item ids", []
    try:
        lines = Path(path).read_text(encoding="utf-8").splitlines()[1:]
    except (OSError, UnicodeError):
        return "the report is unreadable", []
    problems, planned = [], []
    for ident, item in ids.items():
        line = re.compile(rf"\W*DoD\s+[*_`]*{re.escape(ident)}[*_`]*\s*[:|][\s*_`]*({'|'.join(GRADES)})\b", re.IGNORECASE)
        found = [match.group(1).capitalize() for match in map(line.match, lines) if match]
        allowed = {"Passed", "Planned"} if item.get("stage") == "after-merge" else {"Passed"}
        if not found:
            problems.append(f"{ident} is not graded")
        elif len(found) > 1:
            problems.append(f"{ident} is graded more than once ({', '.join(found)})")
        elif item.get("tier") != "supporting" and found[0] not in allowed:
            problems.append(f"mandatory {ident} ({'after-merge' if len(allowed) > 1 else 'due now'}) is {found[0]}")
        elif found[0] == "Planned":
            planned.append(ident)
    return (f"PASS report does not pass every DoD item: {'; '.join(problems)}" if problems else None), planned


def verified_skill_receipt_sha256(report, outcome):
    """Return (sha256, error) for the read's verified session-record.jsonl skill receipt.

    When the runner emitted a skill-receipt-sha256 line on stdout, session-record.jsonl beside the
    report must exist as a non-empty regular file whose sha256 matches that digest. When a custom
    runner omitted the stdout line, a non-empty regular session-record.jsonl beside the report is
    hashed directly. Any missing, empty, symlinked, malformed, or mismatched receipt returns an error.
    """
    if outcome.get("skill_receipt_invalid"):
        return None, "the runner printed a malformed or conflicting skill-receipt-sha256 line"
    emitted = outcome.get("skill_receipt_sha256")
    if emitted is not None and not (isinstance(emitted, str) and re.fullmatch(r"[0-9a-f]{64}", emitted)):
        return None, "the runner recorded a malformed skill_receipt_sha256"
    receipt_path = Path(report).parent / "session-record.jsonl"
    if not receipt_path.is_file() or receipt_path.is_symlink():
        return None, "missing session-record.jsonl skill receipt beside the report"
    try:
        data = receipt_path.read_bytes()
    except OSError:
        return None, "session-record.jsonl skill receipt is unreadable"
    if not data.strip():
        return None, "session-record.jsonl skill receipt is empty"
    actual = hashlib.sha256(data).hexdigest()
    if emitted is not None and actual != emitted:
        return None, f"session-record.jsonl sha256 ({actual[:12]}) does not match runner skill-receipt-sha256 ({emitted[:12]})"
    return actual, None


def read_status(att):
    """'running' while the detached reader holds its lock, 'done' once it wrote its result, else why it ended without one."""
    adir = Path(att["dir"]).parent / (Path(att["dir"]).name + ".run")
    if (adir / "result.json").exists():
        return "done"
    try:
        with open(adir / "lock", "a+") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
            # The reader writes its result before it lets go of the lock, so look again.
            return "done" if (adir / "result.json").exists() else "the read ended without a result"
    except BlockingIOError:
        return "running"
    except OSError:
        return "the read left no lock or result"


def retire(side, live):
    """Mark every ended read of a head that is no longer live as returned, unrecorded and unreported."""
    for sha, head in side.data["heads"].items():
        for att in head["attempts"].values() if sha != live else ():
            if att["state"] == "requested" and read_status(att) != "running":
                att.update(state="returned", reason="the head was superseded before the read ended")


def collect(home, task, url, sha, base, side, meta):
    """Fold the live head's finished reads into the sidecar and record their verdicts; True while one is still outstanding."""
    head = side.head(sha)
    outstanding = False

    def burn(att, model_id, text, reason, key=None, wake=None):
        att.update(state="failed", reason=reason)
        emit(home, task, side, sha, key or f"failed:{model_id}", text, wake)

    def stand_failed(att, actual, report, why=""):
        att["state"] = "returned" if why else "recorded"
        head["outcome"] = {"kind": "fail", "detail": report}
        phase(side, sha, "fail", f"report {report}")
        ran = f"; the runner exited {att['exited']}" if att.get("exited") else ""
        dod_id = (meta or {}).get("dod_id", "").strip()
        if report:
            worktree = (meta or {}).get("worktree", "")
            tree_proc = run(["git", "-C", worktree, "rev-parse", "--verify", f"{sha}^{{tree}}"]) if worktree and os.path.isdir(worktree) else None
            tree_sha = tree_proc.stdout.strip() if tree_proc and tree_proc.returncode == 0 else ""
            receipt_sha = "0" * 64
            rec_file = Path(report).parent / "session-record.jsonl"
            if rec_file.is_file() and not rec_file.is_symlink():
                try:
                    receipt_sha = hashlib.sha256(rec_file.read_bytes()).hexdigest()
                except OSError:
                    receipt_sha = "0" * 64
            reader_name = actual.split(",")[0].strip() or "unknown"
            diff_file = Path(report).parent / "pr.diff"
            if dod_id and (BIN / "fm-dod-registry.py").is_file() and SHA.fullmatch(tree_sha):
                rec_out = run([
                    sys.executable, str(BIN / "fm-dod-registry.py"), "record-outcome",
                    "--dod-id", dod_id,
                    "--verdict", "FAIL",
                    "--repo", (meta or {}).get("project", "") or url,
                    "--commit-sha", sha,
                    "--surface-tree-sha", tree_sha,
                    "--pr-url", url,
                    "--reader-model", reader_name,
                    "--isolated",
                    "--skill-receipt-sha256", receipt_sha,
                    "--report-path", report,
                    "--diff-path", str(diff_file),
                    "--serialize-fixture",
                    "--json",
                ], home)
                if rec_out.returncode != 0:
                    err_detail = (rec_out.stderr.strip() or rec_out.stdout.strip() or f"exit {rec_out.returncode}")[:180]
                    why = f"{why}; dod-registry capture failed: {err_detail}" if why else f"dod-registry capture failed: {err_detail}"
            else:
                # Serialize a Criterion 6 regression fixture even when the task has no registered dod_id.
                try:
                    fx_dir = home.data / "regression-fixtures"
                    fx_dir.mkdir(mode=0o755, parents=True, exist_ok=True)
                    rep_excerpt = Path(report).read_text(encoding="utf-8", errors="replace")[:8192] if Path(report).is_file() else ""
                    diff_excerpt = diff_file.read_text(encoding="utf-8", errors="replace")[:8192] if diff_file.is_file() else ""
                    fx_doc = {
                        "schema_version": "fm-regression-fixture.v1",
                        "dod_id": dod_id or f"task:{task}",
                        "contract": {"contract_path": (meta or {}).get("contract", ""), "contract_sha256": "", "stage": "implementation", "criteria_manifest": []},
                        "input_state": {"repo": (meta or {}).get("project", "") or url, "commit_sha": sha, "surface_tree_sha": tree_sha, "pr_url": url, "diff_excerpt": diff_excerpt},
                        "bad_output": {"verdict": "FAIL", "grades": {}, "failure_fingerprints": sorted(set(re.findall(r"\bCV-(?:0[1-9]|1[0-5])\b", rep_excerpt))), "reader_model": reader_name, "skill_receipt_sha256": receipt_sha, "report_excerpt": rep_excerpt},
                        "override_reason": "",
                        "created_at": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
                    }
                    raw_fx = (json.dumps(fx_doc, indent=2, sort_keys=True) + "\n").encode("utf-8")
                    tag = hashlib.sha256(raw_fx).hexdigest()[:10]
                    fx_dest = fx_dir / f"{re.sub(r'[^A-Za-z0-9._-]', '_', task)}-{sha[:12]}-fail-{tag}.json"
                    if not fx_dest.exists():
                        tmp_fx = fx_dest.with_name(f".{fx_dest.name}.{os.getpid()}.tmp")
                        tmp_fx.write_bytes(raw_fx)
                        os.chmod(str(tmp_fx), 0o444)
                        os.replace(str(tmp_fx), str(fx_dest))
                except OSError as exc:
                    why = f"{why}; regression fixture capture failed: {exc}" if why else f"regression fixture capture failed: {exc}"
        emit(home, task, side, sha, "fail", f"fail: {sha[:12]} read by {actual}, report {report}" + (f" (not recorded: {why})" if why else "") + ran,
             f"FAIL at {sha[:12]} read by {actual}; findings are in {report}{ran}")

    for model_id, att in sorted(head["attempts"].items(), key=lambda item: item[1]["at"]):
        if att["state"] != "requested":
            continue
        status = read_status(att)
        if status == "running":
            outstanding = True
            phase(side, sha, "reading", f"{sha[:12]} by {model_id}")
            continue
        if status != "done":
            att.update(state="failed", reason=status)
            emit(home, task, side, sha, f"failed:{model_id}", f"read of {sha[:12]} by {model_id} failed: {status}")
            continue
        result_path = Path(att["dir"]).parent / (Path(att["dir"]).name + ".run") / "result.json"
        try:
            outcome = json.loads(result_path.read_text(encoding="utf-8"))
        except (OSError, ValueError):
            outcome = {}
        served = outcome.get("served_models")
        if not isinstance(served, list):  # a result written before every served model was kept
            served = [outcome["served_model"]] if outcome.get("served_model") else []
        named = ", ".join(served) or model_id
        report = outcome.get("report") or ""
        verdict, facts, protected, problem = parse_report(report, sha) if report else (None, {}, None, "the runner wrote no report")
        quota = " (usage limit reached)" if "usage_limit_reached" in str(outcome.get("tail", "")) else ""
        exited = outcome.get("rc", 0)
        att["exited"] = exited
        if exited != 0 and verdict != "FAIL":
            # A failed run is a failed read even when it left a report: burn the model, the next one is asked.
            burn(att, model_id, f"read of {sha[:12]} by {named} failed: the runner exited {exited}{quota}", f"the runner exited {exited}{quota}")
            continue
        if problem and verdict == "FAIL":
            stand_failed(att, named, report, problem)
            continue
        if problem:
            burn(att, model_id, f"read of {sha[:12]} by {named} unusable: {problem}{quota}", problem + quota)
            continue
        if not served:
            # No model can be named, so no family can be judged: the read is unusable and the next model is asked.
            why = "the runner printed no 'served-model:' line"
            if verdict == "FAIL":
                stand_failed(att, model_id, report, why)
            else:
                burn(att, model_id, f"read of {sha[:12]} requested from {model_id} unusable: {why}{quota}", why + quota)
            continue
        att.update(report=report, verdict=verdict, actual_models=served, exited=exited)
        if verdict == "INCOMPLETE":
            att["state"] = "returned"
            head["outcome"] = {"kind": "incomplete", "detail": report}
            phase(side, sha, "held", f"review INCOMPLETE, report {report}")
            emit(home, task, side, sha, "incomplete", f"held: review INCOMPLETE at {sha[:12]} by {named}, report {report}",
                 f"INCOMPLETE read of {sha[:12]} by {named}; missing evidence or decision is in {report}")
            continue
        if len(facts) < 3:
            if verdict == "FAIL":
                stand_failed(att, named, report, "the report states no clear yes or no for every fact")
            else:
                names = ", ".join(k for k, _ in FACTS if k not in facts)
                reason = f"PASS report states no clear yes or no for: {names}"
                burn(att, model_id, f"read of {sha[:12]} by {named} unusable: {reason}", reason)
            continue
        if verdict == "PASS" and protected in ("missing", "malformed"):
            # The reader is asked again for the line; a second read without it is unusable and the next model is asked.
            reason = f"the 'Protected class:' line is {protected}"
            if att.get("reasked"):
                burn(att, model_id, f"read of {sha[:12]} by {named} unusable: {reason} again", f"{reason} again")
            else:
                att.update(state="reask", reason=reason)
                emit(home, task, side, sha, f"reask:{model_id}", f"read of {sha[:12]} by {named}: {reason}; asking {model_id} again for it")
            continue
        dod_verified = False
        receipt_sha = None
        if verdict == "PASS":
            reason, planned = dod_grades(report, att.get("dod"))
            if reason:
                burn(att, model_id, f"read of {sha[:12]} by {named} unusable: {reason}", reason)
                continue
            dod_verified = True
            receipt_sha, receipt_err = verified_skill_receipt_sha256(report, outcome)
            if receipt_err:
                burn(att, model_id, f"read of {sha[:12]} by {named} unusable: {receipt_err}", receipt_err)
                continue
        else:
            planned = []
        plan, why = author_plan(home, task, url, sha, base)
        if plan is None:
            if verdict == "FAIL":
                stand_failed(att, named, report, why)
            else:
                burn(att, model_id, f"held: cannot record the PASS of {sha[:12]}: {why}", why, f"plan:{why}", f"cannot record the PASS of {sha[:12]}: {why}")
            continue
        if verdict == "PASS" and plan.get("uncovered"):
            served_fams = [family(m) for m in served]
            if any(sf != family(model_id) for sf in served_fams):
                prefer = [set().union(*(item["prefer_outside"][step] for item in plan["uncovered"])) for step in (0, 1)]
                needs = {}
                for item in plan["uncovered"]:
                    for fam in item["families"]:
                        if fam != "unknown":
                            needs[fam] = needs.get(fam, set()) | set(item["known_reader_outside"][fam])
                        elif "reader_outside" in item:
                            needs[f"unknown:{item['group']}"] = set(item["reader_outside"])
                could_cover = any(sf != "unknown" and any(sf not in excluded for excluded in needs.values()) for sf in served_fams)
                if could_cover and all(any(sf in outside for outside in prefer) for sf in served_fams):
                    tiers, why_tiers = candidate_models(home)
                    if not tiers:
                        reason = f"cannot verify reader preference after {model_id} switched to {named}: {why_tiers}"
                        burn(att, model_id, f"held: {reason}", reason, f"prefer:{why_tiers}", f"{reason} at {sha[:12]}")
                        continue
                    tried_after = set(head["attempts"]) | {model_id}
                    if any(
                        all(sf in outside for sf in served_fams) and any(
                            cand not in tried_after and family(cand) != "unknown" and family(cand) not in outside
                            and any(family(cand) not in excluded for excluded in needs.values())
                            for models in tiers for cand in models
                        )
                        for outside in prefer
                    ):
                        reason = f"served model {named} ({','.join(sorted(set(served_fams)))}) bypassed reader preference while an untried preferred reader remains"
                        burn(att, model_id, f"read of {sha[:12]} requested from {model_id} served by {named} rejected: {reason}", reason)
                        continue
        if len(served) == 1:
            # The reader read the whole diff, so its verdict names every group; the record owner alone judges what it covers.
            covered = sorted(plan["groups"])
        else:
            covered = covered_groups(plan["groups"], [family(m) for m in served])
            if not covered and verdict == "PASS":
                reason = f"reader families {','.join(sorted({family(m) for m in served}))} cover none of the author groups"
                burn(att, model_id, f"read of {sha[:12]} by {named} covers nothing: {reason}", reason)
                continue
            # A FAIL counts whatever the reader's family, so it names every group it read.
            covered = covered or sorted(plan["groups"])
        # One row per served model, each naming the groups covered by the read.
        groups = {g: sorted({a["model"] for a in authors}) for g, authors in plan["groups"].items()}
        why = ""
        recorded_now = False
        worktree = (meta or {}).get("worktree", "")
        in_scope_snap = None
        if verdict == "PASS":
            in_scope_snap = verify_non_repair_readiness(
                home, task, url, sha, base, side, meta, None,
                author_families={a["family"] for gl in (plan.get("groups") or {}).values() for a in gl if isinstance(a, dict) and a.get("family")},
                freeze=True,
            )
            if not in_scope_snap["ok"]:
                reason = in_scope_snap["error"]
                phase(side, sha, "held", f"review pack not built: {reason[:200]}")
                emit(home, task, side, sha, f"pack:{reason[:120]}", f"held: review pack not built for {sha[:12]}: {reason}",
                     f"review pack not built for {sha[:12]}: {reason}")
                continue
        if verdict == "PASS" and in_scope_snap and in_scope_snap.get("in_scope"):
            snap_nonce = in_scope_snap["snapshot_nonce"]
            snap_sha = in_scope_snap["snapshot_sha256"]
            orig_lines = Path(report).read_text(encoding="utf-8", errors="replace").splitlines()
            snap_marker = f"<!-- verified-snapshot: {snap_sha} nonce={snap_nonce} -->"
            if len(orig_lines) >= 2:
                final_lines = [orig_lines[0], snap_marker, *orig_lines[1:]]
            else:
                final_lines = [*orig_lines, snap_marker]
            report_bytes = ("\n".join(final_lines) + "\n").encode("utf-8")
            final_report_path = home.state / f"{task}.readiness-verified" / sha / f"review-{slug(model_id)}-{snap_nonce}.md"
            already = recorded_readers(home, url, sha, str(final_report_path), verdict)

            def build_collect_cmds(frep_path):
                cmds = []
                for served_model in served:
                    if served_model in already:
                        continue
                    command = [sys.executable, str(BIN / "fm-review-record.py"), "review", "--pr", url, "--head", sha,
                               "--verdict", verdict, "--reader-model", served_model, "--author-groups", json.dumps(groups),
                               "--covered-groups", json.dumps(covered), "--report", frep_path]
                    if dod_verified:
                        command.append("--dod-grades-verified")
                    if receipt_sha:
                        command += ["--skill-receipt-sha256", receipt_sha]
                    for key, _ in FACTS:
                        command += [f"--{key.replace('_', '-')}", facts[key]]
                    cmds.append(command)
                return cmds

            recorded_now = any(sm not in already for sm in served)
            ok_tx, status_tx, detail_tx = _commit_snapshot_pass_review(
                home, task, url, sha, base, worktree, in_scope_snap, final_report_path, report_bytes, build_collect_cmds
            )
            if not ok_tx:
                if status_tx == "revoked":
                    att.update(state="returned", reason=detail_tx)
                    phase(side, sha, "held", f"readiness snapshot drift during PASS commit: {detail_tx[:180]}")
                    emit(home, task, side, sha, f"revoked:{sha[:12]}", f"held: {detail_tx[:200]}", f"{detail_tx} at {sha[:12]}")
                    outstanding = True
                else:
                    burn(att, model_id, f"read of {sha[:12]} by {named} unusable: {detail_tx}", detail_tx, "record:PASS",
                         f"could not record the PASS of {sha[:12]} by {named}: {detail_tx}")
                continue
            report = str(final_report_path)
            att["report"] = report
        else:
            already = recorded_readers(home, url, sha, report, verdict)
            for served_model in served:
                if served_model in already:
                    continue
                recorded_now = True
                command = [sys.executable, str(BIN / "fm-review-record.py"), "review", "--pr", url, "--head", sha,
                           "--verdict", verdict, "--reader-model", served_model, "--author-groups", json.dumps(groups),
                           "--covered-groups", json.dumps(covered), "--report", report]
                if verdict == "PASS":
                    if dod_verified:
                        command.append("--dod-grades-verified")
                    if receipt_sha:
                        command += ["--skill-receipt-sha256", receipt_sha]
                for key, _ in FACTS:
                    command += [f"--{key.replace('_', '-')}", facts[key]]
                recorded = run(command, home)
                if recorded.returncode != 0:
                    why = f"the record owner did not record it: {(recorded.stdout or recorded.stderr).strip()[:200]}"
                    break
            if why:
                if verdict == "FAIL":
                    stand_failed(att, named, report, why)
                else:
                    burn(att, model_id, f"read of {sha[:12]} by {named} unusable: {why}", why, "record:PASS",
                         f"could not record the PASS of {sha[:12]} by {named}: {why}")
                continue
        if verdict == "FAIL":
            stand_failed(att, named, report)
            continue
        # The plan already holds a PASS an earlier pass recorded, so only a PASS recorded now is judged:
        # one that removed no owed read is burned.
        after = author_plan(home, task, url, sha, base)[0] if recorded_now else None
        if after is not None and owed(plan) and not owed(plan) - owed(after):
            reason = f"its recorded PASS (reader family {','.join(sorted({family(m) for m in served}))}) leaves every owed read owed"
            burn(att, model_id, f"read of {sha[:12]} by {named} covers nothing: {reason}", reason)
            continue
        att["state"] = "recorded"
        if planned:
            att["planned"] = planned
        planned_note = f"; Planned, evidence still owed: {', '.join(planned)}" if planned else ""
        emit(home, task, side, sha, f"recorded:{named}", f"verdict recorded: PASS for {sha[:12]} by {named}, report {report}{planned_note}")
    side.save()
    return outstanding


def covered_groups(groups, reader_families):
    """The author groups a read counts toward, judged on the family of every model that served it.

    One served model keeps the plan's rule: a group counts when some author's family is not the reader's, and
    the verifier then applies its own per-family rule. A read several models served counts only toward groups of
    known authors that no serving family shares, so every row recorded for it is independent of every author.
    """
    if len(reader_families) == 1:
        return sorted(g for g, authors in groups.items() if any(a["family"] != reader_families[0] for a in authors))
    if "unknown" in reader_families:
        return []
    return sorted(g for g, authors in groups.items()
                  if authors and not {a["family"] for a in authors} & ({"unknown"} | set(reader_families)))


def recorded_readers(home, url, sha, report, verdict):
    """Reader models already recorded for this exact report, so a repeated pass records none of them twice."""
    record = load_record_module()
    try:
        with record.ledger(False, home.home) as fd:
            _, rows = record.newest(fd, record.canonical_pr(url))
    except (record.RecordError, OSError, ValueError):
        return set()
    return {row.get("reader_model") for row in rows if row.get("kind") == "review" and row.get("head") == sha
            and row.get("report") == report and row.get("verdict") == verdict}


def brief_dod(brief):
    """(present, span, pointer) for the brief's Definition Of Done, read by bin/fm-dod-lib.sh, the one owner of that section.

    present: the `## Definition Of Done (task)` heading exists outside a fence. span: that section's body.
    pointer: the task contract its unfenced in-section `contract=<absolute path>` line names, if any.
    Returns a string instead when no Definition Of Done can be named: the contract line problem
    fm_brief_contract reports (conflicting or relative lines), a retired `DoD file:` line with no
    contract line, or the reader's own failure. The caller
    reports it as a missing source.
    """
    script = ('. "$1/fm-dod-lib.sh" || exit 3; fm_brief_heading_present "$2" "$FM_TASK_DOD_SECTION_TITLE" || exit 4; '
              'rc=0; contract=$(fm_brief_contract "$2") || rc=$?; '
              'case $rc in 0) ;; 1) contract= ;; *) printf "%s" "$contract"; exit 5 ;; esac; '
              'if [ -z "$contract" ] && fm_brief_heading_parse "$2" "$FM_TASK_DOD_SECTION_TITLE" unfenced-body | grep -q "^DoD file:"; then '
              'printf "retired DoD file: line; name the adopted contract on a contract= line"; exit 5; fi; '
              'printf "%s\\0" "$contract"; '
              'fm_brief_heading_body "$2" "$FM_TASK_DOD_SECTION_TITLE"')
    done = run(["bash", "-c", script, "fm-pr-auto-review", str(BIN), str(brief)])
    if done.returncode == 4:
        return False, "", ""
    if done.returncode == 5 and done.stdout.strip():
        return f"the brief's Definition Of Done ({done.stdout.strip()})"
    if done.returncode != 0 or "\0" not in done.stdout:
        return "the Definition Of Done reader (bin/fm-dod-lib.sh) failed"
    pointer, span = done.stdout.split("\0", 1)
    return True, span, pointer.strip()


def _snapshot_digest(path, include_mtime=False):
    """Return sha256 (plus ':mtime_ns' when include_mtime) of a regular non-symlink file, 'absent', or 'unreadable'."""
    p = Path(path)
    if not os.path.lexists(str(p)):
        return "absent"
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        fd = os.open(str(p), flags)
    except OSError:
        return "unreadable"
    try:
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return "unreadable"
        with os.fdopen(fd, "rb", closefd=True) as fh:
            fd = -1
            data = fh.read()
        digest = hashlib.sha256(data).hexdigest()
        return f"{digest}:{st.st_mtime_ns}" if include_mtime else digest
    except OSError:
        return "unreadable"
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def _verify_live_readiness_digests(home, task, record_dir, readiness_result, expected_scope):
    """Verify watched live readiness inputs (and timing mtime_ns) and task scope still match validated state."""
    expected = readiness_result.get("input_digests")
    config_path = readiness_result.get("config_path")
    if not isinstance(expected, dict) or not config_path:
        return "guard readiness gate failed: missing input_digests or config_path"
    scopes, scope_err = read_meta_all_scopes(home, task)
    if scope_err:
        return f"guard readiness gate failed: {scope_err} before dispatch"
    live_scope = scopes.get("guard_design_scope", "")
    if isinstance(expected_scope, dict):
        for k, ev in expected_scope.items():
            if scopes.get(k, "") != ev:
                return f"guard readiness inputs changed before dispatch: {k}"
    elif live_scope != expected_scope:
        return "guard readiness inputs changed before dispatch: guard_design_scope"
    all_paths = {
        "case_plan": (record_dir / "case-plan.json", False),
        "case_plan_md": (record_dir / "case-plan.md", False),
        "case_plan_sha": (record_dir / "case-plan.sha256", True),
        "eval_plan": (record_dir / "eval-plan.json", False),
        "eval_plan_sha": (record_dir / "eval-plan.sha256", True),
        "design": (record_dir / "design.md", False),
        "pre_code_check": (record_dir / "pre-code-check.md", True),
        "readiness": (record_dir / "readiness.json", False),
        "config": (Path(config_path), False),
    }
    changed = [
        name for name, exp_val in expected.items()
        if name in all_paths and _snapshot_digest(all_paths[name][0], all_paths[name][1]) != exp_val
    ]
    if changed:
        return f"guard readiness inputs changed before dispatch: {', '.join(sorted(changed))}"
    return None


def contract_text_with_brief(home, task, dod_texts=None):
    """(text, absent, brief_sha): same as contract_text plus exact sha256 of the packed brief.md bytes.

    A dod_texts list receives each Definition Of Done source it packs as (text, scope) for fm_dod_item_ids:
    the brief's own section as inline, a named or implicit DoD file as file.
    """
    brief = home.data / task / "brief.md"
    data_root = Path(os.path.realpath(home.data))
    brief_real = Path(os.path.realpath(brief)) if os.path.lexists(str(brief)) else None
    brief_dev_ino = None
    brief_sha = "absent"
    raw = b""
    text = ""
    if os.path.lexists(str(brief)):
        flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
        fd = -1
        try:
            fd = os.open(str(brief), flags)
            st = os.fstat(fd)
            if stat.S_ISREG(st.st_mode):
                brief_dev_ino = (st.st_dev, st.st_ino)
                with os.fdopen(fd, "rb", closefd=True) as fh:
                    fd = -1
                    raw = fh.read()
                brief_sha = hashlib.sha256(raw).hexdigest()
                text = raw.decode("utf-8", errors="replace")
            else:
                brief_sha = "unreadable"
        except OSError:
            brief_sha = "unreadable"
        finally:
            if fd >= 0:
                try:
                    os.close(fd)
                except OSError:
                    pass
    parts, absent, dod, pointer, seen = [], [], False, "", set()
    sources = [(f"dod/{task}.md", home.data / "dod" / f"{task}.md")]
    if text.strip():
        parts.append(f"<!-- brief.md -->\n{text}")
        seen.add(text)
        # Parse DoD from the exact snapshotted brief bytes (never rereading live brief.md).
        tmp_path = None
        try:
            with tempfile.NamedTemporaryFile(prefix="fm-brief-snap-", suffix=".md", delete=False) as tf:
                tf.write(raw)
                tmp_path = tf.name
            section = brief_dod(tmp_path)
        finally:
            if tmp_path:
                try:
                    os.unlink(tmp_path)
                except OSError:
                    pass
        pin = ((read_meta(home, task) or {}).get("contract") or "").rpartition("@")[0]
        if isinstance(section, str) and not pin:
            absent.append(section)
        else:
            present, span, pointer = (True, "", pin) if isinstance(section, str) else section
            pointer = pin or pointer
            dod = present and not pointer and bool(span.strip())
            if dod and dod_texts is not None:
                dod_texts.append((span, "inline"))
            target = Path(os.path.realpath(pointer)) if pointer else None
            if target is not None:
                if data_root in target.parents:
                    sources.insert(0, (f"contract {target.name}", target))
                else:
                    absent.append(f"contract {target.name} is outside data/")
    else:
        absent.append("brief.md")
    for name, path in sources:
        try:
            os.lstat(str(path))
        except (FileNotFoundError, NotADirectoryError):
            if name.startswith("contract "):
                absent.append(name)
            continue
        except OSError:
            # Never treat a permission/traversal error on a DoD parent directory as absent.
            absent.append(f"{name} is unreadable")
            continue
        try:
            if brief_real is not None and Path(os.path.realpath(path)) == brief_real:
                absent.append(f"{name} cannot alias brief.md")
                continue
        except OSError:
            pass
        # Open each DoD source ONCE and verify fstat(fd) identity against the captured brief
        # before accepting any bytes, eliminating any check-then-open alias swap window.
        sfd = -1
        body = ""
        try:
            sfd = os.open(str(path), os.O_RDONLY | getattr(os, "O_NONBLOCK", 0))
            st = os.fstat(sfd)
            if not stat.S_ISREG(st.st_mode):
                if name.startswith("contract "):
                    absent.append(name)
                elif not stat.S_ISDIR(st.st_mode):
                    absent.append(f"{name} is not a regular file")
                continue
            if brief_dev_ino is not None and (st.st_dev, st.st_ino) == brief_dev_ino:
                absent.append(f"{name} cannot alias brief.md")
                continue
            with os.fdopen(sfd, "rb", closefd=True) as fh:
                sfd = -1
                body = fh.read().decode("utf-8", errors="replace")
        except FileNotFoundError:
            if name.startswith("contract "):
                absent.append(name)
            continue
        except OSError:
            # Never silently omit an existing DoD source (explicit or implicit) when it cannot be read.
            absent.append(f"{name} is unreadable")
            continue
        finally:
            if sfd >= 0:
                try:
                    os.close(sfd)
                except OSError:
                    pass
        if not body.strip():
            if name.startswith("contract "):
                absent.append(name)
            continue
        dod = True
        if dod_texts is not None:
            dod_texts.append((body, "file"))
        if body not in seen:
            seen.add(body)
            parts.append(f"<!-- {name} -->\n{body}")
    if not dod:
        absent.append("a Definition Of Done (the brief's section, the contract it names, or dod/<task>.md)")
    for folder in (home.state / f"{task}.inbox" / "handled", home.state / f"{task}.inbox"):
        for message in sorted(folder.glob("*.msg")) if folder.is_dir() else []:
            body = message.read_text(encoding="utf-8", errors="replace").split("\n--\n", 1)[-1]
            parts.append(f"## Main ruling {message.name}\n{body}")
    return "\n\n".join(parts), absent, brief_sha


def contract_text(home, task):
    """(text, absent): the brief, its Definition Of Done and every steering message, which is what the reader judges against.

    absent names each required source that is missing or empty: the brief, at least one Definition Of
    Done and the contract the brief names. A Definition Of Done is the brief's own section, or the task
    contract its unfenced in-section `contract=<absolute path>` line names (which then replaces the
    section, as bin/fm-dod-lib.sh reads it), or data/dod/<task>.md. A pointer outside data/ is never read and is named in absent.
    An existing DoD source that cannot be read, or that is brief.md itself (by path or hard link),
    is also named in absent. Steering messages are optional.
    """
    text, absent, _ = contract_text_with_brief(home, task)
    return text, absent


def ci_text(sha, view):
    rows = [f"# CI evidence: check runs at head {sha}"]
    for entry in view.get("statusCheckRollup") or []:
        name = entry.get("name") or entry.get("context") or "(unnamed)"
        rows.append(f"- {name}: status={entry.get('status') or entry.get('state')} conclusion={entry.get('conclusion')}")
    return "\n".join(rows) + "\n"


def target_text(url, sha, view):
    """target.md: what the reader judges, as the forge reports it at the reviewed head, with the PR body verbatim."""
    def field(name):
        value = view.get(name)
        return value if isinstance(value, str) else f"(the forge returned no {name})"
    return "\n".join([
        "# Review target",
        "",
        f"- Pull request: {url}",
        f"- Head: {sha}",
        f"- Base: {field('baseRefName')} at {field('baseRefOid')}",
        f"- Title: {field('title')}",
        "",
        f"## Body at head {sha} (verbatim)",
        "",
        "",
    ]) + field("body") + "\n"


def copy_records(home, task, review_dir):
    """Copy data/<task>/records.md, Main's messages to the worker, into the pack when it is a regular file."""
    source = home.data / task / "records.md"
    try:
        if stat.S_ISREG(os.lstat(source).st_mode):
            (review_dir / "records.md").write_bytes(source.read_bytes())
            return
    except OSError:
        pass
    (review_dir / "records.md").unlink(missing_ok=True)


def prior_fail_streak(home, url, sha, side=None):
    """(failed_heads, latest_fail) for consecutive distinct prior heads that ended in FAIL before sha.

    Merges recorded review rows in state/review-records.jsonl with sidecar FAIL outcomes so
    unrecorded FAILs (for example reports whose fact lines failed to parse) cannot hide a streak.
    Stops at the first captain-word or PASS row on another head, so any cleared round resets
    the streak.
    """
    redesign = load_redesign_module()
    return redesign.unified_fail_streak(
        url, sha,
        home_path=home.home,
        state_dir=home.state,
        sidecar_data=side.data if side is not None else None,
    )


def read_prior_report(row):
    """Return bounded text of a recorded FAIL report, verifying its recorded digest when present."""
    path = row.get("report") or ""
    if not path:
        return "(no prior report path recorded)"
    expected = row.get("report_sha256")
    try:
        raw = Path(path).read_bytes()
    except OSError:
        return f"(prior report at {path} could not be read)"
    if expected and hashlib.sha256(raw).hexdigest() != expected:
        return f"(prior report at {path} changed after recording; omitted)"
    text = raw[:PRIOR_REPORT_MAX_BYTES].decode("utf-8", errors="replace").strip()
    if len(raw) > PRIOR_REPORT_MAX_BYTES:
        text += f"\n\n...(truncated at {PRIOR_REPORT_MAX_BYTES} bytes; full report at {path})"
    return text


def closure_pack_section(worktree, sha, review_dir, prior_fail):
    """Build the closure-check header for contract.md and write closure-diff.patch when reachable."""
    prev_head = prior_fail["head"]
    if run(["git", "-C", worktree, "cat-file", "-e", f"{prev_head}^{{commit}}"]).returncode:
        run(["git", "-C", worktree, "fetch", "--quiet", "origin", prev_head])
    has_prev = run(["git", "-C", worktree, "cat-file", "-e", f"{prev_head}^{{commit}}"]).returncode == 0
    stat_text = f"(prior head {prev_head} is not available locally for an incremental diff)"
    if has_prev:
        stat = run(["git", "-C", worktree, "diff", "--stat", f"{prev_head}..{sha}", "--"])
        patch = run(["git", "-C", worktree, "diff", f"{prev_head}..{sha}", "--"])
        if stat.returncode == 0 and patch.returncode == 0:
            stat_text = stat.stdout.strip() or f"(no file changes between {prev_head[:12]} and {sha[:12]})"
            (review_dir / "closure-diff.patch").write_text(
                patch.stdout if patch.stdout else f"# no changes between {prev_head} and {sha}\n",
                encoding="utf-8",
            )
    report_text = read_prior_report(prior_fail)
    return "\n".join([
        "<!-- closure-re-review -->",
        f"# Closure re-review (prior FAIL at {prev_head})",
        "",
        f"This read is a scoped closure check for `{sha}` following a prior FAIL at `{prev_head}`.",
        "Apply the `## Re-reviews (closure checks)` rules in `docs/review-rubric.md`:",
        f"- Grade every prior blocking finding below as `MET` or `NOT MET` against `{sha}`.",
        f"- Raise a new blocking finding only if it is material and introduced by the fix diff (`{prev_head[:12]}..{sha[:12]}`, written to `closure-diff.patch` when available).",
        "- Do not re-audit unchanged code for fresh nits, wording, style, or PR-body prose.",
        f"- Return `VERDICT: PASS head={sha}` when every prior blocking finding is `MET` and the fix diff introduces no new material defect.",
        "",
        f"## Fix diff summary ({prev_head[:12]}..{sha[:12]})",
        "```",
        stat_text,
        "```",
        "",
        f"## Prior FAIL report ({prev_head})",
        report_text,
    ])


def check_guard_readiness(home, task, worktree, base, sha, author_families, record_dir=None, extra_args=()):
    """Run bin/fm-guard-readiness.py --auto --json fail-closed; returns (result_dict, scope_str, error_string)."""
    scopes, scope_err = read_meta_all_scopes(home, task)
    if scope_err:
        return None, "", f"guard readiness gate failed: {scope_err}"
    scope_meta = scopes.get("guard_design_scope", "")
    eval_meta = scopes.get("eval_design_scope", "")
    hook_meta = scopes.get("hook_design_scope", "")
    rdir = Path(record_dir) if record_dir else (home.data / task)
    cmd = [
        sys.executable, str(BIN / "fm-guard-readiness.py"), "check",
        "--auto", "--json",
        "--record-dir", str(rdir),
        "--repo-dir", str(worktree),
        "--base", base,
        "--head", sha,
        "--task-id", task,
        "--state-dir", str(home.state),
    ]
    if scope_meta:
        cmd.extend(["--scope", scope_meta])
    if eval_meta:
        cmd.extend(["--eval-scope", eval_meta])
    if hook_meta:
        cmd.extend(["--hook-scope", hook_meta])
    if author_families:
        cmd.extend(["--derived-author-families", ",".join(sorted(author_families))])
    cfg_override = os.environ.get("FM_GUARD_READINESS_CONFIG")
    if cfg_override:
        cmd.extend(["--config-file", cfg_override])
    if extra_args:
        cmd.extend(list(extra_args))
    result = run(cmd, home)
    try:
        parsed = json.loads(result.stdout)
    except ValueError:
        detail = (result.stderr.strip() or result.stdout.strip() or f"exit {result.returncode}")[:200]
        return None, scope_meta, f"guard readiness gate failed: unparseable output ({detail})"
    if not isinstance(parsed, dict) or parsed.get("schema") != "fm-guard-readiness-result.v1":
        return None, scope_meta, "guard readiness gate failed: invalid result schema"
    if result.returncode != 0 or parsed.get("ok") is not True:
        reasons = parsed.get("reasons") or [f"exit {result.returncode}"]
        return parsed, scope_meta, f"guard readiness gate failed: {'; '.join(str(r) for r in reasons)[:300]}"
    if not isinstance(parsed.get("inputs_sha256"), str) or not parsed["inputs_sha256"]:
        return None, scope_meta, "guard readiness gate failed: missing inputs_sha256 digest"
    return parsed, scope_meta, None


_HELD_READINESS_LOCKS = set()


class _ReadinessLock:
    """Non-blocking cross-process flock on <state>/.pr-auto-review/<task>.readiness.lock with intra-process reentrancy."""

    def __init__(self, home, task):
        self.path = home.root / f"{task}.readiness.lock"
        self.key = os.path.realpath(str(self.path))
        self.fd = None
        self.owned = False
        self.busy = False

    def __enter__(self):
        if self.key in _HELD_READINESS_LOCKS:
            return self
        self.path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
        self.fd = open(self.path, "a+")
        try:
            fcntl.flock(self.fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            self.fd.close()
            self.fd = None
            self.busy = True
            return self
        self.owned = True
        _HELD_READINESS_LOCKS.add(self.key)
        return self

    def __exit__(self, *_exc):
        if self.owned:
            _HELD_READINESS_LOCKS.discard(self.key)
            self.owned = False
        if self.fd is not None:
            try:
                fcntl.flock(self.fd, fcntl.LOCK_UN)
            except OSError:
                pass
            try:
                self.fd.close()
            except OSError:
                pass
            self.fd = None


def _write_readonly_atomic(path, data_bytes, mode=0o444):
    path = Path(path)
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    tmp.write_bytes(data_bytes)
    os.chmod(tmp, mode)
    os.replace(tmp, path)


def _append_ledger_json_entry(path, new_entry):
    path = Path(path)
    entries = []
    if os.path.lexists(str(path)):
        st = os.lstat(str(path))
        if stat.S_ISLNK(st.st_mode) or not stat.S_ISREG(st.st_mode):
            raise OSError(f"{path} is not a regular non-symlink file")
        loaded = json.loads(path.read_text(encoding="utf-8"))
        entries = list(loaded.get("entries") if isinstance(loaded, dict) else loaded)
    entries.append(new_entry)
    payload = (json.dumps({"entries": entries}, indent=2, sort_keys=True) + "\n").encode("utf-8")
    _write_readonly_atomic(path, payload, mode=0o444)


def _read_regular_file_nonblocking(path):
    """Read regular non-symlink file using O_RDONLY|O_NOFOLLOW|O_NONBLOCK. Returns (status, bytes, st) where status is ok|absent|fifo|bad."""
    if not os.path.lexists(str(path)):
        return "absent", None, None
    try:
        st0 = os.lstat(str(path))
    except OSError:
        return "bad", None, None
    if stat.S_ISLNK(st0.st_mode):
        return "bad", None, None
    if stat.S_ISFIFO(st0.st_mode):
        return "fifo", None, None
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    fd = -1
    try:
        fd = os.open(str(path), flags)
        st = os.fstat(fd)
        if not stat.S_ISREG(st.st_mode):
            return ("fifo" if stat.S_ISFIFO(st.st_mode) else "bad"), None, None
        with os.fdopen(fd, "rb", closefd=True) as fh:
            fd = -1
            data = fh.read()
        return "ok", data, st
    except OSError:
        return "bad", None, None
    finally:
        if fd >= 0:
            try:
                os.close(fd)
            except OSError:
                pass


def _promote_data_to_pack(home, task, sha, pack_dir, strict_declared):
    """Promote regular data/<task>/* files into immutable 0444 <head>.pack/ BEFORE validating."""
    rec_dir = home.data / task
    if not os.path.lexists(str(rec_dir)) or os.path.islink(str(rec_dir)):
        if os.path.islink(str(rec_dir)):
            return None, "task data directory cannot be a symlink"
    pack_dir = Path(pack_dir)
    stage_dir = pack_dir.with_name(f".{pack_dir.name}.{os.getpid()}.{secrets.token_hex(4)}.tmp")
    shutil.rmtree(stage_dir, ignore_errors=True)
    stage_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    core_names = [
        "readiness.json", "case-plan.json", "case-plan.md", "case-plan.sha256",
        "eval-plan.json", "eval-plan.sha256", "design.md", "pre-code-check.md",
        "brief.md", "contract.md",
    ]
    if os.path.isdir(str(rec_dir)):
        for fn in sorted(os.listdir(str(rec_dir))):
            if fn.startswith("pre-code-check-r") and fn.endswith(".md") and fn not in core_names:
                core_names.append(fn)
    unreadable_seen = []
    for name in core_names:
        src = rec_dir / name
        status, raw, st = _read_regular_file_nonblocking(src)
        if status == "absent":
            continue
        if status == "fifo" and not strict_declared and name != "readiness.json" and not os.path.lexists(str(rec_dir / "readiness.json")):
            continue
        if status != "ok" or raw is None:
            unreadable_seen.append(name)
            continue
        dest = stage_dir / name
        dest.write_bytes(raw)
        if st is not None:
            try:
                os.utime(dest, ns=(st.st_atime_ns, st.st_mtime_ns))
            except OSError:
                pass
        os.chmod(dest, 0o444)
    # Preserve brief's explicit contract pointer inside home.data if distinct from data/<task>/contract.md.
    brief_pack = stage_dir / "brief.md"
    if brief_pack.is_file():
        m_con = re.search(r"^contract=(.+)$", brief_pack.read_text(encoding="utf-8", errors="replace"), re.MULTILINE)
        if m_con:
            cpath = Path(m_con.group(1).strip())
            if os.path.lexists(str(cpath)) and not (stage_dir / "contract.md").exists():
                cst, craw, cstat = _read_regular_file_nonblocking(cpath)
                if cst == "ok" and craw is not None:
                    cdest = stage_dir / "contract.md"
                    cdest.write_bytes(craw)
                    if cstat is not None:
                        try:
                            os.utime(cdest, ns=(cstat.st_atime_ns, cstat.st_mtime_ns))
                        except OSError:
                            pass
                    os.chmod(cdest, 0o444)
    shutil.rmtree(pack_dir, ignore_errors=True)
    os.replace(stage_dir, pack_dir)
    os.chmod(pack_dir, 0o700)
    return unreadable_seen, None


def _ensure_rv_clean_for_head(home, task, sha):
    rv_dir = home.state / f"{task}.readiness-verified"
    if not os.path.lexists(str(rv_dir)):
        return None
    if os.path.islink(str(rv_dir)) or not os.path.isdir(str(rv_dir)):
        return f"readiness-verified dir {rv_dir} must be a regular non-symlink directory"
    if os.path.lexists(str(rv_dir / f"{sha}.revoked.json")):
        return f"revoked readiness review record exists for {sha[:12]}"
    if list(rv_dir.glob(f"{sha}.pending.*.json")):
        return f"pending uncommitted readiness review transaction exists for {sha[:12]}"
    return None


def verify_non_repair_readiness(home, task, url, sha, base, side, meta, view=None, author_families=None, freeze=True):
    """Promote data/<task>/* into immutable state/<task>.readiness-verified/<head>.pack/ BEFORE validating, and freeze <head>.json."""
    worktree = (meta or {}).get("worktree", "")
    if not worktree or not os.path.isdir(worktree):
        return {"ok": False, "error": "diff unavailable: task metadata missing valid worktree"}
    with _ReadinessLock(home, task) as rlock:
        if rlock.busy:
            return {"ok": False, "error": "readiness lock busy: another pass holds readiness.lock"}
        scopes, scope_err = read_meta_all_scopes(home, task)
        if scope_err:
            return {"ok": False, "error": f"guard readiness gate failed: {scope_err}"}
        guard_sc = scopes.get("guard_design_scope", "")
        eval_sc = scopes.get("eval_design_scope", "")
        hook_sc = scopes.get("hook_design_scope", "")

        rv_dir = home.state / f"{task}.readiness-verified"
        rv_created = not os.path.lexists(str(rv_dir))
        if not rv_created and (os.path.islink(str(rv_dir)) or not os.path.isdir(str(rv_dir))):
            return {"ok": False, "error": "guard readiness gate failed: readiness-verified directory is symlink or non-dir"}
        rv_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
        err_head = _ensure_rv_clean_for_head(home, task, sha)
        if err_head:
            return {"ok": False, "error": f"guard readiness gate failed: {err_head}"}

        snap_path = rv_dir / f"{sha}.json"
        pack_dir = rv_dir / f"{sha}.pack"
        if os.path.lexists(str(snap_path)):
            # Verify existing immutable snapshot rather than silently replacing committed/active state.
            res, _, err = check_guard_readiness(home, task, worktree, base, sha, author_families)
            if err:
                return {"ok": False, "error": err}
            snap_bytes = snap_path.read_bytes()
            snap_doc = json.loads(snap_bytes.decode("utf-8"))
            live_err = _verify_live_readiness_digests(home, task, home.data / task, res, scopes)
            if live_err:
                return {"ok": False, "error": live_err}
            return {
                "ok": True,
                "in_scope": bool(res.get("in_scope")),
                "snapshot_path": str(snap_path),
                "snapshot_sha256": hashlib.sha256(snap_bytes).hexdigest(),
                "snapshot_nonce": snap_doc.get("snapshot_nonce", ""),
                "pack_dir": str(pack_dir),
                "author_families": sorted(author_families) if author_families else [],
                "parsed": res,
            }

        strict_decl = any(v == "strict" for v in (guard_sc, eval_sc, hook_sc))
        unreadable, prom_err = _promote_data_to_pack(home, task, sha, pack_dir, strict_decl)
        if prom_err:
            if rv_created:
                shutil.rmtree(rv_dir, ignore_errors=True)
            return {"ok": False, "error": f"guard readiness gate failed: {prom_err}"}

        if unreadable:
            shutil.rmtree(pack_dir, ignore_errors=True)
            if rv_created and not any(rv_dir.iterdir()):
                shutil.rmtree(rv_dir, ignore_errors=True)
            return {"ok": False, "error": f"guard readiness gate failed: unreadable or symlinked input(s): {', '.join(unreadable)}"}

        nonce = secrets.token_hex(16)
        tmp_snap = rv_dir / f".{sha}.json.{os.getpid()}.{nonce[:8]}.tmp"
        extra = []
        if freeze:
            extra = [
                "--freeze-snapshot", str(tmp_snap),
                "--pr-url", url,
                "--base-tip", base,
                "--live-data-dir", str(home.data / task),
                "--snapshot-nonce", nonce,
            ]
        res, _, err = check_guard_readiness(home, task, worktree, base, sha, author_families, record_dir=pack_dir, extra_args=extra)
        if err:
            tmp_snap.unlink(missing_ok=True)
            shutil.rmtree(pack_dir, ignore_errors=True)
            if rv_created and not any(rv_dir.iterdir()):
                shutil.rmtree(rv_dir, ignore_errors=True)
            return {"ok": False, "error": err}

        if not res.get("in_scope"):
            tmp_snap.unlink(missing_ok=True)
            shutil.rmtree(pack_dir, ignore_errors=True)
            if rv_created and not any(rv_dir.iterdir()):
                shutil.rmtree(rv_dir, ignore_errors=True)
            return {"ok": True, "in_scope": False, "parsed": res}

        live_err = _verify_live_readiness_digests(home, task, home.data / task, res, scopes)
        if live_err:
            tmp_snap.unlink(missing_ok=True)
            shutil.rmtree(pack_dir, ignore_errors=True)
            if rv_created and not any(rv_dir.iterdir()):
                shutil.rmtree(rv_dir, ignore_errors=True)
            return {"ok": False, "error": live_err}
        live_view = gh_view(url)
        if not live_view or live_view.get("headRefOid") != sha or live_view.get("baseRefOid") != base:
            tmp_snap.unlink(missing_ok=True)
            shutil.rmtree(pack_dir, ignore_errors=True)
            return {"ok": False, "error": "PR head or base moved while readiness snapshot was verified"}

        if freeze and tmp_snap.exists():
            os.chmod(tmp_snap, 0o444)
            os.replace(tmp_snap, snap_path)
            snap_sha = hashlib.sha256(snap_path.read_bytes()).hexdigest()
        else:
            snap_sha = ""
        return {
            "ok": True,
            "in_scope": True,
            "snapshot_path": str(snap_path),
            "snapshot_sha256": snap_sha,
            "snapshot_nonce": nonce,
            "pack_dir": str(pack_dir),
            "author_families": sorted(author_families) if author_families else [],
            "parsed": res,
        }


def _commit_snapshot_pass_review(home, task, url, sha, base, worktree, snap_info, final_report_path, report_bytes, build_record_cmds):
    """Two-phase pending-before-record authorization protocol (<head>.pending.<nonce>.json -> <head>.committed.json)."""
    with _ReadinessLock(home, task) as rlock:
        if rlock.busy:
            return False, "busy", "readiness lock busy during review commit"
        rv_dir = home.state / f"{task}.readiness-verified"
        snap_path = rv_dir / f"{sha}.json"
        if not snap_path.is_file() or snap_path.is_symlink():
            return False, "missing-snapshot", f"missing frozen readiness snapshot {snap_path}"
        nonce = snap_info.get("snapshot_nonce") or secrets.token_hex(12)
        snap_sha = snap_info.get("snapshot_sha256") or hashlib.sha256(snap_path.read_bytes()).hexdigest()
        _write_readonly_atomic(final_report_path, report_bytes, mode=0o444)
        rep_sha = hashlib.sha256(report_bytes).hexdigest()
        tx_nonce = f"{nonce}-{secrets.token_hex(4)}"
        pending_path = rv_dir / f"{sha}.pending.{tx_nonce}.json"
        pending_doc = {
            "schema": "fm-readiness-pending.v1",
            "head": sha,
            "nonce": nonce,
            "tx_nonce": tx_nonce,
            "report_path": str(final_report_path),
            "report_sha256": rep_sha,
            "snapshot_sha256": snap_sha,
        }
        _write_readonly_atomic(pending_path, (json.dumps(pending_doc, indent=2, sort_keys=True) + "\n").encode("utf-8"), mode=0o444)

        cmds = build_record_cmds(str(final_report_path))
        for cmd in cmds:
            done = run(cmd, home)
            if done.returncode != 0:
                detail = (done.stdout or done.stderr).strip()[:200]
                try:
                    _append_ledger_json_entry(
                        rv_dir / f"{sha}.revoked.json",
                        {"report_path": str(final_report_path), "report_sha256": rep_sha, "snapshot_sha256": snap_sha, "reason": f"record-failed: {detail}"},
                    )
                    pending_path.unlink(missing_ok=True)
                except OSError:
                    pass
                return False, "record-failed", detail

        # Re-verify live forge, live data/<task>/*, and immutable snapshot before committing authorization.
        drift_reason = None
        live_view = gh_view(url)
        if not live_view or live_view.get("headRefOid") != sha or live_view.get("baseRefOid") != base:
            drift_reason = f"PR head/base moved during review commit ({live_view.get('baseRefOid') if live_view else 'unreadable'})"
        else:
            scopes, scope_err = read_meta_all_scopes(home, task)
            if scope_err:
                drift_reason = scope_err
            else:
                parsed = snap_info.get("parsed")
                if parsed:
                    drift_reason = _verify_live_readiness_digests(home, task, home.data / task, parsed, scopes)
                orig_snap = None
                if not drift_reason:
                    try:
                        snap_now_bytes = snap_path.read_bytes()
                        if hashlib.sha256(snap_now_bytes).hexdigest() != snap_sha:
                            drift_reason = "frozen readiness snapshot digest changed during review commit"
                        else:
                            orig_snap = json.loads(snap_now_bytes.decode("utf-8"))
                    except (OSError, UnicodeError, ValueError) as exc:
                        drift_reason = f"frozen readiness snapshot unreadable during review commit: {exc}"
                if not drift_reason and (rv_dir / f"{sha}.revoked.json").exists():
                    drift_reason = "revoked readiness review record appeared during commit"
                if not drift_reason:
                    with tempfile.TemporaryDirectory(prefix="fm-reverify-") as tmp_dir:
                        tmp_reverify = Path(tmp_dir) / "reverify.json"
                        reverify_args = [
                            "--freeze-snapshot", str(tmp_reverify),
                            "--pr-url", url,
                            "--base-tip", base,
                            "--live-data-dir", str(home.data / task),
                            "--snapshot-nonce", nonce,
                        ]
                        res2, _, err2 = check_guard_readiness(
                            home, task, worktree, base, sha,
                            snap_info.get("author_families") or None,
                            record_dir=Path(snap_info["pack_dir"]),
                            extra_args=reverify_args,
                        )
                        if err2 or not res2 or not res2.get("ok") or not tmp_reverify.is_file():
                            drift_reason = err2 or "post-record readiness check failed"
                        elif parsed and res2.get("inputs_sha256") != parsed.get("inputs_sha256"):
                            drift_reason = "readiness inputs_sha256 drifted during review commit"
                        else:
                            try:
                                new_snap = json.loads(tmp_reverify.read_text(encoding="utf-8"))
                            except (OSError, UnicodeError, ValueError) as exc:
                                drift_reason = f"post-record snapshot unreadable: {exc}"
                            else:
                                for cmp_key in ("head_sha", "base_sha", "base_tip_sha", "surface_tree_sha", "pack_digests", "input_digests", "live_input_digests"):
                                    if new_snap.get(cmp_key) != orig_snap.get(cmp_key):
                                        drift_reason = f"readiness snapshot {cmp_key} drifted during review commit"
                                        break
                        if tmp_reverify.exists():
                            try:
                                os.chmod(tmp_reverify, 0o600)
                            except OSError:
                                pass

        if drift_reason:
            _append_ledger_json_entry(
                rv_dir / f"{sha}.revoked.json",
                {"report_path": str(final_report_path), "report_sha256": rep_sha, "snapshot_sha256": snap_sha, "reason": drift_reason},
            )
            pending_path.unlink(missing_ok=True)
            snap_path.unlink(missing_ok=True)
            return False, "revoked", drift_reason

        _append_ledger_json_entry(
            rv_dir / f"{sha}.committed.json",
            {"report_path": str(final_report_path), "report_sha256": rep_sha, "snapshot_sha256": snap_sha, "nonce": nonce},
        )
        pending_path.unlink(missing_ok=True)
        return True, "", ""


def request_read(home, task, url, sha, base, side, meta, view, plan, model_id, covers, prior_fail=None, reask=""):
    worktree, number = meta.get("worktree", ""), PR_URL.fullmatch(url).group(3)
    if not os.path.isabs(worktree):
        return "diff unavailable: the task records no absolute worktree"
    author_families = {a["family"] for a in (plan.get("groups") or {}).get("ship", []) if isinstance(a, dict) and a.get("family")}
    snap_first = None
    if prior_fail is None:
        snap_first = verify_non_repair_readiness(home, task, url, sha, base, side, meta, view, author_families=author_families, freeze=True)
        if not snap_first["ok"]:
            return snap_first["error"]
    dod_texts = []
    contract, absent, packed_brief_sha = contract_text_with_brief(home, task, dod_texts)
    if absent:
        return f"contract source missing: {', '.join(absent)}"
    dod_ids, unreadable = dod_item_ids(dod_texts)
    if unreadable:
        return unreadable
    if not dod_ids:
        return "contract has no DoD item ids"
    contract_base = contract
    runner, _ = runner_path(home)
    # A repeat read gets its own pack, so the first read's report and result stay as they were.
    review_dir = home.root / f"{task}.d" / (f"{sha[:12]}-{slug(model_id)}" + ("-again" if reask else ""))
    review_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
    pulled = f"refs/fm-review/pull/{number}/head"
    run(["git", "-C", worktree, "update-ref", "-d", pulled])
    diff_args = [str(BIN / "fm-review-diff.sh"), task]
    if uses_project_gate(url):
        diff_args.extend(["--base-sha", base])
    diff = run(diff_args, home)
    if diff.returncode != 0 or not diff.stdout.strip():
        errors = [line for line in diff.stderr.splitlines() if line.startswith("error:")]
        return f"diff unavailable: {(errors[-1] if errors else 'fm-review-diff.sh printed no diff')[:160]}"
    fetched = run(["git", "-C", worktree, "rev-parse", "--verify", "--quiet", f"{pulled}^{{commit}}"]).stdout.strip()
    if fetched != sha:
        return f"diff unavailable: the PR head fm-review-diff.sh fetched is {fetched[:12] or 'none'}, not {sha[:12]}"
    if prior_fail is not None:
        contract = closure_pack_section(worktree, sha, review_dir, prior_fail) + "\n\n" + contract
    if reask:
        contract = "\n".join([
            "<!-- protected-class-reask -->",
            f"# Protected-class answer needed for {sha}",
            "",
            f"The previous read of this head returned a PASS whose report could not be used because {reask}.",
            "The report must carry exactly one line `Protected class: yes - <why>` or `Protected class: no - <why>`.",
            "The protected classes are destructive, irreversible, and security-sensitive changes.",
        ]) + "\n\n" + contract
    (review_dir / "pr.diff").write_text(diff.stdout, encoding="utf-8")
    (review_dir / "contract.md").write_text(contract, encoding="utf-8")
    (review_dir / "ci-evidence.md").write_text(ci_text(sha, view), encoding="utf-8")
    (review_dir / "dod-items.txt").write_text(
        "".join(f"{item['tier']} {item['stage']} {ident}\n" for ident, item in dod_ids.items()), encoding="utf-8")
    again = gh_view(url)
    if not again or again["headRefOid"] != sha or again.get("baseRefOid") != base:
        return "the head or base moved while the review pack was built"
    (review_dir / "target.md").write_text(target_text(url, sha, again), encoding="utf-8")
    copy_records(home, task, review_dir)
    if prior_fail is None:
        record_dir = home.data / task
        scopes_now, s_err = read_meta_all_scopes(home, task)
        if s_err:
            return f"guard readiness gate failed: {s_err}"
        rdir_check = Path(snap_first["pack_dir"]) if snap_first.get("in_scope") else record_dir
        readiness_second, scope_second, problem = check_guard_readiness(home, task, worktree, base, sha, author_families, record_dir=rdir_check)
        if problem:
            return problem
        readiness_first = snap_first["parsed"]
        if readiness_second["inputs_sha256"] != readiness_first["inputs_sha256"]:
            return "guard readiness inputs changed while the review pack was built"
        contract_after, absent_after, brief_sha_after = contract_text_with_brief(home, task)
        if absent_after or contract_after != contract_base or brief_sha_after != packed_brief_sha:
            return "contract sources changed while the review pack was built"
        live_err = _verify_live_readiness_digests(home, task, record_dir, readiness_first, scopes_now)
        if live_err:
            return live_err
    run_dir = review_dir.parent / (review_dir.name + ".run")
    run_dir.mkdir(mode=0o700, exist_ok=True)
    request = {"at": int(time.time()), "model": model_id, "dir": str(review_dir), "head": sha, "base": base, "covers": covers,
               "runner": runner, "pr": url, "root": meta.get("project", ""), "argv_model": model_id,
               "closure_of": prior_fail["head"] if prior_fail is not None else None}
    if snap_first and snap_first.get("in_scope"):
        request["verified_snapshot_sha256"] = snap_first["snapshot_sha256"]
        request["snapshot_nonce"] = snap_first["snapshot_nonce"]
        request["verified_pack_dir"] = snap_first["pack_dir"]
    write_atomic(run_dir / "request.json", json.dumps(request, indent=1) + "\n")
    head = side.head(sha)
    head["attempts"][model_id] = {"state": "requested", "at": request["at"], "dir": str(review_dir), "covers": covers,
                                  "dod": dod_ids}
    if snap_first and snap_first.get("in_scope"):
        head["attempts"][model_id]["verified_snapshot_sha256"] = snap_first["snapshot_sha256"]
        head["attempts"][model_id]["snapshot_nonce"] = snap_first["snapshot_nonce"]
    side.save()
    lock = open(run_dir / "lock", "a+")
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    subprocess.Popen([sys.executable, str(Path(__file__).resolve()), "_read", str(run_dir), str(lock.fileno())],
                     stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                     pass_fds=(lock.fileno(),), start_new_session=True, env=home.env())
    lock.close()
    phase(side, sha, "reading", f"{sha[:12]} by {model_id}")
    closure_note = f" (closure of {prior_fail['head'][:12]})" if prior_fail is not None else ""
    emit(home, task, side, sha, f"requested:{model_id}", f"reading {sha[:12]} by {model_id} for {','.join(covers)}{closure_note}")
    return None


def read_worker(run_dir, fd):
    """The detached reader: holds the inherited lock for as long as the runner runs, then writes result.json."""
    run_dir = Path(run_dir)
    request = json.loads((run_dir / "request.json").read_text(encoding="utf-8"))
    command = [request["runner"], request["dir"], request["pr"], request["head"], "pr.diff",
               request["root"], request["argv_model"]]
    done = subprocess.run(command, stdin=subprocess.DEVNULL, capture_output=True, text=True, check=False,
                          pass_fds=(int(fd),))
    out = (done.stdout or "") + (done.stderr or "")
    served = list(dict.fromkeys(re.findall(r"(?m)^served-model: (\S+)$", done.stdout or "")))
    receipt_lines = [line.split(":", 1)[1].strip() for line in (done.stdout or "").splitlines()
                     if line.startswith("skill-receipt-sha256:")]
    receipt_shas = list(dict.fromkeys(v.lower() for v in receipt_lines if re.fullmatch(r"[0-9a-fA-F]{64}", v)))
    receipt_invalid = bool(receipt_lines) and (
        len(receipt_shas) != 1 or any(not re.fullmatch(r"[0-9a-fA-F]{64}", v) for v in receipt_lines)
    )
    report = Path(request["dir"]) / "review.md"
    result = {
        "rc": done.returncode, "served_models": served, "tail": out[-3000:],
        "report": str(report) if report.is_file() and report.stat().st_size else "",
    }
    if receipt_invalid:
        result["skill_receipt_invalid"] = True
    elif len(receipt_shas) == 1:
        result["skill_receipt_sha256"] = receipt_shas[0]
    write_atomic(run_dir / "result.json", json.dumps(result) + "\n")


def step(home, task):
    meta = read_meta(home, task)
    if not (reviewable(meta) or (meta is not None and meta.get("kind") == "ship" and meta.get("mode") == "repair-lane"
                                and bool(PR_URL.fullmatch(meta.get("pr", ""))))):
        return
    url = meta["pr"]
    home.root.mkdir(mode=0o700, parents=True, exist_ok=True)
    guard = open(home.root / f"{task}.lock", "a+")
    try:
        fcntl.flock(guard, fcntl.LOCK_EX | fcntl.LOCK_NB)
    except BlockingIOError:
        guard.close()
        return  # another pass for this task is running
    side = Sidecar(home, task, url)
    try:
        advance(home, task, url, meta, side)
    finally:
        side.save()
        guard.close()


def _resolve_pinned_contract_sha256(home, task, meta):
    """Return (dod_id, live_contract_sha256) by re-hashing the live contract file on disk (never trusting stale pins)."""
    dod_id = (meta or {}).get("dod_id", "").strip()
    pinned = (meta or {}).get("contract", "").strip()
    if "@" in pinned:
        cpath_str, _, pinned_sha = pinned.rpartition("@")
        cpath = Path(cpath_str) if cpath_str else None
        try:
            if cpath is None or not cpath.is_file() or cpath.is_symlink():
                return "", ""
            live_sha = hashlib.sha256(cpath.read_bytes()).hexdigest()
        except OSError:
            return "", ""
        if re.fullmatch(r"[0-9a-fA-F]{64}", pinned_sha) and live_sha != pinned_sha.lower():
            return "", ""
        return dod_id, live_sha
    for candidate in (home.data / task / "contract.md", home.data / "dod" / f"{dod_id or task}.md"):
        try:
            if candidate.is_file() and not candidate.is_symlink():
                return dod_id, hashlib.sha256(candidate.read_bytes()).hexdigest()
        except OSError:
            return "", ""
    return "", ""


def try_dod_registry_carryover(home, task, url, sha, base, meta, side, plan):
    """Carry over an exact (contract_sha256, merge_base_sha, surface_tree_sha) isolated PASS from dod-registry.jsonl.

    Returns 'carried' when a qualifying isolated PASS was verified and committed, 'held' when
    enforcement-plane or design-gate readiness refused/drifted, or 'none' when no carryover applies.
    """
    ep_err = check_enforcement_plane_diff(home, task, sha, base, meta)
    if ep_err:
        if side is not None:
            phase(side, sha, "held", ep_err[:240])
            emit(
                home, task, side, sha, "enforcement-plane-scope",
                f"held: {ep_err[:240]}",
                f"{ep_err} at {sha[:12]}",
            )
        return "held"
    worktree = (meta or {}).get("worktree", "")
    if not worktree or not os.path.isdir(worktree):
        return "none"
    author_fams = sorted({
        a["family"]
        for authors in (plan.get("groups") or {}).values()
        for a in authors
        if isinstance(a, dict) and a.get("family")
    })
    with _ReadinessLock(home, task) as rlock:
        if rlock.busy:
            if side is not None:
                phase(side, sha, "held", "readiness lock busy during dod-registry carryover")
                emit(home, task, side, sha, "readiness-lock-busy", "held: readiness lock busy during dod-registry carryover")
            return "held"
        snap = verify_non_repair_readiness(home, task, url, sha, base, side, meta, None, author_families=author_fams, freeze=True)
        if not snap["ok"]:
            if side is not None:
                reason = f"review pack not built: {snap['error'][:200]}"
                phase(side, sha, "held", reason)
                emit(home, task, side, sha, f"pack:{snap['error'][:120]}", f"held: {reason}", f"{reason} at {sha[:12]}")
            return "held"

        dod_reg = BIN / "fm-dod-registry.py"
        if not dod_reg.is_file():
            return "none"
        dod_id, contract_sha = _resolve_pinned_contract_sha256(home, task, meta)
        if not contract_sha or not author_fams:
            return "none"
        # If rulings or steering notes exist for this task, do not carry over a pre-ruling standalone PASS.
        for ruling_cand in (home.data / task / "rulings.md", home.state / f"{task}.rulings", home.state / f"{task}.steering"):
            try:
                if ruling_cand.is_file() and not ruling_cand.is_symlink():
                    if ruling_cand.read_text(encoding="utf-8", errors="replace").strip():
                        return "none"
            except OSError:
                return "none"
        tree_proc = run(["git", "-C", worktree, "rev-parse", "--verify", f"{sha}^{{tree}}"])
        if tree_proc.returncode != 0 or not SHA.fullmatch(tree_proc.stdout.strip()):
            return "none"
        tree_sha = tree_proc.stdout.strip()
        mb_proc = run(["git", "-C", worktree, "merge-base", base, sha])
        if mb_proc.returncode != 0 or not SHA.fullmatch(mb_proc.stdout.strip()):
            return "none"
        merge_base_sha = mb_proc.stdout.strip()
        cmd = [
            sys.executable, str(dod_reg), "verify-carryover",
            "--surface-tree-sha", tree_sha,
            "--base-sha", merge_base_sha,
            "--contract-sha256", contract_sha,
            "--author-families", ",".join(author_fams),
            "--json",
        ]
        if dod_id:
            cmd.extend(["--dod-id", dod_id])
        cov = run(cmd, home)
        if cov.returncode != 0:
            return "none"
        try:
            payload = json.loads(cov.stdout)
        except ValueError:
            return "none"
        if not isinstance(payload, dict) or payload.get("ok") is not True:
            return "none"
        orig_report = Path(payload.get("report_path") or "")
        if not orig_report.is_file() or orig_report.is_symlink():
            return "none"
        verified_receipt, receipt_err = verified_skill_receipt_sha256(
            orig_report, {"skill_receipt_sha256": payload.get("skill_receipt_sha256")}
        )
        if receipt_err or not verified_receipt:
            return "none"
        orig_sha = payload.get("commit_sha") or payload.get("surface_tree_sha") or ""
        verdict, facts, protected, problem = parse_report(orig_report, orig_sha) if orig_sha else (None, {}, None, "missing sha")
        if problem or verdict != "PASS" or len(facts) < 3 or protected in ("missing", "malformed"):
            return "none"
        dod_texts = []
        _, absent, _ = contract_text_with_brief(home, task, dod_texts)
        if absent:
            return "none"
        dod_ids, unreadable = dod_item_ids(dod_texts)
        if unreadable or not dod_ids:
            return "none"
        grade_problem, _ = dod_grades(orig_report, dod_ids)
        if grade_problem:
            return "none"

        orig_lines = orig_report.read_text(encoding="utf-8", errors="replace").splitlines()
        groups = {g: sorted({a["model"] for a in authors}) for g, authors in plan["groups"].items()}
        covered = sorted(plan["groups"])

        if snap.get("in_scope"):
            snap_nonce = snap["snapshot_nonce"]
            snap_sha = snap["snapshot_sha256"]
            carried_text = "\n".join([
                f"VERDICT: PASS head={sha}",
                f"<!-- verified-snapshot: {snap_sha} nonce={snap_nonce} base_tip_sha={base} surface_tree_sha={tree_sha} -->",
                f"<!-- carried-over from dod-registry dod_id={payload['dod_id']} contract_sha256={payload['contract_sha256']} surface_tree_sha={tree_sha} -->",
                *orig_lines[1:],
            ]) + "\n"
            final_report_path = home.state / f"{task}.readiness-verified" / sha / f"dod-carryover-review-{snap_nonce}.md"

            def build_carry_cmds(frep_path):
                rec_cmd = [
                    sys.executable, str(BIN / "fm-review-record.py"), "review",
                    "--pr", url, "--head", sha, "--verdict", "PASS",
                    "--reader-model", payload["reader_model"],
                    "--author-groups", json.dumps(groups),
                    "--covered-groups", json.dumps(covered),
                    "--report", frep_path,
                    "--dod-grades-verified",
                    "--skill-receipt-sha256", verified_receipt,
                    "--dod-id", payload["dod_id"],
                    "--surface-tree-sha", tree_sha,
                ]
                for key, _ in FACTS:
                    rec_cmd.extend([f"--{key.replace('_', '-')}", facts[key]])
                return [rec_cmd]

            ok_tx, _, detail_tx = _commit_snapshot_pass_review(
                home, task, url, sha, base, worktree, snap, final_report_path,
                carried_text.encode("utf-8"), build_carry_cmds,
            )
            if not ok_tx:
                if side is not None:
                    reason = f"dod-registry carryover readiness drift: {detail_tx[:180]}"
                    phase(side, sha, "held", reason)
                    emit(home, task, side, sha, f"dod-carryover-held:{payload['dod_id']}", f"held: {reason}", f"{reason} at {sha[:12]}")
                return "held"
        else:
            carried_dir = home.root / f"{task}.d" / f"{sha[:12]}-dod-carryover"
            carried_dir.mkdir(mode=0o700, parents=True, exist_ok=True)
            carried_text = "\n".join([
                f"VERDICT: PASS head={sha}",
                f"<!-- carried-over from dod-registry dod_id={payload['dod_id']} contract_sha256={payload['contract_sha256']} surface_tree_sha={tree_sha} -->",
                *orig_lines[1:],
            ]) + "\n"
            carried_report = carried_dir / "review.md"
            carried_report.write_text(carried_text, encoding="utf-8")
            rec_cmd = [
                sys.executable, str(BIN / "fm-review-record.py"), "review",
                "--pr", url, "--head", sha, "--verdict", "PASS",
                "--reader-model", payload["reader_model"],
                "--author-groups", json.dumps(groups),
                "--covered-groups", json.dumps(covered),
                "--report", str(carried_report),
                "--dod-grades-verified",
                "--skill-receipt-sha256", verified_receipt,
                "--dod-id", payload["dod_id"],
                "--surface-tree-sha", tree_sha,
            ]
            for key, _ in FACTS:
                rec_cmd.extend([f"--{key.replace('_', '-')}", facts[key]])
            rec = run(rec_cmd, home)
            if rec.returncode != 0:
                return "none"
        emit(
            home, task, side, sha, f"dod-carryover:{payload['dod_id']}",
            f"carried PASS from dod-registry {payload['dod_id']} (tree {tree_sha[:12]}, reader {payload['reader_model']}); skipped duplicate LLM review",
        )
        return "carried"


def check_enforcement_plane_diff(home, task, sha, base, meta):
    """Check merge_base..sha PR diff against pinned contract Scope:; return error string or None."""
    ep = load_enforcement_plane_module()
    worktree = ((meta or {}).get("worktree") or (meta or {}).get("project") or "").strip()
    if not worktree or not os.path.isdir(worktree):
        return ep.format_remedy(
            "GIT_REPO_UNAVAILABLE",
            f"missing task worktree/project checkout {worktree!r}",
            [],
            task,
        )
    try:
        ep.check_git_diff(
            repo_dir=worktree,
            base_ref=base,
            head=sha,
            meta_path=home.state / f"{task}.meta",
            data_dir=home.data,
            taskless=False,
        )
        return None
    except ep.EnforcementPlaneError as exc:
        return ep.format_remedy(exc.code, exc.message, exc.targets, task)


def advance(home, task, url, meta, side):
    flush_wakes(home, task, side)
    head_sha = side.data.get("phase", {}).get("head")
    prior = side.head(head_sha) if head_sha else None
    if prior and prior.get("outcome") and prior["outcome"]["kind"] == "merged":
        return
    if time.time() < side.data.get("next_at", 0):
        return
    # A forge read that fails is spaced like one that answers, so an outage is not hammered.
    side.data["next_at"] = int(time.time()) + INTERVAL
    view = gh_view(url)
    if view is None:
        return
    sha, base = view["headRefOid"], view["baseRefOid"]
    side.data["base"] = base
    head = side.head(sha)
    retire(side, sha)
    side.prune(sha)
    if str(view.get("state", "")).upper() == "MERGED":
        if not head.get("outcome"):
            head["outcome"] = {"kind": "merged", "detail": url}
            phase(side, sha, "merged", url)
            # Whoever merged it, the lane knows only the basis it queued the head on.
            queued = f"; this lane queued it on the PASS carried from {head['queued_carry'][:12]}" if head.get("queued_carry") else ""
            emit(home, task, side, sha, "merged", f"merged: {url} at {sha[:12]}{queued}")
        side.save()
        return
    if head.get("outcome") or str(view.get("state", "")).upper() != "OPEN":
        side.save()
        return
    if head.get("left_queue"):
        return  # held for Main once: fm-pr-merge.sh is not called again for this head
    if side.data.get("phase", {}).get("head") == sha and side.data["phase"]["state"] == "queued":
        if queue_state(url) == "wait":
            return
        head["left_queue"] = True
        head.pop("queued_carry", None)
        phase(side, sha, "held", "left the merge queue and is still open")
        emit(home, task, side, sha, "left-queue", f"held: {url} at {sha[:12]} left the merge queue and is still open; the merge is Main's",
             f"{url} left the merge queue at {sha[:12]} and is still open; not queued again, Main decides why and whether to merge it")
        return
    ensure_objects(meta, sha, base)
    if collect(home, task, url, sha, base, side, meta) or head.get("outcome"):
        return
    reason = ready_reason(url, view)
    if reason:
        phase(side, sha, "waiting", reason)
        side.save()
        return
    ep_err = check_enforcement_plane_diff(home, task, sha, base, meta)
    if ep_err:
        phase(side, sha, "held", ep_err[:240])
        emit(
            home, task, side, sha, "enforcement-plane-scope",
            f"held: {ep_err[:240]}",
            f"{ep_err} at {sha[:12]}",
        )
        return
    if is_repair_lane(meta, view):
        if landing_ready(url, view, side):
            merge_repair_lane(home, task, url, sha, side, meta)
        return
    rv_err = _ensure_rv_clean_for_head(home, task, sha)
    if rv_err:
        phase(side, sha, "held", rv_err)
        emit(home, task, side, sha, f"readiness-tx:{sha[:12]}", f"held: {rv_err}", f"{rv_err} at {sha[:12]}")
        return
    has_existing_pass = False
    try:
        record = load_record_module()
        with record.ledger(False, home.home) as fd:
            _, ledger_rows = record.newest(fd, record.canonical_pr(url))
        has_existing_pass = any(
            r.get("kind") == "review" and r.get("verdict") == "PASS" and not r.get("repair_lane")
            for r in ledger_rows
        )
    except Exception:
        has_existing_pass = False
    rv_dir = home.state / f"{task}.readiness-verified"
    if has_existing_pass and not (rv_dir / f"{sha}.json").exists():
        snap_pre = verify_non_repair_readiness(home, task, url, sha, base, side, meta, view, freeze=True)
        if not snap_pre["ok"]:
            reason = f"review pack not built: {snap_pre['error'][:200]}"
            phase(side, sha, "held", reason)
            emit(home, task, side, sha, f"pack:{snap_pre['error'][:120]}", f"held: {reason}", f"{reason} at {sha[:12]}")
            return
    outcome = verify(home, task, url, sha, base)
    error = outcome.get("error") or {}
    if outcome.get("ok") is True:
        if outcome.get("basis") != "independent-review":
            phase(side, sha, "held", "a captain merge word is recorded for this head")
            emit(home, task, side, sha, "captain-word", f"held: a captain merge word is recorded at {sha[:12]}; the merge is Main's",
                 f"a captain merge word is recorded at {sha[:12]}; the merge is Main's")
            return
        # A PASS verify carried from an earlier head answers the protected-class question for this one:
        # verify proved this head adds no change that read did not see.
        if landing_ready(url, view, side):
            merge(home, task, url, sha, side, meta, outcome.get("carried_from") or sha)
        return
    standing = latest_review(home, url)
    if standing and standing.get("head") == sha and standing.get("verdict") == "FAIL":
        head["outcome"] = {"kind": "fail", "detail": standing.get("report", "")}
        phase(side, sha, "fail", f"report {standing.get('report', '')}")
        emit(home, task, side, sha, "fail", f"fail: {sha[:12]}, report {standing.get('report', '')}",
             f"FAIL standing at {sha[:12]}; report {standing.get('report', '')}")
        return
    if error.get("kind") != "not-qualified":
        reason = f"review record {error.get('kind') or 'unavailable'}: {str(error.get('message', ''))[:160]}"
        phase(side, sha, "held", reason)
        emit(home, task, side, sha, f"verify:{reason}", f"held: {reason}", f"{reason} at {sha[:12]}")
        return
    plan, why = author_plan(home, task, url, sha, base)
    if plan is None:
        phase(side, sha, "held", why)
        emit(home, task, side, sha, f"plan:{why}", f"held: {why}", f"{why} at {sha[:12]}")
        return
    needs, stuck = {}, []
    for item in plan["uncovered"]:
        for fam in item["families"]:
            if fam != "unknown":
                # The record owner names who can cover this family; the same family owed in two groups keeps both limits.
                needs[fam] = needs.get(fam, set()) | set(item["known_reader_outside"][fam])
            elif "reader_outside" in item:
                needs[f"unknown:{item['group']}"] = set(item["reader_outside"])
            else:
                stuck.append(item["group"])
    if stuck:
        phase(side, sha, "held", f"author family unknown in {','.join(stuck)}")
        emit(home, task, side, sha, "unknown-family", f"held: author family unknown in {','.join(stuck)} at {sha[:12]}",
             f"author family unknown in {','.join(stuck)} at {sha[:12]}; no known reader can count toward it, repair the author evidence or give the merge word")
        return
    if not needs:
        err_msg = str(error.get("message", ""))
        if err_msg.startswith("guard readiness gate failed:"):
            reason = f"review pack not built: {err_msg[:200]}"
            phase(side, sha, "held", reason)
            emit(home, task, side, sha, f"pack:{err_msg[:120]}", f"held: {reason}",
                 f"{reason} at {sha[:12]}")
            return
        reason = "review record leaves nothing to read"
        phase(side, sha, "held", reason)
        emit(home, task, side, sha, "nothing-to-read", f"held: {reason} at {sha[:12]}",
             f"{reason} at {sha[:12]}, yet verify does not accept it: {str(error.get('message', ''))[:160]}")
        return
    failed_heads, prior_fail = prior_fail_streak(home, url, sha, side=side)
    if prior_fail is None:
        carry_res = try_dod_registry_carryover(home, task, url, sha, base, meta, side, plan)
        if carry_res == "held":
            side.save()
            return
        if carry_res == "carried":
            outcome = verify(home, task, url, sha, base)
            if outcome.get("ok") is True and outcome.get("basis") == "independent-review":
                if landing_ready(url, view, side):
                    merge(home, task, url, sha, side, meta, outcome.get("carried_from") or sha)
            else:
                reason = "dod-registry carryover failed post-record verify"
                phase(side, sha, "held", reason)
                emit(home, task, side, sha, "dod-carryover-unverified", f"held: {reason} at {sha[:12]}")
            side.save()
            return
    redesign_check = load_redesign_module().check_redesign(
        url=url,
        sha=sha,
        home_path=home.home,
        state_dir=home.state,
        task=task,
        sidecar_data=side.data,
        worktree=meta.get("worktree") or None,
    )
    if not redesign_check["ok"]:
        short_heads = ",".join(h[:12] for h in redesign_check["failed_heads"])
        reason = f"premise redesign required ({len(redesign_check['failed_heads'])} consecutive failed heads: {short_heads}): {redesign_check['reason']}"
        phase(side, sha, "held", reason)
        emit(home, task, side, sha, "premise-redesign-required",
             f"held: {reason} at {sha[:12]}",
             f"{url} refused automatic re-review at {sha[:12]}: {reason}; write {redesign_check['redesign_path']} (schema fm-premise-redesign.v1) or record an owner convergence ruling")
        return
    if MAX_FAIL_ROUNDS > 0 and len(failed_heads) >= MAX_FAIL_ROUNDS:
        # Information only: the closure-scoped read of this head proceeds, and nothing waits on Main.
        short_heads = ",".join(h[:12] for h in failed_heads)
        note = f"{len(failed_heads)} consecutive failed heads before {sha[:12]} ({short_heads})"
        emit(home, task, side, sha, "review-loop-notice", f"note: {note}; the closure-scoped read continues",
             f"{url}: {note}; for information only, the closure-scoped read of {sha[:12]} continues and nothing waits on Main")
    runner, why = runner_path(home)
    if not runner:
        phase(side, sha, "held", f"review runner unavailable: {why}")
        emit(home, task, side, sha, "runner-unavailable", f"review runner unavailable: {why}",
             f"review runner unavailable: {why}; set FM_REVIEW_RUNNER or config/review-runner")
        return
    tiers, why = candidate_models(home)
    again = [model_id for model_id, att in head["attempts"].items() if att["state"] == "reask"]
    if again:
        pick = (again[0], head["attempts"][again[0]]["covers"])
    else:
        prefer = [set().union(*(item["prefer_outside"][step] for item in plan["uncovered"])) for step in (0, 1)]
        pick = choose_reader(tiers, set(head["attempts"]), needs, prefer) if tiers else None
    if not pick:
        if tiers:
            # Only an exhaustion of the eligible models ends the head; a config read that fails is retried.
            why = f"no model left for {','.join(sorted(needs))} at {sha[:12]}"
            head["outcome"] = {"kind": "no-eligible-reader", "detail": why}
        phase(side, sha, "held", f"no eligible reader: {why}")
        emit(home, task, side, sha, f"no-eligible-reader:{why}", f"held: no eligible reader: {why}", f"no eligible reader at {sha[:12]}: {why}")
        return
    reask = head["attempts"][pick[0]]["reason"] if again else ""
    problem = request_read(home, task, url, sha, base, side, meta, view, plan, pick[0], pick[1], prior_fail=prior_fail,
                           reask=reask)
    if again and not problem:
        head["attempts"][pick[0]]["reasked"] = True
    if problem:
        phase(side, sha, "held", f"review pack not built: {problem}")
        emit(home, task, side, sha, f"pack:{problem}", f"held: review pack not built for {sha[:12]}: {problem}",
             f"review pack not built for {sha[:12]}: {problem}")
    side.save()


def landing_ready(url, view, side):
    if not uses_project_gate(url):
        return True
    sha, target = view["headRefOid"], view.get("baseRefName")
    head = side.head(sha)
    if target and head.get("blocked_target") == target:
        phase(side, sha, "held", f"review retained; waiting for retarget from {target}")
        side.save()
        return False
    head.pop("blocked_target", None)
    head["target"] = target
    reason = ci_reason(url, view)
    head["ci"] = reason or "PR Gate verified"
    if reason:
        phase(side, sha, "waiting", reason)
        side.save()
        return False
    return True


def remember_destination_refusal(head, result):
    target = head.get("target")
    if target and any(line.startswith("error: WORKING_DESTINATION ") and f" targets {target};" in line
                      for line in result.stderr.splitlines()):
        head["blocked_target"] = target


def merge_repair_lane(home, task, url, sha, side, meta):
    """Merge a gate-removal repair-lane PR directly once exact-head CI is green, with no review loop."""
    head = side.head(sha)
    if head.get("merge_next", 0) > time.time():
        phase(side, sha, "waiting", "repair-lane merge retry backoff")
        return
    env = home.env()
    if meta.get("worktree"):
        env["FM_REPAIR_LANE_FAST_GUARDS_ROOT"] = meta["worktree"]
    done = subprocess.run([str(BIN / "fm-pr-merge.sh"), task, url, "--repair-lane"],
                          capture_output=True, text=True, check=False, env=env)
    if done.returncode == 0:
        head["outcome"] = {"kind": "merged", "detail": url}
        phase(side, sha, "merged", url)
        emit(home, task, side, sha, "merged", f"merged (repair-lane, no review loop): {url} at {sha[:12]}")
        return
    remember_destination_refusal(head, done)
    detail = ((done.stderr or "") + (done.stdout or "")).strip().splitlines()
    summary = detail[-1][:200] if detail else f"exit {done.returncode}"
    # Retry on the next pass at the ratified review cadence, like every other refused merge.
    head["merge_next"] = int(time.time()) + INTERVAL
    phase(side, sha, "waiting", f"repair-lane merge refused: {summary}")
    emit(home, task, side, sha, f"repair-lane-merge-refused:{summary[:80]}",
         f"waiting: repair-lane merge refused at {sha[:12]}: {summary}",
         f"{url} repair-lane merge refused at {sha[:12]}: {summary}")


def protected_reasons(url, sha, meta):
    """Why this head is not a routine merge; empty only when every review recorded at sha answers `Protected class: no`.

    For a PASS verify carried from an earlier head, the caller passes that reviewed head as sha.

    Every review row recorded for the head counts, whoever wrote it and in whatever order: an answer
    of yes, a missing or malformed answer, a report that is gone, changed since it was recorded or
    does not match its row, and a history that cannot be read each hold the merge. A later `no` never
    clears an earlier answer.
    """
    classes = sorted({c for c in meta.get("protected", "").split(",") if c in CLASSES})
    reasons = [f"protected class {','.join(classes)}"] if classes else []
    record = load_record_module()
    try:
        with record.ledger(False, record.task_home()) as fd:
            _, rows = record.newest(fd, record.canonical_pr(url))
    except (record.RecordError, OSError, ValueError) as exc:
        return reasons + [f"the review record history cannot be read: {str(exc)[:120]}"]
    rows = [row for row in rows if row["kind"] == "review" and row["head"] == sha]
    if not rows:
        reasons.append("no review record for the head answers the protected-class question")
    for row in rows:
        who = f"the {row['verdict']} review by {row['reader_model']}"
        try:
            intact = record.report_digest(row["report"], row["verdict"], sha) == row.get("report_sha256")
        except record.RecordError:
            intact = False
        if not intact:
            reasons.append(f"{who} cannot be verified: its report is missing or changed since it was recorded")
            continue
        verdict, _, protected, problem = parse_report(row["report"], sha)
        if problem or verdict != row["verdict"]:
            reasons.append(f"{who} cannot be verified: {problem or 'its report names another verdict'}")
        elif protected != "no":
            reasons.append(f"protected class {protected}" if protected.startswith("yes") else f"protected class line {protected} in a report")
    return sorted(set(reasons))


def merge_carry(output):
    """The head fm-pr-merge.sh's own verify says it carried a PASS from, or None.

    The lane's earlier verify may have seen another basis: a captain word or an
    exact-head PASS recorded since then is what the merge call then relied on.
    """
    found = re.findall(r"(?m)^review: review carried from ([0-9a-f]{40}|[0-9a-f]{64}):", output)
    return found[-1] if found else None


def carried_note(carry):
    return f" on the PASS carried from {carry[:12]}" if carry else ""


def merge(home, task, url, sha, side, meta, read_sha):
    head = side.head(sha)
    rv_dir = home.state / f"{task}.readiness-verified"
    if (rv_dir / f"{sha}.json").exists() or (rv_dir / f"{read_sha}.json").exists() or rv_dir.exists():
        live_view = gh_view(url)
        if not live_view or live_view.get("headRefOid") != sha:
            reason = "live PR head moved before merge dispatch"
            phase(side, sha, "held", reason)
            emit(home, task, side, sha, "pre-merge-head-moved", f"held: {reason} at {sha[:12]}")
            return
        worktree = (meta or {}).get("worktree", "")
        if worktree and os.path.isdir(worktree):
            _, _, r_err = check_guard_readiness(home, task, worktree, live_view["baseRefOid"], sha, None)
            if r_err:
                phase(side, sha, "held", r_err[:240])
                emit(home, task, side, sha, f"pre-merge-readiness:{hashlib.sha256(r_err.encode()).hexdigest()[:12]}",
                     f"held: {r_err[:240]}", f"{r_err} at {sha[:12]}")
                return
    reasons = protected_reasons(url, read_sha, meta)
    if reasons:
        # Not terminal: the evidence is read again every pass, so a readable report or a repaired history is judged anew.
        reason = "; ".join(reasons)
        phase(side, sha, "held", reason)
        emit(home, task, side, sha, f"protected:{hashlib.sha256(reason.encode()).hexdigest()[:12]}",
             f"held: {reason} at {sha[:12]}; the merge is Main's",
             f"{url} held: {reason}; not merged, Main decides it and takes a protected class to the captain")
        return
    done = run([str(BIN / "fm-pr-merge.sh"), task, url], home)
    if done.returncode == 0 and re.search(rf"(?m)^verified: {re.escape(url)} is queued ", done.stdout):
        carry = merge_carry(done.stderr + done.stdout)
        if carry:
            head["queued_carry"] = carry
        phase(side, sha, "queued", url)
        emit(home, task, side, sha, "queued", f"queued: {url} at {sha[:12]} is in the merge queue{carried_note(carry)}")
        return
    if done.returncode == 0:
        head["outcome"] = {"kind": "merged", "detail": url}
        phase(side, sha, "merged", url)
        emit(home, task, side, sha, "merged", f"merged: {url} at {sha[:12]}{carried_note(merge_carry(done.stderr + done.stdout))}")
        return
    output = [line.strip() for line in (done.stderr + done.stdout).splitlines() if line.strip()]
    errors = [line for line in output if line.startswith("error:")]
    reason = (errors[0][6:].strip() if errors else output[-1] if output else f"fm-pr-merge.sh exited {done.returncode}")[:240]
    remember_destination_refusal(head, done)
    head["merge"] = {"reason": reason}
    phase(side, sha, "held", f"merge not landed: {reason}")
    emit(home, task, side, sha, f"merge:{hashlib.sha256(reason.encode()).hexdigest()[:12]}", f"held: merge not landed at {sha[:12]}: {reason}",
         f"merge of {url} at {sha[:12]} did not land: {reason}")


def sweep(home):
    if not home.root.is_dir():
        return
    for path in home.root.glob("*.json"):
        if not (home.state / f"{path.stem}.meta").exists():
            path.unlink(missing_ok=True)
            (home.root / f"{path.stem}.lock").unlink(missing_ok=True)
            shutil.rmtree(home.root / f"{path.stem}.d", ignore_errors=True)


def state_line(home, task):
    try:
        data = json.loads((home.root / f"{task}.json").read_text(encoding="utf-8"))
        current = data["phase"]
    except (OSError, ValueError, KeyError):
        return "idle"
    name, detail = current["state"], current.get("detail", "")
    return {"reading": f"reading {detail}", "queued": f"queued {detail}", "merged": f"merged {detail}",
            "fail": f"fail {detail}", "held": f"held: {detail}"}.get(name, f"waiting: {detail}")


def events_text(home, task):
    try:
        data = json.loads((home.root / f"{task}.json").read_text(encoding="utf-8"))
        rows = data.get("events", [])
    except (OSError, ValueError):
        return ""
    return "".join(f"{row['at']} {row['head']} {row['text']}\n" for row in rows)


def main(argv):
    if len(argv) == 4 and argv[1] == "_read":
        read_worker(argv[2], argv[3])
        return 0
    if len(argv) == 2 and argv[1] == "runner-check":
        note = runner_check(Home())
        if note:
            print(note)
        return 1 if note else 0
    if len(argv) != 3 or argv[1] not in ("step", "state", "events") or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._-]*", argv[2]):
        print("usage: fm-pr-auto-review.py step|state|events <task-id> | runner-check", file=sys.stderr)
        return 2
    home = Home()
    if argv[1] == "state":
        print(state_line(home, argv[2]))
        return 0
    if argv[1] == "events":
        sys.stdout.write(events_text(home, argv[2]))
        return 0
    sweep(home)
    try:
        step(home, argv[2])
    except (OSError, ValueError, KeyError, TypeError, subprocess.SubprocessError) as exc:
        print(f"pr-auto-review: {argv[2]}: {type(exc).__name__}: {exc}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
