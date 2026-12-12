#!/usr/bin/env python3
"""fm-premise-redesign-check.py - require a premise redesign after 2 consecutive review FAILs.

Prevents repeated patch rounds on the same broken premise (decision-log D23,
D26, D31, D40, D45, D51). Counts consecutive distinct failed heads from BOTH
state/review-records.jsonl AND the auto-review sidecar so unrecorded FAILs
(such as reports that failed fact-line parsing) never hide a fail streak.

After 2 or more consecutive distinct failed heads for a PR without an
intervening PASS or captain-word, dispatching another review round on a new
head is refused unless <data>/<task>/redesign.json (or --redesign PATH) carries
a valid fm-premise-redesign.v1 record bound to that exact head SHA, naming:
  - abandoned_premise (non-empty)
  - new_premise (non-empty, materially distinct from abandoned_premise and any
    earlier failed round's premise)
  - deleted_or_replaced (non-empty list of deleted/replaced files or mechanisms;
    when --worktree is available and prior head is reachable, git diff
    prior..head must delete at least one line)
  - eliminated_failure_classes (non-empty list)
OR an explicit owner_convergence_ruling ({date: YYYY-MM-DD, words: "..."}).

Usage:
  fm-premise-redesign-check.py --pr URL --head SHA
    [--home DIR] [--state-dir DIR] [--task TASK]
    [--sidecar PATH] [--redesign PATH] [--worktree DIR] [--json]

Exit: 0 allowed; 1 refused (missing/invalid redesign); 2 usage error.
"""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import subprocess
import sys

BIN = Path(__file__).resolve().parent
SCHEMA = "fm-premise-redesign.v1"
SHA_RE = re.compile(r"^[0-9a-f]{40}([0-9a-f]{24})?$")
DATE_RE = re.compile(r"^\d{4}-\d{2}-\d{2}$")
TOKEN_RE = re.compile(r"[a-z0-9]+")
FAIL_STREAK_REDESIGN_THRESHOLD = 2

_RECORD_MOD = []


def _load_record_mod():
    if not _RECORD_MOD:
        spec = importlib.util.spec_from_file_location("fm_review_record", BIN / "fm-review-record.py")
        mod = importlib.util.module_from_spec(spec)
        spec.loader.exec_module(mod)
        _RECORD_MOD.append(mod)
    return _RECORD_MOD[0]


def _canonical_pr(url):
    try:
        return _load_record_mod().canonical_pr(url)
    except Exception:
        return (url or "").strip().rstrip("/")


def _read_review_rows(home_path, state_dir, url):
    if not home_path and not state_dir:
        return []
    record = _load_record_mod()
    prev_state = os.environ.get("FM_STATE_OVERRIDE")
    try:
        if state_dir:
            os.environ["FM_STATE_OVERRIDE"] = str(state_dir)
        base_home = Path(home_path) if home_path else Path(state_dir).parent
        with record.ledger(False, base_home) as fd:
            _, rows = record.newest(fd, _canonical_pr(url))
            return rows
    except Exception:
        return []
    finally:
        if state_dir:
            if prev_state is None:
                os.environ.pop("FM_STATE_OVERRIDE", None)
            else:
                os.environ["FM_STATE_OVERRIDE"] = prev_state


def _read_sidecar(sidecar_path):
    if not sidecar_path:
        return None
    path = Path(sidecar_path)
    if not path.is_file():
        return None
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, dict) else None
    except (OSError, ValueError):
        return None


def unified_fail_streak(url, sha, home_path=None, state_dir=None, sidecar_data=None, sidecar_path=None):
    """Return (failed_heads, latest_fail_row) merging review-records.jsonl and sidecar FAILs.

    failed_heads is ordered newest-first, skipping sha itself, stopping at the
    most recent PASS or captain-word on another head.
    """
    rows = _read_review_rows(home_path, state_dir, url)
    canon = _canonical_pr(url)
    reset_at = 0
    ledger_fails = []
    latest_fail_row = None

    for row in reversed(rows):
        row_head = row.get("head")
        if row_head == sha:
            continue
        kind = row.get("kind")
        if kind == "captain-word":
            reset_at = max(reset_at, int(row.get("at") or 0))
            break
        if kind != "review":
            continue
        if row.get("verdict") == "PASS":
            if row.get("repair_lane"):
                continue
            reset_at = max(reset_at, int(row.get("at") or 0))
            break
        if row.get("verdict") == "FAIL" and row_head:
            if latest_fail_row is None:
                latest_fail_row = row
            ledger_fails.append((int(row.get("at") or 0), row_head))

    side = sidecar_data if isinstance(sidecar_data, dict) else _read_sidecar(sidecar_path)
    side_fails = []
    if side and (not side.get("pr") or _canonical_pr(side.get("pr")) == canon):
        heads = side.get("heads") or {}
        for h, info in heads.items():
            if not isinstance(info, dict) or h == sha:
                continue
            outcome = info.get("outcome") or {}
            if outcome.get("kind") != "fail":
                continue
            ts = int(info.get("seen") or 0)
            for attempt in (info.get("attempts") or {}).values():
                if isinstance(attempt, dict):
                    ts = max(ts, int(attempt.get("at") or 0))
            if reset_at and ts and ts <= reset_at:
                continue
            side_fails.append((ts, h))
            if latest_fail_row is None:
                latest_fail_row = {
                    "kind": "review",
                    "head": h,
                    "verdict": "FAIL",
                    "report": outcome.get("detail") or "",
                }

    combined = sorted(ledger_fails + side_fails, key=lambda item: item[0], reverse=True)
    failed_heads, seen = [], set()
    for _, h in combined:
        if h not in seen:
            seen.add(h)
            failed_heads.append(h)
    return failed_heads, latest_fail_row


def _tokens(text):
    return set(TOKEN_RE.findall((text or "").lower()))


def _norm(text):
    return " ".join(TOKEN_RE.findall((text or "").lower()))


def _too_similar(a, b):
    na, nb = _norm(a), _norm(b)
    if not na or not nb or na == nb:
        return True
    ta, tb = _tokens(a), _tokens(b)
    if not ta or not tb:
        return True
    overlap = len(ta & tb) / len(ta | tb)
    return overlap >= 0.85


def _diff_deletions(worktree, prior_head, sha):
    """Return (available, total_deletions, deleted_paths) for git diff prior_head..sha."""
    if not worktree or not prior_head or not sha:
        return False, 0, set()
    wt = Path(worktree)
    if not wt.is_dir():
        return False, 0, set()
    for rev in (prior_head, sha):
        probe = subprocess.run(
            ["git", "-C", str(wt), "cat-file", "-e", f"{rev}^{{commit}}"],
            capture_output=True, text=True,
        )
        if probe.returncode != 0:
            return False, 0, set()
    diff = subprocess.run(
        ["git", "-C", str(wt), "diff", "--numstat", f"{prior_head}..{sha}", "--"],
        capture_output=True, text=True,
    )
    if diff.returncode != 0:
        return False, 0, set()
    total_del = 0
    del_paths = set()
    for line in diff.stdout.splitlines():
        parts = line.split("\t")
        if len(parts) < 3:
            continue
        dels = 0 if parts[1] == "-" else int(parts[1])
        if dels > 0:
            total_del += dels
            del_paths.add(parts[2])
    return True, total_del, del_paths


def check_redesign(url, sha, home_path=None, state_dir=None, task=None,
                   sidecar_data=None, sidecar_path=None, redesign_path=None, worktree=None):
    """Evaluate whether sha may enter another review round.

    Returns dict: {ok, failed_heads, threshold, reason, redesign_path}.
    """
    if not sidecar_path and not sidecar_data and task:
        base_state = Path(state_dir) if state_dir else (Path(home_path) / "state" if home_path else None)
        if base_state:
            sidecar_path = str(base_state / ".pr-auto-review" / f"{task}.json")

    failed_heads, _ = unified_fail_streak(
        url, sha,
        home_path=home_path,
        state_dir=state_dir,
        sidecar_data=sidecar_data,
        sidecar_path=sidecar_path,
    )

    resolved_redesign = redesign_path
    if not resolved_redesign and home_path and task:
        resolved_redesign = str(Path(home_path) / "data" / task / "redesign.json")

    if len(failed_heads) < FAIL_STREAK_REDESIGN_THRESHOLD:
        return {
            "ok": True,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": "below premise-redesign threshold",
            "redesign_path": resolved_redesign or "",
        }

    if not resolved_redesign or not Path(resolved_redesign).is_file():
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": f"redesign record missing at {resolved_redesign or '<data>/<task>/redesign.json'}",
            "redesign_path": resolved_redesign or "",
        }

    try:
        doc = json.loads(Path(resolved_redesign).read_text(encoding="utf-8"))
    except (OSError, ValueError) as exc:
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": f"redesign record unreadable or invalid JSON: {exc}",
            "redesign_path": resolved_redesign,
        }

    if not isinstance(doc, dict) or doc.get("schema") != SCHEMA:
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": f"redesign record schema must be {SCHEMA}",
            "redesign_path": resolved_redesign,
        }

    rec_head = str(doc.get("head") or "").strip()
    if rec_head != sha:
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": f"redesign record head ({rec_head[:12] or 'missing'}) does not match live head {sha[:12]}",
            "redesign_path": resolved_redesign,
        }

    ruling = doc.get("owner_convergence_ruling")
    if isinstance(ruling, dict):
        rdate = str(ruling.get("date") or "").strip()
        rwords = str(ruling.get("words") or "").strip()
        if DATE_RE.match(rdate) and len(rwords) >= 3:
            return {
                "ok": True,
                "failed_heads": failed_heads,
                "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
                "reason": f"owner convergence ruling recorded ({rdate})",
                "redesign_path": resolved_redesign,
            }
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": "owner_convergence_ruling requires valid date (YYYY-MM-DD) and verbatim words",
            "redesign_path": resolved_redesign,
        }

    abandoned = str(doc.get("abandoned_premise") or "").strip()
    new_premise = str(doc.get("new_premise") or "").strip()
    if len(abandoned) < 10:
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": "abandoned_premise must describe the failing premise (>= 10 chars)",
            "redesign_path": resolved_redesign,
        }
    if len(new_premise) < 10:
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": "new_premise must describe the replacement design (>= 10 chars)",
            "redesign_path": resolved_redesign,
        }
    if _too_similar(abandoned, new_premise):
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": "new_premise repeats abandoned_premise; replace the premise instead of patching it",
            "redesign_path": resolved_redesign,
        }

    prior_premises = doc.get("prior_premises") or []
    if isinstance(prior_premises, list):
        for prior_p in prior_premises:
            if isinstance(prior_p, str) and _too_similar(prior_p, new_premise):
                return {
                    "ok": False,
                    "failed_heads": failed_heads,
                    "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
                    "reason": "new_premise repeats a previously failed round's premise",
                    "redesign_path": resolved_redesign,
                }

    deleted = doc.get("deleted_or_replaced")
    if not isinstance(deleted, list) or not deleted or not all(isinstance(x, str) and x.strip() for x in deleted):
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": "deleted_or_replaced must be a non-empty list of deleted or replaced files/mechanisms",
            "redesign_path": resolved_redesign,
        }

    eliminated = doc.get("eliminated_failure_classes")
    if not isinstance(eliminated, list) or not eliminated or not all(isinstance(x, str) and x.strip() for x in eliminated):
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": "eliminated_failure_classes must be a non-empty list naming eliminated FAIL classes",
            "redesign_path": resolved_redesign,
        }

    avail, total_del, _ = _diff_deletions(worktree, failed_heads[0], sha)
    if avail and total_del == 0:
        return {
            "ok": False,
            "failed_heads": failed_heads,
            "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
            "reason": f"diff {failed_heads[0][:12]}..{sha[:12]} has 0 deleted lines; a pure additive patch is not a premise redesign",
            "redesign_path": resolved_redesign,
        }

    return {
        "ok": True,
        "failed_heads": failed_heads,
        "threshold": FAIL_STREAK_REDESIGN_THRESHOLD,
        "reason": "valid premise-redesign record bound to live head",
        "redesign_path": resolved_redesign,
    }


def main(argv):
    parser = argparse.ArgumentParser(description="Enforce a premise redesign after 2 consecutive review FAILs.")
    parser.add_argument("--pr", required=True, help="Canonical pull request URL")
    parser.add_argument("--head", required=True, help="Full head commit SHA")
    parser.add_argument("--home", default=os.environ.get("FM_HOME", ""), help="Firstmate home directory")
    parser.add_argument("--state-dir", default=os.environ.get("FM_STATE_OVERRIDE", ""), help="State directory override")
    parser.add_argument("--task", default="", help="Task ID for locating sidecar and redesign.json")
    parser.add_argument("--sidecar", default="", help="Explicit path to auto-review sidecar JSON")
    parser.add_argument("--redesign", default="", help="Explicit path to redesign.json")
    parser.add_argument("--worktree", default="", help="Git worktree for verifying structural deletions")
    parser.add_argument("--json", action="store_true", help="Emit JSON result on stdout")
    args = parser.parse_args(argv)

    if not SHA_RE.match(args.head):
        print(f"fm-premise-redesign-check: invalid head SHA: {args.head}", file=sys.stderr)
        return 2

    res = check_redesign(
        url=args.pr,
        sha=args.head,
        home_path=args.home or None,
        state_dir=args.state_dir or None,
        task=args.task or None,
        sidecar_path=args.sidecar or None,
        redesign_path=args.redesign or None,
        worktree=args.worktree or None,
    )
    if args.json:
        print(json.dumps(res, sort_keys=True))
    if not res["ok"]:
        short_heads = ",".join(h[:12] for h in res["failed_heads"])
        target = res["redesign_path"] or "<data>/<task>/redesign.json"
        print(
            f"fm-premise-redesign-check: refused: {len(res['failed_heads'])} consecutive failed heads "
            f"({short_heads}) for {args.pr} without a valid premise redesign for {args.head[:12]}: "
            f"{res['reason']}; stop patching the same premise and write {target} "
            f"(schema {SCHEMA}) naming abandoned_premise, new_premise, deleted_or_replaced, and "
            f"eliminated_failure_classes, or record an owner convergence ruling.",
            file=sys.stderr,
        )
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
