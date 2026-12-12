#!/usr/bin/env python3
"""Standalone ready-PR pass that keeps PR landing moving while Main's watcher is down.

Usage (FM_HOME names the absolute home; FM_STATE_OVERRIDE, FM_CONFIG_OVERRIDE and FM_DATA_OVERRIDE
select state/config/data):
  fm-landing-loop.py step              one bounded pass (launchd entrypoint)
  fm-landing-loop.py status [--json]   print the last recorded pass

step runs bin/fm-pr-ready-reconcile.sh, the pass Main's watcher runs, so registered ready ship PRs
keep stepping through bin/fm-pr-auto-review.py (independent review, carried PASS verification and
bin/fm-pr-merge.sh) even while the watcher is down. Like the watcher, it stops that pass only when
it goes silent for FM_PR_READY_RECONCILE_TIMEOUT seconds (default 120) under fm-duration.py
keep-going, never for taking long. It adds no merge gate and runs no merge command of its own.
A step that finds another step holding the lock exits without running.

Durable state lives under <state>/.landing-loop/: the lock, and state.json, which records when the
last pass finished and its exit status.
Exit status: 0 on a normal command, including a skipped or failed pass; 1 when FM_HOME is not
absolute; 2 on a usage error.
FM_LANDING_LOOP_RECONCILE_BIN replaces the reconcile helper, honored only when FM_TEST_SEAM=1.
"""
import argparse
import fcntl
import json
import os
from pathlib import Path
import subprocess
import sys
import time

BIN = Path(__file__).resolve().parent


class Home:
    def __init__(self):
        home = os.environ.get("FM_HOME", "")
        if not home or not os.path.isabs(home):
            raise SystemExit("error: FM_HOME must name the absolute home")
        self.home = Path(home)
        self.state = Path(os.environ.get("FM_STATE_OVERRIDE") or self.home / "state")
        self.config = Path(os.environ.get("FM_CONFIG_OVERRIDE") or self.home / "config")
        self.data = Path(os.environ.get("FM_DATA_OVERRIDE") or self.home / "data")
        self.root = self.state / ".landing-loop"

    def env(self):
        return {
            **os.environ,
            "FM_HOME": str(self.home),
            "FM_STATE_OVERRIDE": str(self.state),
            "FM_CONFIG_OVERRIDE": str(self.config),
            "FM_DATA_OVERRIDE": str(self.data),
        }


def write_atomic(path, text):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    tmp = path.with_name(f".{path.name}.{os.getpid()}.tmp")
    tmp.write_text(text, encoding="utf-8")
    os.chmod(tmp, 0o600)
    os.replace(tmp, path)


def read_json(path, default):
    try:
        data = json.loads(path.read_text(encoding="utf-8"))
        return data if isinstance(data, type(default)) else default
    except (OSError, ValueError):
        return default


def run_step(home):
    home.root.mkdir(mode=0o700, parents=True, exist_ok=True)
    with open(home.root / "lock", "a+") as lock_file:
        try:
            fcntl.flock(lock_file, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return 0
        reconcile_bin = str(BIN / "fm-pr-ready-reconcile.sh")
        if os.environ.get("FM_TEST_SEAM") == "1" and os.environ.get("FM_LANDING_LOOP_RECONCILE_BIN"):
            reconcile_bin = os.environ["FM_LANDING_LOOP_RECONCILE_BIN"]
        # The watcher's stall interval (fm_pr_ready_reconcile_secs) bounds the pass
        # and is handed down to the helper's own reads.
        script = (
            '. "$1/fm-timeout-lib.sh" || exit 127\n'
            'FM_PR_READY_RECONCILE_TIMEOUT=$(fm_pr_ready_reconcile_secs)\n'
            'export FM_PR_READY_RECONCILE_TIMEOUT\n'
            'exec "$2" "$1/fm-duration.py" keep-going "$FM_PR_READY_RECONCILE_TIMEOUT" -- "$3"\n'
        )
        try:
            rc = subprocess.run(
                ["bash", "-c", script, "fm-landing-loop", str(BIN), sys.executable, reconcile_bin],
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                stderr=subprocess.DEVNULL,
                check=False,
                env=home.env(),
            ).returncode
        except OSError:
            rc = 127
        state_doc = {"last_reconcile": {"at": int(time.time()), "rc": rc}}
        write_atomic(home.root / "state.json", json.dumps(state_doc, sort_keys=True, indent=1) + "\n")
    return 0


def cmd_status(home, as_json=False):
    state_doc = read_json(home.root / "state.json", {})
    if as_json:
        print(json.dumps(state_doc, indent=1))
        return 0
    last = state_doc.get("last_reconcile")
    if not isinstance(last, dict):
        print("landing-loop: idle (no passes recorded)")
        return 0
    print(f"last_reconcile_at={last.get('at', 0)} rc={last.get('rc')}")
    return 0


def main(argv):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    sub = parser.add_subparsers(dest="cmd", required=True)
    sub.add_parser("step")
    p_status = sub.add_parser("status")
    p_status.add_argument("--json", action="store_true")
    args = parser.parse_args(argv[1:])
    home = Home()
    if args.cmd == "step":
        return run_step(home)
    return cmd_status(home, as_json=args.json)


if __name__ == "__main__":
    sys.exit(main(sys.argv))
