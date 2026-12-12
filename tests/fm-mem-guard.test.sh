#!/usr/bin/env bash
# fm-mem-guard.test.sh - Memory/pressure parsing, verdicts, wrapper, and CLI exit semantics.
set -euo pipefail
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
python3 - "$SCRIPT_DIR/../bin/fm-mem-guard.py" <<'PY'
import contextlib
import io
import json
import runpy
import subprocess
import sys
from unittest.mock import mock_open, patch

engine = sys.argv[1]


class Output(io.StringIO):
    def reconfigure(self, **kwargs):
        pass


def audit(platform, meminfo="", host="", pressure="", ps="", failure=None,
          thresholds=(), clock=None):
    def native(command, **kwargs):
        if failure == command[0]:
            raise subprocess.TimeoutExpired(command, kwargs["timeout"])
        text = {"/usr/sbin/sysctl": host, "/usr/bin/memory_pressure": pressure,
                "/bin/ps": ps}[command[0]]
        return subprocess.CompletedProcess(command, 0, text, "")

    output = Output()
    with contextlib.ExitStack() as stack:
        stack.enter_context(patch.object(sys, "platform", platform))
        stack.enter_context(patch.object(sys, "argv", [engine, "--json", "--check", *thresholds]))
        stack.enter_context(patch.object(sys, "stdout", output))
        stack.enter_context(patch("builtins.open", mock_open(read_data=meminfo)))
        stack.enter_context(patch("os.listdir", side_effect=PermissionError))
        stack.enter_context(patch("subprocess.run", side_effect=native))
        if clock is not None:
            stack.enter_context(patch("time.monotonic", side_effect=clock))
        code = 0
        try:
            runpy.run_path(engine, run_name="__main__")
        except SystemExit as exc:
            code = exc.code
    return json.loads(output.getvalue()), code


def verdict(result, status, code):
    report, actual_code = result
    assert report["status"] == status, report
    assert actual_code == code, (actual_code, report)
    return report


# Linux fixtures preserve MemAvailable semantics and inclusive threshold boundaries.
linux = "MemTotal: 33554432 kB\nMemAvailable: 16777216 kB\nSwapTotal: 4194304 kB\nSwapFree: 3145728 kB\n"
report = verdict(audit("linux", meminfo=linux), "OK", 0)
assert report["summary"] == {"mem_total_gb": 32.0, "mem_available_gb": 16.0,
                             "mem_used_pct": 50.0, "swap_total_gb": 4.0,
                             "swap_used_gb": 1.0, "swap_used_pct": 25.0}
report = verdict(audit("linux", meminfo=linux, thresholds=("--warn-mem-pct", "50")), "WARNING", 1)
assert "bin/fm-mem-guard.py --json" in report["recommendation"], report
verdict(audit("linux", meminfo=linux, thresholds=("--crit-mem-pct", "50")), "CRITICAL", 1)
verdict(audit("linux", meminfo=linux, thresholds=("--crit-swap-pct", "25")), "CRITICAL", 1)
report = verdict(audit("linux", meminfo=linux.replace("SwapFree: 3145728 kB\n", "")), "OK", 0)
assert report["summary"]["swap_used_pct"] is None
report = verdict(audit("linux", meminfo="MemTotal: 33554432 kB\n"), "UNKNOWN", 0)
assert report["reason"] == "meminfo-unavailable"
assert all(value is None for value in report["summary"].values())
report = verdict(audit("linux", meminfo="MemTotal: 1024 kB\nMemAvailable: 1024 kB\nSwapTotal: 0 kB\n"), "OK", 0)
assert report["summary"]["swap_used_pct"] == 0.0
print("ok - Linux fixtures, thresholds, incomplete readings, and zero swap")

# Native macOS pressure accounts for reclaimable memory, unlike raw vm_stat free pages.
host = "34359738368\ntotal = 4096.00M  used = 1024.00M  free = 3072.00M  (encrypted)\n"
pressure = "The system has 34359738368 (2097152 pages with a page size of 16384).\nSystem-wide memory free percentage: 50%\n"
ps = " 101 10240 Worker One      \n 102 40960 big-worker      \n 103 10239 small-worker\nmalformed\n"
report = verdict(audit("darwin", host=host, pressure=pressure, ps=ps), "OK", 0)
assert report["summary"] == {"mem_total_gb": 32.0, "mem_available_gb": 16.0,
                             "mem_used_pct": 50.0, "swap_total_gb": 4.0,
                             "swap_used_gb": 1.0, "swap_used_pct": 25.0}
assert report["top_processes"] == [{"pid": 102, "comm": "big-worker", "rss_mb": 40.0},
                                    {"pid": 101, "comm": "Worker One", "rss_mb": 10.0}]
verdict(audit("darwin", host=host, pressure=pressure.replace("50%", "10%")), "WARNING", 1)
verdict(audit("darwin", host=host, pressure=pressure.replace("50%", "5%")), "CRITICAL", 1)
# An expandable macOS swap pool can be nearly full while native pressure is healthy.
high_swap = "34359738368\ntotal = 1000.00M used = 967.00M free = 33.00M\n"
report = verdict(audit("darwin", host=high_swap, pressure=pressure), "OK", 0)
assert report["summary"]["swap_used_pct"] == 96.7
verdict(audit("darwin", host=high_swap, pressure=pressure,
              thresholds=("--warn-swap-pct", "0", "--crit-swap-pct", "0")), "OK", 0)
for swap in ("total = 4.00G used = 1.00G free = 3.00G", "total = 4194304K used = 1048576K free = 3145728K"):
    report = verdict(audit("darwin", host="34359738368\n" + swap, pressure=pressure), "OK", 0)
    assert report["summary"]["swap_used_pct"] == 25.0
report = verdict(audit("darwin", host="34359738368\ntotal = 0.00M used = 0.00M free = 0.00M", pressure=pressure), "OK", 0)
assert report["summary"]["swap_used_pct"] == 0.0
for bad_swap in ("", "total = 4096.00M used = 1024.00M", "total = 4M used = 5M free = 0M"):
    report = verdict(audit("darwin", host="34359738368\n" + bad_swap, pressure=pressure), "OK", 0)
    assert report["summary"]["swap_used_pct"] is None
print("ok - macOS native pressure, swap units, RSS ordering/cutoff, and verdicts")

# Broken native readings are unknown, not zero utilization or a check failure.
for broken in ("", "System-wide memory free percentage: 101%", "System-wide memory free percentage: nope"):
    report = verdict(audit("darwin", host=host, pressure=broken), "UNKNOWN", 0)
    assert report["reason"] == "macos-memory-unavailable"
    assert all(value is None for value in report["summary"].values())
for failure in ("/usr/sbin/sysctl", "/usr/bin/memory_pressure"):
    verdict(audit("darwin", host=host, pressure=pressure, failure=failure), "UNKNOWN", 0)
report = verdict(audit("darwin", host=host, pressure=pressure, failure="/bin/ps"), "OK", 0)
assert report["top_processes"] == []
# Total command budget exhausted before pressure query; no fabricated verdict.
verdict(audit("darwin", host=host, pressure=pressure, clock=[0.0, 0.0, 0.5, 0.5, 0.5]), "UNKNOWN", 0)
# Slow memory reads cannot starve the top-RSS listing, which has its own budget.
report = verdict(audit("darwin", host=host, pressure=pressure, ps=ps,
                       clock=[0.0, 0.0, 0.1, 0.45, 0.45]), "OK", 0)
assert [p["pid"] for p in report["top_processes"]] == [102, 101], report
report = verdict(audit("freebsd"), "UNKNOWN", 0)
assert report["reason"] == "unsupported-platform"
print("ok - native command failures, deadline exhaustion, and unsupported platform")
PY

# The public wrapper reaches the engine and passes --json/--check through on this host.
pass_args=(--json --check --warn-mem-pct 101 --crit-mem-pct 101 --warn-swap-pct 101 --crit-swap-pct 101)
wrapper_json="$("$SCRIPT_DIR/../bin/fm-mem-guard.sh" "${pass_args[@]}")"
python3 - "$wrapper_json" <<'PY'
import json
import sys

report = json.loads(sys.argv[1])
assert report["name"] == "fm-mem-guard", report
assert report["status"] in ("OK", "UNKNOWN"), report
assert (report["reason"] is None) == (report["status"] == "OK"), report
assert isinstance(report["top_processes"], list), report
PY
echo "ok - fm-mem-guard.sh wrapper --json --check exits 0 with a pass verdict"

# Exercise the real shell entrypoint, append-only records, and existing wake
# queue with native-command fixtures. Existing work is a real live child.
python3 - "$SCRIPT_DIR/../bin/fm-mem-guard.sh" <<'PY'
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

wrapper = str(Path(sys.argv[1]).resolve())
gib = 1024 ** 3
if sys.platform == "darwin":
    with tempfile.TemporaryDirectory(prefix="fm-memory-ownership-") as temp:
        fleet_home = (Path(temp)/"home").resolve()
        outside = (Path(temp)/"home-unrelated").resolve()
        fleet_home.mkdir(); outside.mkdir()
        clean = dict(os.environ)
        for key in ("FM_TASK_ID", "FM_TASK_INBOX", "FM_MEMORY_FLEET_ROOT"):
            clean.pop(key,None)
        children = []
        try:
            for cwd, extra in ((fleet_home,{}),(outside,{}),
                    (outside,{"FM_TASK_ID":"owned", "FM_TASK_INBOX":str(fleet_home/"state/owned.inbox")})):
                children.append(subprocess.Popen([sys.executable,"-c","import time; time.sleep(120)"],
                                                cwd=cwd,env={**clean,**extra}))
            result = subprocess.run([sys.executable,str(Path(wrapper).with_name("fm-proc-info.py")),"memory"],
                                    capture_output=True,text=True,check=True,
                                    env={**clean,"FM_MEMORY_FLEET_ROOT":str(fleet_home)})
            by_pid = {row["pid"]:row for row in json.loads(result.stdout)}
            assert [by_pid[child.pid]["fleet"] for child in children] == [True,False,True], by_pid
            assert all("cwd" not in by_pid[child.pid] for child in children)
            print("ok - actual native census independently attributes kernel home cwd and paired markers without claiming a sibling-prefix process")
        finally:
            for child in children:
                child.terminate(); child.wait()
else:
    print("skip - native kernel fleet attribution requires macOS; portable alarm/ancestry fixtures still run")
with tempfile.TemporaryDirectory(prefix="fm-memory-admission-") as temp:
    home = Path(temp)
    fixture = home / "native"
    fixture.mkdir()
    env = {**os.environ, "FM_HOME":str(home), "FM_ROOT_OVERRIDE":"",
           "FM_STATE_OVERRIDE":"", "FM_MEMORY_FIXTURE_DIR":str(fixture)}
    state = home / "state"
    daemon = {"pid":101, "ppid":1, "comm":"xprotectd", "started":"start-101",
              "rss_bytes":gib, "fleet":False, "run":None}
    fleet = {"pid":201, "ppid":1, "comm":"node", "started":"start-201",
             "rss_bytes":6*gib, "fleet":True, "run":None}
    child = {"pid":202, "ppid":201, "comm":"python3", "started":"start-202",
             "rss_bytes":5*gib, "fleet":False, "run":None}

    def facts(pressure=1, rss=None, total=32*gib, available=8*gib):
        (fixture / "sysctl").write_text(f"{total}\n{pressure}\ntotal = 3072.00M used = 1565.88M free = 1506.12M\n")
        (fixture / "vm_stat").write_text(
            "Mach Virtual Memory Statistics: (page size of 16384 bytes)\n"
            "Pages free: 1000.\nPages speculative: 100.\n"
            f"Anonymous pages: 1048576.\nFile-backed pages: {available//16384 - 1100}.\n"
            "Pages purgeable: 100.\nPages occupied by compressor: 32768.\n")
        rows = [dict(daemon), dict(fleet), dict(child)] if rss is None else rss
        (fixture / "processes.json").write_text(json.dumps(rows))

    def call(mode, *args, code=0, environ=None):
        result = subprocess.run(["bash",wrapper,mode,*args],capture_output=True,text=True,env=environ or env)
        assert result.returncode == code, (mode,result.returncode,result.stdout,result.stderr)
        return json.loads(result.stdout) if result.stdout else None

    def queue(where=state):
        path = where / ".wake-queue"
        return path.read_text() if path.exists() else ""

    def rows(key, where=state):
        return queue(where).count(f"\t{key}\t")

    facts()
    report = call("baseline",code=75)
    assert any("at least two probe readings" in r and "has 0" in r for r in report["reasons"]), report
    assert not (state / ".memory-baseline.json").exists()
    report = call("admit")
    assert report["admission"] == "admit" and report["baseline"] is None
    assert "no baseline" in report["calibration"] and "no calibration" in report["headroom_calibration"], report
    assert report["headroom"] is None and report["available_bytes"] == 8*gib and queue() == ""
    call("probe")
    call("probe")
    assert rows("memory-health-uncalibrated") == 1 and "admission is unaffected" in queue()
    # A confined worker's admission cannot read other users' RSS, so its lower
    # maximum must neither fake spread nor lower the episode floor.
    facts(rss=[{**daemon,"rss_bytes":gib//4},dict(fleet),dict(child)])
    call("admit")
    call("sample")
    facts()
    report = call("baseline",code=75)
    assert any("varies" in r and "all 2" in r for r in report["reasons"]), report
    assert not (state / ".memory-baseline.json").exists()
    facts(rss=[{**daemon,"rss_bytes":gib//2},dict(fleet),dict(child)])
    call("probe")
    facts()
    baseline = call("baseline")["baseline"]
    assert baseline["non_fleet_max_bytes"] == gib and baseline["smallest_reading_max_bytes"] == gib//2, baseline
    assert baseline["samples"] == 3 and baseline["first_checked_at"] < baseline["last_checked_at"], baseline
    report = call("admit")
    assert report["anonymous_bytes"] == 16*gib and report["compressor_bytes"] == gib//2
    assert report["unused_bytes"] == 1100*16384 and report["swap_used_bytes"] > 0
    assert report["alarms"] == [] and report["calibration"] is None  # equality does not alarm
    original = (state / ".memory-baseline.json").read_bytes()
    call("baseline",code=75)
    assert (state / ".memory-baseline.json").read_bytes() == original
    print("ok - a missing alarm baseline never defers admission; only the probe reports calibration once; baseline needs varying root probe readings, ignores confined admission samples and never silently grows")

    worker = subprocess.Popen(["sleep","120"])
    try:
        ran = home / "new-run"
        # This represents the actual new-run entrypoint; its work must not start
        # on pressure, while an already running process must remain alive.
        launch = ("--",sys.executable,"-c","from pathlib import Path; import sys; Path(sys.argv[1]).touch()",str(ran))
        call("run",*launch)
        assert ran.exists()
        ran.unlink()
        facts(pressure=2)
        call("run",*launch,code=75)
        assert not ran.exists() and worker.poll() is None
        facts(pressure=4)
        call("admit",code=75)
        facts(pressure=0)
        report = call("admit",code=75)
        assert any("unexpected native pressure level 0" in e for e in report["errors"]), report
        assert worker.poll() is None
        print("ok - real run-start exec admits healthy work, refuses pressure 2/4 and an unreadable level with 75 and preserves existing work")
    finally:
        worker.terminate()
        worker.wait()

    facts()
    call("probe")
    before = rows("memory-health")
    facts(rss=[{**daemon,"rss_bytes":gib+1},dict(fleet),dict(child)])
    report = call("probe")
    assert len(report["alarms"]) == 1 and report["alarms"][0]["pid"] == 101
    assert rows("memory-health") == before+1
    assert "xprotectd PID 101" in queue() and "across 3 healthy readings" in queue()
    assert "restarting any system daemon requires" in queue()
    facts(rss=[{**daemon,"pid":102,"started":"start-102","rss_bytes":gib+2},dict(fleet),dict(child)])
    call("probe")
    facts(rss=[{**daemon,"rss_bytes":gib*3//4},dict(fleet),dict(child)])
    assert call("probe")["alarm_hold"] == ["xprotectd"]
    facts(rss=[{**daemon,"rss_bytes":gib+1},dict(fleet),dict(child)])
    call("probe")
    assert rows("memory-health") == before+1
    facts(rss=[{**daemon,"rss_bytes":gib//2},dict(fleet),dict(child)])
    call("probe")
    facts(rss=[{**daemon,"rss_bytes":gib+1},dict(fleet),dict(child)])
    call("probe")
    assert rows("memory-health") == before+2
    print("ok - a named non-fleet outlier wakes once per episode, held until it falls to the low end of measured healthy variation; fleet children never masquerade as leaks")

    facts()
    (fixture / "vm_stat").unlink()
    report = call("admit",code=75)
    assert report["errors"] and "anonymous_bytes" not in report and report["admission"] == "defer"
    assert report["calibration"] == "not judged: this reading has errors", report
    uncalibrated = rows("memory-health-uncalibrated")
    call("probe")
    assert "admission measurements are unavailable (memory:" in queue()
    assert rows("memory-health-uncalibrated") == uncalibrated
    facts()
    (fixture / "processes.json").write_text('[{"pid":101,"rss_bytes":"unknown"}]')
    report = call("admit",code=75)
    assert any("processes:" in e for e in report["errors"])
    facts()
    (state / ".memory-baseline.json").write_text('{"invalid":true}')
    report = call("admit")
    assert "unusable" in report["calibration"] and report["admission"] == "admit"
    (state / ".memory-baseline.json").write_text(json.dumps({**baseline, "smallest_reading_max_bytes":gib}))
    report = call("admit")
    assert "no spread" in report["calibration"] and report["alarms"] == []
    (state / ".memory-baseline.json").write_text(json.dumps({**baseline, "host":"other-host"}))
    report = call("admit")
    assert "not host" in report["calibration"] and report["admission"] == "admit"
    replaced = call("baseline")["baseline"]
    assert replaced["host"] == report["host"] and replaced["samples"] > baseline["samples"]
    records = [json.loads(line) for line in (state / "memory-readings.jsonl").read_text().splitlines()]
    assert all(row["fixture"] == str(fixture) for row in records)
    assert any(row["source"] == "probe" and row["alarms"] for row in records)
    print("ok - unreadable facts fail closed and judge no calibration; an unusable or other-host baseline only reports calibration and is replaced; every observation is parseable JSONL")

    # A local secondmate home (and any confined worker in it) records only its
    # own admission readings and reads the root's baseline; the root alone probes.
    sub = home / "secondmate"
    (sub / "state").mkdir(parents=True)
    (sub / ".fm-secondmate-parent").write_text(f"schema=fm-secondmate-parent.v1\nroute=local\nparent_home={home}\n")
    sub_env = {**env, "FM_HOME":str(sub)}
    root_queue, root_readings = queue(), (state / "memory-readings.jsonl").read_bytes()
    facts(rss=[{**daemon,"rss_bytes":2*gib},dict(fleet),dict(child)])
    report = call("admit",environ=sub_env)
    assert report["baseline"]["host"] == replaced["host"] and report["alarms"][0]["pid"] == 101
    assert call("probe",environ=sub_env) is None
    assert queue() == root_queue and (state / "memory-readings.jsonl").read_bytes() == root_readings
    assert sorted(path.name for path in (sub / "state").iterdir()) == ["memory-readings.jsonl"]
    assert json.loads((sub / "state/memory-readings.jsonl").read_text())["source"] == "admit"
    print("ok - a secondmate home records only its own admission reading; periodic probes and alarms belong to the root home")

    # Run records come from real run trees: a task's paired-marker process with
    # its unattributed descendants, alongside another task's process.
    calib = home / "calib"
    (calib / "state").mkdir(parents=True)
    calib_env = {**env, "FM_HOME":str(calib)}
    def run_rows(child_rss):
        return [dict(daemon),
                {"pid":401, "ppid":1, "comm":"omp", "started":"s401", "rss_bytes":2*gib, "fleet":True, "run":"task:a"},
                {"pid":402, "ppid":401, "comm":"bash", "started":"s402", "rss_bytes":child_rss, "fleet":False, "run":None},
                {"pid":501, "ppid":1, "comm":"claude", "started":"s501", "rss_bytes":gib, "fleet":True, "run":"task:b"}]
    facts(rss=run_rows(gib), available=20*gib)
    report = call("probe",environ=calib_env)
    assert report["runs"] == {"task:a":{"rss_bytes":3*gib,"processes":2,"unreadable":0},
                              "task:b":{"rss_bytes":gib,"processes":1,"unreadable":0}}, report["runs"]
    assert "at least two readings" in report["headroom_calibration"] and "pressure 2" in report["headroom_calibration"]
    facts(rss=run_rows(None), available=20*gib)
    call("probe",environ=calib_env)
    facts(rss=run_rows(gib*3//2), available=20*gib)
    report = call("probe",environ=calib_env)
    assert "at least two readings" not in report["headroom_calibration"], report
    facts(pressure=2, rss=run_rows(gib), available=6*gib)
    report = call("probe",environ=calib_env)
    assert report["headroom"] == {"run_peak_bytes":gib*7//2, "run":"task:a", "run_samples":4,
                                  "run_incomplete_samples":1, "runs_measured":2,
                                  "headroom_bytes":6*gib, "pressured_samples":1}, report["headroom"]
    record = json.loads((calib / "state/.memory-calibration.json").read_text())
    assert record["runs"]["task:a"]["first_seen"] < record["runs"]["task:a"]["last_seen"]
    assert record["runs"]["task:a"]["max_gap_seconds"] > 0 and record["pressured"]["highest_level"] == 2
    facts(rss=run_rows(gib), available=gib)
    report = call("admit",environ=calib_env)
    assert report["reasons"] == [] and report["headroom"]["headroom_bytes"] == 6*gib, report
    print("ok - probes record each run's resident-tree peak, samples, span, gaps and omissions; the derived peak and margin are shown but never refuse normal-pressure work")

    # Studio fixture from JetsamEvent-2026-10-27-113941.ips (sha256
    # 907ef8e738586a5434f9884c3f928dcadc8c075711de979db5bc75614684d8f7),
    # 16384-byte pages. Recorded there: xprotectd 2910176 resident pages; all
    # listed processes 6586830; the terminal coalition holding the 12 runs
    # 701024; wired 450714; compressor 440477; 7912 low-swap kills; and
    # memoryStatus.memoryPages free 4488434, fileBacked 1306749, purgeable
    # 73987, anonymous 1831731 and speculative 181265. The report does not say
    # when memoryPages was taken relative to the kills, and those counters give
    # about 89.6 GiB available by this code's formula, so this fixture does not
    # use them. It does not record RAM size (128 GiB is from the incident
    # report), a native pressure level, process parents, run identity, or any
    # run's peak. So this fixture splits that coalition evenly into 12 runs,
    # ESTIMATES available memory before the kills as RAM minus all listed
    # resident, wired and compressor pages (shared pages make that a lower
    # bound), and represents the kills as level-4 readings. The estimate is not
    # the report's own available-memory reading, and nothing here is recorded
    # whole-run telemetry, a calibrated refusal, or live target-host proof.
    page = 16384
    studio = home / "studio"
    (studio / "state").mkdir(parents=True)
    studio_env = {**env, "FM_HOME":str(studio)}
    run_bytes = 701024*page//12
    available = (128*gib//page - 6586830 - 450714 - 440477)*page
    runs = [{"pid":300+n, "ppid":1, "comm":"claude", "started":f"start-{300+n}",
             "rss_bytes":run_bytes, "fleet":True, "run":f"task:studio-run-{n}"} for n in range(12)]
    def studio_facts(pressure=1):
        facts(pressure=pressure, total=128*gib, available=available,
              rss=[{**daemon,"rss_bytes":2910176*page}] + [dict(row) for row in runs])
    studio_facts(pressure=4)
    call("probe",environ=studio_env)
    call("probe",environ=studio_env)
    studio_facts()
    ran = home / "studio-run"
    launch = ("--",sys.executable,"-c","from pathlib import Path; import sys; Path(sys.argv[1]).touch()",str(ran))
    report = call("admit",environ=studio_env)
    assert report["headroom"]["run_peak_bytes"] == run_bytes and report["headroom"]["headroom_bytes"] == available
    assert report["reasons"] == [], report
    call("run",*launch,environ=studio_env)
    assert ran.exists()
    ran.unlink()
    studio_facts(pressure=2)
    call("run",*launch,code=75,environ=studio_env)
    assert not ran.exists()
    print("ok - estimated 113941 Studio shape: the margin is recorded and shown but a normal-pressure 13th start is admitted; pressure 2 still refuses")

    # Invariant: physical footprints name what holds memory under pressure,
    # including a root daemon only setuid top can read, and never change
    # admission. Authority: the engine header; RSS hid a 31 GB fseventsd
    # footprint behind 1.7 GiB on the Studio. Boundary: the wrapper's readings
    # and exit codes.
    fp_home = home / "footprint"
    (fp_home / "state").mkdir(parents=True)
    fp_env = {**env, "FM_HOME":str(fp_home)}
    root_daemon = {**daemon, "comm":"fseventsd", "start_us":101000001, "footprint_bytes":None}
    fp_rows = [root_daemon, {**fleet, "footprint_bytes":3*gib}, {**child, "footprint_bytes":5*gib}]
    facts(rss=fp_rows)
    (fixture / "top").write_text("PID    MEM\n101    31G\n201    9999M+\n9999   1K\n")
    report = call("probe", environ=fp_env)
    assert report["admission"] == "admit" and "footprint_error" not in report, report
    assert [(p["comm"], p["footprint_bytes"]) for p in report["top_footprints"]] == [
        ("fseventsd", 31*gib), ("python3", 5*gib), ("node", 3*gib)], report["top_footprints"]
    report = call("admit", environ=fp_env)
    assert report["reasons"] == [] and report["top_footprints"][0]["comm"] == "python3", report
    facts(pressure=2, rss=fp_rows)
    reason = call("admit", code=75, environ=fp_env)["reasons"][-1]
    assert reason.startswith("native memory pressure level 2 (2 or higher defers); largest physical footprints: "
                             "fseventsd PID 101 31.0 GiB (probe "), reason
    assert reason.endswith("), python3 PID 202 5.0 GiB, node PID 201 3.0 GiB"), reason
    with (fp_home / "state/memory-readings.jsonl").open("a") as readings:
        readings.write((json.dumps({"source":"admit", "filler":"x"*5000}) + "\n") * 100)
    reason = call("admit", code=75, environ=fp_env)["reasons"][-1]
    assert "fseventsd PID 101 31.0 GiB (probe " in reason, reason
    facts(pressure=2, rss=[{**root_daemon, "start_us":101000002}, fp_rows[1]])
    reason = call("admit", code=75, environ=fp_env)["reasons"][-1]
    assert reason.endswith("largest physical footprints: node PID 201 3.0 GiB"), reason
    facts(rss=fp_rows)
    readings = fp_home / "state/memory-readings.jsonl"
    old = [json.loads(l) for l in readings.read_text().splitlines()]
    probe_row = [r for r in old if r["source"] == "probe"][-1]
    assert probe_row["unreadable_footprints"] == [{"pid":101, "start_us":101000001, "footprint_bytes":31*gib}], probe_row
    ranked = [{**fleet, "pid":3000+i, "comm":f"big{i}", "start_us":5000+i, "footprint_bytes":(40+i)*gib} for i in range(10)]
    eleventh = {**root_daemon, "footprint_bytes":None}
    facts(rss=[eleventh, *ranked])
    (fixture / "top").write_text("PID    MEM\n101    31G\n")
    call("probe", environ=fp_env)
    facts(pressure=2, rss=[eleventh])
    reason = call("admit", code=75, environ=fp_env)["reasons"][-1]
    assert "fseventsd PID 101 31.0 GiB (probe " in reason, reason
    facts(pressure=2, rss=[{**eleventh, "start_us":101000002}])
    reason = call("admit", code=75, environ=fp_env)["reasons"][-1]
    assert "fseventsd" not in reason, reason
    legacy = {k: v for k, v in probe_row.items() if k != "unreadable_footprints"}
    legacy["top_footprints"] = [{"pid":101, "start_us":101000001, "footprint_bytes":31*gib}]
    readings.write_text(json.dumps(legacy) + "\n")
    facts(pressure=2, rss=[eleventh])
    reason = call("admit", code=75, environ=fp_env)["reasons"][-1]
    assert "fseventsd PID 101 31.0 GiB (probe " in reason, reason
    facts(rss=fp_rows)
    (fixture / "top").unlink()
    report = call("probe", environ=fp_env)
    assert report["admission"] == "admit" and report["errors"] == [], report
    assert report["footprint_error"].startswith("top: "), report
    facts(rss=[{**fleet, "footprint_bytes":"large"}])
    report = call("admit", code=75, environ=fp_env)
    assert any("invalid process census" in e for e in report["errors"]), report
    print("ok - probes fill root daemons' physical footprints from top; a pressure deferral names the largest, joining the latest probe, however far back, only by pid and exact start time; footprints never change admission")

    # Outside evidence: a completed capture that matches its directory's glob
    # wakes once; incomplete, unmatched and already reported folders stay quiet.
    facts()
    config = home / "config"
    config.mkdir(exist_ok=True)
    evidence = home / "fseventsd capture"
    evidence.mkdir()
    for name in ("20261206T000000Z-pid1-x-baseline", "20261206T010000Z-pid1-x-1g"):
        (evidence / name).mkdir()
    (evidence / "20261206T000000Z-pid1-x-baseline" / "COMPLETE").touch()
    call("probe")
    assert not (state / ".memory-evidence-seen").exists()
    before = rows("memory-health-evidence")
    (config / "memory-evidence-dirs").write_text(f"# collector captures\n\n{evidence}\t*-[0-9]g\n")
    call("probe")
    assert rows("memory-health-evidence") == before, queue()
    (evidence / "20261206T010000Z-pid1-x-1g" / "COMPLETE").touch()
    call("probe")
    assert rows("memory-health-evidence") == before + 1
    assert f"completed the evidence capture {evidence}/20261206T010000Z-pid1-x-1g;" in queue()
    assert "restarting any system daemon requires the captain's decision" in queue()
    call("probe")
    assert rows("memory-health-evidence") == before + 1
    (evidence / "20261206T020000Z-pid1-x-8g").mkdir()
    (evidence / "20261206T020000Z-pid1-x-8g" / "COMPLETE").touch()
    call("probe")
    assert rows("memory-health-evidence") == before + 2
    assert f"{evidence}/20261206T020000Z-pid1-x-8g;" in queue()
    print("ok - a completed outside capture matching its directory's glob wakes once; incomplete, unmatched and reported captures stay quiet")

    # A configured directory that cannot be read wakes once per episode; a
    # relative path is never trusted as a location.
    missing = home / "not-yet"
    (config / "memory-evidence-dirs").write_text(f"{evidence}\t*-[0-9]g\n{missing}\nrelative/dir")
    call("probe")
    assert rows("memory-health-evidence") == before + 4, queue()
    assert f"evidence directory {missing} from" in queue() and "evidence directory relative/dir from" in queue()
    call("probe")
    assert rows("memory-health-evidence") == before + 4
    missing.mkdir()
    call("probe")
    missing.rmdir()
    call("probe")
    assert rows("memory-health-evidence") == before + 5
    assert rows("memory-health-evidence") == queue().count("check: memory-health: an outside") + queue().count("check: memory-health: evidence directory")
    print("ok - a missing, unreadable or relative evidence directory wakes once per episode and again after it recovers and fails")

    # Reported captures stay reported when their directory vanishes and returns,
    # overlapping configured lines wake once, and hidden folders match only a
    # glob that starts with a literal dot.
    (config / "memory-evidence-dirs").write_text(f"{evidence}\t*-[0-9]g\n{evidence}\n")
    call("probe")
    settled = rows("memory-health-evidence")
    away = home / "fseventsd away"
    evidence.rename(away)
    call("probe")
    assert rows("memory-health-evidence") == settled + 1, queue()
    away.rename(evidence)
    call("probe")
    assert rows("memory-health-evidence") == settled + 1, queue()
    overlap = home / "overlap"
    overlap.mkdir()
    (overlap / "c-1g").mkdir()
    (overlap / "c-1g" / "COMPLETE").touch()
    (config / "memory-evidence-dirs").write_text(f"{overlap}\t*-[0-9]g\n{overlap}\n")
    call("probe")
    assert rows("memory-health-evidence") == settled + 2, queue()
    (overlap / ".c-1g").mkdir()
    (overlap / ".c-1g" / "COMPLETE").touch()
    call("probe")
    assert rows("memory-health-evidence") == settled + 2, queue()
    (config / "memory-evidence-dirs").write_text(f"{overlap}\t.c-*\n")
    call("probe")
    assert rows("memory-health-evidence") == settled + 3, queue()
    assert f"capture {overlap}/.c-1g;" in queue()
    (overlap / "..c-1g").mkdir()
    (overlap / "..c-1g" / "COMPLETE").touch()
    (config / "memory-evidence-dirs").write_text(f"{overlap}\t..c-*\n")
    call("probe")
    assert rows("memory-health-evidence") == settled + 4, queue()
    assert f"capture {overlap}/..c-1g;" in queue()
    aside = home / "aside"
    aside.mkdir()
    (config / "memory-evidence-dirs").write_text(f"{overlap}\t..c-*\n")
    (overlap / "..c-1g").rename(aside / "..c-1g")
    call("probe")
    (aside / "..c-1g").rename(overlap / "..c-1g")
    call("probe")
    assert rows("memory-health-evidence") == settled + 4, queue()
    (config / "memory-evidence-dirs").write_text(f"{evidence}\t*-[0-9]g\n")
    (overlap / "..c-1g").rename(aside / "..c-1g")
    call("probe")
    (config / "memory-evidence-dirs").write_text(f"{overlap}\t..c-*\n")
    call("probe")
    (aside / "..c-1g").rename(overlap / "..c-1g")
    call("probe")
    assert rows("memory-health-evidence") == settled + 4, queue()
    print("ok - reported captures survive a vanished directory, overlapping lines wake once, and hidden folders need a dot-led glob")
PY
