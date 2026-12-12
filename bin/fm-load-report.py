#!/usr/bin/env python3
"""
fm-load-report.py - record host load and CPU pass pool usage.

Usage:
  fm-load-report.sh record [--out FILE]
  fm-load-report.sh watch [--interval SECONDS] [--out FILE]
  fm-load-report.sh report [--samples FILE] [--since EPOCH] [--json]

`record` appends one tab-separated sample line:
  epoch  load1  load5  load15  cpus  pool_size  pool_held
from os.getloadavg(), os.cpu_count() and `fm-cpu-pass.sh status --json`
(pool fields are empty when the pool is unavailable).
`watch` records one sample every --interval seconds (default 60) until it is
stopped; it is the long-running recorder for a measurement window.
The default samples file is FM_LOAD_SAMPLES, else load-samples.tsv in the CPU
pass pool directory (FM_CPU_POOL_DIR, else $HOME/.cache/fm-cpu-pool), so one
host-wide file serves every home.

`report` prints the window's load facts and verdict whose acceptance rules
are owned by docs/cpu-pass-pool.md#judging-the-pool:
  - load: sample count, cpus, load1 p50/p95/max, the share of samples above
    2x cpus, and pool use.
--since defaults to the first sample's epoch.

`report` is read-only; `record` and `watch` append samples and query pool status,
which may create the pool directory and slot files. No network or model call.
Exit status: 0 on a report or recorded sample, 1 when the samples file
cannot be read, 2 for a usage error.
"""

import argparse
import json
import os
import subprocess
import sys
import time
from typing import Any, Dict, List, Optional

SCRIPT_DIR = os.path.dirname(os.path.abspath(__file__))


def default_samples_path() -> str:
    explicit = os.environ.get("FM_LOAD_SAMPLES", "").strip()
    if explicit:
        return explicit
    pool = os.environ.get("FM_CPU_POOL_DIR", "").strip()
    if not pool:
        pool = os.path.join(os.environ.get("HOME", ""), ".cache", "fm-cpu-pool")
    return os.path.join(pool, "load-samples.tsv")


def pool_status() -> Dict[str, Any]:
    try:
        done = subprocess.run(
            [os.path.join(SCRIPT_DIR, "fm-cpu-pass.sh"), "status", "--json"],
            capture_output=True, text=True, timeout=10, check=False)
        return json.loads(done.stdout or "{}")
    except (OSError, ValueError, subprocess.TimeoutExpired):
        return {}


def record(out: str) -> int:
    load1, load5, load15 = os.getloadavg()
    status = pool_status()
    size = status.get("size", "") if status.get("available") else ""
    held = status.get("held", "") if status.get("available") else ""
    line = "%d\t%.2f\t%.2f\t%.2f\t%d\t%s\t%s\n" % (
        int(time.time()), load1, load5, load15, os.cpu_count() or 1, size, held)
    os.makedirs(os.path.dirname(os.path.abspath(out)), exist_ok=True)
    with open(out, "a", encoding="utf-8") as handle:
        handle.write(line)
    return 0


def watch(out: str, interval: float) -> int:
    while True:
        record(out)
        time.sleep(interval)


def percentile(values: List[float], fraction: float) -> Optional[float]:
    if not values:
        return None
    ordered = sorted(values)
    index = min(len(ordered) - 1, max(0, int(round(fraction * (len(ordered) - 1)))))
    return ordered[index]


def read_samples(path: str) -> List[List[str]]:
    rows = []
    with open(path, "r", encoding="utf-8") as handle:
        for line in handle:
            parts = line.rstrip("\n").split("\t")
            if len(parts) >= 5 and parts[0].isdigit():
                rows.append(parts)
    return rows


def load_section(rows: List[List[str]], since: int) -> Dict[str, Any]:
    window = [row for row in rows if int(row[0]) >= since]
    if not window:
        return {"samples": 0, "load_within_2x_cpus": None}
    cpus = int(window[-1][4])
    load1 = [float(row[1]) for row in window]
    held = [int(row[6]) for row in window if len(row) > 6 and row[6].isdigit()]
    p95 = percentile(load1, 0.95)
    return {
        "samples": len(window),
        "first": int(window[0][0]),
        "last": int(window[-1][0]),
        "cpus": cpus,
        "load1_p50": percentile(load1, 0.50),
        "load1_p95": p95,
        "load1_max": max(load1),
        "share_above_2x_cpus": round(sum(1 for v in load1 if v > 2 * cpus) / len(load1), 4),
        "pool_held_max": max(held) if held else None,
        "pool_held_mean": round(sum(held) / len(held), 2) if held else None,
        "load_within_2x_cpus": p95 is not None and p95 <= 2 * cpus,
    }


def print_text(report: Dict[str, Any]) -> None:
    load = report["load"]
    print("window since %d" % report["since"])
    if load["samples"]:
        print("load: samples=%d cpus=%d load1 p50=%.1f p95=%.1f max=%.1f share>2x=%.1f%% "
              "pool_held max=%s mean=%s load_within_2x_cpus=%s" % (
                  load["samples"], load["cpus"], load["load1_p50"], load["load1_p95"],
                  load["load1_max"], 100 * load["share_above_2x_cpus"],
                  load["pool_held_max"], load["pool_held_mean"], load["load_within_2x_cpus"]))
    else:
        print("load: no samples in the window")


def report(args: argparse.Namespace) -> int:
    try:
        rows = read_samples(args.samples)
    except OSError as exc:
        print("cannot read samples %s: %s" % (args.samples, exc), file=sys.stderr)
        return 1
    since = args.since if args.since is not None else (int(rows[0][0]) if rows else 0)
    result: Dict[str, Any] = {"since": since, "load": load_section(rows, since)}
    if args.json:
        print(json.dumps(result, sort_keys=True))
    else:
        print_text(result)
    return 0


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        prog="fm-load-report.sh",
        description="Record host load and CPU pass pool usage; see the engine header.")
    sub = parser.add_subparsers(dest="action")
    rec = sub.add_parser("record", help="append one load sample")
    rec.add_argument("--out", default=default_samples_path())
    wat = sub.add_parser("watch", help="record a sample every --interval seconds")
    wat.add_argument("--out", default=default_samples_path())
    wat.add_argument("--interval", type=float, default=60.0)
    rep = sub.add_parser("report", help="summarize host load and CPU pass pool usage")
    rep.add_argument("--samples", default=default_samples_path())
    rep.add_argument("--since", type=int, default=None)
    rep.add_argument("--json", action="store_true")
    return parser


def main(argv: Optional[List[str]] = None) -> int:
    parser = build_parser()
    try:
        args = parser.parse_args(argv)
    except SystemExit as exc:
        return 0 if exc.code == 0 else 2
    if args.action == "record":
        return record(args.out)
    if args.action == "watch":
        if args.interval <= 0:
            print("--interval must be positive", file=sys.stderr)
            return 2
        return watch(args.out, args.interval)
    if args.action == "report":
        return report(args)
    parser.print_help(sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main())
