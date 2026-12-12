#!/usr/bin/env python3
"""Open-work reconciler. bin/fm-open-loops.sh owns the CLI; docs/configuration.md owns the schemas.

The CLI owner's configuration reference describes collection sources, quota refusal, and degraded coverage.
"""
import argparse
import fcntl
import datetime as dt
import hashlib
import json
import math
import os
from pathlib import Path
import re
import runpy
import signal
import sqlite3
import stat
import subprocess
import sys
import tempfile
import time

BIN = Path(__file__).resolve().parent
PROGRESS_API = runpy.run_path(str(BIN / "fm-duration.py"))
COMMUNICATE_PROGRESS = PROGRESS_API["communicate_progress"]
GH_REST = BIN / "fm-gh-rest.sh"  # conditional REST reads and the shared quota floor
DEFAULT_AGES = {
    "missing_worker": 600, "ready_not_started": 1800, "unanswered_question": 1800,
    "spec_conflict": 0, "unhandled_board_answer": 300, "interrupted_teardown": 1800,
    "failed_task": 1800, "completed_task": 1800, "stalled_worker": 3600, "unlanded_commit": 86400,
    "open_pr": 1800, "review_pass_not_merged": 600, "red_check": 0, "coverage": 0, "silent_report": 900,
}
CHECK_IN_TEXT = ("Check in: report progress, blockers, and cross-workstream dependencies that need resolution. "
                 "Reply through your supervised status/report channel before acknowledging this inbox message; "
                 "secondmates must preserve the request correlation in their parent-channel reply. "
                 "Handle this at your next safe checkpoint; do not interrupt a running step.")
RED_CONCLUSIONS = {"failure", "timed_out", "cancelled", "action_required", "startup_failure"}
GITHUB_PR = re.compile(r"https://github[.]com/([^/]+/[^/]+)/pull/(\d+)")
DAY_SECONDS = int(dt.timedelta(days=1).total_seconds())  # policy: longest deferral, unseen-row retention
RECEIPT_SECONDS = int(dt.timedelta(hours=4).total_seconds())  # policy: current-turn receipt answer bound
DEFAULT_HOME_INPUT_MAX_AGE = 360  # seconds state/.home-input.json remains usable by --heartbeat (over HOME_SUMMARY_INTERVAL = 300s)
RECORD_NAME = re.compile(r"[0-9]+[.]msg")
# A return-pending record holds three short lines (spawn_gen=, slot=, child=); a linked one is
# read only up to this many bytes, and a longer target gives no evidence.
LINKED_RECORD_MAX_BYTES = 4096
REPLY_ID = re.compile(r"[0-9a-fA-F]{16}")  # bin/fm-pending-reply-lib.sh correlation id
# A prerequisite carrying one of these overdue rows is stalled, missing or failed: it no longer carries a wait.
PREREQUISITE_TROUBLE = ("stalled_worker", "missing_worker", "failed_task")
ELAPSED_TIME = re.compile(r"\b\d+(?:[.]\d+)?[hms](?: ?\d+(?:[.]\d+)?[hms])*\b")
# Categories a captain decision can park: the same set a question-bound dependency wait may bind.
CAPTAIN_PARKABLE = ("open_pr", "unanswered_question", "spec_conflict", "unlanded_commit")
# A wait on a named live task may also bind a red PR whose worker is parked until that task lands.
TASK_WAITABLE = CAPTAIN_PARKABLE + ("red_check",)
# Only a PR row may wait on a named task by reason alone; other rows need a delivery naming them.
REASON_WAITABLE = ("open_pr", "red_check")
# Merge authority for a reviewed, green PR is AGENTS.md section 7's standing rule; the ledger only points at it.
MERGE_ACTION_REVIEWED_PR = "merge through bin/fm-pr-merge.sh under AGENTS.md section 7"
MERGE_ACTION_GREEN_PR = "route the green PR's review; merge it under AGENTS.md section 7"
GITHUB_ORIGIN = re.compile(r"(?:https?://github[.]com/|git://github[.]com/"
                           r"|ssh://(?:git@)?github[.]com/|git@github[.]com:)"
                           r"([^/]+/[^/]+?)(?:[.]git)?")
PIPELINE_ENDED = {"completed", "failed", "cancelled", "aborted"}
EXECUTING_RUN_STATUSES = {"pending", "running", "fixing", "ci"}
STOP_STATES = {"done", "parked", "paused"}
# fm-crew-state.sh verdicts of a live session; unknown covers a gone, dead or unreadable one.
LIVE_STATES = {"working", "blocked", "spec-conflict"} | STOP_STATES
SIGNATURE = re.compile(r"usage.?limit|rate.?limit|quota|auth|unauthorized|login|network|connection"
                       r"|timed? ?out|ECONN|ENOTFOUND|\b(?:error|failure|failed|exception|fatal)\b"
                       r"|\b(?-i:E[A-Z][A-Z0-9_]{2,})\b", re.I)


def is_local_origin(origin):
    """Git's own rule for a filesystem remote: a file:// URL, or neither a scheme URL nor scp-style host:path."""
    if origin.startswith("file://"):
        return True
    if "://" in origin:
        return False
    colon, slash = origin.find(":"), origin.find("/")
    return colon < 0 or 0 <= slash < colon


SOURCE_ERRORS = (OSError, ValueError, KeyError, TypeError, RuntimeError, subprocess.TimeoutExpired,
                 sqlite3.Error, json.JSONDecodeError)


class PrHeadMissing(Exception):
    """The PR's recorded head commit is not an object in the task's copy, so its coverage cannot be read."""


class QuotaLow(Exception):
    """The recorded GitHub quota is below the floor; the sweep stops instead of publishing partial rows."""


def epoch(value):
    if isinstance(value, (int, float)):
        return int(value)
    if not value or not isinstance(value, str):
        return None
    try:
        parsed = dt.datetime.fromisoformat(value.replace("Z", "+00:00"))
    except ValueError:
        return None
    return int((parsed if parsed.tzinfo else parsed.replace(tzinfo=dt.timezone.utc)).timestamp())


def mtime(path):
    try:
        return int(Path(path).stat().st_mtime)
    except OSError:
        return None


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def home_input_max_age():
    raw = os.environ.get("FM_OPEN_LOOPS_HOME_INPUT_MAX_AGE", "").strip()
    if raw and re.fullmatch(r"[0-9]+", raw):
        return int(raw)
    return DEFAULT_HOME_INPUT_MAX_AGE


def live_task_generations(state):
    """Map each live state/*.meta task to its spawn_gen; None when any cannot be identified."""
    generations = {}
    try:
        for meta in state.iterdir():
            if meta.name.startswith(".") or not meta.name.endswith(".meta"):
                continue
            if not stat.S_ISREG(os.lstat(meta).st_mode):
                return None
            generations[meta.name[:-len(".meta")]] = Collector.spawn_gen(meta)
    except (OSError, ValueError):
        return None
    return generations


def _opt(value, kind):
    return value is None or isinstance(value, kind)


def _opt_list(value, check):
    return value is None or (isinstance(value, list) and all(check(item) for item in value))


def _valid_cached_record(record):
    if not isinstance(record, dict) or not isinstance(record.get("structured"), bool):
        return False
    if not record["structured"]:
        return _opt(record.get("raw"), str) and _opt(record.get("state"), str)
    since = record.get("since")
    return (isinstance(record.get("id"), str) and bool(record["id"])
            and isinstance(record.get("state"), str)
            and all(_opt(record.get(key), str) for key in (
                "hold_kind", "hold_bucket", "hold_set", "hold_reason", "hold_until", "pr_url", "title"))
            and all(_opt(record.get(key), bool) for key in ("requires_child_metadata", "captain_drop"))
            and (since is None or (not isinstance(since, bool) and isinstance(since, (int, float, str))
                                   and (not isinstance(since, float) or math.isfinite(since))))
            and _opt_list(record.get("unresolved_blocker_ids"), lambda x: isinstance(x, str) and bool(x))
            and _opt_list(record.get("links"), lambda x: isinstance(x, str))
            and _opt_list(record.get("body_lines"), lambda x: isinstance(x, str)))


def _valid_cached_task(task):
    if not isinstance(task, dict) or not isinstance(task.get("id"), str) or not task["id"] \
            or not isinstance(task.get("kind"), str):
        return False
    if not all(_opt(task.get(key), str) for key in ("project", "branch", "backend", "spawn_gen")):
        return False
    remote = task.get("remote")
    if remote is not None and not (isinstance(remote, dict) and isinstance(remote.get("host"), str)
                                   and isinstance(remote.get("root"), str)):
        return False
    shapes = (("current_state", (("state", str), ("source", str), ("detail", str))),
              ("endpoint", (("exists", bool), ("agent_alive", str), ("target", str))),
              ("pr", (("url", str), ("source", str), ("head", str))))
    for name, fields in shapes:
        section = task.get(name)
        if not isinstance(section, dict) or not all(_opt(section.get(k), t) for k, t in fields):
            return False
    paths = task.get("paths")
    if not isinstance(paths, dict) or not isinstance(paths.get("worktree"), dict):
        return False
    worktree = paths["worktree"]
    if not _opt(worktree.get("path"), str) or not _opt(worktree.get("present"), bool):
        return False
    home = paths.get("home")
    return home is None or (isinstance(home, dict) and _opt(home.get("path"), str))


def _valid_cached_snapshot_shapes(snap):
    backlog, tasks = snap.get("backlog"), snap.get("tasks")
    return (isinstance(backlog, dict) and isinstance(backlog.get("records"), list)
            and all(_valid_cached_record(record) for record in backlog["records"])
            and isinstance(tasks, list) and all(_valid_cached_task(task) for task in tasks))


def try_read_cached_home_input(state, data, home, now, max_age):
    """Read and validate state/.home-input.json when fresh for this home; return None on any miss."""
    path = state / ".home-input.json"
    flags = os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0)
    try:
        if not stat.S_ISREG(os.lstat(path).st_mode):
            return None
        fd = os.open(path, flags)
    except OSError:
        return None
    try:
        if not stat.S_ISREG(os.fstat(fd).st_mode):
            return None
        with os.fdopen(fd, "r", encoding="utf-8") as stream:
            fd = None
            snap = json.load(stream)
    except (OSError, ValueError, UnicodeDecodeError):
        return None
    finally:
        if fd is not None:
            os.close(fd)
    if not isinstance(snap, dict) or snap.get("schema") != "fm-fleet-home-input.v1":
        return None
    fm_home = snap.get("fm_home")
    if not isinstance(fm_home, str) or not fm_home:
        return None
    try:
        if Path(fm_home).resolve() != home.resolve():
            return None
    except (OSError, ValueError, RuntimeError):
        return None
    generated_epoch = snap.get("generated_epoch")
    if type(generated_epoch) is not int:
        return None
    age = now - generated_epoch
    if age < 0 or age > max_age:
        return None
    backlog = snap.get("backlog")
    tasks = snap.get("tasks")
    if not isinstance(backlog, dict) or not isinstance(backlog.get("present"), bool) \
            or (not backlog["present"] and (data / "backlog.md").exists()) \
            or not isinstance(backlog.get("records"), list):
        return None
    if not _valid_cached_snapshot_shapes(snap):
        return None
    backlog_path = backlog.get("path")
    if not isinstance(backlog_path, str) or not backlog_path:
        return None
    try:
        if Path(backlog_path).resolve() != (data / "backlog.md").resolve():
            return None
    except (OSError, ValueError, RuntimeError):
        return None
    generations = live_task_generations(state)
    if generations is None or len(generations) != len(tasks) \
            or generations != {task["id"]: task.get("spawn_gen") or "" for task in tasks}:
        return None
    return snap


COMPACT_DURATION = re.compile(r"^(?:(\d+)d)?(?:(\d+)h)?(?:(\d+)m)?(?:(\d+)s)?$")
AXI_ACTIVE_STEPS_HEADER = re.compile(r"^(\s*)active_steps\[\d+\]\{([^}]*)\}:\s*$")
AXI_LAST_ACTIVITY = re.compile(r"^(?:quiet\s+)?([0-9dhms]+)\s+ago(?::\s*.*)?$")


def parse_compact_duration(text):
    match = COMPACT_DURATION.fullmatch((text or "").strip())
    if not match or not any(match.groups()):
        return None
    days, hours, minutes, seconds = (int(group or 0) for group in match.groups())
    return ((days * 24 + hours) * 60 + minutes) * 60 + seconds


def split_toon_row(line):
    cells, buf, in_quotes, index, text = [], [], False, 0, line.strip()
    while index < len(text):
        ch = text[index]
        if in_quotes:
            if ch == "\\" and index + 1 < len(text):
                esc = text[index + 1]
                buf.append({"n": "\n", "r": "\r", "t": "\t"}.get(esc, esc))
                index += 2
                continue
            if ch == '"':
                in_quotes = False
                index += 1
                continue
            buf.append(ch)
        else:
            if ch == '"' and not buf:
                in_quotes = True
            elif ch == ",":
                cells.append("".join(buf).strip())
                buf = []
            else:
                buf.append(ch)
        index += 1
    cells.append("".join(buf).strip())
    return cells


def parse_axi_active_steps(toon_text):
    rows, columns, header_indent = [], None, 0
    for line in toon_text.splitlines():
        if columns is None:
            match = AXI_ACTIVE_STEPS_HEADER.match(line)
            if match:
                header_indent = len(match.group(1))
                columns = [col.strip() for col in match.group(2).split(",")]
            continue
        if not line.strip():
            break
        indent = len(line) - len(line.lstrip(" \t"))
        if indent <= header_indent:
            break
        cells = split_toon_row(line)
        entry = {columns[i]: cells[i] if i < len(cells) else "" for i in range(len(columns))}
        activity = entry.get("last_activity", "").strip()
        age = None
        act_match = AXI_LAST_ACTIVITY.fullmatch(activity)
        if act_match:
            age = parse_compact_duration(act_match.group(1))
        rows.append((entry.get("step", "").strip(), entry.get("status", "").strip(), age))
    return rows


class Collector:
    def __init__(self, home, now, heartbeat=False):
        self.home = Path(home).resolve()
        self.now = now
        self.heartbeat = bool(heartbeat)
        self.home_input_source = "fresh" if self.heartbeat else None
        self.home_input_generated_epoch = None
        self.fixed_now = "FM_OPEN_LOOPS_NOW" in os.environ
        self.state = Path(os.environ.get("FM_STATE_OVERRIDE") or self.home / "state")
        self.data = Path(os.environ.get("FM_DATA_OVERRIDE") or self.home / "data")
        self.config = Path(os.environ.get("FM_CONFIG_OVERRIDE") or self.home / "config")
        self.projects_dir = Path(os.environ.get("FM_PROJECTS_OVERRIDE") or self.home / "projects")
        self.load_config()
        self.required = {}
        self.env = dict(os.environ, FM_HOME=str(self.home), FM_STATE_OVERRIDE=str(self.state),
                        FM_DATA_OVERRIDE=str(self.data), FM_CONFIG_OVERRIDE=str(self.config),
                        FM_PROJECTS_OVERRIDE=str(self.projects_dir), FM_SNAPSHOT_NOW_EPOCH=str(now),
                        GIT_TERMINAL_PROMPT="0", GIT_OPTIONAL_LOCKS="0")
        self.env["FM_SNAPSHOT_NOW"] = dt.datetime.fromtimestamp(now, dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")
        self.rows = {}
        self.consumer_tasks = {}
        self.silence_transport = {}
        self.stale_reason = None
        self.stale_generated = None
        self.degraded = []
        self.tasks = []
        self.direct_reports = []
        self.reply_by_task = None
        self.backlog = []
        self.prs = {}
        self.missing_heads = {}
        self.state_files = []
        self.owned_urls = set()
        self.owned_branches = set()
        self.lane = self.is_secondmate_home()

    def is_secondmate_home(self):
        """A genuine secondmate-home marker: a regular file holding a valid id (fm-primary-scope-lib.sh)."""
        marker = self.home / ".fm-secondmate-home"
        try:
            if marker.is_symlink() or not marker.is_file():
                return False
            first = marker.read_text().splitlines()[:1]
        except (OSError, UnicodeDecodeError):
            return False
        ident = re.sub(r"\s", "", first[0]) if first else ""
        return bool(ident) and re.fullmatch(r"[A-Za-z0-9._-]+", ident) is not None

    def load_config(self):
        path = self.config / "open-loops.json"
        config = json.loads(path.read_text()) if path.exists() else {}
        if not isinstance(config, dict) or set(config) - {"age_limits_seconds", "command_timeout_seconds", "review_lanes"}:
            raise ValueError("open-loops configuration supports age_limits_seconds, command_timeout_seconds and review_lanes")
        self.review_lanes = config.get("review_lanes", {})
        if not isinstance(self.review_lanes, dict) or any(
                not isinstance(slug, str) or not re.fullmatch(r"[^/\s]+/[^/\s]+", slug)
                or not isinstance(lanes, list) or not lanes
                or any(not isinstance(lane, str) or not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]*", lane)
                       for lane in lanes) for slug, lanes in self.review_lanes.items()):
            raise ValueError("review_lanes must map owner/repository to nonempty lists of local review task ids")
        self.review_lanes = {slug.casefold(): lanes for slug, lanes in self.review_lanes.items()}
        self.ages = dict(DEFAULT_AGES)
        supplied = config.get("age_limits_seconds", {})
        if not isinstance(supplied, dict) or set(supplied) - set(self.ages):
            raise ValueError("unknown open-loop age category")
        self.ages.update(supplied)
        if any(type(v) is not int or v < 0 for v in self.ages.values()):
            raise ValueError("age limits must be non-negative integer seconds")
        # spec_conflict is always an immediate captain-visible obligation (limit 0).
        self.ages["spec_conflict"] = 0
        self.timeout = config.get("command_timeout_seconds", PROGRESS_API["NO_PROGRESS_LIMIT"])
        if type(self.timeout) is not int or not 1 <= self.timeout <= PROGRESS_API["NO_PROGRESS_LIMIT"]:
            raise ValueError("command_timeout_seconds must be 1..900 (no-progress seconds)")

    def process_table(self, pids=None):
        if pids is not None and not pids:
            return {}
        selection = ["-A"] if pids is None else ["-p", ",".join(str(pid) for pid in pids)]
        done = subprocess.run(["ps", *selection, "-o", "pid=", "-o", "ppid=", "-o", "lstart="],
                              env=self.env, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL)
        if done.returncode:
            if pids is not None and done.returncode == 1 and not done.stdout.strip() and not done.stderr.strip():
                return {}
            raise RuntimeError("cannot enumerate command process tree: "
                               + (done.stderr or "ps failed").strip()[:200])
        return {int(pid): (int(parent), identity.strip())
                for pid, parent, identity in (line.split(None, 2) for line in done.stdout.splitlines())}

    def group_state(self, pgid):
        """States of the collector-created command group's members, or None when unknown."""
        done = subprocess.run(["ps", "-A", "-o", "pid=", "-o", "pgid=", "-o", "stat="],
                              env=self.env, capture_output=True, text=True,
                              stdin=subprocess.DEVNULL)
        if done.returncode:
            return None
        members = []
        for line in done.stdout.splitlines():
            fields = line.split()
            if len(fields) != 3 or not (fields[0].isdigit() and fields[1].isdigit()):
                return None
            if int(fields[1]) == pgid:
                members.append(fields[2])
        return members

    def signal_command_group(self, child, sig):
        if child.poll() is not None:
            return
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            pass
        except PermissionError:
            # Darwin can refuse a group signal while the leader is becoming
            # defunct. The signal is unnecessary only when the child has
            # completed or the collector-created group holds no live member;
            # live, unreadable, or unknown groups keep the refusal.
            if child.poll() is not None:
                return
            members = self.group_state(child.pid)
            if members is not None and all(state.startswith(("Z", "X")) for state in members):
                return
            raise

    def stop_command(self, child):
        descendants = {}
        try:
            try:
                self.signal_command_group(child, signal.SIGSTOP)
                table = self.process_table()
                children = {}
                for pid, (parent, _identity) in table.items():
                    children.setdefault(parent, []).append(pid)
                pending = list(children.get(child.pid, []))
                while pending:
                    pid = pending.pop()
                    if pid not in descendants:
                        descendants[pid] = table[pid][1]
                        pending.extend(children.get(pid, []))
                self.signal_command_group(child, signal.SIGTERM)
                self.signal_command_group(child, signal.SIGCONT)
                for pid in descendants:
                    try:
                        os.kill(pid, signal.SIGTERM)
                    except ProcessLookupError:
                        pass
                try:
                    child.communicate(timeout=1)
                except subprocess.TimeoutExpired:
                    pass
            finally:
                try:
                    self.signal_command_group(child, signal.SIGKILL)
                finally:
                    if descendants:
                        current = self.process_table(descendants)
                        for pid, identity in descendants.items():
                            if current.get(pid, (None, None))[1] == identity:
                                try:
                                    os.kill(pid, signal.SIGKILL)
                                except ProcessLookupError:
                                    pass
        finally:
            child.wait()
            child.stdout.close()
            child.stderr.close()

    def run(self, args, cwd=None, missing_ok=False, env=None):
        command = [str(a) for a in args]
        child = subprocess.Popen(command, cwd=cwd, env=self.env if env is None else env,
                                 stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, errors="replace",
                                 stdin=subprocess.DEVNULL, start_new_session=True)
        try:
            # Inner progress-owned reads keep their own bounds, so one hung
            # lane is cut there and this source still answers.
            stdout, stderr = COMMUNICATE_PROGRESS(child, self.timeout)
        except BaseException:
            self.stop_command(child)
            raise
        if child.returncode == 75 and command[0] == str(GH_REST):
            raise QuotaLow(stderr.strip())
        if missing_ok and child.returncode == 1 and not stderr:
            return ""
        if child.returncode:
            raise RuntimeError((stderr or stdout or "command failed").strip()[:300])
        return stdout

    def git(self, repo, *args):
        return self.run(["git", "-C", repo, *args]).strip()

    def bash(self, script, *args):
        return self.run(["bash", "-c", script, "open-loops", *args])

    def add(self, category, subject, action, since=None, owner="firstmate", evidence="", informational=False,
            source=None, opening=None, consumer_task=None):
        """An informational row is visible context, never an obligation: it is not overdue at any age."""
        identity = hashlib.sha256(f"{self.home}\0{category}\0{subject}".encode()).hexdigest()[:24]
        age = None if since is None or since > self.now else self.now - since
        limit = self.ages[category]
        row = dict(id=identity, category=category, subject=str(subject), owner=owner,
                   next_action=action, age_seconds=age, limit_seconds=limit,
                   overdue=not informational and (age is None or age >= limit), evidence=str(evidence)[:400])
        if informational:
            row["informational"] = True
        if source is not None:
            row["source"] = source
        if opening is not None:
            row["opening"] = opening
        self.rows[identity] = row
        if consumer_task is not None:
            self.consumer_tasks[identity] = consumer_task
        return row

    def source(self, name, reader, *args):
        """Run one reader; its failure marks the ledger partly blind and never aborts the others."""
        try:
            return reader(*args)
        except SOURCE_ERRORS as error:
            self.degraded.append(f"{name}: {str(error)[:160]}")
            return None

    # -- sources ---------------------------------------------------------------------------------

    def read_state_inventory(self):
        self.state_files = sorted(self.state.iterdir())

    def _consume_snapshot(self, snap, cached=False):
        if cached and not _valid_cached_snapshot_shapes(snap):
            raise ValueError("malformed cached home input")
        direct_reports = snap["tasks"]
        tasks = [t for t in direct_reports if t["kind"] != "secondmate"]
        records = snap["backlog"]["records"]
        backlog = [r for r in records if r.get("structured")]
        if snap["backlog"].get("present") is False:
            raise ValueError("backlog is unavailable")
        for record in backlog:
            _ = record["id"], record["state"]
        for task in tasks:
            _ = task["pr"].get("url"), task["paths"]["worktree"].get("path")
        unstructured = [
            "unstructured backlog row: " + str(record.get("raw", ""))[:100]
            for record in records
            if not record.get("structured") and record.get("state") != "done"
        ]
        self.direct_reports = direct_reports
        self.tasks = tasks
        self.backlog = backlog
        self.degraded.extend(unstructured)

    def read_snapshot(self):
        if self.heartbeat:
            snap = try_read_cached_home_input(self.state, self.data, self.home, self.now, home_input_max_age())
            if snap is not None:
                try:
                    self._consume_snapshot(snap, cached=True)
                    self.home_input_source = "cached"
                    self.home_input_generated_epoch = snap["generated_epoch"]
                    return
                except (KeyError, TypeError, ValueError, AttributeError):
                    pass
            self.home_input_source = "fresh"
            self.home_input_generated_epoch = None
        snap = json.loads(self.run([BIN / "fm-fleet-snapshot.sh", "--home-input"]))
        if not isinstance(snap, dict) or snap.get("schema") != "fm-fleet-home-input.v1":
            raise ValueError("unsupported fleet snapshot")
        if self.heartbeat and type(snap.get("generated_epoch")) is int:
            self.home_input_generated_epoch = snap["generated_epoch"]
        self._consume_snapshot(snap)

    def reply_records(self, task_id):
        if self.reply_by_task is None:
            directory = self.state / "pending-replies"
            grouped = {}
            for path in directory.iterdir() if directory.exists() else ():
                if re.fullmatch(r"[a-fA-F0-9]{16}", path.name) and path.is_file():
                    record = self.read_fields(path)
                    grouped.setdefault(record.get("task_id"), []).append(record)
            self.reply_by_task = grouped
        return self.reply_by_task.get(task_id, [])

    @staticmethod
    def read_fields(path):
        return dict(line.split("=", 1) for line in path.read_text().splitlines() if "=" in line)

    def report_status(self, task_id):
        # The shared parser owns stamps, logical events and standing pause declarations.
        path = self.state / (task_id + ".status")
        out = self.bash('. "$1/fm-classify-lib.sh"; last=$(last_status_line "$2"); '
                        'printf "%s\\n" "$(status_line_at_epoch "$last" || :)" '
                        '"$(status_line_verb "$last")"; '
                        'own=$(status_own_open_decisions "$2") || exit 1; '
                        'printf "%s\\n" "$own" | awk -F"\\t" \'$2 == "needs-decision" || $2 == "blocked" || $2 == "spec-conflict" '
                        '{ n = 1 } END { print n + 0 }\'; '
                        'wait=$(status_declared_wait_line "$2"); '
                        'if status_is_paused_or_captain_held "$wait" && [ -n "$(status_line_note "$wait")" ]; then '
                        'printf "%s\\n%s\\n%s\\n" "${FM_PAUSE_RESURFACE_SECS:-$FM_PAUSE_RESURFACE_SECS_DEFAULT}" '
                        '"$(status_paused_until "$wait" || :)" "$(status_line_note "$wait")"; fi', BIN, path)
        fields = out.splitlines()
        fields += [""] * (6 - len(fields))
        stamp, verb, open_decision, cadence, until, note = fields[:6]
        return (int(stamp) if stamp.isdigit() else mtime(path), verb, open_decision == "1",
                int(cadence) if cadence.isdigit() and int(cadence) > 0 else None,
                int(until) if until.isdigit() else None, note)

    def secondmate_has_work(self, task):
        if task.get("remote"):
            output = self.run([BIN / "fm-on.sh", task["id"], "fm-fleet-snapshot.sh", "--contribution-input"])
        else:
            home = (task["paths"].get("home") or {}).get("path")
            if not home:
                raise ValueError("secondmate home is unavailable")
            env = dict(self.env, FM_HOME=home)
            for key in ("FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_CONFIG_OVERRIDE", "FM_PROJECTS_OVERRIDE"):
                env.pop(key, None)
            output = self.run([BIN / "fm-fleet-snapshot.sh", "--contribution-input"], env=env)
        snapshot = json.loads(output)
        if not isinstance(snapshot.get("backlog"), dict) or not snapshot["backlog"].get("present"):
            raise ValueError("secondmate backlog is unavailable")
        return any(row.get("state") == "in_flight" for row in snapshot["backlog"]["records"])

    def gate_awaits_human(self, task):
        state = task["current_state"]
        if state.get("state") != "parked" or state.get("source") != "run-step":
            return False
        return bool(self.bash('. "$1/fm-classify-lib.sh"; crew_gate_awaits_human_decision "$2" || :',
                              BIN, task["id"]).strip())

    def silent_report(self, task):
        ident = task["id"]
        if task["current_state"].get("detail") == "task generation changed during snapshot":
            raise ValueError("task generation changed during snapshot")
        if task["endpoint"].get("exists") is False or task["endpoint"].get("agent_alive") in ("dead", "missing"):
            return
        status_at, verb, open_decision, pause_limit, until, pause_note = self.report_status(ident)
        records = self.reply_records(ident)
        open_replies = [r for r in records if r.get("phase") != "resolved"]
        inbox = self.state / (ident + ".inbox")
        handled = inbox / "handled"
        # rename preserves the message's send mtime; directory mtime records the acknowledgement move.
        ack_at = mtime(handled) if any(handled.glob("[0-9]*.msg")) else None
        reply_at = max((int(r["resolved_epoch"]) for r in records
                        if r.get("phase") == "resolved" and r.get("resolved_epoch", "").isdigit()
                        and int(r["resolved_epoch"]) <= self.now), default=None)
        stamps = [s for s in (status_at, ack_at, reply_at) if s is not None and s <= self.now]
        dispatched = mtime(self.state / (ident + ".meta"))
        since = max(stamps, default=dispatched if dispatched is not None and dispatched <= self.now else None)
        evidence = f"last heard: status={status_at}; inbox acknowledgement={ack_at}; resolved reply={reply_at}"
        excluded = None
        long_wait = False
        if task["kind"] != "secondmate" and (verb == "done" or task["current_state"].get("state") == "done"):
            excluded = "excluded: done/ready task is covered by PR or completion handoff"
        elif task["kind"] == "secondmate" and not open_replies and not self.secondmate_has_work(task):
            excluded = "excluded: idle secondmate has no routed work in flight"
        elif open_decision or self.gate_awaits_human(task):
            excluded = "excluded: waiting on firstmate; its unanswered question or human-owned gate owns the next move"
        elif pause_limit and (until is None or until > self.now):
            # Keep the declared wait visible on the watcher's long cadence, not the ordinary check-in cadence.
            excluded = "declared wait uses long cadence: " + pause_note
            long_wait = True
        pending = bool(open_replies) or any(CHECK_IN_TEXT in path.read_text()
                                           for path in inbox.glob("[0-9]*.msg"))
        informational = bool(excluded and not long_wait) or pending
        if pending:
            evidence += "; pending reply/check-in: do not repeat; existing reply or inbox escalation owns recovery"
        if excluded:
            evidence += "; " + excluded
        if not stamps:
            evidence += "; no report yet: clock starts at dispatch"
        row = self.add("silent_report", ident, "check in: progress, blockers, cross-workstream dependencies",
                       since, evidence=evidence, informational=informational, consumer_task=ident)
        if not excluded and (pending or (ack_at is not None and since == ack_at)):
            # Transport activity may reset the ordinary check-in cadence, but
            # only a report or resolved reply can settle a recorded steer.
            self.silence_transport[row["id"]] = max(
                (stamp for stamp in (status_at, reply_at) if stamp is not None and stamp <= self.now), default=-1)
        if long_wait:
            row["limit_seconds"] = pause_limit
            row["overdue"] = not informational and (row["age_seconds"] is None or row["age_seconds"] >= pause_limit)

    def silent_reports(self):
        for task in self.direct_reports:
            self.source("report silence " + task["id"], self.silent_report, task)

    def check_in(self, task_id):
        row = next((r for r in self.rows.values() if r["category"] == "silent_report"
                    and r["subject"] == task_id), None)
        if not row:
            raise ValueError("no live direct report eligible for a check-in: " + task_id)
        if not row["overdue"]:
            return dict(check_in="not_sent", subject=task_id,
                        reason="report is fresh, excluded, or already has a pending request")
        task = next(t for t in self.direct_reports if t["id"] == task_id)
        env = dict(self.env)
        if task.get("spawn_gen"):
            env["FM_SEND_EXPECTED_SPAWN_GEN"] = task["spawn_gen"]
        self.run([BIN / "fm-send.sh", task_id, "--answers-none", CHECK_IN_TEXT], env=env)
        return dict(check_in="sent", subject=task_id)

    def recorded_stop(self, task):
        """True when the worker's own durable record says it stopped on purpose, so its endpoint
        being gone or its live state being unreadable is expected rather than a loss."""
        if task["current_state"].get("detail") == "task generation changed during snapshot":
            return False
        state = task["current_state"].get("state")
        if state in ("working", "blocked", "failed"):
            return False
        if state in STOP_STATES:
            return True
        return self.bash('. "$1"; last=$(last_status_line "$2"); '
                         'if [ "$(status_line_verb "$last")" = done ] || '
                         'status_is_paused "$(status_declared_wait_line "$2")"; then printf stopped; fi',
                         BIN / "fm-status-event-lib.sh", self.state / (task["id"] + ".status")).strip() == "stopped"

    def declared_done(self, task_id):
        """True when the task's latest durable status event is `done`; read without folding the log."""
        return self.bash('. "$1"; status_line_verb "$(last_status_line "$2")"', BIN / "fm-status-event-lib.sh",
                         self.state / (task_id + ".status")).strip() == "done"

    def backlog_rows(self):
        by_id = {t["id"]: t for t in self.tasks}
        dispatched = {p.name.rsplit(".", 1)[0] for p in self.state_files if p.name.endswith((".meta", ".status"))}
        today = dt.datetime.fromtimestamp(self.now, dt.timezone.utc).strftime("%Y-%m-%d")
        for record in self.backlog:
            since = epoch(record.get("since"))
            task = by_id.get(record["id"])
            if record["state"] == "in_flight" and record.get("requires_child_metadata"):
                if not task or (task["endpoint"].get("exists") is False and not self.recorded_stop(task)):
                    self.add("missing_worker", record["id"], "recover the assigned worker without discarding work",
                             since)
            elif (record["state"] == "queued" and not record.get("hold_kind")
                  and not record.get("unresolved_blocker_ids")
                  and (not record.get("hold_until") or record["hold_until"] <= today)):
                # Only work whose dispatch began (a task record or status log exists) is an obligation;
                # the rest of the queue is the captain's backlog, shown but never overdue.
                selected = record["id"] in by_id or record["id"] in dispatched
                self.add("ready_not_started", record["id"],
                         "dispatch the dependency-cleared work" if selected
                         else "informational: queued and not selected for dispatch",
                         since, informational=not selected)

    def liveness(self, task):
        alive = task["endpoint"].get("agent_alive")
        if task["endpoint"].get("exists") is True and alive not in ("alive", "dead", "missing") \
                and task.get("backend") and task["endpoint"].get("target"):
            state = self.bash('. "$1"; fm_backend_agent_state "$2" "$3"', BIN / "fm-backend.sh",
                              task["backend"], task["endpoint"]["target"]).strip()
            if state == "unverified" and task["current_state"].get("state") == "working":
                return "alive"
            alive = state
        if task["endpoint"].get("exists") is not False and alive not in ("alive", "dead", "missing"):
            raise ValueError("worker liveness is inconclusive: " + str(alive))
        return alive

    def worker_rows(self):
        for task in self.tasks:
            stopped = self.source("worker stop " + task["id"], self.recorded_stop, task)
            if stopped:  # a recorded stop explains an unreadable endpoint; it never degrades coverage
                try:
                    alive = self.liveness(task)
                except SOURCE_ERRORS:
                    alive = None
            else:
                alive = self.source("worker liveness " + task["id"], self.liveness, task)
            # Silence tracking shares this observation rather than probing again or counting a dead worker as live.
            task["endpoint"]["agent_alive"] = alive
            if (task["current_state"].get("state") == "unknown" and not stopped
                    and not (alive in ("dead", "missing")
                             and (task["current_state"].get("detail") or "").startswith("backend target gone:"))):
                self.degraded.append("worker current state " + task["id"] + ": "
                                     + (task["current_state"].get("detail") or "observation unavailable"))
            if not stopped and (task["endpoint"].get("exists") is False or alive in ("dead", "missing")):
                self.add("missing_worker", task["id"], "recover the assigned worker without discarding work",
                         mtime(self.state / (task["id"] + ".status")) or mtime(self.state / (task["id"] + ".meta")),
                         consumer_task=task["id"])
            state = task["current_state"].get("state")
            if state == "failed":
                # A scout's report is output to consume, not proof its failed
                # investigation has been resolved by the supervising owner.
                if not self.captain_dropped(task) and (task["kind"] == "scout" or not self.source(
                        "failed deliverable " + task["id"], self.deliverable_landed, task)):
                    self.add("failed_task", task["id"], "recover the failed work or record why it ends",
                             mtime(self.state / (task["id"] + ".status")),
                             consumer_task=task["id"])
            elif ((state == "done" or (state == "unknown" and stopped)) and not task["pr"].get("url")
                  and not self.captain_dropped(task)
                  # The durable status log, not the live pane, owns the completion declaration: a closed
                  # or unreadable pane must not retire the owner handoff its last `done` line created.
                  and (state == "done" or self.source("completion declaration " + task["id"],
                                                      self.declared_done, task["id"]))
                  and (task["kind"] == "scout" or not self.source(
                      "completed deliverable " + task["id"], self.deliverable_landed, task))):
                # A report still needs owner consumption, but an already landed
                # ship has no remaining review or validation handoff to advance.
                status = self.source("completion status " + task["id"], self.report_status, task["id"])
                status_at = status[0] if status else mtime(self.state / (task["id"] + ".status"))
                self.add("completed_task", task["id"],
                         "consume the report, complete the owner handoff and tear the task down"
                         if task["kind"] == "scout"
                         else "advance the committed candidate through its selected delivery path",
                         status_at, evidence="worker completion is a handoff, not final acceptance",
                         source=self.source("completion provenance " + task["id"], self.task_source, task["id"]))
            elif state == "working" and alive == "alive":
                self.source("progress " + task["id"], self.stalled, task)
            self.source("unlanded work " + task["id"], self.unlanded, task)

    def observed_epoch(self, value):
        """Progress timestamp observed during collection, clamped to self.now when written after collection started."""
        stamp = epoch(value)
        if stamp is None:
            return None
        if stamp > self.read_clock():
            return None
        return min(stamp, self.now)

    def read_clock(self):
        return self.now if self.fixed_now else max(self.now, int(time.time()))

    def task_branch(self, task, worktree):
        if worktree:
            return self.run(["git", "-C", worktree, "symbolic-ref", "--quiet", "--short", "HEAD"],
                            missing_ok=True).strip()
        return task.get("branch") or ""

    def worktree_repo_roots(self, worktree):
        top = Path(self.git(worktree, "rev-parse", "--show-toplevel")).resolve()
        common = Path(self.git(worktree, "rev-parse", "--path-format=absolute", "--git-common-dir")).resolve()
        if common.name == ".git":
            main_root = common.parent.resolve()
        else:
            cfg = self.run(["git", "--git-dir", str(common), "config", "--get", "core.worktree"],
                           missing_ok=True).strip()
            if cfg:
                wt_cfg = Path(cfg)
                main_root = (wt_cfg if wt_cfg.is_absolute() else common / wt_cfg).resolve()
            else:
                main_root = top
        roots = [str(top)]
        if main_root != top:
            roots.append(str(main_root))
        return roots

    def head_matches_worktree(self, worktree, *candidates):
        local_head = self.run(["git", "-C", worktree, "rev-parse", "HEAD"], missing_ok=True).strip()
        if not local_head:
            return False
        for sha in candidates:
            if not sha or not isinstance(sha, str):
                continue
            full = self.run(["git", "-C", worktree, "rev-parse", "--verify", "--quiet", sha + "^{commit}"],
                            missing_ok=True).strip()
            if not full:
                continue
            if full == local_head:
                return True
            probe = subprocess.run(["git", "-C", worktree, "merge-base", "--is-ancestor", local_head, full],
                                   env=self.env, capture_output=True, text=True, stdin=subprocess.DEVNULL)
            if probe.returncode == 0:
                return True
        return False

    def stalled(self, task):
        status_path = self.state / (task["id"] + ".status")
        status_stamp = self.observed_epoch(mtime(status_path))
        other_stamps = []
        worktree = self.task_worktree(task)
        if worktree:
            other_stamps.append(self.observed_epoch(int(self.git(worktree, "show", "-s", "--format=%ct", "HEAD"))))
            # The reflog stamps when a commit was observed, not when it was authored.
            other_stamps.append(self.observed_epoch(
                mtime(Path(self.git(worktree, "rev-parse", "--absolute-git-dir")) / "logs/HEAD")))
        other_since = max((s for s in other_stamps if s is not None), default=None)
        if other_since is not None and self.now - other_since < self.ages["stalled_worker"]:
            return
        if status_stamp is not None and self.now - status_stamp < self.ages["stalled_worker"]:
            return
        status_out = self.bash(
            '. "$1"; last=$(last_status_line "$2" || :); '
            'if status_is_paused "$(status_declared_wait_line "$2" || :)"; then paused=1; else paused=0; fi; '
            'printf "%s\\n%s\\n" "$paused" "$last"',
            BIN / "fm-status-event-lib.sh", status_path)
        _, _, declaration = status_out.partition("\n")
        declaration = declaration.strip()
        stamps = list(other_stamps)
        stamps.append(status_stamp)
        since = max((s for s in stamps if s is not None), default=None)
        if since is not None and self.now - since < self.ages["stalled_worker"]:
            return
        pane = [re.sub(r"[0-9]+", "#", line.strip())
                for line in self.run([BIN / "fm-peek.sh", task["id"], "80"]).splitlines()]
        signatures = [line for line in pane if SIGNATURE.search(line)]
        waits = [line for line in pane if re.search(r"\b(waiting|awaiting|lint|background job|step)\b", line, re.I)]
        wait = (waits[-1] if waits else declaration)[:150]
        if re.fullmatch(r"(?:harness |agent )?busy[.!]?", declaration.split(":", 1)[-1].strip(), re.I) and not waits:
            wait = ""
        # Elapsed time belongs in age_seconds, not in the evidence identity: time
        # passing alone must not turn the same stalled obligation into changed work.
        progress = "last progress unknown" if since is None else f"last progress at {since}"
        evidence = f"{wait or 'worker has not recorded its concrete wait'}; {progress}"
        declared_at = re.search(r"\[at=([0-9]+)\]", declaration.split(":", 1)[0])
        if declaration and declared_at and self.observed_epoch(int(declared_at[1])) is not None:
            evidence += f"; declaration at {declared_at[1]}"
        if signatures:
            evidence += "; " + signatures[-1][:150]
        self.add("stalled_worker", task["id"], "follow up on the recorded wait and recover the worker", since,
                 owner="worker:" + task["id"], evidence=evidence,
                 consumer_task=task["id"])

    def task_worktree(self, task):
        worktree = task["paths"]["worktree"].get("path")
        return worktree if worktree and Path(worktree).is_dir() else None

    def default_ref(self, worktree, mode=None):
        refs = ("refs/remotes/origin/HEAD", "refs/remotes/origin/main", "refs/remotes/origin/master",
                "refs/heads/main", "refs/heads/master")
        if mode == "local-only":
            try:
                remote = self.git(worktree, "symbolic-ref", "--quiet", "refs/remotes/origin/HEAD")
            except RuntimeError:
                remote = ""
            refs = tuple(dict.fromkeys(
                ([remote.replace("refs/remotes/origin/", "refs/heads/", 1)]
                 if remote.startswith("refs/remotes/origin/") else [])
                + ["refs/heads/main", "refs/heads/master"]))
        for ref in refs:
            try:
                self.git(worktree, "rev-parse", "--verify", "--quiet", ref)
            except RuntimeError:
                continue
            try:
                return self.git(worktree, "symbolic-ref", "--quiet", ref)
            except RuntimeError:
                return ref
        raise ValueError("default branch is unknown")

    def pending_commits(self, worktree, base, head="HEAD"):
        return self.git(worktree, "rev-list", "--reverse", "--cherry-pick", "--right-only",
                        "--no-merges", base + "..." + head).splitlines()

    def pr_pending(self, worktree, pending, pr, head_ref="HEAD"):
        head = pr["head"]["sha"]
        # rev-parse --verify --quiet exits 1 without output only for an absent object; any other failure still raises.
        if not self.run(["git", "-C", worktree, "rev-parse", "--verify", "--quiet", head + "^{commit}"],
                        missing_ok=True).strip():
            raise PrHeadMissing(head)
        uncovered = self.pending_commits(worktree, head, head_ref)
        if pending is None:
            return uncovered
        uncovered = set(uncovered)
        return [commit for commit in pending if commit in uncovered]

    def pr_head_pending(self, task, worktree, pending, pr, head_ref="HEAD"):
        """pr_pending, except that a PR head absent from this copy is a note on this task's own row.

        None means PR coverage could not be applied; the caller then judges the task without it. The ledger is
        not degraded: every other source is still read, and the task's own rows say why coverage was skipped.
        """
        try:
            return self.source("PR head " + task["id"], self.pr_pending, worktree, pending, pr, head_ref)
        except PrHeadMissing as missing:
            self.missing_heads[task["id"]] = str(missing)
            return None

    def custody_proof(self, checkout, task, *refs):
        """bin/fm-custody.sh prove --json: the one landed-or-held predicate, exit 1 (unproven) included."""
        base = ["--base", self.default_ref(checkout, "local-only")] if task.get("mode") == "local-only" else []
        proof = json.loads(self.bash('"$1" prove --json "${@:2}" || [ "$?" = 1 ]', BIN / "fm-custody.sh",
                                     *base, checkout, task["id"], *refs))
        if proof["verdict"] == "unknown":
            raise ValueError("custody proof is unknown: " + proof["why"])
        return proof

    @staticmethod
    def custody_fingerprint(proof):
        return fingerprint("\n".join(sorted(f"{c['ref']} {c['sha']}" for c in proof["custody"])))

    def captain_dropped(self, task):
        return any(record.get("id") == task["id"] and record.get("captain_drop") for record in self.backlog)

    def deliverable_landed(self, task):
        if self.captain_dropped(task):
            return True
        if task["kind"] == "scout":
            report = self.data / task["id"] / "report.md"
            return report.is_file() and not report.is_symlink() and report.stat().st_size > 0
        worktree = self.task_worktree(task)
        pr = self.pr_state(task["pr"]["url"]) if task["pr"].get("url") else None
        if not worktree:
            return bool(pr and pr.get("merged_at"))
        if self.git(worktree, "status", "--porcelain"):
            return False
        if pr and pr.get("merged_at"):
            uncovered = self.pr_head_pending(task, worktree, None, pr)
            if uncovered == []:
                return True
        return self.custody_proof(worktree, task, "HEAD")["verdict"] == "landed"

    def unlanded(self, task):
        if task["kind"] != "ship" or self.captain_dropped(task):
            return
        worktree = self.task_worktree(task)
        checkout = worktree or (task.get("project") if task.get("project") and Path(task["project"]).is_dir() else None)
        if not checkout:
            return
        proof = self.custody_proof(checkout, task, *(["HEAD"] if worktree else []))
        base = proof["base"]
        head = proof["tips"][0]["sha"] if worktree else None
        held = [c for c in proof["custody"] if c["landed"] is False]
        unknown = [c for c in proof["custody"] if c["landed"] is None]
        pending, coverage = [], ""
        if worktree and proof["tips"][0]["state"] != "landed":
            pending = self.pending_commits(worktree, base, head)
            pr = self.pr_state(task["pr"]["url"]) if task["pr"].get("url") else None
            if pending and pr and (pr.get("merged_at") or pr.get("state") == "open"):
                covered = self.pr_head_pending(task, worktree, pending, pr, head)
                if covered is not None:
                    pending = covered
            missing = self.missing_heads.get(task["id"])
            coverage = f"; PR head {missing[:8]} is not in this copy, so PR coverage was not applied" if missing else ""
        # A held commit is never silent: custody keeps it, but it is still not landed.
        if unknown:
            self.degraded.append(f"custody comparison {task['id']}: {len(unknown)} held tip(s) could not be compared with {base}")
        if not pending and not held and not unknown:
            return
        tips = [c["sha"] for c in held + unknown]
        unlanded_work = [commit for tip in tips for commit in self.pending_commits(checkout, base, tip)]
        listed = list(dict.fromkeys(pending + unlanded_work + tips))
        oldest = min(int(self.git(checkout, "show", "-s", "--format=%ct", c)) for c in listed)
        title = self.git(checkout, "show", "-s", "--format=%s", (pending or listed)[-1])
        evidence = f"{len(pending)} commit(s) not on {base}{coverage}; newest: {title}" if pending else \
            f"{len(held) or len(unknown)} custody tip(s) not confirmed on {base}; newest: {title}" if unknown and not held else \
            f"{len(held)} custody tip(s) not on {base}; newest: {title}"
        if held:
            evidence += f"; held in custody by {len(held)} ref(s)"
        if unknown:
            evidence += f"; {len(unknown)} held tip(s) could not be compared with {base}, so their landing is unknown"
        self.add("unlanded_commit", task["id"], "land this work through its PR, or obtain the captain's drop",
                 oldest, evidence=evidence,
                 source=self.source("commit provenance " + task["id"], lambda: dict(
                     self.task_source(task["id"]), kind="commits", worktree=str(Path(checkout).resolve()),
                     head=head, copy_path=task["paths"]["worktree"].get("path"), copy_present=bool(worktree),
                     mode=task.get("mode"), base=base, base_commit=proof["base_commit"], commits=fingerprint(listed),
                     custody=self.custody_fingerprint(proof))))

    def forge(self, path):
        """Pages of one conditional REST read, flattened; fm-gh-rest.sh owns the ETag cache and quota headers."""
        pages = json.loads(self.run([GH_REST, "get", path, "--paginate", "--slurp"]))
        return [row for page in pages for row in (page if isinstance(page, list) else [page])]

    def quota_reset(self):
        try:
            return int(json.loads((self.state / "gh-ratelimit.core.json").read_text())["reset"])
        except (OSError, ValueError, KeyError, TypeError):
            return None

    def pr_state(self, url):
        if url in self.prs:
            return self.prs[url]
        match = GITHUB_PR.fullmatch(url)
        if not match:
            self.add("coverage", "no forge coverage: " + url,
                     "none: this pull request is not on GitHub, so it is outside this ledger's scope",
                     None, evidence="unsupported PR forge: " + url, informational=True)
            self.prs[url] = None
            return None
        pr = self.source("PR state " + url, lambda: self.forge(f"/repos/{match[1]}/pulls/{match[2]}")[0])
        self.prs[url] = pr
        return pr

    def load_ownership(self):
        """PRs this home owns: recorded on its tasks or backlog, or opened from a task's branch."""
        self.owned_urls = {t["pr"]["url"] for t in self.tasks if t["pr"].get("url")}
        for record in self.backlog:
            for link in [record.get("pr_url"), *(record.get("links") or [])]:
                if isinstance(link, str) and GITHUB_PR.fullmatch(link):
                    self.owned_urls.add(link)

    def owns_pr(self, pr):
        head = pr.get("head") or {}
        return pr["html_url"] in self.owned_urls or \
            (((head.get("repo") or {}).get("full_name") or "").casefold(), head.get("ref")) in self.owned_branches

    def repo_slugs(self):
        paths = {t["project"] for t in self.tasks if t.get("project")}
        if not self.lane:  # a lane's shared clones are not its obligations; only the main home surveys them
            if (self.home / ".git").exists():
                paths.add(str(self.home))
            if self.projects_dir.is_dir():
                projects = self.source("projects inventory", lambda: list(self.projects_dir.iterdir())) or []
                paths |= {str(p) for p in projects if (p / ".git").exists()}
        slugs = set()
        for url in self.owned_urls:
            match = GITHUB_PR.fullmatch(url)
            if match:
                slugs.add(match[1])
        for task in self.tasks:
            url = task["pr"].get("url")
            if not url:
                continue
            match = GITHUB_PR.fullmatch(url)
            if match:
                slugs.add(match[1])
            else:
                self.pr_state(url)
        for path in sorted(paths):
            origin = self.source("project origin " + path, self.repo_origin, path)
            if not origin:
                continue
            match = GITHUB_ORIGIN.fullmatch(origin)
            if match:
                slugs.add(match[1])
                self.owned_branches.update((match[1].casefold(), t["branch"]) for t in self.tasks
                                           if t.get("project") == path and t.get("branch"))
            elif is_local_origin(origin):  # a local path has no forge to read
                self.add("coverage", "no forge coverage: " + Path(path).name,
                         "none: this project's origin is a local path, so it has no forge pull requests to collect",
                         None, evidence=f"{path}: local origin {origin}", informational=True)
            else:
                self.add("coverage", "no forge coverage: " + Path(path).name,
                         "none: this project's origin is not GitHub, so its pull requests are outside this ledger's scope",
                         None, evidence=f"{path}: unsupported non-GitHub origin {origin}", informational=True)
        return sorted(slugs)

    def repo_origin(self, path):
        self.git(path, "rev-parse", "--git-dir")
        return self.run(["git", "-C", path, "config", "--get", "remote.origin.url"], missing_ok=True).strip()

    def latest_checks(self, slug, sha):
        runs = [c for page in self.forge(f"/repos/{slug}/commits/{sha}/check-runs?per_page=100")
                for c in page.get("check_runs", [])]
        newest = {}
        for run in runs:  # a re-run supersedes an older run of the same check
            key = (run.get("app", {}).get("id"), run.get("name"))
            if key not in newest or run.get("id", 0) > newest[key].get("id", 0):
                newest[key] = run
        statuses = {}
        for status in self.forge(f"/repos/{slug}/commits/{sha}/statuses?per_page=100"):
            statuses.setdefault(status["context"], status)  # newest first
        return list(newest.values()), list(statuses.values())

    def review_pass(self, slug, pr, task):
        """The record owner's verified independent-review evidence at this live head.

        review_lanes is only a discovery hint: a repository absent from it is
        not checked for review readiness, and the lane ids themselves supply no
        verdict or model metadata. bin/fm-review-record.py is the sole
        authority, asked once for the live head (it may accept a PASS carried
        across a clean base update) and consumed as one
        atomic fm-review-verification.v1 object. A typed not-qualified answer is
        ordinary absence of qualifying review; unreadable or corrupt history and
        invalid input degrade coverage instead of reading as unreviewed. The
        record owner derives authors from the owning task and the PR's live
        base, so a PR no task owns is not checked.
        """
        if slug.casefold() not in self.review_lanes or task is None:
            return None
        url, sha, base = pr["html_url"], pr["head"]["sha"], pr["base"]["sha"]
        script = ('"$1" verify --pr "$2" --head "$3" --task "$4" --base "$5" --review-only --json; '
                  'rc=$?; printf "\\n__FM_REVIEW_EXIT=%s\\n" "$rc"; exit 0')
        try:
            out = self.bash(script, BIN / "fm-review-record.py", url, sha, task["id"], base)
        except SOURCE_ERRORS as error:
            self.degraded.append(f"review record for {url}: {str(error)[:160]}")
            return None
        lines = out.splitlines()
        code = next((int(line.split("=", 1)[1]) for line in lines
                     if line.startswith("__FM_REVIEW_EXIT=") and line.split("=", 1)[1].isdigit()), None)
        payload = next((line for line in lines
                        if line.strip() and not line.startswith("__FM_REVIEW_EXIT=")), "")
        try:
            evidence = json.loads(payload) if payload else None
        except ValueError:
            evidence = None
        if code is None or not isinstance(evidence, dict) \
                or evidence.get("schema") != "fm-review-verification.v1":
            self.degraded.append(f"review record for {url}: the verifier did not return one typed fm-review-verification.v1 object")
            return None
        error = evidence.get("error") if isinstance(evidence.get("error"), dict) else {}
        if evidence.get("ok") is True and evidence.get("basis") == "independent-review":
            at, reader_model = evidence.get("at"), evidence.get("reader_model")
            reader_family, groups = evidence.get("reader_family"), evidence.get("author_groups")
            families = {author.get("family") for authors in groups.values()
                        for author in authors} if isinstance(groups, dict) else set()
            if type(at) is not int or at < 0 or not isinstance(reader_model, str) \
                    or not isinstance(reader_family, str) or not families \
                    or evidence.get("head") != sha:
                self.degraded.append(f"review record for {url}: a success envelope is not this exact head's independent review evidence")
                return None
            if at > self.now:
                return None
            authors = "+".join(sorted(str(family) for family in families))
            return at, reader_model, reader_family, authors
        if evidence.get("ok") is False and error.get("kind") == "not-qualified":
            return None
        reason = error.get("message") or "no typed failure reason"
        self.degraded.append(f"review record for {url}: {error.get('kind') or 'unexpected result'}: {str(reason)[:140]}")
        return None

    def required_checks_green(self, slug, pr, checks, statuses):
        base = pr["base"]["ref"]
        key = (slug, base)
        if key not in self.required:
            from urllib.parse import quote
            branch = quote(base, safe="")
            summary = self.forge(f"/repos/{slug}/branches/{branch}")[0]
            requirements = []
            if summary["protected"]:
                protection = summary["protection"]["required_status_checks"]
                requirements += [(r["context"], r.get("app_id")) for r in protection.get("checks", [])]
                requirements += [(context, None) for context in protection.get("contexts", [])]
            for rule in self.forge(f"/repos/{slug}/rules/branches/{branch}"):
                if rule["type"] == "required_status_checks":
                    requirements += [(r["context"], r.get("integration_id"))
                                     for r in rule["parameters"]["required_status_checks"]]
            self.required[key] = [(name, None if app == -1 else app) for name, app in requirements]
        # Match app-bound requirements to the actual producer; missing checks never count as green.
        # A commit status names no producing app, so only a matching check run satisfies an app binding.
        for name, app in self.required[key]:
            runs = [c for c in checks if c.get("name") == name and
                    (app is None or c.get("app", {}).get("id") == app)]
            contexts = [s for s in statuses if s.get("context") == name] if app is None else []
            if not runs and not contexts:
                return False
            if any(c.get("status") != "completed" or c.get("conclusion") not in
                   ("success", "neutral", "skipped") for c in runs):
                return False
            if any(s.get("state") != "success" for s in contexts):
                return False
        return True

    def pr_row(self, slug, pr):
        url, sha = pr["html_url"], pr["head"]["sha"]
        task = next((t for t in self.tasks if t["pr"].get("url") == url), None)
        worker = "worker:" + task["id"] if task else "firstmate"
        checks, statuses = self.latest_checks(slug, sha)
        red = [c for c in checks if c.get("conclusion") in RED_CONCLUSIONS]
        red += [s for s in statuses if s["state"] in ("failure", "error")]
        task_id = task["id"] if task else next((r["id"] for r in self.backlog
                    if url == r.get("pr_url") or url in (r.get("links") or [])), None)
        source = self.source("PR provenance " + url, self.task_source, task_id) if task_id else self.source_context()
        provenance = dict(source, kind="pr", url=url, head=sha) if source is not None else None
        if red:
            since = min((epoch(c.get("completed_at") or c.get("updated_at") or c.get("created_at")) or self.now)
                        for c in red)
            self.add("red_check", url, "diagnose: code or test", since, worker,
                     "; ".join(c.get("name") or c.get("context") or "check" for c in red), source=provenance)
            return
        pending = (not checks and not statuses) or any(c.get("status") != "completed" for c in checks) \
            or any(s["state"] == "pending" for s in statuses)
        review = self.review_pass(slug, pr, task)
        green = not pending and all(c.get("conclusion") in ("success", "neutral", "skipped") for c in checks) \
            and all(s.get("state") == "success" for s in statuses)
        if review and green and not pr.get("draft") and self.required_checks_green(slug, pr, checks, statuses):
            finished = [epoch(c.get("completed_at")) for c in checks] \
                + [epoch(s.get("updated_at") or s.get("created_at")) for s in statuses]
            since = max([review[0]] + [stamp for stamp in finished if stamp is not None])
            self.add("review_pass_not_merged", url, MERGE_ACTION_REVIEWED_PR, since,
                     evidence=(f"independent review PASS by {review[1]} ({review[2]} reviewing {review[3]}) "
                               f"at live head {sha}; required checks green"))
            return
        if pr.get("draft"):
            owner, action = worker, "finish the PR and mark it ready"
        elif pending:
            owner, action = "firstmate", "monitor CI and route its result"
        elif pr.get("requested_reviewers") or pr.get("requested_teams"):
            people = [r["login"] for r in pr.get("requested_reviewers", [])]
            teams = ["team:" + t["slug"] for t in pr.get("requested_teams", [])]
            owner, action = ",".join(people + teams), "complete the requested PR review"
        else:
            owner, action = "firstmate", MERGE_ACTION_GREEN_PR
        self.add("open_pr", url, action, epoch(pr.get("updated_at")), owner, source=provenance)

    def pr_rows(self, slug):
        pulls = self.forge(f"/repos/{slug}/pulls?state=open&per_page=100")
        for pr in pulls:
            url = pr["html_url"]
            if not GITHUB_PR.fullmatch(url):
                self.pr_state(url)
                continue
            self.prs[url] = pr
            if self.owns_pr(pr):
                self.source(f"PR {slug}#{pr.get('number', '?')}", self.pr_row, slug, pr)

    def source_context(self):
        return {name: str(path.resolve()) for name, path in
                (("home", self.home), ("state", self.state), ("data", self.data), ("config", self.config))}

    def task_source(self, task):
        source = dict(self.source_context(), task=task)
        meta = self.state / (task + ".meta")
        if meta.is_symlink():
            raise ValueError(f"task metadata {meta.name} must not be a symbolic link")
        if meta.exists() and not meta.is_file():
            raise ValueError(f"task metadata {meta.name} must be a regular file")
        source["generation"] = fingerprint(meta.read_text()) if meta.is_file() else None
        return source

    @staticmethod
    def decision_identity(stream, key, decision):
        """The canonical opening's identity, independent of optional task provenance."""
        return dict(stream=stream, key=key, decision=fingerprint(decision))

    def status_decisions(self, task):
        path = self.state / (task + ".status")
        if path.is_symlink() or not path.is_file():
            raise ValueError("decision status must be a regular file")
        out = self.bash('[ -r "$2" ] || exit 1; . "$1/fm-status-decision-lib.sh"; '
                        'status_open_decisions_dated "$2" "" --with-identity', BIN, path)
        decisions = []
        for line in out.splitlines():
            key, verb, opened, opening, stream, summary = line.split("\t", 5)
            device, inode = stream.split(":")
            # The digest now includes the opening ordinal, so a binding recorded under the older digest
            # no longer matches and that question needs one fresh action to reconcile it.
            decision = "\t".join((key, verb, opened, opening, summary))
            decisions.append(dict(key=key, verb=verb, opened=opened, summary=summary,
                                  identity=self.decision_identity([int(device), int(inode)], key, decision)))
        return decisions

    def decision_source(self, task, identity, observed_pr=None):
        path = self.state / (task + ".status")
        if path.is_symlink() or not path.is_file():
            raise ValueError("decision status must be a regular file")
        source = dict(self.task_source(task), kind="status", **identity)
        if observed_pr is None:
            assigned = next((t for t in self.tasks if t["id"] == task), {})
            pr = self.prs.get(assigned.get("pr", {}).get("url"))
            if pr and pr.get("head", {}).get("sha"):
                observed_pr = dict(url=pr["html_url"], head=pr["head"]["sha"])
        if observed_pr is not None:
            source["pr"] = observed_pr
        return source

    def hold_source(self, record):
        # The canonical backlog projection, not hold-reason prose, owns eligibility.
        return dict(self.source_context(), kind="captain_hold", task=record["id"],
                    decision=fingerprint({key: record.get(key) for key in
                        ("id", "state", "hold_kind", "hold_bucket", "hold_set", "hold_reason",
                         "hold_until", "unresolved_blocker_ids", "body_lines")}))

    def question_rows(self):
        for record in self.backlog:
            if record.get("hold_kind") == "captain" and record.get("hold_bucket") in ("live", "aged"):
                self.add("unanswered_question", record["id"] + ":captain-hold",
                         "resolve the captain hold or record its next decision date",
                         epoch(record.get("hold_set") or record.get("since")), owner="captain",
                         evidence=record.get("hold_reason") or record.get("title") or "",
                         source=self.hold_source(record))
        for status in (p for p in self.state_files if p.name.endswith(".status")):
            if status.is_symlink():
                continue
            try:
                decisions = self.status_decisions(status.stem)
            except SOURCE_ERRORS as error:
                self.degraded.append(f"questions {status.name}: {str(error)[:120]}")
                continue
            for decision in decisions:
                key, opened = decision["key"], decision["opened"]
                if decision["verb"] == "spec-conflict":
                    row = self.add("spec_conflict", f"{status.stem}:{key}",
                                   "resolve the spec/test conflict via captain-hold answer or fm-send --resolve-key",
                                   int(opened) if opened.isdigit() else None, owner="captain",
                                   evidence=f"spec-conflict [key={key}]: {decision['summary']}",
                                   opening=decision["identity"],
                                   source=self.source("question provenance " + status.name,
                                                      self.decision_source, status.stem, decision["identity"]))
                    row["captain_visible"] = True
                else:
                    self.add("unanswered_question", f"{status.stem}:{key}",
                             "answer or close this question, or record why it no longer applies",
                             int(opened) if opened.isdigit() else None,
                             evidence=f"{decision['verb']}: {decision['summary']}", opening=decision["identity"],
                             source=self.source("question provenance " + status.name,
                                                self.decision_source, status.stem, decision["identity"]))

    def board_answer_rows(self):
        inbox = self.state / "procevent-inbox"
        try:
            results = sorted(inbox.iterdir())
        except FileNotFoundError:
            return
        for result in results:
            if result.suffix != ".result" or result.is_symlink() or not result.is_file():
                continue
            handled = result.with_suffix(".handled")
            if handled.exists() or handled.is_symlink():
                continue
            adapter_file = result.with_suffix(".adapter")
            if not adapter_file.is_file() or adapter_file.is_symlink():
                continue
            adapter = self.source("board answer adapter " + result.name, adapter_file.read_text)
            if adapter is None or adapter.strip() != "lavish":
                continue
            owner_file = result.with_suffix(".owner-task")
            task = None
            if owner_file.is_file() and not owner_file.is_symlink():
                task = self.source("board answer owner " + result.name, owner_file.read_text)
            owner_task = task.strip() if task and task.strip() else ""
            if self.owner_working(owner_task):
                self.add("unhandled_board_answer", result.name,
                         f"informational: live working owner task {owner_task} holds this board round",
                         mtime(result), owner="worker:" + owner_task, evidence=result, informational=True)
                continue
            self.add("unhandled_board_answer", result.name,
                     f"read and route the captured board answer {result}; owner task: "
                     + (owner_task or "unknown (no owner task recorded)"),
                     mtime(result), evidence=result)

    @staticmethod
    def spawn_gen(path):
        """The last spawn_gen= value, as bin/fm-wake-lib.sh's fm_teardown_return_pending reads it."""
        value = ""
        for line in path.read_text().splitlines():
            if line.startswith("spawn_gen="):
                value = line[len("spawn_gen="):]
        return value

    def linked_record_text(self, marker, task_id):
        """The evidence text of a linked return-pending record, which counts as pending whatever it holds.

        The target is read only when it is a regular file of at most LINKED_RECORD_MAX_BYTES and is not
        another task's record; a FIFO, device, directory, oversized, missing or unreadable target, or another
        task's record, gives empty text, the same outcome as an unreadable record.
        """
        try:
            target = marker.resolve(strict=True)
            if not stat.S_ISREG(os.lstat(target).st_mode):
                return ""
        except (OSError, RuntimeError, ValueError):
            return ""
        own = task_id + ".teardown-return-pending"
        prefix = target.name.split(".", 1)[0]
        if target.name.endswith(".teardown-return-pending") and target.name != own:
            return ""
        if prefix != task_id and (self.state / (prefix + ".meta")).exists():
            return ""
        try:
            fd = os.open(target, os.O_RDONLY | os.O_NONBLOCK | getattr(os, "O_NOFOLLOW", 0))
        except OSError:
            return ""
        try:
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode) or info.st_size > LINKED_RECORD_MAX_BYTES:
                return ""
            data = os.read(fd, LINKED_RECORD_MAX_BYTES + 1)
        except OSError:
            return ""
        finally:
            os.close(fd)
        if len(data) > LINKED_RECORD_MAX_BYTES:
            return ""
        return data.decode("utf-8", "replace")

    def interrupted_teardown_rows(self):
        """A teardown that closed a pool task but has not returned its slot leaves a record naming that task."""
        for marker in self.state_files:
            if not marker.name.endswith(".teardown-return-pending"):
                continue
            linked = marker.is_symlink()
            if not linked and not marker.is_file():
                continue
            task_id = marker.name[:-len(".teardown-return-pending")]
            meta = self.state / (task_id + ".meta")
            if meta.is_symlink() or not meta.is_file():
                continue
            if not linked and self.spawn_gen(marker) != self.spawn_gen(meta):
                continue
            text = self.linked_record_text(marker, task_id) if linked else marker.read_text()
            fields = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
            child = f" for child {fields['child']}" if fields.get("child") else ""
            self.add("interrupted_teardown", task_id,
                     f"re-run bin/fm-teardown.sh {task_id} to finish returning its pool slot{child}; "
                     "its processes and endpoint may already be closed",
                     mtime(marker), evidence=fields.get("slot", ""))

    def owner_working(self, owner_task):
        """A board round held by a live, working owner task is the worker's to finish, not an overdue answer."""
        task = next((t for t in self.tasks if t["id"] == owner_task), None)
        if task is None or task["current_state"].get("state") != "working":
            return False
        try:
            return self.liveness(task) == "alive"
        except SOURCE_ERRORS:
            return False

    # -- run -------------------------------------------------------------------------------------

    def collect(self):
        self.source("state inventory", self.read_state_inventory)
        self.source("fleet snapshot", self.read_snapshot)
        self.source("backlog", self.backlog_rows)
        self.source("ownership", self.load_ownership)
        slugs = self.source("project origins", self.repo_slugs) or []
        for slug in slugs:
            self.source("open PRs " + slug, self.pr_rows, slug)
        self.source("workers", self.worker_rows)
        self.source("report silence", self.silent_reports)
        self.source("questions", self.question_rows)
        self.source("board answers", self.board_answer_rows)
        self.source("interrupted teardowns", self.interrupted_teardown_rows)
        if self.degraded:
            self.add("coverage", "ledger degraded", "restore the unreadable sources and rerun the reconciler",
                     None, evidence="; ".join(self.degraded))

    def hold_last(self, reason):
        """Quota is below the floor: keep the last published rows, each marked stale, and say when it resets."""
        self.stale_reason = reason
        self.rows = {}
        self.degraded = []
        previous = None
        try:
            target = self.state / "open-loops.json"
            if not target.is_symlink():
                previous = json.loads(target.read_text())
            if not (isinstance(previous, dict) and previous.get("schema") == "fm-open-loops.v1"
                    and isinstance(previous.get("rows"), list) and isinstance(previous.get("generated_epoch"), int) and not isinstance(previous.get("generated_epoch"), bool)):
                previous = None
        except (OSError, ValueError):
            previous = None
        if previous is None:  # nothing to hold: say so rather than read as "nothing owed"
            self.degraded.append(reason)
            self.add("coverage", "ledger degraded", "restore the unreadable sources and rerun the reconciler",
                     None, evidence=reason)
            return
        self.stale_generated = previous["generated_epoch"]
        for row in previous["rows"]:
            if isinstance(row, dict) and isinstance(row.get("id"), str) and row.get("subject") != "ledger stale":
                self.rows[row["id"]] = dict(row, stale=True)
        self.add("coverage", "ledger stale", "wait for the GitHub quota window to reset; the next run refreshes every row",
                 None, evidence=reason, informational=True)

    def consumer_observations(self):
        """Reuse this collection's liveness, bound to the captured task generation."""
        observations = {}
        for task in self.direct_reports:
            if not task.get("spawn_gen") or task["current_state"].get("detail") == "task generation changed during snapshot":
                continue
            meta = self.state / (task["id"] + ".meta")
            try:
                if meta.is_symlink() or not meta.is_file():
                    continue
                text = meta.read_text()
                fields = dict(line.split("=", 1) for line in text.splitlines() if "=" in line)
                if fields.get("spawn_gen") != task["spawn_gen"]:
                    continue
            except SOURCE_ERRORS:
                continue  # optional/unknown availability is not proof of a healthy consumer
            endpoint = task["endpoint"]
            unavailable = endpoint.get("exists") is False or endpoint.get("agent_alive") in ("dead", "missing")
            available = False if unavailable else True if endpoint.get("agent_alive") == "alive" else None
            observations[task["id"]] = dict(
                source=dict(self.source_context(), task=task["id"], generation=fingerprint(text)),
                spawn_gen=task["spawn_gen"], available=available)
        return observations

    def result(self, consumers=None):
        rows = sorted(self.rows.values(), key=lambda r: (r["category"], r["subject"]))
        if consumers is None:
            consumers = self.consumer_observations()
        for row in rows:
            source = row.get("source")
            task = source.get("task") if isinstance(source, dict) else self.consumer_tasks.get(row["id"])
            observed = consumers.get(task)
            if observed and (source is None or all(source.get(key) == value for key, value in observed["source"].items())):
                # These direct-report rows are bound by their producer. Missing optional liveness
                # provenance must not change the existing collector coverage verdict.
                if source is None:
                    row["source"] = observed["source"]
                row["consumer"] = observed
            row["current_identity"] = row_digest(row)
        report = dict(schema="fm-open-loops.v1", generated_epoch=self.stale_generated or self.now,
                      home=str(self.home), complete=not self.degraded and not self.stale_reason,
                      rows=rows)
        if self.heartbeat and self.home_input_source is not None:
            report["home_input_source"] = self.home_input_source
            report["home_input_generated_epoch"] = self.home_input_generated_epoch
        if self.stale_reason:
            report.update(stale=True, stale_reason=self.stale_reason,
                          stale_until_epoch=self.quota_reset())
        return report

    def publish(self):
        self.state.mkdir(parents=True, exist_ok=True)
        lock_fd = os.open(self.state / ".open-loops.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        try:
            fcntl.lockf(lock_fd, fcntl.LOCK_EX, 1, 1)
            return self.publish_locked()
        finally:
            os.close(lock_fd)

    def publish_locked(self):
        target = self.state / "open-loops.json"
        if target.is_symlink():
            raise ValueError("open-loop ledger must not be a symbolic link")
        consumers = self.consumer_observations()
        report = self.result(consumers)
        try:
            previous = read_ledger(self.state)
        except (OSError, ValueError):  # an unreadable ledger has no handling to keep; this publication replaces it
            previous = None
        if previous and "handling" in previous:
            handling = report["handling"] = previous["handling"]
            current = {row["id"]: idx for idx, row in enumerate(report["rows"])}
            unfinished = {task["id"] for task in self.tasks
                          if task["current_state"].get("state") not in STOP_STATES | {"failed"}}
            losses = {row["source"]["task"]: row["consumer"] for row in report["rows"]
                      if row["category"] == "missing_worker" and consumer_unavailable(row)
                      and row["source"]["task"] in unfinished}
            # Secondmate silence uses the same producer, but secondmates do not
            # enter worker_rows. Use only their already verified local endpoint.
            for task in self.direct_reports:
                observed = consumers.get(task["id"])
                if task["kind"] == "secondmate" and not task.get("remote") and observed \
                        and observed["available"] is False \
                        and task["current_state"].get("state") not in STOP_STATES | {"failed"}:
                    losses[task["id"]] = observed
            for row in previous["rows"]:
                ident = row["id"]
                if not row.get("overdue") or row.get("stale") \
                        or row.get("category") not in ("silent_report", "stalled_worker"):
                    continue
                action = handling["actions"].get(ident, {})
                if action.get("kind") != "steered" or not same_work(action, row, previous["generated_epoch"]):
                    continue
                source = row.get("source")
                if source is not None and not isinstance(source, dict):
                    continue
                source = source or {}
                slot = current.get(ident)
                if slot is not None:
                    # The silence producer's ordinary cadence is transport-aware.
                    # Preserve the original result clock and evidence while only
                    # transport changed, not a report, reply, or intentional wait.
                    observed = report["rows"][slot]
                    sent = action.get("sent_epoch", action.get("at_epoch"))
                    if ident not in self.silence_transport or type(sent) is not int \
                            or self.silence_transport[ident] >= sent or observed.get("stale") \
                            or observed["limit_seconds"] != row["limit_seconds"]:
                        continue
                    new_source = observed.get("source") or {}
                    if source and new_source and any(source.get(key) != new_source.get(key)
                                                     for key in ("home", "state", "data", "config", "task")):
                        continue
                    retained = dict(observed, age_seconds=row["age_seconds"], overdue=True, evidence=row["evidence"])
                    retained.pop("informational", None)
                else:
                    # Endpoint loss stops these live-only producers, but is
                    # not a report or resumed work. Keep only verified losses.
                    loss = losses.get(source.get("task"))
                    if not loss or not all(source.get(key) == loss["source"][key]
                                           for key in ("home", "state", "data", "config", "task")):
                        continue
                    retained = dict(row, source=loss["source"], consumer=loss)
                if type(retained.get("age_seconds")) is int:
                    retained["age_seconds"] += max(0, self.now - previous["generated_epoch"])
                if slot is None:
                    current[ident] = len(report["rows"])
                    report["rows"].append(retained)
                else:
                    report["rows"][slot] = retained
            if not report["complete"]:
                presented = {ident for actor in handling["presentations"].values() for ident in actor}
                for row in previous["rows"]:
                    # Unconfirmed either way: shown stale, never an overdue obligation needing a receipt.
                    seen = row.get("last_seen", previous["generated_epoch"])
                    if row["id"] in presented and row["id"] not in current and self.now - seen < DAY_SECONDS:
                        retained = dict(row, stale=True, overdue=False, informational=True, last_seen=seen)
                        if retained.get("age_seconds") is not None:
                            retained["age_seconds"] += max(0, self.now - previous["generated_epoch"])
                        report["rows"].append(retained)
            published = {row["id"] for row in report["rows"]}
            handling["actions"] = {ident: action for ident, action in handling["actions"].items()
                                   if ident in published}
            handling["presentations"] = {actor: {ident: sequence for ident, sequence in pending.items()
                                                 if ident in published}
                                         for actor, pending in handling["presentations"].items()}
            handling["presented_at"] = {actor: {ident: stamp for ident, stamp in stamps.items() if ident in published}
                                        for actor, stamps in handling.get("presented_at", {}).items()}
            open_episodes = {row["id"] for row in report["rows"] if row.get("overdue") or row.get("stale")}
            handling["episodes"] = {ident: episode for ident, episode in handling.get("episodes", {}).items()
                                    if ident in open_episodes}
            for row in report["rows"]:
                if captain_visible(handling["actions"].get(row["id"], {}), row, self.now):
                    row["captain_visible"] = True
        for row in report["rows"]:
            action = report.get("handling", {}).get("actions", {}).get(row["id"], {})
            if steer_needs_followup(action, row, self.now):
                action["requires_followup"] = True
            row["current_identity"] = notification_identity(row, action, self.now)
        write_ledger(self.state, report)
        try:
            (self.state / ".open-loops-stale-surfaced").unlink()
        except FileNotFoundError:
            pass
        return report


def render(report):
    lines = ["bin: " + str(BIN / "fm-open-loops.sh"),
             "description: Reconcile assigned work against live delivery evidence",
             "complete: " + str(report["complete"]).lower(), f"generated_epoch: {report['generated_epoch']}"]
    fields = ["category", "subject", "owner", "next_action", "age_seconds", "overdue", "evidence"]
    if report["rows"]:
        lines.append(f"rows[{len(report['rows'])}]{{{','.join(fields)}}}:")
        lines += ["  " + ",".join(json.dumps(r.get(f), ensure_ascii=False) for f in fields) for r in report["rows"]]
    else:
        lines.append("rows: []")
    lines.append("help: Run bin/fm-open-loops.sh --json for age limits and structured rows")
    return "\n".join(lines)


def read_ledger(state):
    path = state / "open-loops.json"
    if path.is_symlink():
        raise ValueError("open-loop ledger must not be a symbolic link")
    if not path.exists():
        return None
    report = json.loads(path.read_text())
    handling = report.get("handling", {}) if isinstance(report, dict) else None
    if not isinstance(report, dict) or report.get("schema") != "fm-open-loops.v1" \
            or type(report.get("generated_epoch")) is not int or not isinstance(report.get("rows"), list) \
            or any(not isinstance(row, dict) or not isinstance(row.get("id"), str) for row in report["rows"]) \
            or not isinstance(handling, dict) or handling and (
                type(handling.get("sequence")) is not int
                or not isinstance(handling.get("actions"), dict) or not isinstance(handling.get("presentations"), dict)
                or not isinstance(handling.get("presented_at", {}), dict)
                or not isinstance(handling.get("episodes", {}), dict)
                or any(not isinstance(v, dict) for v in handling.get("episodes", {}).values())
                or not isinstance(handling.get("completed", {}), dict)
                or any(type(v) is not int for v in handling.get("completed", {}).values())
                or any(not isinstance(v, dict) for v in handling.get("presented_at", {}).values())
                or any(not isinstance(v, dict) for v in [*handling["actions"].values(),
                                                         *handling["presentations"].values()])):
        raise ValueError("unsupported open-loop ledger")
    return report


def write_ledger(state, report, receipt=False):
    target = state / "open-loops.json"
    if target.is_symlink():
        raise ValueError("open-loop ledger must not be a symbolic link")
    publication = target.stat() if receipt else None
    fd, temp = tempfile.mkstemp(prefix=".open-loops-", dir=state)
    try:
        with os.fdopen(fd, "w") as stream:
            json.dump(report, stream)
            stream.write("\n")
            stream.flush()
            os.fsync(stream.fileno())
        if publication is not None:
            # The watcher dates reconciler freshness from the heartbeat's mtime;
            # recording an action must not conceal a stopped collector.
            os.utime(temp, ns=(publication.st_atime_ns, publication.st_mtime_ns))
        os.replace(temp, target)
    finally:
        if os.path.exists(temp):
            os.unlink(temp)


def overdue_rows(report, now):
    rows = []
    for original in report.get("rows", []):
        row = dict(original)
        age = row.get("age_seconds")
        if age is not None:
            row["age_seconds"] = age + max(0, now - report["generated_epoch"])
        if not row.get("informational") and (age is None or row["age_seconds"] >= row["limit_seconds"]):
            rows.append(row)
    return rows


def row_digest(row):
    # Preserve ordinary receipt identity, except that a status question belongs
    # to its canonical opening, not just its display text or available clock.
    # Waiting also verifies its full collected source and dependency live.
    fields = [row.get(f) for f in ("category", "subject", "owner", "next_action", "evidence")]
    source, opening = row.get("source"), row.get("opening")
    if row.get("category") in ("unanswered_question", "spec_conflict"):
        if not isinstance(opening, dict) and isinstance(source, dict) and source.get("kind") == "status":
            opening = source  # an already identified receipt from before identity was retained separately
        if isinstance(opening, dict):
            fields.append([opening.get(key) for key in ("stream", "key", "decision")])
    if row.get("category") == "unlanded_commit" and isinstance(source, dict) and "custody" in source:
        fields.append([source.get("custody"), source.get("commits")])
    if row.get("category") == "stalled_worker" and isinstance(fields[-1], str):
        fields[-1] = ELAPSED_TIME.sub("<age>", fields[-1])  # a heartbeat's growing age is not a changed obligation
    return hashlib.sha256(json.dumps(fields).encode()).hexdigest()[:24]


def parkable(row):
    """A firstmate-owned row a captain decision can park: the only rows an escalation may bind to a hold."""
    return row.get("category") in CAPTAIN_PARKABLE and row.get("owner") == "firstmate"


def deferral_stands(action, row, now):
    """A recorded deferral still answers its unchanged row; never a reviewed-green PR or a row needing follow-up."""
    return action.get("kind") == "deferred" and row.get("category") != "review_pass_not_merged" \
        and not action.get("requires_followup") and same_work(action, row, now) \
        and action.get("recheck_epoch", 0) > now


def captain_visible(action, row, now):
    """The one owner of a row's captain visibility, read by the printed row and the stored row.

    A row is captain-visible once a deferral mark was made, or once its one deferral has been used and no
    longer stands. A further deferral on the unchanged row is refused even while the first stands, and that
    refusal makes the mark, so a refused row never prints false. Both count only on the unchanged work the
    action observed (same_work), so a changed row is new work with a fresh allowance.
    """
    if row.get("category") == "spec_conflict":
        return True
    return same_work(action, row, now) and (bool(action.get("captain_visible")) or (
        action.get("deferrals", 0) >= 1 and not deferral_stands(action, row, now)))


def overdue_since(row, now):
    """When an overdue row, aged to now by overdue_rows, became overdue; now when its record cannot say."""
    age, limit = row.get("age_seconds"), row.get("limit_seconds")
    if type(age) is not int or type(limit) is not int or limit < 0 or age < limit:
        return now
    return now - age + limit


def obligation_clock(row, now):
    """When this row's obligation clock started: its age aged to now, taken from now; None when the record has no age."""
    age = row.get("age_seconds")
    return now - age if type(age) is int else None


def clock_restarted(episode, row, now):
    """The row's age clock restarted after the episode was stored, whatever its evidence text now says."""
    clock = obligation_clock(row, now)
    return clock is not None and type(episode.get("clock")) is int and clock > episode["clock"]


def episode_record(row, now, start):
    clock = obligation_clock(row, now)
    return dict(digest=row_digest(row), start=start, **({} if clock is None else {"clock": clock}))


def note_episode(controls, row, now):
    """Open a row's overdue episode at the moment it became overdue, or now when its evidence materially changed.

    The episode follows the row's obligation clock as well as its digest: when the clock restarted on unchanged
    text, a new episode opens at the current overdue boundary, so a delivery from the earlier episode is refused.
    """
    episodes = controls.setdefault("episodes", {})
    current = episodes.get(row["id"])
    if not isinstance(current, dict) or current.get("digest") != row_digest(row):
        episodes[row["id"]] = episode_record(row, now, now if isinstance(current, dict) else overdue_since(row, now))
    elif clock_restarted(current, row, now):
        episodes[row["id"]] = episode_record(row, now, overdue_since(row, now))
    elif "clock" not in current and obligation_clock(row, now) is not None:
        current["clock"] = obligation_clock(row, now)  # an episode stored before clocks were kept adopts its row's


def episode_boundary(controls, row, actor, now):
    """The earliest moment a steer can answer this row: the start of its current overdue episode.

    Re-presenting the same unchanged row never moves it. A ledger written before episodes existed falls back to
    the acting actor's latest presentation, or the earliest presentation by any actor.
    """
    episode = controls.get("episodes", {}).get(row["id"])
    if isinstance(episode, dict) and episode.get("digest") == row_digest(row) and type(episode.get("start")) is int:
        return overdue_since(row, now) if clock_restarted(episode, row, now) else episode["start"]
    stamps = controls["presented_at"]
    boundary = stamps.get(actor, {}).get(row["id"])
    if boundary is None:
        boundary = min((marked[row["id"]] for marked in stamps.values() if row["id"] in marked), default=now)
    return boundary


def answered_at(action):
    """When an ordinary receipt's four hours began: a steer's own delivery, else the action."""
    base = action.get("at_epoch", 0)
    return min(base, action["sent_epoch"]) if action.get("kind") == "steered" and "sent_epoch" in action else base


class WaitVerifier:
    """Verify explicit per-obligation dependencies against this home's existing source owners."""
    def __init__(self, report, state, now):
        home = Path(os.environ.get("FM_HOME") or os.environ.get("FM_ROOT_OVERRIDE") or BIN.parent).resolve()
        self.collector = Collector(home, now)
        if self.collector.state.resolve() != state.resolve() or report.get("home") != str(home):
            raise ValueError("waiting requires a current ledger collected for the effective home and state directory")
        self.stale = bool(report.get("stale"))
        self.rows = {row["id"]: row for row in report["rows"]}
        # The public gate's decision at this time: published ages advance to now, so a row that crossed its
        # limit since the last collection is overdue here too.
        self.overdue = {row["id"] for row in overdue_rows(report, now)}
        self.actions = report.get("handling", {}).get("actions", {})
        self.backlog = None
        self.backlog_error = None
        self.decisions = {}
        self.unread = {}  # prerequisite task -> state, where its PR source gave no answer this pass

    def backlog_records(self):
        """This home's canonical backlog records, read once, or the first read's error when it is unavailable."""
        if self.backlog_error is not None:
            raise self.backlog_error
        if self.backlog is None:
            try:
                snapshot = json.loads(self.collector.run([BIN / "fm-fleet-snapshot.sh", "--contribution-input"]))
                if not snapshot["backlog"].get("present"):
                    raise ValueError("prerequisite backlog is unavailable")
                self.backlog = snapshot["backlog"]["records"]
            except SOURCE_ERRORS as error:
                self.backlog_error = error
                raise
        return self.backlog

    def captain_hold(self, task, buckets=("live", "aged")):
        """The canonical backlog record of a task still held for the captain, or ValueError."""
        record = next((r for r in self.backlog_records() if r.get("structured") and r["id"] == task
                       and r.get("hold_kind") == "captain" and r.get("hold_bucket") in buckets), None)
        if record is None:
            raise ValueError("captain prerequisite was answered, released, or is no longer actionable")
        return record

    def hold_marker(self, task):
        """Identity of one hold lifecycle: a re-hold restamps it, while a note, aging or a deferral date does not."""
        record = self.captain_hold(task, ("live", "aged", "dated"))
        return str(record.get("hold_set") or record.get("since") or "")

    def named_hold(self, row, explicit):
        """The one captain hold an escalation of this row waits on, as a {task, marker} record, or None.

        An explicit --hold must be held for the captain. Otherwise the first of the row's key (a keyed
        question's captain-held task id), its legacy <task>-decision-<key> task and its own task that
        is held binds; an unreadable backlog raises instead of naming none.
        """
        if explicit:
            return dict(task=explicit, marker=self.hold_marker(explicit))
        source = row.get("source") if isinstance(row.get("source"), dict) else {}
        subject = str(row.get("subject", ""))
        task = source.get("task") or (subject.split(":", 1)[0] if row.get("category") == "unanswered_question" else "")
        key = source.get("key") or (subject.split(":", 1)[1] if ":" in subject else "")
        names = [name for name in (key, f"{task}-decision-{key}" if task and key else "", task) if name]
        if names:
            self.backlog_records()
        for name in names:
            try:
                return dict(task=name, marker=self.hold_marker(name))
            except SOURCE_ERRORS:
                continue
        return None

    def hold_stands(self, action, row):
        """An escalation bound to a captain hold waits on the captain until that hold ends.

        Only the local backlog and the row decide it, so a quota-stale ledger does not end it.
        """
        hold = action.get("hold")
        if not parkable(row) or not isinstance(hold, dict):
            return False
        try:
            return self.hold_marker(hold["task"]) == hold["marker"]
        except SOURCE_ERRORS:
            return False  # an answered, released, blocked, or unreadable hold restores the action requirement

    def current_source(self, source):
        c = self.collector
        if not isinstance(source, dict) or any(source.get(k) != v for k, v in c.source_context().items()):
            raise ValueError("waiting source does not belong to the effective home")
        task = source.get("task")
        if task is not None and not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]*", task):
            raise ValueError("invalid prerequisite task identity")
        kind = source.get("kind")
        if kind == "captain_hold":
            return c.hold_source(self.captain_hold(task))
        if not task:
            raise ValueError("waiting source has no task identity; recollect before binding it")
        if kind == "status":
            if task not in self.decisions:
                self.decisions[task] = c.status_decisions(task)
            decision = next((record for record in self.decisions[task]
                             if record["key"] == source.get("key")), None)
            if decision is None:
                raise ValueError("prerequisite decision is no longer open")
            # PR identity is the collector's latest forge observation; full source
            # comparisons invalidate a changed head on publication, while this read rechecks the live local key.
            return c.decision_source(task, decision["identity"], source.get("pr"))
        if kind in ("pr", "commits"):
            current = dict(source, **c.task_source(task))
            if kind == "commits":
                if source.get("head") is not None:
                    current["head"] = c.git(source["worktree"], "rev-parse", "HEAD")
                copy_path = source.get("copy_path")
                current["copy_present"] = bool(copy_path and Path(copy_path).is_dir())
                proof = c.custody_proof(source["worktree"], {"id": task, "mode": source.get("mode")})
                current.update(base=proof["base"], base_commit=proof["base_commit"], custody=c.custody_fingerprint(proof))
            return current
        if kind == "task":
            meta = c.state / (task + ".meta")
            current = c.task_source(task)
            fields = c.read_fields(meta)
            if fields.get("kind") not in ("ship", "scout") or not fields.get("spawn_gen"):
                raise ValueError("prerequisite must be an assigned ship or scout with a launch generation")
            path = c.state / (task + ".status")
            if path.is_symlink() or not path.is_file():
                raise ValueError("prerequisite status is unavailable")
            status = c.bash('. "$1/fm-classify-lib.sh"; export FM_CREW_STATE_NO_FORGE=1; '
                            'if crew_is_provably_working "$3"; then last_status_line "$2" || '
                            '{ echo "prerequisite status is past the read limits and cannot be verified" >&2; exit 2; }; fi',
                            BIN, path, task).strip()
            if not status:
                raise ValueError("routed prerequisite is no longer working; follow up on its result or wait")
            stat = path.stat()
            return dict(current, kind="task", status=fingerprint(status), stream=[stat.st_dev, stat.st_ino])
        if kind == "task-live":
            return self.live_task(task)
        raise ValueError("unsupported waiting source; recollect before binding it")

    def live_task(self, task):
        """A named prerequisite is live: assigned, a live fm-crew-state.sh verdict, unmerged, not stalled or failed.

        A done task with no PR from any source (task_pr) has landed, since its report is its delivery; a done task
        with a PR stays live until that PR's merge is recorded.

        It binds the prerequisite's launch generation and status stream, not its latest status line or whether it
        is busy right now, so ordinary progress, an idle turn end or a parked PR awaiting review keeps the wait
        standing; a finished or parked run's verdict can outlast its session. A replacement, a gone, dead or
        unreadable endpoint with no run verdict, a failure, a merge or trouble ends it.

        A PR source that gave no answer (a stalled or failed no-mistakes status read) is unknown, never a verdict:
        a standing wait stays, the drain notes it, and the next pass reads again; only an answering read ends it.
        """
        c = self.collector
        fields = c.read_fields(c.state / (task + ".meta"))
        if fields.get("kind") not in ("ship", "scout") or not fields.get("spawn_gen"):
            raise ValueError("prerequisite must be an assigned ship or scout with a launch generation")
        path = c.state / (task + ".status")
        if path.is_symlink() or not path.is_file():
            raise ValueError("prerequisite status is unavailable")
        verdict = c.bash('. "$1/fm-classify-lib.sh"; export FM_CREW_STATE_NO_FORGE=1; "$FM_CREW_STATE_BIN" "$2"',
                         BIN, task).strip()
        state = verdict.split(" ", 2)[1] if verdict.startswith("state: ") else ""
        if state not in LIVE_STATES:
            raise ValueError("prerequisite task is not live (its session is gone, dead, failed or unreadable);"
                             " follow up on it")
        pr = self.task_pr(path, fields)
        if pr is None:
            self.unread[task] = state  # unknown, not a verdict: the wait stands and the read repeats next pass
        else:
            self.unread.pop(task, None)
            if state == "done" and not pr:
                raise ValueError("prerequisite task is done with no PR; its report is its delivery;"
                                 " follow up on its result")
            if pr and self.pr_merged(pr):
                raise ValueError("prerequisite task's PR has merged; follow up on its result")
        if any(row.get("subject") == task and row.get("category") in PREREQUISITE_TROUBLE
               and row["id"] in self.overdue and not row.get("informational") and not row.get("stale")
               for row in self.rows.values()):
            raise ValueError("prerequisite task is stalled, missing or failed; follow up on it")
        stat = path.stat()
        return dict(c.task_source(task), generation=fingerprint(fields["spawn_gen"]), kind="task-live",
                    stream=[stat.st_dev, stat.st_ino])

    def pr_merged(self, pr):
        """This prerequisite PR has a merge recorded, on any provider bin/fm-pr-lib.sh's fm_pr_url_parse accepts.

        A GitHub PR keeps the ledger's own marker read. Any other PR is read through the canonical marker
        reader fm_pr_poll_merge_marker_matches, and a PR identity or marker area it cannot read fails closed:
        it raises, so the wait is never admitted, kept or renewed on a PR whose landing cannot be checked.
        A marker file that fails the canonical private-file validation (fm_pr_private_file_valid: regular,
        not a symlink, mode 600, same device, one link) or is unreadable is such a case; a validated, readable
        marker that does not name this PR continues the scan, and no marker at all means open.
        """
        if GITHUB_PR.fullmatch(pr):
            return merge_marker(self.collector.state, pr)
        try:
            verdict = self.collector.bash(
                '. "$1/fm-pr-lib.sh"; fm_pr_url_parse "$3" || { echo "prerequisite PR identity is unreadable" >&2; exit 3; }; '
                'device=$(fm_pr_file_device "$2") || { echo "prerequisite merge records are unreadable" >&2; exit 3; }; '
                'for marker in "$2"/*.pr-poll-merge-notified; do [ -e "$marker" ] || [ -L "$marker" ] || continue; '
                'fm_pr_private_file_valid "$marker" 600 "$device" && [ -r "$marker" ] || '
                '{ echo "prerequisite merge records are unreadable" >&2; exit 3; }; '
                'fm_pr_poll_merge_marker_matches "$marker" "$device" "$FM_PR_PROVIDER" "$FM_PR_HOST" "$FM_PR_PATH" '
                '"$FM_PR_NUMBER" && { echo merged; exit 0; }; done; echo open',
                BIN, self.collector.state, pr).strip()
        except SOURCE_ERRORS as error:
            raise ValueError("prerequisite PR landing cannot be read; " + str(error)[:120]) from error
        return verdict == "merged"

    def task_pr(self, path, fields):
        """A task's PR: its recorded pr=, or for a ship the PR its done note names or its no-mistakes run records.

        A done-note or run PR counts only when bin/fm-pr-lib.sh's fm_pr_url_parse accepts it, the shape the PR
        registrar (bin/fm-pr-ready-reconcile.sh) needs, so a PR no merge can be recorded for never keeps a task live.
        Returns "" when the sources answer that there is no PR, and None when the run read gave no answer.
        """
        if fields.get("pr"):
            return fields["pr"]
        if fields.get("kind") != "ship":
            return ""
        out = self.collector.bash(
            '. "$1/fm-classify-lib.sh"; . "$1/fm-dod-lib.sh"; . "$1/fm-pr-lib.sh"; '
            'pr() { fm_pr_url_parse "$1" 2>/dev/null && printf "%s\\n" "$FM_PR_URL"; }; '
            'if line=$(last_status_line "$2") && [[ $line == done* ]]; then status_line_note "$line" note; '
            'pr "$(fm_dod_pr_url_from_done_note "$note")" && exit 0; fi; true',
            BIN, path).strip()
        return out

    def verify_source(self, source):
        if isinstance(source, dict) and source.get("kind") != "captain_hold" and not source.get("generation"):
            raise ValueError("waiting requires existing task metadata; recollect after assignment")
        if self.current_source(source) != source:
            raise ValueError("prerequisite identity or evidence changed")

    def binding(self, row, prerequisite, task, evidence, boundary):
        if self.stale:
            raise ValueError("waiting requires a current ledger; this one is held stale until the quota window resets")
        if row["category"] not in (TASK_WAITABLE if task and not prerequisite else CAPTAIN_PARKABLE) \
                or row.get("stale") or row.get("owner") == "captain":
            raise ValueError("this obligation cannot have a standing dependency wait")
        source = row.get("source")
        self.verify_source(source)
        if source.get("key", "").startswith(("pending-reply-", "remote-reply-continuity-")):
            raise ValueError("unanswered correlated replies cannot have a standing wait")
        if prerequisite:
            dependency = self.rows.get(prerequisite)
            if dependency is None or prerequisite == row["id"] or dependency.get("stale") \
                    or dependency.get("informational") or dependency["category"] != "unanswered_question" \
                    or self.actions.get(prerequisite, {}).get("kind") == "waiting":
                raise ValueError("prerequisite must be a distinct current unanswered question, not another wait")
            dep_source = dependency.get("source", {})
            if dep_source.get("key", "").startswith(("pending-reply-", "remote-reply-continuity-")):
                raise ValueError("an unanswered correlated reply is not a standing-wait prerequisite")
            if dep_source.get("task") != source.get("task"):
                raise ValueError("cross-task dependencies require a new explicitly routed task delivery")
            self.verify_source(dep_source)
            return dict(source=source, prerequisite=prerequisite, dependency=dep_source,
                        digest=row_digest(dependency))
        if not task or task == source.get("task") or not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]*", task):
            raise ValueError("waiting requires a distinct assigned prerequisite task")
        c = self.collector
        if not RECORD_NAME.fullmatch(evidence):
            if row["category"] not in REASON_WAITABLE:
                raise ValueError("only a PR row can wait on a task by reason; cite the prerequisite-task delivery"
                                 " (NNN.msg) whose body names open-loop-row: " + row["id"])
            # Free-text evidence is the reason for the wait; the prerequisite's own live state is the proof.
            dep_source = self.current_source(dict(c.source_context(), kind="task-live", task=task))
            if self.unread.get(task) == "done":
                raise ValueError("prerequisite task is done and its PR source could not be read; try again next pass")
            return dict(source=source, dependency=dep_source, reason=evidence)
        dep_source = self.current_source(dict(c.source_context(), kind="task", task=task))
        proof_row = dict(owner="worker:" + task, subject=task)
        inbox = c.state / (task + ".inbox")
        if inbox.is_symlink() or (inbox / "handled").is_symlink():
            raise ValueError("prerequisite delivery namespace must not be redirected")
        sent = steer_record_epoch(c.state, proof_row, evidence)
        if sent is None or sent < boundary:
            raise ValueError("waiting requires a prerequisite-task delivery sent after this row became overdue"
                             " or its evidence last changed")
        proof = next((p for p in (inbox / evidence, inbox / "handled" / evidence) if p.is_file()), None)
        if proof is None or proof.is_symlink():
            raise ValueError("waiting delivery is unavailable")
        text = proof.read_text()
        if "open-loop-row: " + row["id"] not in text.split("\n--\n", 1)[-1].splitlines():
            raise ValueError("prerequisite delivery must explicitly name open-loop-row: " + row["id"])
        return dict(source=source, dependency=dep_source, delivery=evidence, proof=fingerprint(text))

    def stands(self, action, row, now):
        if self.stale or row.get("stale") or action.get("recheck_epoch", 0) <= now \
                or action.get("digest") != row_digest(row):
            return False
        try:
            binding = action["binding"]
            if binding["source"] != row.get("source"):
                return False
            self.verify_source(binding["source"])
            self.verify_source(binding["dependency"])
            prerequisite = binding.get("prerequisite")
            if prerequisite:
                dependency = self.rows.get(prerequisite)
                return bool(dependency and not dependency.get("stale") and not dependency.get("informational")
                            and self.actions.get(prerequisite, {}).get("kind") != "waiting"
                            and dependency.get("source") == binding["dependency"]
                            and binding["digest"] == row_digest(dependency))
            if binding["dependency"].get("kind") == "task-live":
                return bool(binding.get("reason"))
            task, record = binding["dependency"]["task"], binding["delivery"]
            inbox = self.collector.state / (task + ".inbox")
            if not re.fullmatch(r"[0-9]+[.]msg", record) or inbox.is_symlink() \
                    or (inbox / "handled").is_symlink():
                return False
            proof = next((p for p in (inbox / record, inbox / "handled" / record)
                          if p.is_file() and not p.is_symlink()), None)
            return proof is not None and fingerprint(proof.read_text()) == binding["proof"]
        except (KeyError, *SOURCE_ERRORS):
            return False  # unreadable or changed evidence never buys standing acknowledgement


def same_work(action, row, now):
    """The action was recorded against this row's current evidence and age clock."""
    age = row.get("age_seconds")
    return action.get("digest") == row_digest(row) and not (
        age is not None and now - age > action.get("clock_start", action.get("at_epoch", now)))


def consumer_unavailable(row):
    """Use only the current collected launch bound to this row, not a name match or old launch."""
    source, observed = row.get("source"), row.get("consumer")
    if row.get("stale") or not isinstance(source, dict) or not isinstance(observed, dict) \
            or observed.get("available") is not False or not observed.get("spawn_gen"):
        return False
    proof = observed.get("source")
    keys = ("home", "state", "data", "config", "task", "generation")
    return isinstance(proof, dict) and all(source.get(key) and proof.get(key) == source[key] for key in keys)


def steer_stands(action, row, now):
    """Delivery buys a bounded reconciliation window, never proof of its intended result."""
    sent = action.get("sent_epoch", action.get("at_epoch"))
    limit = row.get("limit_seconds")
    if type(sent) is not int or type(limit) is not int or limit < 0:
        return False
    elapsed = now - sent
    # Zero-limit work may be handled in its delivery instant, not indefinitely.
    if elapsed < 0 or (elapsed != 0 and elapsed >= limit):
        return False
    return not consumer_unavailable(row)


def steer_needs_followup(action, row, now):
    return action.get("kind") == "steered" and same_work(action, row, now) \
        and (action.get("requires_followup") or not steer_stands(action, row, now))


def notification_identity(row, action, now):
    """Expose one due-follow-up transition to the existing opaque-token watcher."""
    identity = row_digest(row)
    if same_work(action, row, now):
        previous = action.get("notification_identity")
        if isinstance(previous, str) and re.fullmatch(r"[0-9a-f]{24}", previous):
            identity = previous
    if steer_needs_followup(action, row, now):
        return fingerprint([identity, "steer-result-due", action.get("sent_epoch", action.get("at_epoch"))])[:24]
    return identity


def receipt_covers(action, row, now, waits=None):
    """The last action still answers the row: a standing receipt, or an escalation waiting on the captain.

    A steer buys only its bounded result-follow-up window; a reviewed green PR never has standing cover.
    An escalation never stands: only a bound captain hold is proof it waits on the captain,
    and the end of that hold is a change that needs firstmate's next action.
    A row whose age clock restarted after the one the action observed (a new PR head, push, status or hold),
    including between that ledger's generation and the record time, is changed work too.
    """
    if not same_work(action, row, now) or row.get("category") == "review_pass_not_merged" \
            or action.get("requires_followup"):
        return False
    kind = action.get("kind")
    if kind == "escalated":
        if action.get("hold"):
            return waits is not None and waits.hold_stands(action, row)
        return False
    if kind == "waiting":
        return waits is not None and waits.stands(action, row, now)
    if kind == "deferred":
        return action.get("recheck_epoch", 0) > now and not captain_visible(action, row, now)
    if kind == "steered":
        return steer_stands(action, row, now)
    return kind == "merged"


def needs_no_action(action, row, now, waits=None):
    """Change-gated eligibility: the last action covers the row, or is an escalation without proof it reached
    the captain recorded on this unchanged work, which leaves the row in the periodic waiting list instead."""
    return receipt_covers(action, row, now, waits) or (
        action.get("kind") == "escalated" and not action.get("hold") and not action.get("unverified")
        and not action.get("requires_followup") and row.get("category") != "review_pass_not_merged"
        and same_work(action, row, now))


def action_answers(action, row, required, now, waits):
    """Reads preserve an answered presentation, not an expired or invalid receipt."""
    if action.get("sequence", 0) <= required or action.get("requires_followup") \
            or not same_work(action, row, now):
        return False
    kind = action.get("kind")
    if kind == "deferred":
        return action.get("recheck_epoch", 0) > now and not action.get("captain_visible")
    if kind == "waiting" or action.get("hold"):
        return receipt_covers(action, row, now, waits)
    if kind == "steered":
        return steer_stands(action, row, now) and (row.get("category") != "review_pass_not_merged"
                                                  or 0 <= now - answered_at(action) < RECEIPT_SECONDS)
    return 0 <= now - answered_at(action) < RECEIPT_SECONDS


def steer_record_epoch(state, row, record):
    """When the row's task steering inbox (bin/fm-task-inbox-lib.sh) recorded this delivery, or None.

    A remote secondmate's inbox lives on its own host, so the parent's delivery record for it is the confirmed
    pending-reply correlation id (bin/fm-pending-reply-lib.sh): its delivered_epoch is the delivery time.
    """
    if not RECORD_NAME.fullmatch(record) and not REPLY_ID.fullmatch(record):
        return None
    owner = str(row.get("owner", ""))
    source = row.get("source") if isinstance(row.get("source"), dict) else {}
    tasks = [str(source.get("task", ""))]
    if owner.startswith("worker:"):
        tasks.append(owner[len("worker:"):])
    tasks.append(str(row.get("subject", "")).split(":", 1)[0])
    for task in tasks:
        if not re.fullmatch(r"[A-Za-z0-9_-][A-Za-z0-9._-]*", task):
            continue
        if REPLY_ID.fullmatch(record):
            path = state / "pending-replies" / record
            if path.is_file() and not path.is_symlink():
                fields = Collector.read_fields(path)
                if fields.get("task_id") == task and fields.get("delivered_epoch", "").isdigit():
                    return int(fields["delivered_epoch"])
            continue
        inbox = state / (task + ".inbox")
        for path in (inbox / record, inbox / "handled" / record):
            if path.is_file() and not path.is_symlink():
                header = path.read_text(errors="replace").split("\n--\n", 1)[0].splitlines()
                return next((epoch(line[3:]) for line in header if line.startswith("at=")), None)
    return None


def merge_marker(state, url):
    """This GitHub PR has a merge recorded by bin/fm-merge-outcome-lib.sh (fm-pr-poll-merge-notified-v1).

    Any other URL is never merged here; WaitVerifier.pr_merged reads other providers' markers.
    """
    match = GITHUB_PR.fullmatch(url)
    if not match:
        return False
    expected = ["fm-pr-poll-merge-notified-v1", "github", "github.com", match[1], match[2]]
    return any(marker.is_file() and not marker.is_symlink() and marker.read_text().splitlines() == expected
               for marker in state.glob("*.pr-poll-merge-notified"))


def merge_recorded(state, row, url):
    """The row's own PR has its merge recorded."""
    return url == row.get("subject") and merge_marker(state, url)


def render_digest(rows, actions, captain_waiting):
    """One list for the existing periodic ledger wake, with no per-row notification churn."""
    fields = ["id", "owner", "subject", "next_action", "age_seconds", "evidence", "status", "last_action"]
    lines = ["WAITING OPEN WORK (periodic list for the captain):", f"rows[{len(rows)}]{{{','.join(fields)}}}:"]
    for row in rows:
        action = actions.get(row["id"], {})
        status = action.get("kind")
        if status == "escalated":
            status = "escalated, waiting on the captain" if row["id"] in captain_waiting \
                else "escalated, no proof it reached the captain"
        last = {key: action.get(key) for key in ("kind", "evidence", "at_epoch")}
        values = [row.get(field) for field in fields[:-2]] + [status, last]
        lines.append("  " + ",".join(json.dumps(value, ensure_ascii=False) for value in values))
    return "\n".join(lines)


def render_overdue(rows, actions=None, now=None):
    fields = ["id", "owner", "subject", "next_action", "age_seconds", "evidence", "captain_visible"]
    lines = ["OVERDUE:", f"rows[{len(rows)}]{{{','.join(fields)}}}:"]
    for row in rows:
        shown = dict(row)
        if actions is not None and steer_needs_followup(actions.get(row["id"], {}), row, now):
            shown["evidence"] = str(row.get("evidence", "")) + "; steered, result not observed"
        lines.append("  " + ",".join(json.dumps(shown.get(field), ensure_ascii=False) for field in fields))
    return "\n".join(lines)


def ledger_action(args, state, now, batch=()):
    """Receipts and per-actor presentations share the ledger's short publication lock range."""
    try:
        report = read_ledger(state)
    except (OSError, ValueError) as error:
        if args.command == "action" or args.report:
            raise
        if args.complete_actions:
            return 0  # the acknowledgement check already printed the repair diagnostic
        print(f"error: open-loops ledger unreadable ({str(error)[:120]}); this drain is not gated on overdue rows."
              f" Repair: rm {state / 'open-loops.json'} (the next heartbeat rebuilds it)", file=sys.stderr)
        return 0
    if report is None:
        if args.command == "action":
            raise ValueError("no published ledger; run bin/fm-open-loops.sh --heartbeat first")
        return 0
    if args.present_overdue and not overdue_rows(report, now):
        return 0
    if args.complete_actions and "handling" not in report:
        return 0
    controls = report.setdefault("handling", dict(sequence=0, presentations={}, presented_at={}, actions={}))
    stamps = controls.setdefault("presented_at", {})
    actor = os.environ.get("FM_SUPERVISION_ACTOR") or "main"
    if actor not in ("main", "branch"):
        raise ValueError("unknown supervision actor")
    rows = overdue_rows(report, now)
    by_id = {r["id"]: r for r in rows}
    actions = controls["actions"]
    waits, waits_error = None, ""
    recorded = getattr(args, "kind", None)
    pending_waits = any(a.get("kind") == "waiting" or a.get("hold") for a in actions.values())
    parks = recorded == "escalated" and getattr(args, "row_id", None) in by_id and parkable(by_id[args.row_id])
    if recorded == "waiting" or pending_waits or parks or getattr(args, "batch", None):
        try:
            waits = WaitVerifier(report, state, now)
        except SOURCE_ERRORS as error:
            if recorded == "waiting":
                raise
            waits_error = str(error)[:120]
            if pending_waits:
                print(f"error: standing evidence unavailable ({waits_error}); its obligations need follow-up",
                      file=sys.stderr)
    for row in rows:
        row["captain_visible"] = captain_visible(actions.get(row["id"], {}), row, now)
    pending = controls["presentations"].setdefault(actor, {})
    if args.digest:
        listed = [row for row in rows if needs_no_action(actions.get(row["id"], {}), row, now, waits)]
        if listed:
            print(render_digest(listed, actions, {row["id"] for row in listed
                                                  if receipt_covers(actions.get(row["id"], {}), row, now, waits)}))
        return 0
    if args.present_overdue:
        needing, standing = [], []
        completed = controls.get("completed", {}).get(actor, -1)
        for row in rows:
            ident = row["id"]
            note_episode(controls, row, now)
            action = actions.get(ident, {})
            current = ident in pending and pending[ident] >= completed
            if needs_no_action(action, row, now, waits) \
                    or current and action_answers(action, row, pending[ident], now, waits):
                standing.append(row)
                continue
            needing.append(row)
            if not current or action.get("sequence", 0) > pending[ident]:
                pending[ident] = controls["sequence"]
                stamps.setdefault(actor, {})[ident] = now
        write_ledger(state, report, receipt=True)
        if waits is not None and waits.unread:
            print("note: PR source unreadable this pass for " + ", ".join(sorted(waits.unread))
                  + "; its standing wait is unchanged and the read repeats next pass", file=sys.stderr)
        if needing:
            print(render_overdue(needing, actions, now))
            if standing and args.include_standing:
                print(render_overdue(standing).replace(
                    "OVERDUE:", "STANDING (unchanged since its last action; no action needed):", 1))
            print("help: Run bin/fm-open-loops.sh action <id> <steered|merged|escalated|deferred|waiting>"
                  " --evidence <delivery-id|PR-URL|escalation|reason> [--recheck <UTC-time>]"
                  " [--prerequisite <row-id> | --prerequisite-task <task-id>]"
                  " [--hold <captain-held-task-id>]"
                  " or: bin/fm-open-loops.sh action --batch <jsonl-file|-> (one action object per line)")
        return 0
    if args.complete_actions:
        # Only a successful wake acknowledgement closes this actor's handling turn.
        # Receipts stay available to other actors and to later standing checks.
        controls.setdefault("completed", {})[actor] = controls["sequence"]
        write_ledger(state, report, receipt=True)
        return 0
    if args.check_actions:
        def presentation_answered(ident):
            # A reviewed green PR's action, or an escalation whose captain hold could not be verified,
            # answers only the presentation it followed.
            action = actions.get(ident, {})
            if action.get("kind") == "waiting" or (action and not same_work(action, by_id[ident], now)):
                return False
            return action_answers(action, by_id[ident], pending[ident], now, waits)
        missing = [row for ident, row in by_id.items()
                   if ident in pending
                   and not needs_no_action(actions.get(ident, {}), row, now, waits)
                   and not ((row.get("category") == "review_pass_not_merged"
                             or actions.get(ident, {}).get("unverified")) and presentation_answered(ident))]
        if missing:
            print("error: overdue rows have no action recorded since presentation; acknowledgement refused")
            print(render_overdue(missing, actions, now))
            return 1
        return 0
    if args.report:
        print(f"generated_epoch: {report['generated_epoch']}")
        print("complete: " + str(report.get("complete", False)).lower())
        print(render_overdue(rows, actions, now) if rows else "OVERDUE: none")
        return 0
    if args.batch:
        return record_batch(batch, state, now, report, waits, waits_error)
    message = record_action(args, state, now, report, waits, waits_error)
    print("action: " + json.dumps(args.row_id) + "\nkind: " + args.kind)
    if message:
        print("standing: " + message)
    return 0


def read_batch(path):
    """The whole JSONL input as raw lines, read before any ledger lock so a slow producer never holds it."""
    return (sys.stdin.buffer.read() if path == "-" else Path(path).read_bytes()).splitlines()


def record_batch(lines, state, now, report, waits, waits_error):
    """JSONL input; each row commits independently under one lock and one cached backlog read."""
    defaults = dict(row_id=None, kind=None, evidence=None, recheck=None, hold=None,
                    prerequisite=None, prerequisite_task=None)
    results = []
    for line, text in enumerate(lines, 1):
        ident, kind = "", ""
        try:
            record = json.loads(text.decode())
            if not isinstance(record, dict) or set(record) - set(defaults):
                raise ValueError("batch row must be an action object with known fields only")
            ident, kind = (value if isinstance(value, str) else ""
                           for value in (record.get("row_id", ""), record.get("kind", "")))
            if any(not isinstance(value, str) for value in record.values()):
                raise ValueError("batch action fields must be strings")
            if not ident or kind not in ("steered", "merged", "escalated", "deferred", "waiting"):
                raise ValueError("row_id and a valid action kind are required")
            if record.get("prerequisite") and record.get("prerequisite_task"):
                raise ValueError("select only one prerequisite option")
            args = argparse.Namespace(**(defaults | record))
            message = record_action(args, state, now, report, waits, waits_error)
            results.append((line, ident, kind, "recorded", message))
        except SOURCE_ERRORS as error:
            results.append((line, ident, kind, "refused", str(error)))
    print(f"results[{len(results)}]{{line,id,kind,result,message}}:")
    for result in results:
        print("  " + ",".join(json.dumps(value) for value in result))
    return int(any(result[3] == "refused" for result in results))


def record_action(args, state, now, report, waits, waits_error):
    """The single-row and batch forms use identical evidence validation and shared snapshot state."""
    controls = report["handling"]
    stamps, actions = controls["presented_at"], controls["actions"]
    actor = os.environ.get("FM_SUPERVISION_ACTOR") or "main"
    by_id = {row["id"]: row for row in overdue_rows(report, now)}
    if args.row_id not in by_id:
        raise ValueError("row is not currently overdue in the published ledger")
    ident = args.row_id
    if not any(ident in presented for presented in controls["presentations"].values()):
        raise ValueError("row has not been presented; run bin/fm-wake-drain.sh first")
    old = actions.get(ident, {})
    if not args.evidence or not args.evidence.strip():
        raise ValueError("--evidence is required for every action")
    cited = old.get("cited", [])
    sent = None
    if args.kind == "steered":
        sent = steer_record_epoch(state, by_id[ident], args.evidence)
        if sent is None:
            raise ValueError("steered evidence must be a delivery record name (NNN.msg) in this row's task inbox,"
                             " or for a remote secondmate the delivered pending-reply correlation id")
        if sent < episode_boundary(controls, by_id[ident], actor, now):
            raise ValueError("steered evidence must be a new delivery sent after this row became overdue"
                             " or its evidence last changed")
        if now - sent >= RECEIPT_SECONDS:
            raise ValueError("steered evidence is older than four hours; send a new delivery")
        if old.get("kind") == "steered" and old.get("requires_followup") \
                and same_work(old, by_id[ident], now) and sent <= answered_at(old):
            raise ValueError("this delivery already needs result follow-up; old evidence cannot renew it")
        if not steer_stands(dict(sent_epoch=sent), by_id[ident], now):
            raise ValueError("steered delivery needs result follow-up: its row limit has elapsed or its consumer"
                             " is unavailable; reconcile the outcome or use an applicable explicit wait")
    if args.kind == "merged" and not merge_recorded(state, by_id[ident], args.evidence):
        raise ValueError("merged evidence must be this row's PR URL with its merge recorded by bin/fm-pr-merge.sh")
    recheck = epoch(args.recheck)
    binding = None
    wait_history = old.get("waits", [])
    if args.kind == "waiting":
        if recheck is None or recheck <= now or recheck > now + DAY_SECONDS:
            raise ValueError("waiting requires --recheck at a future UTC time within 24 hours")
        if waits is None:
            raise ValueError("waiting evidence unavailable: " + waits_error)
        binding = waits.binding(by_id[ident], args.prerequisite, args.prerequisite_task, args.evidence,
                                episode_boundary(controls, by_id[ident], actor, now))
        if binding.get("delivery"):
            delivery = f"waiting:{args.prerequisite_task}:{args.evidence}"
            if delivery in cited:
                raise ValueError("waiting delivery has already been cited for this obligation")
            cited = cited + [delivery]
        if "reason" not in binding:
            # A live-task wait re-proves its prerequisite's liveness at every record and presentation, so only a
            # wait resting on past evidence needs the renewal guard.
            proof = fingerprint(binding)
            if proof in wait_history:
                raise ValueError("unchanged dependency wait cannot be renewed; follow up on its prerequisite")
            wait_history = wait_history + [proof]
    elif args.prerequisite or args.prerequisite_task:
        raise ValueError("prerequisite options are only valid for waiting actions")
    same = same_work(old, by_id[ident], now)
    prior_deferrals = old.get("deferrals", 0) if same else 0
    visible = bool(old.get("captain_visible")) and same
    if args.kind == "deferred":
        if prior_deferrals:
            old["captain_visible"] = True
            old["requires_followup"] = True
            actions[ident] = old
            for row in report["rows"]:
                if row["id"] == ident:
                    row["captain_visible"] = True
            # Reopen the requirement even if the first deferral had already cleared this presentation.
            for presented in controls["presentations"].values():
                if ident in presented:
                    presented[ident] = controls["sequence"]
            for marked in stamps.values():
                if ident in marked:
                    marked[ident] = now
            write_ledger(state, report, receipt=True)
            category = by_id[ident]["category"]
            remedy = ("merge, wait on a named live task or escalate it" if category in REASON_WAITABLE
                      else "wait on a task through a delivery naming the row or escalate it"
                      if category in TASK_WAITABLE else "merge or escalate it")
            if by_id[ident].get("limit_seconds") != 0:
                remedy = "steer, " + remedy
            raise ValueError("second deferral refused; row is captain-visible; " + remedy)
        if recheck is None or recheck <= now or recheck > now + DAY_SECONDS:
            raise ValueError("deferral requires --recheck at a future UTC time within 24 hours")
    elif args.recheck and args.kind != "waiting":
        raise ValueError("--recheck is only valid for deferred or waiting actions")
    hold, parked, unverified = None, False, ""
    if args.hold and args.kind != "escalated":
        raise ValueError("--hold is only valid for escalated actions")
    if args.kind == "escalated" and parkable(by_id[ident]):
        parked = True
        if waits is not None:
            try:
                hold = waits.named_hold(by_id[ident], args.hold)
            except SOURCE_ERRORS as error:
                if args.hold:
                    raise ValueError("--hold must name a task still held for the captain: " + str(error)[:120])
                unverified = str(error)[:120] or "backlog unreadable"
        elif args.hold:
            raise ValueError("--hold needs a current ledger and readable backlog to verify the captain hold")
        else:
            unverified = waits_error or "standing evidence unavailable"
    elif args.hold:
        raise ValueError("only a firstmate-owned open_pr, unanswered_question or unlanded_commit row can wait on a hold")
    if args.kind == "deferred":
        for marked in stamps.values():
            if ident in marked:
                marked[ident] = now
        controls.setdefault("episodes", {})[ident] = episode_record(by_id[ident], now, now)
    controls["sequence"] += 1
    actions[ident] = dict(kind=args.kind, evidence=args.evidence, at_epoch=now,
                         sequence=controls["sequence"], deferrals=prior_deferrals
                         + int(args.kind == "deferred"), captain_visible=visible,
                         digest=row_digest(by_id[ident]), cited=cited)
    previous_identity = by_id[ident].get("current_identity")
    if same and isinstance(previous_identity, str) and re.fullmatch(r"[0-9a-f]{24}", previous_identity):
        # Handling the due notification is not another notification; the next due result is.
        actions[ident]["notification_identity"] = previous_identity
    if sent is not None:
        actions[ident]["sent_epoch"] = sent
    if by_id[ident].get("age_seconds") is not None:
        actions[ident]["clock_start"] = max(now, report["generated_epoch"]) - by_id[ident]["age_seconds"]
    if wait_history:
        actions[ident]["waits"] = wait_history
    if binding is not None:
        actions[ident]["binding"] = binding
    if hold:
        actions[ident]["hold"] = hold
    elif unverified:
        actions[ident]["unverified"] = True
    if recheck is not None:
        actions[ident]["recheck_epoch"] = recheck
    shown = captain_visible(actions[ident], by_id[ident], now)
    for row in report["rows"]:
        if row["id"] == ident:
            # Only the collector publishes notification identities. A receipt
            # write must not migrate a legacy row or create a new wake by itself.
            if shown:
                row["captain_visible"] = True
            else:
                row.pop("captain_visible", None)
    write_ledger(state, report, receipt=True)
    message = ""
    if parked:
        if hold:
            message = ("captain hold " + hold["task"] + "; covers this row until it changes"
                       " or that hold is answered, released, blocked or held again")
        elif unverified:
            message = (f"no; the captain hold could not be verified ({unverified}), so this receipt answers only"
                       " the turn it followed (record it again once the backlog is readable)")
        else:
            message = ("no; no task held for the captain was named, so this escalation has no hold binding:"
                       " it is never listed as waiting on the captain, and while the row is unchanged it needs no"
                       " new action and stays in the periodic waiting list (name the hold with --hold TASK_ID)")
    return message


class CliParser(argparse.ArgumentParser):
    def error(self, message):
        print("error: " + json.dumps(message))
        raise SystemExit(2)


def main():
    parser = CliParser(description="Reconcile assigned work against live reality")
    parser.add_argument("--json", action="store_true")
    parser.add_argument("--heartbeat", action="store_true", help="publish state/open-loops.json")
    parser.add_argument("--check-in", metavar="TASK_ID", help="send one inbox check-in for an overdue silent report")
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--present-overdue", action="store_true", help="present and require actions before wake acknowledgement")
    parser.add_argument("--include-standing", action="store_true",
                        help="include covered rows in a periodic overdue presentation")
    modes.add_argument("--check-actions", action="store_true", help="refuse acknowledgement with unactioned presented rows")
    modes.add_argument("--report", action="store_true", help="report all overdue rows with current ages without collecting")
    modes.add_argument("--complete-actions", action="store_true",
                       help="close this actor's handling turn after successful wake acknowledgement")
    modes.add_argument("--digest", action="store_true", help="list unchanged overdue work, its status and last action for the periodic captain list")
    commands = parser.add_subparsers(dest="command")
    action = commands.add_parser("action", help="record an action on a presented overdue row")
    action.add_argument("row_id", nargs="?")
    action.add_argument("kind", nargs="?", choices=("steered", "merged", "escalated", "deferred", "waiting"))
    action.add_argument("--batch", metavar="JSONL_FILE", help="one action object per line; - reads stdin")
    action.add_argument("--evidence", help="delivery id, PR URL, escalation, deferral or dependency reason")
    action.add_argument("--recheck", help="future UTC ISO time (deferred or waiting)")
    action.add_argument("--hold", metavar="TASK_ID",
                        help="task held for the captain that this escalation waits on (escalated only)")
    dependency = action.add_mutually_exclusive_group()
    dependency.add_argument("--prerequisite", help="exact same-task unanswered-question row id (waiting only)")
    dependency.add_argument("--prerequisite-task", help="distinct routed ship or scout task id (waiting only)")
    args = parser.parse_args()
    if args.include_standing and not args.present_overdue:
        parser.error("--include-standing requires --present-overdue")
    receipt_mode = args.command == "action" or args.present_overdue or args.check_actions or args.report \
        or args.complete_actions or args.digest
    if args.command == "action":
        if args.batch:
            if any(getattr(args, key) for key in ("row_id", "kind", "evidence", "recheck", "hold",
                                                  "prerequisite", "prerequisite_task")):
                parser.error("--batch cannot be combined with single-row action arguments")
        elif not args.row_id or not args.kind or not args.evidence:
            parser.error("action requires row_id, kind and --evidence, or --batch JSONL_FILE")
    if args.command == "action" and (args.present_overdue or args.check_actions or args.report
                                     or args.complete_actions or args.digest):
        parser.error("action cannot be combined with presentation, acknowledgement or report modes")
    if receipt_mode and (args.heartbeat or args.json or args.check_in):
        parser.error("receipt and report commands cannot collect or publish a heartbeat")
    if args.check_in and not os.environ.get("FM_HOME"):
        print('error: "FM_HOME is required for a check-in"')
        return 1
    home = Path(os.environ.get("FM_HOME") or os.environ.get("FM_ROOT_OVERRIDE") or BIN.parent).resolve()
    try:
        batch = read_batch(args.batch) if args.command == "action" and args.batch else ()
        lock_dir = Path(os.environ.get("FM_STATE_OVERRIDE") or home / "state").resolve()
        lock_dir.mkdir(parents=True, exist_ok=True)
        lock_fd = os.open(lock_dir / ".open-loops.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
        now = int(os.environ.get("FM_OPEN_LOOPS_NOW", time.time()))
        if receipt_mode:
            # Byte 0 excludes concurrent collections; byte 1 serializes only
            # atomic publication and receipts on the same existing lock file.
            fcntl.lockf(lock_fd, fcntl.LOCK_EX, 1, 1)
            return ledger_action(args, lock_dir, now, batch)
        try:
            fcntl.lockf(lock_fd, fcntl.LOCK_EX | (fcntl.LOCK_NB if args.heartbeat else 0), 1, 0)
        except (BlockingIOError, PermissionError):
            os.close(lock_fd)
            return 0
        collector = Collector(home, now, heartbeat=bool(args.heartbeat and not args.check_in))
    except (OSError, ValueError) as error:
        print("error: " + json.dumps(str(error)))
        return 1

    # Source commands own no-progress detection. An overall alarm would kill
    # a productive collection merely because several valid reads took time.
    try:
        collector.collect()
    except QuotaLow as low:
        collector.hold_last(str(low))
    except SOURCE_ERRORS as error:
        collector.degraded.insert(0, "reconciler: " + str(error)[:160])
        collector.add("coverage", "ledger degraded", "restore the unreadable sources and rerun the reconciler",
                      None, evidence="; ".join(collector.degraded))
    try:
        if args.check_in:
            if collector.stale_reason:
                raise ValueError("cannot send a check-in from retained stale ledger evidence")
            outcome = collector.check_in(args.check_in)
            print(json.dumps(outcome) if args.json else "\n".join(
                key + ": " + json.dumps(value) for key, value in outcome.items()))
            return 0
        report = collector.publish() if args.heartbeat else collector.result()
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as error:
        print("error: " + json.dumps(str(error)))
        return 1
    print(json.dumps(report) if args.json else render(report))
    return 0


if __name__ == "__main__":
    sys.exit(main())
