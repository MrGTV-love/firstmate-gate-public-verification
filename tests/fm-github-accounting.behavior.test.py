#!/usr/bin/env python3
"""Behavioral observer regressions with labeled local process/quota inputs only."""
import fcntl
import json
import os
from pathlib import Path
import shutil
import sqlite3
import subprocess
import sys
import tempfile
import time
import unittest

OWNER = Path(__file__).resolve().parents[1] / "bin/fm-github-accounting.py"


class ObserverTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix="fm-github-accounting-test-")
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.fakebin = self.root / "bin"
        self.fakebin.mkdir()
        self.state = self.root / "state"
        self.state.mkdir()
        self.env = dict(os.environ, PATH=str(self.fakebin) + os.pathsep + os.environ["PATH"],
                        FM_STATE_OVERRIDE=str(self.state), PYTHONDONTWRITEBYTECODE="1",
                        FIXTURE_ROOT=str(self.root))
        self.env.pop("FM_GITHUB_ACCOUNTING_FORCE_PS", None)
        self.tool("ps", "printf '%s\\n' '100 0 Sun Nov  1 13:00:00 2026 /fixture/parent'\n")
        self.tool("gh-axi", "printf 'api_response:\\n  body: used=23 reset=1794000000 limit=5000 remaining=4977\\n'\n")

    def tool(self, name, body):
        path = self.fakebin / name
        path.write_text("#!/bin/sh\n" + body)
        path.chmod(0o700)

    def cli(self, *args, check=True, env=None, owner_path=None):
        merged_env = self.env if env is None else dict(self.env, **env)
        target = OWNER if owner_path is None else owner_path
        reply = subprocess.run([sys.executable, str(target), *args], env=merged_env, capture_output=True, text=True)
        if check:
            self.assertEqual(reply.returncode, 0, (args, reply.stdout, reply.stderr))
        return reply

    def records(self, kind):
        return [json.loads(line) for line in self.cli("records", "--kind", kind).stdout.splitlines()]

    def scaled_owner(self, duration, hung_ps=False, setup="", source="lambda:{}"):
        # A labeled scaled clock runs the real 15 s cadence and a labeled 30 s
        # no-progress interval twenty times faster. The real ps samples CPU.
        env = dict(self.env, FM_DURATION_NO_PROGRESS_SECS="30")
        if hung_ps:
            env["FM_PROC_ROOT_OVERRIDE"] = str(self.root / "no-proc")
        else:
            (self.fakebin / "ps").unlink()
        launcher = self.root / "scaled-clock.py"
        launcher.write_text(f'''import os,runpy,signal,sys,time
{setup}
scale=20.0
real_monotonic,real_sleep=time.monotonic,time.sleep
base=real_monotonic()
time.monotonic=lambda: base+(real_monotonic()-base)*scale
time.sleep=lambda seconds: real_sleep(seconds/scale)
owner=runpy.run_path(sys.argv[1])
owner["run"](owner["private_root"](),duration={duration},process_source={source})
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], capture_output=True, text=True,
                               env=env)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        return self.records("quota")

    def prune_at(self, now):
        launcher = self.root / "clock.py"
        launcher.write_text(f"import sys,time,runpy\ntime.time=lambda:{now!r}\nsys.argv=[sys.argv[1],'prune']\nrunpy.run_path(sys.argv[0],run_name='__main__')\n")
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env, capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        return json.loads(reply.stdout)["removed"]

    def assertProcessGone(self, pid):
        # A killed orphan can briefly remain a zombie; /proc on Linux or the
        # existing native identity table on Darwin distinguishes it from live.
        import runpy
        from types import SimpleNamespace
        shared = SimpleNamespace(**runpy.run_path(str(OWNER.with_name("fm-proc-budget-tree.py"))))
        rows = shared.Table().read()
        self.assertTrue(pid not in rows or rows[pid][3], f"process {pid} survived")

    def test_reused_pid_ancestry_and_private_arguments(self):
        self.tool("ps", '''n=0
[ ! -e "$FIXTURE_ROOT/count" ] || n=$(cat "$FIXTURE_ROOT/count")
n=$((n+1)); printf '%s' "$n" > "$FIXTURE_ROOT/count"
case "$n" in 1) born=01 ;; *) born=02 ;; esac
printf '%s\n' "201 100 Sun Nov  1 13:00:$born 2026 /fixture/gh pr checks --body fixture-secret-one --header Authorization:fixture-secret-two" \
'202 999 Sun Nov  1 13:00:03 2026 /fixture/gh-axi api rate_limit --field payload=fixture-secret-three' \
'100 0 Sun Nov  1 13:00:00 2026 /bin/sh /fixture/caller.sh -c fixture-secret-four'
''')
        self.cli("run", "--duration", "2.8")
        rows = self.records("process")
        self.assertEqual([(row["pid"], row["start"]) for row in rows], [
            (201, "Sun Nov 1 13:00:01 2026"), (202, "Sun Nov 1 13:00:03 2026"),
            (201, "Sun Nov 1 13:00:02 2026"), (202, "Sun Nov 1 13:00:03 2026"),
            (201, "Sun Nov 1 13:00:02 2026")])
        self.assertEqual([(row["pid"], row["start"]) for row in self.records("process_end")],
                         [(201, "Sun Nov 1 13:00:01 2026")])
        first = rows[0]
        self.assertEqual(first["argv"][:3], ["gh", "pr", "checks"])
        self.assertEqual(first["ancestors"][0]["pid"], 100)
        self.assertEqual(first["ancestor_end"], "root")
        self.assertEqual(first["argv_source"], "ps-command-line-projection")
        missing = rows[1]
        self.assertEqual(missing["ancestors"], [])
        self.assertEqual(missing["ancestor_end"], "unobserved")
        self.assertNotIn("fixture-secret", json.dumps(rows))
        self.assertEqual(self.records("quota")[0]["graphql"]["used"], 23)

    def test_native_argument_whitespace_does_not_change_the_caller_name(self):
        launcher = self.root / "whitespace-table.py"
        launcher.write_text('''import runpy,sys
owner=runpy.run_path(sys.argv[1])
def source():
    return {
      31:(0,"fixture-worker",["/tmp/gh\\tworker","pr","checks"]),
      32:(0,"fixture-worker-script",["/bin/sh","/tmp/gh\\tworker"]),
      33:(34,"fixture-spaced",["/tmp/tools\\tlocal/gh","pr","checks"]),
      34:(0,"fixture-spaced-script",["/bin/sh","/tmp/tools\\tlocal/gh","pr","checks"])}
owner["run"](owner["private_root"](),duration=2*owner["PROCESS_INTERVAL"],process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env, capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        rows = {row["pid"]: row for row in self.records("process")}
        self.assertEqual(sorted(rows), [33, 34])
        self.assertEqual(rows[33]["argv"], ["tools", "[REDACTED]", "[REDACTED]", "[REDACTED]"])
        self.assertEqual(rows[33]["ancestors"][0]["argv"], ["sh", "tools", "[REDACTED]", "[REDACTED]", "[REDACTED]"])
        self.assertEqual(rows[34]["argv"], ["sh", "tools", "[REDACTED]", "[REDACTED]", "[REDACTED]"])
        self.assertNotIn("local", json.dumps(rows))

    def test_injected_tables_filter_script_identity_and_ancestor_cycles(self):
        # Labeled table fixtures exercise the actual owner/filter/storage path,
        # not a subprocess stub claiming that these are observed OS processes.
        launcher = self.root / "injected-table.py"
        launcher.write_text('''import runpy,sys
owner=runpy.run_path(sys.argv[1])
scans=0
def source():
    global scans
    scans+=1
    born="fixture-start-one" if scans==1 else "fixture-start-two"
    return {
      21:(10,born,["/bin/sh","/fixture/gh","pr","checks","--body","fixture-secret"]),
      22:(10,"fixture-wrapper",["/bin/sh","-c","gh api graphql"]),
      23:(0,"fixture-noncaller",["/fixture/other","gh-axi"]),
      10:(9,"fixture-parent",["python3","/fixture/parent.py","fixture-secret"]),
      9:(10,"fixture-grandparent",["/bin/sh","/fixture/root.sh"])}
owner["run"](owner["private_root"](),duration=4*owner["PROCESS_INTERVAL"],process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env, capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        rows = self.records("process")
        self.assertEqual([(row["pid"], row["start"]) for row in rows],
                         [(21, "fixture-start-one"), (21, "fixture-start-two"), (21, "fixture-start-two")])
        for row in rows:
            self.assertEqual(row["argv"], ["sh", "gh", "pr", "checks", "--body", "[REDACTED]"])
            self.assertEqual([item["pid"] for item in row["ancestors"]], [10, 9])
            self.assertEqual(row["ancestors"][0]["argv"], ["python3", "parent.py", "[REDACTED]"])
            self.assertEqual(row["ancestor_end"], "cycle")
        self.assertNotIn("fixture-secret", json.dumps(rows))

    def test_process_table_is_scanned_about_once_a_second(self):
        # Each scan is a ps over the whole host table, so the pace is a cost the
        # owner pays all day. Three seconds of the real clock hold a scan at 0, 1
        # and 2 s, and one more if the last tick falls inside the window.
        launcher = self.root / "scan-pace.py"
        launcher.write_text('''import runpy,sys
owner=runpy.run_path(sys.argv[1])
def source():
    with open(sys.argv[2],"a") as log:
        log.write("scan\\n")
    return {}
owner["run"](owner["private_root"](),duration=3.0,process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER), str(self.root / "scans")], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        scans = len((self.root / "scans").read_text().splitlines())
        self.assertGreaterEqual(scans, 2)
        self.assertLessEqual(scans, 4, f"{scans} process-table scans in 3 s")

    def test_a_scan_slower_than_the_pace_is_followed_at_once_by_the_next(self):
        # A tick that finds the earlier scan in flight must stay due. With reads of
        # 1.1 s the scans start near 0, 1.1, 2.2 and 3.3 s; a tick that moved on a
        # whole pace would start them at 0 and 2 s only.
        launcher = self.root / "slow-scan.py"
        launcher.write_text('''import runpy,sys,time
owner=runpy.run_path(sys.argv[1])
def source():
    with open(sys.argv[2],"a") as log:
        log.write("scan\\n")
    time.sleep(1.1)
    return {}
owner["run"](owner["private_root"](),duration=3.0,process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER), str(self.root / "scans")], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        scans = len((self.root / "scans").read_text().splitlines())
        self.assertGreaterEqual(scans, 3, f"{scans} scans in 3 s with 1.1 s reads")

    def test_caller_outliving_quota_intervals_has_an_end_row_and_a_survivor_has_none(self):
        # Labeled table: 71 lives until the fourth quota request starts, one scan
        # then fails, and later scans omit 71. 70 is listed until the owner stops.
        self.tool("gh-axi", '''printf 'x\\n' >> "$FIXTURE_ROOT/requests"
printf 'api_response:\\n  body: used=23 reset=1794000000 limit=5000 remaining=4977\\n'
''')
        setup = '''after=0
def source():
    global after
    requests=os.path.join(os.environ["FIXTURE_ROOT"],"requests")
    table={70:(0,"fixture-survivor",["/fixture/gh","pr","checks","--watch"])}
    if not os.path.exists(requests) or len(open(requests).readlines())<4:
        table[71]=(0,"fixture-ender",["/fixture/gh","pr","checks","--watch"])
        return table
    after+=1
    if after==1:
        raise RuntimeError("fixture scan failure")
    if after==4:
        os.kill(os.getpid(),signal.SIGTERM)
    return table
'''
        quota = [row for row in self.scaled_owner(None, setup=setup, source="source") if row["status"] == "observed"]
        rows = self.records("process")
        self.assertEqual(sorted(row["pid"] for row in rows), [70, 70, 71])
        ended = self.records("process_end")
        self.assertEqual([(row["pid"], row["start"]) for row in ended], [(71, "fixture-ender")])
        end = ended[0]
        began = next(row for row in rows if row["pid"] == 71)
        self.assertEqual((end["run_id"], end["epoch"]), (began["run_id"], began["epoch"]))
        self.assertLess(began["observed_at"], quota[1]["observed_at"])
        self.assertLess(quota[2]["observed_at"], end["observed_at"])
        self.assertGreaterEqual(sum(row["failures"] for row in self.records("sampling")), 1)
        self.assertEqual(self.records("owner")[-1]["action"], "stop")
        self.prune_at(end["observed_at"] + 172799)
        self.assertEqual(len(self.records("process_end")), 1)
        self.assertGreaterEqual(self.prune_at(end["observed_at"] + 172801), 1)
        self.assertEqual(self.records("process_end"), [])

    def test_live_caller_keeps_joinable_rows_across_retention_and_departure(self):
        # A controlled clock crosses 48 h while the same two caller identities
        # remain visible. Later argv/ancestor changes must not replace the saved
        # sanitized first-sighting projection when its process row is renewed.
        launcher = self.root / "retention-clock.py"
        launcher.write_text('''import os,runpy,signal,sys,time
base=1794000000
elapsed=0
real_monotonic=time.monotonic
time.time=lambda:base+elapsed
time.monotonic=lambda:real_monotonic()+elapsed
owner=runpy.run_path(sys.argv[1])
scans=0
def source():
    global scans,elapsed
    offsets=[0,1,86401,172801,172802,172803]
    elapsed=offsets[min(scans,len(offsets)-1)]
    scans+=1
    argv=["/fixture/gh","pr","checks","--body","fixture-secret"] if scans<3 else ["/fixture/gh","issue","list"]
    table={70:(10,"fixture-survivor",argv),
           10:(0,"fixture-parent",["python3","/fixture/original.py" if scans<3 else "/fixture/changed.py"])}
    if scans<5:
        table[71]=(10,"fixture-ender",argv)
    if scans>=6:
        os.kill(os.getpid(),signal.SIGTERM)
    return table
owner["run"](owner["private_root"](),process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env, capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        rows = self.records("process")
        self.assertEqual([(row["pid"], row["observed_at"] - 1794000000) for row in rows],
                         [(70, 86401), (71, 86401), (70, 172801), (71, 172801), (70, 172803)])
        for row in rows:
            self.assertEqual(row["argv"], ["gh", "pr", "checks", "--body", "[REDACTED]"])
            self.assertEqual(row["ancestors"], [{"pid": 10, "ppid": 0, "start": "fixture-parent",
                                                  "argv": ["python3", "original.py"]}])
        self.assertNotIn("fixture-secret", json.dumps(rows))
        ended = self.records("process_end")
        self.assertEqual([(row["pid"], row["start"]) for row in ended], [(71, "fixture-ender")])
        end = ended[0]
        began = [row for row in rows if (row["pid"], row["start"], row["run_id"], row["epoch"]) ==
                 (end["pid"], end["start"], end["run_id"], end["epoch"])]
        self.assertEqual(end["observed_at"] - 1794000000, 172802)
        self.assertEqual(began[-1]["observed_at"] - 1794000000, 172801)
        self.assertEqual(began[-1]["first_observed_at"], began[0]["first_observed_at"])
        self.assertEqual(self.records("owner")[-1]["action"], "stop")
        # Only the ended caller's latest row outlives 48 h, and only with its end row.
        self.prune_at(end["observed_at"] + 172800)
        self.assertEqual([(row["pid"], row["observed_at"] - 1794000000) for row in self.records("process")],
                         [(71, 172801), (70, 172803)])
        self.assertEqual(len(self.records("process_end")), 1)
        self.prune_at(end["observed_at"] + 172802)
        self.assertEqual(self.records("process"), [])
        self.assertEqual(self.records("process_end"), [])

    def test_cold_reader_distinguishes_continuous_caller_from_later_exec(self):
        # Labeled clock/table/quota inputs exercise the real owner and public
        # records. The same PID/start exists before it execs into gh at 86401.
        self.tool("gh-axi", '''while [ ! -e "$FIXTURE_ROOT/release-quota" ]; do sleep 0.01; done
printf 'api_response:\\n  body: used=23 reset=1794000000 limit=5000 remaining=4977\\n'
''')
        launcher = self.root / "cold-reader-clock.py"
        launcher.write_text('''import json,os,runpy,signal,sqlite3,sys,time
from pathlib import Path
base=1794000000
elapsed=0
real_monotonic=time.monotonic
time.time=lambda:base+elapsed
time.monotonic=lambda:real_monotonic()+elapsed
owner=runpy.run_path(sys.argv[1])
root=owner["private_root"]()
step=0
def source():
    global step,elapsed
    offsets=[35999,36000,36020,86401,122400,172802,172803,172804]
    elapsed=offsets[step]
    if elapsed>=36000:  # fixed-wait: pacing - simulated clock offset, not a wait
        Path(os.environ["FIXTURE_ROOT"],"release-quota").touch()
    advance=True
    if elapsed in (36000,36020):
        with sqlite3.connect(root/"observations.sqlite") as db:
            quota=[json.loads(row[0]) for row in db.execute("SELECT payload FROM observations WHERE kind='quota'")]
        advance=any(row.get("status")=="observed" and row["observed_at"]==base+elapsed for row in quota)
    table={10:(0,"fixture-parent",["python3","/fixture/caller.py","fixture-secret"]),
           72:(10,"fixture-survivor",["/fixture/gh","pr","checks"])}
    if elapsed<172803:  # fixed-wait: pacing - simulated clock offset, not a wait
        table[70]=(10,"fixture-continuous",["/fixture/gh","pr","checks"])
        table[71]=(10,"fixture-exec",["/fixture/other"] if elapsed<86401 else ["/fixture/gh","issue","list"])  # fixed-wait: pacing - simulated clock offset, not a wait
    if step==len(offsets)-1:
        os.kill(os.getpid(),signal.SIGTERM)
    elif advance:
        step+=1
    return table
owner["run"](root,process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env, capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        base = 1794000000
        self.prune_at(base + 172804)
        quota = [row for row in self.records("quota") if row.get("status") == "observed"]
        interval_start, interval_end = base + 36000, base + 36020
        self.assertTrue(any(row["observed_at"] == interval_start for row in quota), quota)
        self.assertTrue(any(row["observed_at"] == interval_end for row in quota), quota)
        # At 172804 the original 35999 row is still within 48 h. Move to
        # cutoff=36000 too, when that row expires but both quota rows remain.
        self.prune_at(base + 208800)
        processes = self.records("process")
        self.assertTrue(all(row["observed_at"] > interval_end for row in processes), processes)
        ended = self.records("process_end")
        self.assertEqual(sorted(row["pid"] for row in ended), [70, 71])
        joined = []
        for end in ended:
            candidates = [row for row in processes if (row["pid"], row["start"], row["run_id"], row["epoch"]) ==
                          (end["pid"], end["start"], end["run_id"], end["epoch"])]
            self.assertTrue(candidates, end)
            first = {row["first_observed_at"] for row in candidates}
            self.assertEqual(first, {base + (35999 if end["pid"] == 70 else 86401)})
            if min(first) <= interval_end and end["observed_at"] >= interval_start:
                joined.append(end["pid"])
        self.assertEqual(joined, [70])
        self.assertNotIn("fixture-secret", json.dumps(processes))
        self.assertTrue(all(row["ancestors"][0]["argv"] == ["python3", "caller.py", "[REDACTED]"]
                            for row in processes))
        self.assertEqual(self.records("owner")[-1]["action"], "stop")
        self.prune_at(base + 172804 + 172801)
        self.assertEqual(self.records("process"), [])
        self.assertEqual(self.records("process_end"), [])

    def repeated_caller_epochs(self):
        # Labeled PID 42 leaves gh and re-enters with the same OS birth identity.
        # Only the process table, wall clock and quota inputs are fixtures.
        launcher = self.root / "epoch-clock.py"
        launcher.write_text('''import os,runpy,signal,sys,time
base=1794000000
elapsed=0
real_monotonic=time.monotonic
time.time=lambda:base+elapsed
time.monotonic=lambda:real_monotonic()+elapsed
owner=runpy.run_path(sys.argv[1])
step=0
def source():
    global step,elapsed
    offsets=[10,60,80,100,110,120,130]
    elapsed=offsets[step]
    argv=["/fixture/gh","pr","checks","--body","fixture-secret"] if elapsed<100 else (  # fixed-wait: pacing - simulated clock offset, not a wait
        ["/fixture/gh","issue","list"] if elapsed==110 else ["/fixture/other"])
    table={42:(10,"same-start",argv),
           10:(0,"fixture-parent",["python3","/fixture/caller.py","fixture-secret"])}
    if step==len(offsets)-1:
        os.kill(os.getpid(),signal.SIGTERM)
    else:
        step+=1
    return table
owner["run"](owner["private_root"](),process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        base = 1794000000
        db = sqlite3.connect(self.state / "github-accounting/observations.sqlite")
        for offset in (60, 75, 101, 105, 111, 115):
            stamp = base + offset
            payload = {"observed_at": stamp, "kind": "quota", "status": "observed",
                       "source": "labeled epoch fixture", "graphql": {"used": offset}}
            db.execute("INSERT INTO observations VALUES (?,?,?)", (stamp, "quota", json.dumps(payload)))
        db.commit()
        db.close()

    def test_repeated_caller_epochs_keep_each_retained_interval(self):
        self.repeated_caller_epochs()
        base = 1794000000
        for stage in ("before", "after"):
            with self.subTest(stage=stage):
                if stage == "after":
                    self.prune_at(base + 172851)  # Strict cutoff 51.
                processes = self.records("process")
                self.assertEqual([(row["first_observed_at"] - base, row["argv"]) for row in processes],
                                 [(10, ["gh", "pr", "checks", "--body", "[REDACTED]"]),
                                  (110, ["gh", "issue", "list"])])
                self.assertNotIn("fixture-secret", json.dumps(processes))
                self.assertTrue(all(row["ancestors"][0]["argv"] ==
                                    ["python3", "caller.py", "[REDACTED]"] for row in processes))
                ends = self.records("process_end")
                self.assertEqual([row["observed_at"] - base for row in ends], [100, 120])
                # Only the epoch joins a particular sighting to its particular end.
                key = lambda row: (row["pid"], row["start"], row["run_id"], row["epoch"])
                ended = {key(row): row["observed_at"] for row in ends}
                self.assertEqual(len(ended), 2)
                for begin, finish, expected in ((60, 75, [["gh", "pr", "checks", "--body", "[REDACTED]"]]),
                                                (101, 105, []), (111, 115, [["gh", "issue", "list"]])):
                    hits = [row["argv"] for row in processes if row["first_observed_at"] <= base + finish
                            and ended[key(row)] >= base + begin]
                    self.assertEqual(hits, expected)
                quotas = self.records("quota")
                self.assertTrue(all(any(row["observed_at"] == base + offset for row in quotas)
                                    for offset in (60, 75, 101, 105, 111, 115)))
        # Each ended epoch's retained projection expires with its own end, not
        # with a later epoch's end or a later renewal of the same OS process.
        self.prune_at(base + 172901)  # cutoff 101: only the second end survives.
        self.assertEqual([row["argv"] for row in self.records("process")], [["gh", "issue", "list"]])
        self.assertEqual([row["observed_at"] - base for row in self.records("process_end")], [120])
        self.prune_at(base + 172921)
        self.assertEqual(self.records("process"), [])
        self.assertEqual(self.records("process_end"), [])

    def clocked_caller(self, offsets, quota_offsets, gone_at=None):
        # Labeled clock/table/quota inputs drive the real owner, which gets SIGTERM
        # at offsets[-1]. The caller is listed until gone_at, if given. The clock
        # holds each quota offset until its observed row is stored.
        self.tool("gh-axi", """while [ ! -e "$FIXTURE_ROOT/release-quota" ]; do sleep 0.01; done
printf 'api_response:\\n  body: used=23 reset=1794000000 limit=5000 remaining=4977\\n'
""")
        launcher = self.root / "caller-clock.py"
        launcher.write_text(f"""import json,os,runpy,signal,sqlite3,sys,time
from pathlib import Path
base=1794000000
offsets={offsets!r}
quota_offsets={quota_offsets!r}
gone_at={gone_at!r}
elapsed=0
real_monotonic=time.monotonic
time.time=lambda:base+elapsed
time.monotonic=lambda:real_monotonic()+elapsed
owner=runpy.run_path(sys.argv[1])
root=owner["private_root"]()
step=0
def source():
    global step,elapsed
    elapsed=offsets[step]
    if elapsed>=quota_offsets[0]:  # fixed-wait: pacing - simulated clock offset, not a wait
        Path(os.environ["FIXTURE_ROOT"],"release-quota").touch()
    advance=True
    if elapsed in quota_offsets:
        with sqlite3.connect(root/"observations.sqlite") as db:
            quota=[json.loads(row[0]) for row in db.execute("SELECT payload FROM observations WHERE kind='quota'")]
        advance=any(row.get("status")=="observed" and row["observed_at"]==base+elapsed for row in quota)
    table={{10:(0,"fixture-parent",["python3","/fixture/caller.py","fixture-secret"])}}
    if gone_at is None or elapsed<gone_at:  # fixed-wait: pacing - simulated clock offset, not a wait
        table[70]=(10,"fixture-caller",["/fixture/gh","pr","checks","--body","fixture-secret"])
    if step==len(offsets)-1:
        os.kill(os.getpid(),signal.SIGTERM)
    elif advance:
        step+=1
    return table
owner["run"](root,process_source=source)
""")
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env, capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertEqual(self.records("owner")[-1]["action"], "stop")

    def assertCallerJoinsQuota(self, first, quota, retained, end=None):
        # A cold reader's join, using only the rows that strict 48 h prune retained.
        base = 1794000000
        observed = {row["observed_at"] for row in self.records("quota") if row.get("status") == "observed"}
        self.assertIn(base + quota, observed)
        rows = self.records("process")
        self.assertEqual([(row["pid"], row["start"], row["observed_at"]) for row in rows],
                         [(70, "fixture-caller", base + retained)])
        row = rows[0]
        ended = self.records("process_end")
        self.assertEqual([(item["pid"], item["start"], item["run_id"], item["epoch"], item["observed_at"])
                          for item in ended],
                         [] if end is None else [(70, "fixture-caller", row["run_id"], row["epoch"], base + end)])
        self.assertEqual(row["first_observed_at"], base + first)
        self.assertLessEqual(row["first_observed_at"], base + quota)
        self.assertGreaterEqual(retained if end is None else end, quota)
        self.assertEqual(row["argv"], ["gh", "pr", "checks", "--body", "[REDACTED]"])
        self.assertEqual(row["ancestors"][0]["argv"], ["python3", "caller.py", "[REDACTED]"])
        self.assertNotIn("fixture-secret", json.dumps(rows))

    def test_end_row_keeps_a_process_row_when_its_caller_is_short_lived(self):
        self.clocked_caller([14, 15, 16, 17], [15], gone_at=16)
        self.assertGreaterEqual(self.prune_at(1794000000 + 15 + 172800), 1)
        self.assertCallerJoinsQuota(14, 15, 14, end=16)

    def test_end_row_keeps_a_process_row_when_its_last_row_would_expire_first(self):
        base = 1794000000
        self.clocked_caller([0, 72000, 82800, 82801], [0, 72000], gone_at=82800)
        self.assertGreaterEqual(self.prune_at(base + 176400), 1)
        self.assertCallerJoinsQuota(0, 72000, 0, end=82800)
        self.assertNotIn(base, {row["observed_at"] for row in self.records("quota")})
        self.prune_at(base + 82800 + 172801)
        self.assertEqual(self.records("process"), [])
        self.assertEqual(self.records("process_end"), [])

    def test_normal_stop_writes_a_process_row_and_no_end_for_a_listed_caller(self):
        base = 1794000000
        self.clocked_caller([0, 72000, 82800], [0, 72000])
        self.assertGreaterEqual(self.prune_at(base + 176400), 1)
        self.assertCallerJoinsQuota(0, 72000, 82800)
        self.prune_at(base + 82800 + 172801)
        self.assertEqual(self.records("process"), [])

    def test_prune_keeps_only_the_latest_process_row_of_the_same_ended_identity(self):
        # Labeled owner-format rows: only (1, "a", "r") has a retained end row.
        self.cli("prune")
        now = 1794000000
        old, fresh = now - 172801, now - 1
        rows = [("process", 1, "a", "r", old - 1), ("process", 1, "a", "r", old),
                ("process_end", 1, "a", "r", fresh),
                ("process", 2, "a", "r", old), ("process", 1, "b", "r", old), ("process", 1, "a", "s", old),
                ("process", 3, "a", "r", old), ("process_end", 3, "a", "r", old)]
        db = sqlite3.connect(self.state / "github-accounting/observations.sqlite")
        for kind, pid, start, run_id, stamp in rows:
            db.execute("INSERT INTO observations VALUES (?,?,?)", (stamp, kind, json.dumps(
                {"pid": pid, "start": start, "run_id": run_id, "epoch": 1,
                 "observed_at": stamp, "kind": kind})))
        db.commit()
        db.close()
        self.assertEqual(self.prune_at(now), 6)
        self.assertEqual([(row["pid"], row["start"], row["run_id"], row["observed_at"])
                          for row in self.records("process")], [(1, "a", "r", old)])
        self.assertEqual([row["pid"] for row in self.records("process_end")], [1])

    def test_interpreter_flags_keep_script_names_and_withhold_payloads(self):
        launcher = self.root / "injected-forms.py"
        launcher.write_text('''import runpy,sys
owner=runpy.run_path(sys.argv[1])
forms=[
  ["/Library/Developer/MacOS/Python","/fixture/fm-caller.py","fixture-secret"],
  ["/fixture/bin/python","-u","/fixture/fm-caller.py"],
  ["/bin/bash","-eu","/fixture/fm-caller.sh"],
  ["/bin/bash","-eu","-c","fixture-secret"],
  ["/bin/bash","-ec","fixture-secret"],
  ["python3.11","-m","fixture-secret"],
  ["node","-e","fixture-secret"],
  ["perl","-E","fixture-secret"],
  ["ruby","-I","fixture-secret","/fixture/caller.rb"],
  ["bash","-s","fixture-secret"],
]
table={50:(100,"fixture-start",["node","--no-warnings","/opt/homebrew/bin/gh-axi","api","graphql"]),
       60:(0,"fixture-noncaller",["node","-e","gh-axi"]),
       61:(0,"fixture-noncaller",["python3","-c","gh"]),
       62:(0,"fixture-noncaller",["node","--inspect=9229","/fixture/gh"])}
for index,form in enumerate(forms):
    table[100+index]=(101+index if index+1<len(forms) else 0,"fixture-start",form)
owner["run"](owner["private_root"](),duration=0.5,process_source=lambda:table)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env, capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        rows = self.records("process")
        self.assertEqual({row["pid"] for row in rows}, {50})
        self.assertEqual(rows[0]["argv"], ["node", "--no-warnings", "gh-axi", "api", "graphql"])
        self.assertEqual([item["argv"] for item in rows[0]["ancestors"]], [
            ["Python", "fm-caller.py", "[REDACTED]"],
            ["python", "-u", "fm-caller.py"],
            ["bash", "-eu", "fm-caller.sh"],
            ["bash", "-eu", "-c", "[REDACTED]"],
            ["bash", "[REDACTED]", "[REDACTED]"],
            ["python3.11", "-m", "[REDACTED]"],
            ["node", "[REDACTED]", "[REDACTED]"],
            ["perl", "[REDACTED]", "[REDACTED]"],
            ["ruby", "[REDACTED]", "[REDACTED]", "[REDACTED]"],
            ["bash", "[REDACTED]", "[REDACTED]"],
        ])
        self.assertNotIn("fixture-secret", json.dumps(rows))

    def test_quiet_quota_request_is_killed_and_the_next_tick_sends_a_new_one(self):
        self.tool("gh-axi", '''n=0
[ ! -e "$FIXTURE_ROOT/count" ] || n=$(cat "$FIXTURE_ROOT/count")
n=$((n+1)); printf '%s' "$n" > "$FIXTURE_ROOT/count"
if [ -e "$FIXTURE_ROOT/request-pid" ] && kill -0 "$(cat "$FIXTURE_ROOT/request-pid")" 2>/dev/null; then
  : > "$FIXTURE_ROOT/overlap"
fi
printf '%s' "$$" > "$FIXTURE_ROOT/request-pid"
if [ "$n" = 1 ]; then
  sleep 3600 &
  printf '%s' "$!" > "$FIXTURE_ROOT/quota-child"
  wait
fi
printf 'api_response:\\n  body: used=23 reset=1794000000 limit=5000 remaining=4977\\n'
''')
        rows = self.scaled_owner(100)
        expired = [index for index, row in enumerate(rows) if row.get("reason") == "timeout"]
        self.assertEqual(len(expired), 1, rows)
        timeout = rows[expired[0]]
        self.assertEqual((timeout["status"], timeout["graphql"], timeout["exit_code"]), ("unavailable", {}, -9))
        self.assertIn("pending", [row["status"] for row in rows[:expired[0]]])
        later = rows[expired[0] + 1:]
        self.assertEqual(later[0]["status"], "observed", rows)
        self.assertGreaterEqual(later[0]["request_started_at"] - timeout["request_started_at"], 30 / 20)
        self.assertFalse((self.root / "overlap").exists(), "a new request overlapped the timed-out one")
        self.assertProcessGone(int((self.root / "quota-child").read_text()))

    def test_quota_request_still_using_cpu_is_not_killed(self):
        self.tool("gh-axi", '''end=$(( $(date +%s) + 3 ))
while [ "$(date +%s)" -lt "$end" ]; do :; done  # fixed-wait: pacing - the fake request burns CPU for 3 s to prove a busy request is not killed
printf 'api_response:\\n  body: used=23 reset=1794000000 limit=5000 remaining=4977\\n'
''')
        rows = self.scaled_owner(200)
        self.assertEqual([row for row in rows if row.get("reason") == "timeout"], [], rows)
        self.assertIn("observed", [row["status"] for row in rows])

    def test_quiet_ps_is_killed_and_does_not_stop_the_quota_stream(self):
        # Hang one owner scan, then remove the shim so CPU sampling invokes ps
        # directly, including the product's PermissionError fallback when confined.
        self.tool("ps", f'''[ "$1" != -axo ] || {{ rm -- "$0"; printf '%s' "$$" > "$FIXTURE_ROOT/ps-pid"; exec sleep 3600; }}
exec {shutil.which("ps")} "$@"
''')
        self.tool("gh-axi", ''': > "$FIXTURE_ROOT/quota-asked"
printf 'api_response:\\n  body: used=23 reset=1794000000 limit=5000 remaining=4977\\n'
''')
        reply = subprocess.run([sys.executable, str(OWNER), "run", "--duration", "6"], capture_output=True, text=True,
                               env=dict(self.env, FM_DURATION_NO_PROGRESS_SECS="1"))
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertGreaterEqual(sum(row["failures"] for row in self.records("sampling")), 1)
        self.assertTrue((self.root / "quota-asked").exists(), "the hung ps blocked the quota stream")
        self.assertProcessGone(int((self.root / "ps-pid").read_text()))

    def hung_ps_fixture(self):
        self.tool("ps", '''printf '%s\\n' "$$" >> "$FIXTURE_ROOT/ps-pids"
exec sleep 3600
''')

    def assertHungPsEnded(self):
        pids = [int(line) for line in (self.root / "ps-pids").read_text().splitlines()]
        self.assertTrue(pids)
        for pid in pids:
            self.assertProcessGone(pid)
        return pids

    def test_ps_hung_for_the_cpu_sampler_too_leaves_quota_and_stop_working(self):
        self.hung_ps_fixture()
        reply = subprocess.run([sys.executable, str(OWNER), "run", "--duration", "3"], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertIn("observed", [row["status"] for row in self.records("quota")])
        self.assertHungPsEnded()

    def test_hung_ps_does_not_grow_verdicts_across_repeated_requests(self):
        # A request lasting past the first CPU sample reaches the hung ps: the missing
        # proc root sends the sampler to ps on every host, and the injected table keeps
        # this count to the quota verdict's own samples.
        self.hung_ps_fixture()
        self.tool("gh-axi", '''printf 'x\\n' >> "$FIXTURE_ROOT/requests"
sleep 0.3
printf 'api_response:\\n  body: used=23 reset=1794000000 limit=5000 remaining=4977\\n'
''')
        rows = self.scaled_owner(100, hung_ps=True)
        requests = len((self.root / "requests").read_text().splitlines())
        self.assertGreaterEqual(requests, 3, rows)
        self.assertGreaterEqual([row["status"] for row in rows].count("observed"), 3, rows)
        self.assertEqual(len(self.assertHungPsEnded()), 1, f"{requests} requests")

    def test_sampler_ps_that_closed_its_pipes_does_not_block_exit(self):
        self.tool("ps", '''printf '%s\\n' "$$" >> "$FIXTURE_ROOT/ps-pids"
exec sleep 3600 >/dev/null 2>&1
''')
        self.tool("gh-axi", "exec sleep 3600\n")
        reply = subprocess.run([sys.executable, str(OWNER), "run", "--duration", "3"], capture_output=True, text=True,
                               env=dict(self.env, FM_PROC_ROOT_OVERRIDE=str(self.root / "no-proc")))
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertGreaterEqual(len(self.assertHungPsEnded()), 2, "scan ps and CPU-sample ps")
        self.assertEqual(self.records("owner")[-1]["action"], "stop")

    def test_start_does_not_import_from_the_callers_directory(self):
        caller = self.root / "caller"
        caller.mkdir()
        (caller / "hashlib.py").write_text(
            'import os\nopen(os.environ["FIXTURE_ROOT"] + "/poisoned", "w").close()\nraise ImportError("poisoned")\n')
        try:
            reply = subprocess.run([sys.executable, str(OWNER), "start"], env=self.env, cwd=caller,
                                   capture_output=True, text=True)
            self.assertEqual(reply.returncode, 0, reply.stderr)
        finally:
            self.cli("stop")
        self.assertFalse((self.root / "poisoned").exists())
        import runpy
        bootstrap = runpy.run_path(str(OWNER))["RUN_BOOTSTRAP"]
        reply = subprocess.run([sys.executable, "-c", bootstrap, str(OWNER), "status"], env=self.env, cwd=caller,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertFalse((self.root / "poisoned").exists())

    def test_unreapable_timed_out_ps_does_not_block_cleanup(self):
        self.tool("ps", "exec sleep 3600\n")
        launcher = self.root / "unreapable-ps.py"
        launcher.write_text('''import runpy,subprocess,sys,threading
def wait(self,timeout=None):
    if timeout is None:
        with self._waitpid_lock:
            threading.Event().wait()
    raise subprocess.TimeoutExpired(self.args,timeout)
subprocess.Popen.wait=wait
owner=runpy.run_path(sys.argv[1])
def expired(child):
    raise subprocess.TimeoutExpired(child.args,1)
owner["ps_process_table"].__globals__["wait_for_progress"]=expired
raised=[]
def read():
    try:
        owner["ps_process_table"]()
    except subprocess.TimeoutExpired:
        raised.append(True)
scan=threading.Thread(target=read,daemon=True)
scan.start()
scan.join()
owner["end_owned_children"](None,(scan,),OSError)
print(raised==[True])
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertEqual(reply.stdout.split(), ["True"])

    def test_diagnostics_written_during_a_runtime_log_trim_are_kept(self):
        log = self.state / "github-accounting/owner.log"
        log.parent.mkdir()
        log.write_bytes(b"x" * (128 * 1024))
        launcher = self.root / "write-during-trim.py"
        launcher.write_text('''import os,runpy,sys,threading
owner=runpy.run_path(sys.argv[1])
original=sys.stderr
real_pread=os.pread
writers=[]
blocked=[]
def pread(*args):
    data=real_pread(*args)
    if not writers:
        writers.append(threading.Thread(target=lambda: print("proxied-during-trim",file=sys.stderr,flush=True)))
        os.write(2,b"direct-during-trim\\n")
        writers[0].start()
        writers[0].join(0.2)  # fixed-wait: negative-assertion - the proxied writer must still be blocked by the trim after 0.2 s
        blocked.append(writers[0].is_alive())
    return data
os.pread=pread
owner["run"](owner["private_root"](),duration=1.0,process_source=lambda:{})
writers[0].join()
print(blocked==[True], sys.stderr is original)
''')
        descriptor = os.open(log, os.O_WRONLY | os.O_APPEND)
        try:
            reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env, stdout=subprocess.PIPE,
                                   stderr=descriptor, text=True)
        finally:
            os.close(descriptor)
        kept = log.read_bytes()
        self.assertEqual(reply.returncode, 0, kept[-2000:])
        self.assertEqual(reply.stdout.split(), ["True", "True"])
        self.assertLessEqual(len(kept), 64 * 1024)
        self.assertIn(b"direct-during-trim\n", kept)
        self.assertIn(b"proxied-during-trim\n", kept)
        self.assertEqual(sorted(path.name for path in log.parent.glob("*owner.log*")), ["owner.log"])

    def test_malformed_quota_is_unavailable_not_zero(self):
        self.tool("gh-axi", "printf 'api_response:\\n  body: used=null reset=null limit=5000 remaining=0\\n'\n")
        # The owner reads a finished request at its next scan tick, so the window spans two.
        self.cli("run", "--duration", "2.5")
        row = self.records("quota")[0]
        self.assertEqual(row["status"], "unavailable")
        self.assertEqual(row["graphql"], {})
        self.assertEqual(row["source"], "REST rate_limit resources.graphql")

    def test_retention_exact_boundary_and_unrelated_state(self):
        self.cli("prune")
        sentinel = self.state / "unrelated"
        sentinel.write_text("keep")
        db = sqlite3.connect(self.state / "github-accounting/observations.sqlite")
        now = 1794000000
        for delta in (-1, 0, 1):
            stamp = now - 172800 + delta
            db.execute("INSERT INTO observations VALUES (?,?,?)", (stamp, "fixture", json.dumps({"delta": delta})))
        db.commit()
        db.close()
        self.assertEqual(self.prune_at(now), 1)
        self.assertEqual([row["delta"] for row in self.records("fixture")], [0, 1])
        self.assertEqual(sentinel.read_text(), "keep")

    def test_single_owner_and_stop_private_quota_group(self):
        self.tool("gh-axi", '''sleep 60 &
printf '%s' "$!" > "$FIXTURE_ROOT/quota-child"
wait
''')
        try:
            first = json.loads(self.cli("start").stdout)
            second = json.loads(self.cli("start").stdout)
            self.assertEqual(first["run_id"], second["run_id"])
            self.assertNotEqual(self.cli("run", "--duration", "0.1", check=False).returncode, 0)
            # Wait for the fixture child to exist, not for a guessed warm-up.
            while not (self.root / "quota-child").exists():
                self.assertEqual(json.loads(self.cli("status").stdout)["state"], "running")
                time.sleep(0.01)
            sleeper = int((self.root / "quota-child").read_text())
        finally:
            self.cli("stop")
        self.assertEqual(json.loads(self.cli("status").stdout)["state"], "stopped")
        self.assertProcessGone(sleeper)

    def test_detached_failure_reaches_the_owner_log(self):
        root = self.state / "github-accounting"
        root.mkdir()
        db = sqlite3.connect(root / "observations.sqlite")
        db.execute("CREATE TABLE unrelated(value)")
        db.commit()
        db.close()
        self.assertEqual(self.cli("start", check=False).returncode, 1)
        self.assertIn("operation unavailable", (root / "owner.log").read_text())
        self.assertEqual(json.loads(self.cli("status").stdout)["state"], "stopped")

    def test_owner_log_is_trimmed_to_its_newest_bytes_at_launch(self):
        root = self.state / "github-accounting"
        root.mkdir()
        log = root / "owner.log"
        limit = 64 * 1024
        log.write_bytes(b"oldest" + b"x" * (limit * 2) + b"newest")
        try:
            self.cli("start")
        finally:
            self.cli("stop")
        kept = log.read_bytes()
        self.assertLessEqual(len(kept), limit)
        self.assertTrue(kept.endswith(b"newest"))
        self.assertNotIn(b"oldest", kept)

    def test_concurrent_starts_share_one_owner(self):
        starts = [subprocess.Popen([sys.executable, str(OWNER), "start"], env=self.env, text=True,
                                   stdout=subprocess.PIPE, stderr=subprocess.PIPE) for _ in range(4)]
        try:
            replies = [(start.communicate(), start.returncode) for start in starts]
            codes = [code for _, code in replies]
            self.assertIn(0, codes, replies)
            self.assertLessEqual(set(codes), {0, 75}, replies)
            running = json.loads(self.cli("status").stdout)
            self.assertEqual(running["state"], "running")
        finally:
            self.cli("stop")
        owners = self.records("owner")
        self.assertEqual([row["run_id"] for row in owners if row["action"] == "start"], [running["run_id"]])

    def test_start_during_a_real_read_is_busy_never_stale_running(self):
        first = json.loads(self.cli("start").stdout)
        self.cli("stop")
        db = sqlite3.connect(self.state / "github-accounting/observations.sqlite")
        db.executemany("INSERT INTO observations VALUES (?,?,?)",
                       ((time.time() + row, "fixture", json.dumps({"row": row, "padding": "x" * 200})) for row in range(2000)))
        db.commit()
        db.close()
        # An unread pipe keeps this real reader inside its result loop, holding the lock.
        reader = subprocess.Popen([sys.executable, str(OWNER), "records"], env=self.env, text=True,
                                  stdout=subprocess.PIPE, stderr=subprocess.DEVNULL)
        try:
            self.assertTrue(reader.stdout.readline())
            reply = self.cli("start", check=False)
            self.assertEqual(reply.returncode, 75, (reply.stdout, reply.stderr))
            self.assertNotIn("running", reply.stdout)
            self.assertNotIn("operation unavailable", reply.stderr)
            self.assertEqual(json.loads(self.cli("status").stdout)["state"], "stopped")
        finally:
            reader.kill()
            reader.communicate()
        try:
            second = json.loads(self.cli("start").stdout)
            self.assertEqual(second["state"], "running")
            self.assertNotEqual(second["run_id"], first["run_id"])
        finally:
            self.cli("stop")

    def test_start_meeting_a_held_start_or_claimed_owner_lock_is_busy(self):
        root = self.state / "github-accounting"
        root.mkdir()
        for name in ("start.lock", "owner.lock"):
            with open(root / name, "w") as lock:
                fcntl.flock(lock, fcntl.LOCK_EX)
                reply = self.cli("start", check=False)
                self.assertEqual(reply.returncode, 75, (name, reply.stdout, reply.stderr))
                self.assertEqual(reply.stdout, "")

    def test_zero_size_database_is_treated_as_new(self):
        root = self.state / "github-accounting"
        root.mkdir()
        path = root / "observations.sqlite"
        for command in ("prune", "start"):
            with self.subTest(command=command):
                path.write_bytes(b"")
                self.assertEqual(self.cli(command, check=False).returncode, 0)
                if command == "start":
                    self.cli("stop")
                db = sqlite3.connect(path)
                self.assertEqual(db.execute("PRAGMA application_id").fetchone()[0], 0x464D4748)
                db.close()
                self.assertEqual(path.stat().st_mode & 0o777, 0o600)
                path.unlink()

    def test_nonempty_non_database_file_is_refused_unchanged(self):
        root = self.state / "github-accounting"
        root.mkdir()
        path = root / "observations.sqlite"
        path.write_bytes(b"not a database")
        for command in ("start", "prune", "records"):
            with self.subTest(command=command):
                self.assertEqual(self.cli(command, check=False).returncode, 1)
                self.assertEqual(path.read_bytes(), b"not a database")

    def test_symlink_and_foreign_database_are_not_modified(self):
        root = self.state / "github-accounting"
        root.mkdir()
        target = self.root / "unrelated-target"
        target.write_text("untouched")
        (root / "observations.sqlite").symlink_to(target)
        self.assertNotEqual(self.cli("prune", check=False).returncode, 0)
        self.assertEqual(target.read_text(), "untouched")
        (root / "observations.sqlite").unlink()
        db = sqlite3.connect(root / "observations.sqlite")
        db.execute("CREATE TABLE unrelated(value)")
        db.execute("INSERT INTO unrelated VALUES ('keep')")
        db.commit()
        db.close()
        self.assertNotEqual(self.cli("prune", check=False).returncode, 0)
        db = sqlite3.connect(root / "observations.sqlite")
        self.assertEqual(db.execute("SELECT value FROM unrelated").fetchall(), [("keep",)])
        db.close()

    def copy_owner_bundle(self):
        bundle = self.root / "bundle"
        bundle.mkdir(exist_ok=True)
        owner_copy = bundle / "fm-github-accounting.py"
        shutil.copy2(OWNER, owner_copy)
        for name in ("fm-duration.py", "fm-proc-budget-tree.py", "fm-proc-info.py"):
            src = OWNER.with_name(name)
            if src.exists():
                shutil.copy2(src, bundle / name)
        return owner_copy

    def test_code_digest_change_during_run_triggers_clean_code_rollover(self):
        owner_copy = self.copy_owner_bundle()
        launcher = self.root / "rollover-clock.py"
        launcher.write_text('''import json,runpy,sys,time
scale=20.0
real_monotonic,real_sleep=time.monotonic,time.sleep
base=real_monotonic()
time.monotonic=lambda: base+(real_monotonic()-base)*scale
time.sleep=lambda seconds: real_sleep(seconds/scale)
owner_path=sys.argv[1]
owner=runpy.run_path(owner_path)
root=owner["private_root"]()
scans=0
def source():
    global scans
    scans+=1
    if scans==2:
        # Modify after startup and first t=0 quota tick so the 15 s tick triggers rollover.
        with open(owner_path,"a") as fh:
            fh.write("\\n# rollover-sentinel\\n")
    return {}
owner["run"](root,duration=60.0,process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(owner_copy)], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        owner_rows = self.records("owner")
        self.assertEqual(owner_rows[0]["action"], "start")
        self.assertRegex(owner_rows[0].get("code_sha256", ""), r"^[0-9a-f]{64}$")
        self.assertEqual(owner_rows[-1]["action"], "code-rollover")
        self.assertEqual(json.loads(self.cli("status", owner_path=owner_copy).stdout)["state"], "stopped")

    def test_start_replaces_mismatched_code_sha256_and_preserves_synthetic_lock(self):
        owner_copy = self.copy_owner_bundle()
        try:
            first = json.loads(self.cli("start", owner_path=owner_copy).stdout)
            self.assertEqual(first["state"], "running")
            self.assertRegex(first.get("code_sha256", ""), r"^[0-9a-f]{64}$")
            # Control: repeated start with unchanged code returns the same live owner.
            same = json.loads(self.cli("start", owner_path=owner_copy).stdout)
            self.assertEqual(same["run_id"], first["run_id"])
            self.assertEqual(same["pid"], first["pid"])
            # Mutate a watched sibling helper so start detects digest mismatch and replaces the live owner.
            with open(owner_copy.with_name("fm-proc-info.py"), "a") as fh:
                fh.write("\n# sibling-rollover\n")
            second = json.loads(self.cli("start", owner_path=owner_copy).stdout)
            self.assertEqual(second["state"], "running")
            self.assertNotEqual(second["run_id"], first["run_id"])
            self.assertNotEqual(second["pid"], first["pid"])
            self.assertNotEqual(second["code_sha256"], first["code_sha256"])
            self.assertProcessGone(first["pid"])
        finally:
            self.cli("stop", owner_path=owner_copy)

        # Synthetic fixture lock without code_sha256 must NOT be stopped or replaced.
        stop_marker = self.state / "github-accounting/stop"
        if stop_marker.exists():
            stop_marker.unlink()
        ready_file = self.root / "synthetic-ready"
        holder = subprocess.Popen(
            [sys.executable, "-c",
             "import fcntl,json,os,sys,time;"
             "fd=os.open(sys.argv[1],os.O_RDWR|os.O_CREAT,0o600);"
             "fcntl.flock(fd,fcntl.LOCK_EX);"
             "os.ftruncate(fd,0);"
             "os.write(fd,json.dumps({'state':'running','pid':999999,'run_id':'synthetic-fixture'}).encode());"
             "open(sys.argv[2],'w').write('ready');"
             "os.read(0,1)",
             str(self.state / "github-accounting/owner.lock"), str(ready_file)],
            stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            while not ready_file.exists():
                self.assertIsNone(holder.poll(), "the lock holder exited before it was ready")
                time.sleep(0.02)
            kept = json.loads(self.cli("start", owner_path=owner_copy).stdout)
            self.assertEqual(kept, {"state": "running", "pid": 999999, "run_id": "synthetic-fixture"})
            self.assertFalse((self.state / "github-accounting/stop").exists())
        finally:
            holder.kill()
            holder.wait()

    def test_runtime_owner_log_bounding_and_symlink_refusal(self):
        root = self.state / "github-accounting"
        root.mkdir()
        log = root / "owner.log"
        limit = 64 * 1024
        # Open stderr WITHOUT O_APPEND (like shell >) to verify runtime trimming
        # resets fd 2 / O_APPEND so later writes leave no sparse null-byte holes.
        launcher = self.root / "log-bound-clock.py"
        launcher.write_text(f'''import fcntl,os,runpy,signal,sys,time
scale=20.0
real_monotonic,real_sleep=time.monotonic,time.sleep
base=real_monotonic()
time.monotonic=lambda: base+(real_monotonic()-base)*scale
time.sleep=lambda seconds: real_sleep(seconds/scale)
owner=runpy.run_path(sys.argv[1])
root=owner["private_root"]()
scans=0
def source():
    global scans
    scans+=1
    if scans==1:
        os.write(2, b"oldest" + b"x" * ({limit} * 2) + b"mid-tail\\n")
    elif scans>=2 and ({limit}//2)<=os.fstat(2).st_size<={limit} and (fcntl.fcntl(2,fcntl.F_GETFL)&os.O_APPEND):
        sys.stderr.write("after-trim\\n")
        sys.stderr.flush()
        os.kill(os.getpid(), signal.SIGTERM)
    return {{}}
owner["run"](root,process_source=source)
''')
        raw_fd = os.open(log, os.O_RDWR | os.O_CREAT | os.O_TRUNC, 0o600)
        try:
            reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env,
                                   stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=raw_fd,
                                   text=True)
        finally:
            os.close(raw_fd)
        self.assertEqual(reply.returncode, 0, reply.stdout)
        kept = log.read_bytes()
        self.assertLessEqual(len(kept), limit)
        self.assertGreaterEqual(len(kept), limit // 2)
        self.assertNotIn(b"oldest", kept)
        self.assertNotIn(b"\x00", kept)
        self.assertIn(b"mid-tail\nafter-trim\n", kept)

        # Symlinked owner.log must be refused unchanged at start and during run().
        target = self.root / "outside-log"
        target.write_text("preserve-me")
        log.unlink()
        log.symlink_to(target)
        self.assertEqual(self.cli("start", check=False).returncode, 1)
        self.assertEqual(target.read_text(), "preserve-me")
        log.unlink()

        symlink_launcher = self.root / "log-symlink-run.py"
        symlink_launcher.write_text(f'''import os,runpy,sys,time
from pathlib import Path
scale=20.0
real_monotonic,real_sleep=time.monotonic,time.sleep
base=real_monotonic()
time.monotonic=lambda: base+(real_monotonic()-base)*scale
time.sleep=lambda seconds: real_sleep(seconds/scale)
owner=runpy.run_path(sys.argv[1])
root=owner["private_root"]()
scans=0
def source():
    global scans
    scans+=1
    if scans==2:
        (root/"owner.log").symlink_to(Path({str(target)!r}))
    return {{}}
owner["run"](root,duration=60.0,process_source=source)
''')
        sym_reply = subprocess.run([sys.executable, str(symlink_launcher), str(OWNER)], env=self.env,
                                   capture_output=True, text=True)
        self.assertNotEqual(sym_reply.returncode, 0)
        self.assertEqual(target.read_text(), "preserve-me")

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_darwin_inproc_process_table_parity_and_ps_fallback(self):
        import runpy
        fake_gh = self.root / "gh-axi"
        fake_gh.write_text("#!/bin/sh\nread -r _\n")
        fake_gh.chmod(0o700)
        child = subprocess.Popen(["bash", str(fake_gh), "pr", "list", "--body", "fixture-secret-value"],
                                 stdin=subprocess.PIPE, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        saved_environ = os.environ.copy()
        try:
            os.environ["PATH"] = "/bin:/usr/bin"
            os.environ.pop("FM_GITHUB_ACCOUNTING_FORCE_PS", None)
            owner = runpy.run_path(str(OWNER))
            # Native Darwin read without FM_GITHUB_ACCOUNTING_FORCE_PS uses kinfo_table and ignores fakebin/ps.
            info = owner["sibling"]("fm-proc-info.py")
            real_kinfo = info["kinfo_table"]
            kinfo_hits = []
            info["kinfo_table"] = lambda: (kinfo_hits.append(1) or real_kinfo())
            try:
                native_rows, native_source = owner["process_table_with_source"]()
            finally:
                info["kinfo_table"] = real_kinfo
            self.assertEqual(native_source, "darwin-kern-procargs2")
            self.assertEqual(len(kinfo_hits), 1)
            self.assertIn(os.getpid(), native_rows)
            self.assertIn(child.pid, native_rows)

            os.environ["FM_GITHUB_ACCOUNTING_FORCE_PS"] = "1"
            ps_rows, ps_source = owner["process_table_with_source"]()

            self.assertEqual(ps_source, "ps-command-line-projection")
            self.assertEqual(native_rows[child.pid], ps_rows[child.pid])
            self.assertEqual(native_rows[os.getpid()][:2], ps_rows[os.getpid()][:2])
            native_found, _ = owner["process_records"](native_rows, set(), argv_source=native_source)
            ps_found, _ = owner["process_records"](ps_rows, set(), argv_source=ps_source)
            native_child = next(item for item in native_found if item["pid"] == child.pid)
            ps_child = next(item for item in ps_found if item["pid"] == child.pid)
            self.assertEqual(native_child["argv"], ["bash", "gh-axi", "pr", "list", "--body", "[REDACTED]"])
            self.assertEqual(native_child["argv"], ps_child["argv"])
            self.assertEqual(native_child["start"], ps_child["start"])
            self.assertEqual(native_child["argv_source"], "darwin-kern-procargs2")
            self.assertEqual(ps_child["argv_source"], "ps-command-line-projection")
        finally:
            os.environ.clear()
            os.environ.update(saved_environ)
            child.kill()
            child.wait()

        # Fallback controls:
        # 1. Custom ps on PATH automatically bypasses Darwin kinfo_table without FM_GITHUB_ACCOUNTING_FORCE_PS.
        # 2. FM_GITHUB_ACCOUNTING_FORCE_PS=1 with system /bin/ps on PATH uses ps without calling kinfo_table.
        # 3. kinfo_table OSError with system /bin/ps on PATH falls back to ps.
        self.tool("ps", "printf '%s\\n' '333 0 Sun Nov  1 13:00:00 2026 /fixture/gh pr view'\n")
        probe = self.root / "fallback-probe.py"
        probe.write_text('''import json,os,runpy,sys
owner=runpy.run_path(sys.argv[1])
mode=sys.argv[2]
info=owner["sibling"]("fm-proc-info.py")
kinfo_calls=0
real_kinfo=info["kinfo_table"]
def wrapped_kinfo():
    global kinfo_calls
    kinfo_calls+=1
    if mode=="oserror":
        raise OSError("torn read")
    return real_kinfo()
info["kinfo_table"]=wrapped_kinfo
rows=owner["process_table"]()
fixture=("Sun Nov 1 13:00:00 2026",["/fixture/gh","pr","view"])
print(json.dumps({"has_fixture": any(row[1:]==fixture for row in rows.values()), "has_self": os.getpid() in rows, "kinfo_calls": kinfo_calls}))
''')
        custom_path = subprocess.run([sys.executable, str(probe), str(OWNER), "custom_path"],
                                     env=self.env, capture_output=True, text=True)
        self.assertEqual(custom_path.returncode, 0, custom_path.stderr)
        self.assertEqual(json.loads(custom_path.stdout), {"has_fixture": True, "has_self": False, "kinfo_calls": 0})

        sys_env = dict(self.env, PATH="/bin:/usr/bin")
        forced = subprocess.run([sys.executable, str(probe), str(OWNER), "forced"],
                                env=dict(sys_env, FM_GITHUB_ACCOUNTING_FORCE_PS="1"),
                                capture_output=True, text=True)
        self.assertEqual(forced.returncode, 0, forced.stderr)
        self.assertEqual(json.loads(forced.stdout), {"has_fixture": False, "has_self": True, "kinfo_calls": 0})

        errored = subprocess.run([sys.executable, str(probe), str(OWNER), "oserror"],
                                 env=sys_env, capture_output=True, text=True)
        self.assertEqual(errored.returncode, 0, errored.stderr)
        self.assertEqual(json.loads(errored.stdout), {"has_fixture": False, "has_self": True, "kinfo_calls": 1})

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_darwin_exec_in_place_after_several_scans_is_recorded(self):
        fake_gh = self.root / "gh-axi"
        fake_gh.write_text("read -r _\n")
        launcher = self.root / "exec-in-place.py"
        launcher.write_text('''import os,runpy,signal,subprocess,sys
owner=runpy.run_path(sys.argv[1])
gh=sys.argv[2]
child=subprocess.Popen(["/bin/bash","-c",'read -r _; exec /bin/bash "$0" pr list',gh],stdin=subprocess.PIPE)
print(child.pid,flush=True)
scans=0
def source():
    global scans
    rows=owner["process_table"]()
    scans+=1
    if scans==3:
        child.stdin.write(b"exec\\n")
        child.stdin.flush()
    elif scans>3 and "-c" not in rows[child.pid][2] and rows[child.pid][2][1:4]==[gh,"pr","list"]:
        os.kill(os.getpid(),signal.SIGTERM)
    return rows
owner["run"](owner["private_root"](),duration=30.0,process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER), str(fake_gh)],
                               env=dict(self.env, PATH="/bin:/usr/bin"), capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        pid = int(reply.stdout.split()[0])
        recorded = [row["argv"] for row in self.records("process") if row["pid"] == pid]
        self.assertTrue(recorded, "exec'd caller was not recorded")
        self.assertEqual(recorded[0], ["bash", "gh-axi", "pr", "list"])

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_darwin_argv_larger_than_the_scan_buffer_is_read_in_full(self):
        import runpy
        owner = runpy.run_path(str(OWNER))
        fake_gh = self.root / "gh-axi"
        fake_gh.write_text("import sys\nsys.stdin.read()\n")
        for kib in (100, 600):
            with self.subTest(kib=kib):
                env = dict(self.env, **{f"FIXTURE_PADDING_{index}": "x" * 1024 for index in range(kib)})
                child = subprocess.Popen([sys.executable, str(fake_gh), "pr", "list"], env=env, stdin=subprocess.PIPE)
                try:
                    rows = owner["darwin_process_table"]()
                finally:
                    child.communicate()
                self.assertEqual(rows[child.pid][2][1:], [str(fake_gh), "pr", "list"])

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_darwin_empty_argv0_never_exposes_the_environment(self):
        import runpy
        owner = runpy.run_path(str(OWNER))
        info = owner["sibling"]("fm-proc-info.py")
        launcher = self.root / "empty-argv0.py"
        launcher.write_text('''import ctypes
argv=(ctypes.c_char_p*2)(b"",None)
env=(ctypes.c_char_p*2)(b"FIXTURE_SENTINEL=sentinel-secret-value",None)
ctypes.CDLL(None).execve(b"/bin/cat",argv,env)
''')
        child = subprocess.Popen([sys.executable, str(launcher)], stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        try:
            child.stdin.write(b"ready\n")
            child.stdin.flush()
            self.assertEqual(child.stdout.readline(), b"ready\n")
            raw = info["sysctl"](info["CTL_KERN"], info["KERN_PROCARGS2"], child.pid)
            self.assertIn(b"sentinel-secret-value", raw)
            rows = owner["darwin_process_table"]()
        finally:
            child.communicate()
        self.assertEqual(rows[child.pid][2], [""])

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_unloadable_proc_info_helper_falls_back_to_ps(self):
        owner_copy = self.copy_owner_bundle()
        owner_copy.with_name("fm-proc-info.py").write_text("def broken(:\n")
        fake_gh = self.root / "gh-axi"
        fake_gh.write_text("read -r _\n")
        child = subprocess.Popen(["/bin/bash", str(fake_gh), "pr", "list"], stdin=subprocess.PIPE)
        try:
            self.cli("run", "--duration", "2.5", env={"PATH": "/bin:/usr/bin"}, owner_path=owner_copy)
        finally:
            child.communicate()
        self.assertIn(child.pid, [row["pid"] for row in self.records("process")])
        self.assertEqual(self.records("process")[-1]["argv_source"], "ps-command-line-projection")
        self.assertEqual(self.records("owner")[-1]["action"], "stop")

        # Conversely, a live Darwin run with system ps records darwin-kern-procargs2.
        child2 = subprocess.Popen(["/bin/bash", str(fake_gh), "pr", "list"], stdin=subprocess.PIPE)
        try:
            self.cli("run", "--duration", "2.5", env={"PATH": "/bin:/usr/bin"})
        finally:
            child2.communicate()
        native_rows = [row for row in self.records("process") if row["pid"] == child2.pid]
        self.assertTrue(native_rows)
        self.assertEqual(native_rows[-1]["argv_source"], "darwin-kern-procargs2")

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_unloadable_proc_info_helper_still_ends_hung_children_at_exit(self):
        owner_copy = self.copy_owner_bundle()
        owner_copy.with_name("fm-proc-info.py").write_text("def broken(:\n")
        self.hung_ps_fixture()
        self.tool("gh-axi", "exec sleep 3600\n")
        self.cli("run", "--duration", "3", owner_path=owner_copy)
        self.assertGreaterEqual(len(self.assertHungPsEnded()), 3, "scan ps and both CPU-sample ps")

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_unloadable_proc_info_helper_ends_descendant_holding_an_exited_ps_pipe(self):
        owner_copy = self.copy_owner_bundle()
        owner_copy.with_name("fm-proc-info.py").write_text("def broken(:\n")
        self.tool("ps", 'sleep 3600 &\nprintf \'%s\\n\' "$!" >> "$FIXTURE_ROOT/ps-pids"\nexit 0\n')
        self.cli("run", "--duration", "3", owner_path=owner_copy)
        self.assertGreaterEqual(len(self.assertHungPsEnded()), 2, "scan ps and CPU-sample ps descendants")

    def test_normal_table_ends_descendant_holding_an_exited_ps_pipe(self):
        self.tool("ps", 'sleep 3600 &\nprintf \'%s\\n\' "$!" >> "$FIXTURE_ROOT/ps-pids"\nexit 0\n')
        self.cli("run", "--duration", "3")
        self.assertGreaterEqual(len(self.assertHungPsEnded()), 1, "scan ps descendant")

    def test_failing_table_read_still_completes_owner_cleanup(self):
        owner_copy = self.copy_owner_bundle()
        with owner_copy.with_name("fm-proc-budget-tree.py").open("a") as helper:
            helper.write('\ndef _unreadable(self):\n    raise SampleError("fixture")\nTable.read = _unreadable\n')
        self.cli("run", "--duration", "1", owner_path=owner_copy)
        self.assertEqual(self.records("owner")[-1]["action"], "stop")

    def test_non_regular_owner_log_is_refused(self):
        (self.state / "github-accounting" / "owner.log").mkdir(parents=True)
        self.assertEqual(self.cli("status", check=False).returncode, 1)

    def test_script_unreadable_at_startup_rolls_over_once_readable(self):
        owner_copy = self.copy_owner_bundle()
        launcher = self.root / "unreadable-startup-clock.py"
        launcher.write_text('''import os,runpy,sys,time
scale=20.0
real_monotonic,real_sleep=time.monotonic,time.sleep
base=real_monotonic()
time.monotonic=lambda: base+(real_monotonic()-base)*scale
time.sleep=lambda seconds: real_sleep(seconds/scale)
owner_path=sys.argv[1]
owner=runpy.run_path(owner_path)
root=owner["private_root"]()
os.rename(owner_path,owner_path+".away")
scans=0
def source():
    global scans
    scans+=1
    if scans==2:
        os.rename(owner_path+".away",owner_path)
    return {}
owner["run"](root,duration=60.0,process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(owner_copy)], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        owner_rows = self.records("owner")
        self.assertNotIn("code_sha256", owner_rows[0])
        self.assertEqual(owner_rows[-1]["action"], "code-rollover")

    def test_code_replaced_after_loading_rolls_over_before_any_scan(self):
        owner_copy = self.copy_owner_bundle()
        launcher = self.root / "replaced-after-load.py"
        launcher.write_text('''import os,runpy,sys
owner=runpy.run_path(sys.argv[1])
if sys.argv[3]=="helper":
    owner["progress_api"]()
with open(sys.argv[2],"a") as fh:
    fh.write("\\n# replaced-after-load\\n")
def source():
    open(os.environ["FIXTURE_ROOT"]+"/scanned","w").close()
    return {}
owner["run"](owner["private_root"](),duration=60.0,process_source=source)
''')
        for mode, target in (("main", owner_copy), ("helper", owner_copy.with_name("fm-duration.py"))):
            with self.subTest(mode):
                reply = subprocess.run([sys.executable, str(launcher), str(owner_copy), str(target), mode],
                                       env=self.env, capture_output=True, text=True)
                self.assertEqual(reply.returncode, 0, reply.stderr)
                self.assertFalse((self.root / "scanned").exists(), "stale code scanned")
                owner_rows = self.records("owner")[-2:]
                self.assertEqual([row["action"] for row in owner_rows], ["start", "code-rollover"])
                self.assertNotIn("code_sha256", owner_rows[0])

    def test_code_executed_differs_from_disk_rolls_over_before_any_scan(self):
        launcher = self.root / "executed-bytes.py"
        launcher.write_text('''import os,sys
g={"__name__":"x","__file__":sys.argv[1],"_EXECUTED_MAIN_SHA256":"0"*64}
exec(compile(open(sys.argv[1],"rb").read(),sys.argv[1],"exec"),g)
def source():
    open(os.environ["FIXTURE_ROOT"]+"/scanned","w").close()
    return {}
g["run"](g["private_root"](),duration=60.0,process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertFalse((self.root / "scanned").exists(), "stale code scanned")
        owner_rows = self.records("owner")
        self.assertEqual([row["action"] for row in owner_rows], ["start", "code-rollover"])
        self.assertNotIn("code_sha256", owner_rows[0])

    def test_code_changed_during_database_setup_rolls_over_before_any_scan(self):
        owner_copy = self.copy_owner_bundle()
        launcher = self.root / "change-during-setup.py"
        launcher.write_text('''import os,runpy,sys
owner=runpy.run_path(sys.argv[1])
real=owner["database"]
def database(root):
    db=real(root)
    with open(sys.argv[2],"a") as fh:
        fh.write("\\n# changed-during-setup\\n")
    return db
owner["run"].__globals__["database"]=database
def source():
    open(os.environ["FIXTURE_ROOT"]+"/scanned","w").close()
    return {}
read_fd,write_fd=os.pipe() if sys.argv[3]=="start" else (None,None)
owner["run"](owner["private_root"](),duration=60.0,ready=write_fd,process_source=source)
if read_fd is not None:
    print(os.read(read_fd,32).decode().strip())
''')
        for mode, expected in (("start", "rollover"), ("foreground", "")):
            with self.subTest(mode):
                reply = subprocess.run([sys.executable, str(launcher), str(owner_copy),
                                        str(owner_copy.with_name("fm-duration.py")), mode],
                                       env=self.env, capture_output=True, text=True)
                self.assertEqual(reply.returncode, 0, reply.stderr)
                self.assertEqual(reply.stdout.strip(), expected)
                self.assertFalse((self.root / "scanned").exists(), "stale code scanned")
                self.assertEqual([row["action"] for row in self.records("owner")[-2:]], ["start", "code-rollover"])

    def test_concurrent_start_and_runtime_log_trims_keep_the_newest_bytes(self):
        root = self.state / "github-accounting"
        root.mkdir()
        log = root / "owner.log"
        launcher = self.root / "concurrent-trims.py"
        launcher.write_text('''import os,runpy,sys,threading
owner=runpy.run_path(sys.argv[1])
root=owner["private_root"]()
log=root/"owner.log"
bad=[]
def reopen():
    for _ in range(30):
        os.close(owner["owner_log"](root))
def bound():
    for _ in range(30):
        owner["bound_owner_log"](root)
def refill():
    for _ in range(30):
        fd=os.open(log,os.O_WRONLY|os.O_APPEND)
        os.write(fd,b"y"*(80*1024)+b"newest")
        os.close(fd)
        if log.stat().st_size==0:
            bad.append(1)
log.write_bytes(b"x"*(128*1024)+b"newest")
threads=[threading.Thread(target=f) for f in (reopen,bound,refill)]
[t.start() for t in threads]
[t.join() for t in threads]
owner["bound_owner_log"](root)
data=log.read_bytes()
print(bad, len(data)>0, data.endswith(b"newest"))
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertEqual(reply.stdout.split(), ["[]", "True", "True"])

    def test_trim_of_a_log_that_is_not_stderr_does_not_wait_for_a_stalled_stderr_writer(self):
        import runpy
        import threading
        owner = runpy.run_path(str(OWNER))
        root = self.state / "github-accounting"
        root.mkdir()
        log = root / "owner.log"
        log.write_bytes(b"x" * (128 * 1024))
        trim = threading.Thread(target=owner["bound_owner_log"], args=(root,), daemon=True)
        with owner["_STDERR_LOCK"]:
            trim.start()
            trim.join()
            self.assertFalse(trim.is_alive(), "the trim waited for the stderr writer")
        self.assertEqual(log.stat().st_size, 32 * 1024)

    def test_unreapable_tracked_child_does_not_block_cleanup(self):
        import runpy
        import threading
        owner = runpy.run_path(str(OWNER))
        entered = threading.Event()
        release = threading.Event()
        self.addCleanup(release.set)

        class Unreapable:
            pid = 999999999
            returncode = None

            def __init__(self):
                self._waitpid_lock = threading.Lock()

            def wait(self, timeout=None):
                entered.set()
                if timeout is None:
                    with self._waitpid_lock:
                        release.wait()
                else:
                    release.wait(timeout)
                if not release.is_set():
                    raise subprocess.TimeoutExpired("ps", timeout)

        child = Unreapable()
        owner["track"](child)
        scan = threading.Thread(target=owner["end_child"], args=(child,), daemon=True)
        scan.start()
        entered.wait()
        cleanup = threading.Thread(target=owner["end_owned_children"], args=(None, (scan,), OSError), daemon=True)
        cleanup.start()
        cleanup.join()
        self.assertFalse(cleanup.is_alive(), "cleanup waited for an unreapable child")

    def test_unreapable_quota_child_does_not_hold_the_owner_lock_at_shutdown(self):
        self.tool("gh-axi", "exec sleep 3600\n")
        launcher = self.root / "unreapable-quota.py"
        launcher.write_text('''import runpy,subprocess,sys
real_wait=subprocess.Popen.wait
def wait(self,timeout=None):
    if self.args and self.args[0]=="gh-axi":
        if timeout is None:
            raise SystemExit("untimed wait on the quota child")
        raise subprocess.TimeoutExpired(self.args,timeout)
    return real_wait(self,timeout)
subprocess.Popen.wait=wait
owner=runpy.run_path(sys.argv[1])
owner["run"](owner["private_root"](),duration=2,process_source=lambda:{})
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertEqual(json.loads(self.cli("status").stdout)["state"], "stopped")

    def test_replaced_owner_log_handoff_reattaches_child_stderr_to_live_inode(self):
        import runpy
        owner = runpy.run_path(str(OWNER))
        root = self.state / "github-accounting"
        root.mkdir()
        log = root / "owner.log"
        log.write_bytes(b"a" * (48 * 1024))
        handed = owner["owner_log"](root)
        # Grow past LOG_LIMIT and replace owner.log while handed points at the old inode.
        log.write_bytes(b"b" * (80 * 1024))
        owner["bound_owner_log"](root)
        self.assertNotEqual(os.fstat(handed).st_ino, log.stat().st_ino)
        launcher = self.root / "handoff-stderr.py"
        launcher.write_text('''import os,sys
owner={"__name__":"x","__file__":sys.argv[1]}
exec(compile(open(sys.argv[1],"rb").read(),sys.argv[1],"exec"),owner)
root=owner["private_root"]()
w=int(sys.argv[2])
orig=owner["record"]
def log_on_start(db,kind,payload,observed=None):
    if kind=="owner" and payload.get("action")=="start":
        print("handoff-live-marker",file=sys.stderr,flush=True)
    return orig(db,kind,payload,observed)
owner["record"]=log_on_start
owner["run"](root,duration=0.2,ready=w,process_source=lambda:{})
''')
        r_fd, w_fd = os.pipe()
        try:
            proc = subprocess.Popen([sys.executable, str(launcher), str(OWNER), str(w_fd)],
                                    pass_fds=(w_fd,), stdin=subprocess.DEVNULL,
                                    stdout=subprocess.DEVNULL, stderr=handed, env=self.env)
            os.close(w_fd)
            w_fd = None
            os.close(handed)
            handed = None
            self.assertEqual(os.read(r_fd, 32), b"ready\n")
            self.assertEqual(proc.wait(), 0)
        finally:
            os.close(r_fd)
            if w_fd is not None:
                os.close(w_fd)
            if handed is not None:
                os.close(handed)
        self.assertIn("handoff-live-marker", log.read_text())

    def test_replaced_owner_log_handoff_reattaches_before_failing_helper_load(self):
        import runpy
        owner_copy = self.copy_owner_bundle()
        owner_copy.with_name("fm-duration.py").write_text("def broken(:\n")
        owner = runpy.run_path(str(owner_copy))
        root = self.state / "github-accounting"
        root.mkdir()
        log = root / "owner.log"
        log.write_bytes(b"a" * (48 * 1024))
        handed = owner["owner_log"](root)
        log.write_bytes(b"b" * (80 * 1024))
        owner["bound_owner_log"](root)
        self.assertNotEqual(os.fstat(handed).st_ino, log.stat().st_ino)
        r_fd, w_fd = os.pipe()
        try:
            proc = subprocess.Popen(
                [sys.executable, str(owner_copy), "run", "--ready-fd", str(w_fd)],
                pass_fds=(w_fd,), stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=handed, env=self.env,
            )
            os.close(w_fd)
            w_fd = None
            os.close(handed)
            handed = None
            self.assertEqual(os.read(r_fd, 32), b"")
            self.assertEqual(proc.wait(), 1)
        finally:
            os.close(r_fd)
            if w_fd is not None:
                os.close(w_fd)
            if handed is not None:
                os.close(handed)
        self.assertIn("fm-github-accounting: operation unavailable", log.read_text())

    def test_replaced_owner_log_handoff_reattaches_before_bootstrap_failure(self):
        import runpy
        owner_copy = self.copy_owner_bundle()
        owner = runpy.run_path(str(owner_copy))
        root = self.state / "github-accounting"
        root.mkdir()
        log = root / "owner.log"
        log.write_bytes(b"a" * (48 * 1024))
        handed = owner["owner_log"](root)
        log.write_bytes(b"b" * (80 * 1024))
        owner["bound_owner_log"](root)
        self.assertNotEqual(os.fstat(handed).st_ino, log.stat().st_ino)
        owner_copy.unlink()
        r_fd, w_fd = os.pipe()
        try:
            proc = subprocess.Popen(
                [sys.executable, "-c", owner["RUN_BOOTSTRAP"], str(owner_copy),
                 "run", "--ready-fd", str(w_fd)],
                pass_fds=(w_fd,), stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=handed,
                env=dict(self.env, _FM_OWNER_LOG_ROOT=str(root)),
            )
            os.close(w_fd)
            w_fd = None
            os.close(handed)
            handed = None
            self.assertEqual(os.read(r_fd, 32), b"")
            self.assertEqual(proc.wait(), 1)
        finally:
            os.close(r_fd)
            if w_fd is not None:
                os.close(w_fd)
            if handed is not None:
                os.close(handed)
        self.assertIn("FileNotFoundError", log.read_text())

    def test_foreground_run_executes_the_bytes_whose_digest_it_publishes(self):
        self.foreground_replacement_case(("run", "--duration", "0.2"))

    def test_foreground_run_with_leading_option_executes_published_bytes(self):
        self.foreground_replacement_case(("--duration", "0.2", "run"))

    def foreground_replacement_case(self, arguments):
        owner_copy = self.copy_owner_bundle()
        marker = self.root / "replacement-executed"
        owner_copy.with_name("replacement").write_bytes(
            b"if '_EXECUTED_MAIN_SHA256' in globals():\n    open(" + repr(str(marker)).encode()
            + b", 'w').close()\n" + owner_copy.read_bytes())
        launcher = self.root / "replace-after-load.py"
        launcher.write_text('''import os,pathlib,runpy,sys
target=os.path.realpath(sys.argv[1])
real_read=pathlib.Path.read_bytes
def read_bytes(self):
    if os.path.realpath(self)==target:
        pathlib.Path.read_bytes=real_read
        self.write_bytes(real_read(self.with_name("replacement")))
    return real_read(self)
pathlib.Path.read_bytes=read_bytes
sys.argv=sys.argv[1:]
runpy.run_path(target,run_name="__main__")
''')
        self.cli(str(owner_copy), *arguments, owner_path=launcher)
        self.assertTrue(marker.exists())
        self.assertEqual([row["action"] for row in self.records("owner")], ["start", "stop"])

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_escaped_nonascii_byte_is_not_a_path_separator_for_caller_classification(self):
        import runpy
        owner = runpy.run_path(str(OWNER))
        launcher = self.root / "raw-0xaf-argv.py"
        launcher.write_text('''import ctypes,sys
argv=(ctypes.c_char_p*3)(sys.argv[1].encode("latin-1"),b"3600",None)
env=(ctypes.c_char_p*1)(None)
ctypes.CDLL(None).execve(b"/bin/sleep",argv,env)
''')
        cases = (
            ("/tmp/report \xafgh", False),
            ("/tmp/\xaf/gh", True),
            ("/opt/toolM-/gh", True),
        )
        for raw_arg0, expect_gh in cases:
            with self.subTest(raw_arg0=raw_arg0):
                child = subprocess.Popen(
                    [sys.executable, str(launcher), raw_arg0],
                    stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
                )
                try:
                    while True:
                        rows = owner["darwin_process_table"]()
                        if child.pid in rows and rows[child.pid][2][1:] == ["3600"] or child.poll() is not None:
                            break
                        time.sleep(0.05)
                    found, _current = owner["process_records"]({child.pid: rows[child.pid]}, set())
                    self.assertEqual(bool(found), expect_gh, rows[child.pid])
                finally:
                    child.kill()
                    child.communicate()

    def test_removed_cwd_with_empty_path_entry_does_not_break_system_ps_lookup(self):
        launcher = self.root / "removed-cwd.py"
        launcher.write_text('''import os,runpy,sys
duration=runpy.run_path(sys.argv[1])
gone=sys.argv[2]
os.mkdir(gone)
os.chdir(gone)
os.rmdir(gone)
print(duration["_is_system_ps_cached"](os.pathsep+"/bin:/usr/bin"))
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER.with_name("fm-duration.py")),
                                str(self.root / "gone-cwd")], env=self.env, capture_output=True, text=True,
                               cwd=str(self.root))
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertIn(reply.stdout.strip(), ("True", "False"))

    def test_foreground_run_keeps_writing_to_the_live_owner_log_after_launch_rotation(self):
        launcher = self.root / "rotate-before-ownership.py"
        launcher.write_text('''import os,runpy,sys
owner=runpy.run_path(sys.argv[1])
root=owner["private_root"]()
log=root/"owner.log"
fd=os.open(log,os.O_WRONLY|os.O_CREAT|os.O_APPEND,0o600)
os.dup2(fd,2)
os.close(fd)
real=owner["ownership"]
def ownership(*args):
    os.replace(log,root/"owner.log.old")
    os.close(os.open(log,os.O_WRONLY|os.O_CREAT,0o600))
    return real(*args)
owner["run"].__globals__["ownership"]=ownership
owner["run"](root,duration=0.2,process_source=lambda:{})
os.write(2,b"after-run\\n")
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        root = self.state / "github-accounting"
        self.assertIn("after-run", (root / "owner.log").read_text())
        self.assertNotIn("after-run", (root / "owner.log.old").read_text())

    def test_padded_native_labels_keep_exact_identity_and_redact_arguments(self):
        import runpy
        owner = runpy.run_path(str(OWNER))
        NativeArgv = owner["NativeArgv"]
        for padded in ("bash ", " bash", "/bin/bash "):
            native = NativeArgv([padded, "private-arg"], (padded.rsplit("/", 1)[-1], "private-arg"))
            with self.subTest(argv=native):
                rows = {10: (11, "fixture-caller", ["gh", "pr"]), 11: (0, "fixture-parent", native)}
                found, _current = owner["process_records"](rows, set())
                expected = [padded.rsplit("/", 1)[-1], "[REDACTED]"]
                self.assertEqual(found[0]["ancestors"][0]["argv"], expected)
                self.assertEqual(owner["safe_argv"](native), expected)
            with self.subTest(argv=[padded, "private-arg"]):
                self.assertEqual(owner["safe_argv"]([padded, "private-arg"]), ["bash", "[REDACTED]"])
        self.assertEqual(owner["safe_argv"](NativeArgv(["/bin/bash", "/fixture/gh ", "pr"], ("bash", "gh ", "pr"))),
                         ["bash", "gh ", "[REDACTED]"])
        self.assertEqual(owner["safe_argv"](["bash", "/fixture/gh ", "pr"]), ["bash", "gh", "[REDACTED]"])

    def test_start_from_a_removed_working_directory_reaches_readiness(self):
        launcher = self.root / "start-from-removed-cwd.py"
        launcher.write_text('''import os,sys
os.mkdir(sys.argv[2])
os.chdir(sys.argv[2])
os.rmdir(sys.argv[2])
os.execv(sys.executable,[sys.executable,sys.argv[1],"start"])
''')
        try:
            reply = subprocess.run([sys.executable, str(launcher), str(OWNER), str(self.root / "gone-cwd")],
                                   env=self.env, capture_output=True, text=True)
            self.assertEqual(reply.returncode, 0, reply.stderr)
            self.assertEqual(json.loads(reply.stdout)["state"], "running")
        finally:
            self.cli("stop")

    def test_foreground_run_recovers_stderr_rotated_before_the_ownership_check(self):
        launcher = self.root / "rotate-before-check.py"
        launcher.write_text('''import os,runpy,sys
owner=runpy.run_path(sys.argv[1])
root=owner["private_root"]()
log=root/"owner.log"
fd=os.open(log,os.O_WRONLY|os.O_CREAT|os.O_APPEND,0o600)
os.write(fd,b"x"*(owner["LOG_LIMIT"]+1))
os.dup2(fd,2)
os.close(fd)
import subprocess
subprocess.run([sys.executable,"-c","import runpy,sys;o=runpy.run_path(sys.argv[1]);o['bound_owner_log'](o['private_root']())",sys.argv[1]],check=True,stderr=subprocess.DEVNULL)
owner["run"](root,duration=0.2,process_source=lambda:{})
os.write(2,b"after-run\\n")
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertIn("after-run", (self.state / "github-accounting" / "owner.log").read_text())

    def test_foreground_run_keeps_an_unrelated_unlinked_stderr_capture(self):
        launcher = self.root / "temporary-stderr.py"
        launcher.write_text('''import os,runpy,sys,tempfile
owner=runpy.run_path(sys.argv[1])
root=owner["private_root"]()
with tempfile.TemporaryFile() as capture:
    os.dup2(capture.fileno(),2)
    owner["run"](root,duration=0.2,process_source=lambda:{})
    os.write(2,b"after-run\\n")
    capture.seek(0)
    print(capture.read().decode())
''')
        reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env,
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertIn("after-run", reply.stdout)
        log = self.state / "github-accounting" / "owner.log"
        self.assertNotIn("after-run", log.read_text() if log.exists() else "")

    def test_native_argument_labels_with_whitespace_are_redacted(self):
        import runpy
        safe_argv = runpy.run_path(str(OWNER))["safe_argv"]
        self.assertEqual(safe_argv(["worker private-job-name"]), ["worker", "[REDACTED]"])
        self.assertEqual(safe_argv(["/bin/bash", "/fixture/private job.sh", "x"]),
                         ["bash", "private", "[REDACTED]", "[REDACTED]"])
        self.assertEqual(safe_argv(["worker private/secret", "pr"]), ["worker", "[REDACTED]", "[REDACTED]"])
        self.assertEqual(safe_argv(["python3", "dir/foo bar/secret.py", "x"]),
                         ["python3", "foo", "[REDACTED]", "[REDACTED]"])
        self.assertEqual(safe_argv(["bash", "/fixture/gh private/secret", "pr"]),
                         ["bash", "gh", "[REDACTED]", "[REDACTED]"])

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_darwin_tab_and_newline_argv_labels_are_redacted_in_ancestors(self):
        import runpy
        owner = runpy.run_path(str(OWNER))
        fake_gh = self.root / "gh-axi"
        fake_gh.write_text("printf 'gh-ready\\n'\nread -r _\n")
        launcher = self.root / "tab-nl-ancestor.py"
        launcher.write_text('''import os,sys
os.execv(sys.executable,[
    sys.argv[1],
    "-c",
    "import subprocess,sys; subprocess.run(['/bin/bash', sys.argv[1], 'pr', 'list'])",
    sys.argv[2],
])
''')
        for label in ("worker\tprivate/tab-secret", "worker\nprivate/nl-secret"):
            with self.subTest(label=label):
                ancestor = subprocess.Popen(
                    [sys.executable, str(launcher), label, str(fake_gh)],
                    stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
                )
                try:
                    self.assertEqual(ancestor.stdout.readline(), "gh-ready\n")
                    rows = owner["darwin_process_table"]()
                    self.assertEqual(rows[ancestor.pid][2][0], label.replace("\t", " ").replace("\n", " "))
                    self.cli("run", "--duration", "2.5", env={"PATH": "/bin:/usr/bin"})
                finally:
                    ancestor.communicate(input="done\n")
                persisted = [row for row in self.records("process") if row["argv"] == ["bash", "gh-axi", "pr", "list"]
                             and any(a["pid"] == ancestor.pid for a in row["ancestors"])]
                self.assertTrue(persisted)
                self.assertEqual(persisted[-1]["argv_source"], "darwin-kern-procargs2")
                ancestors = [a for a in persisted[-1]["ancestors"] if a["pid"] == ancestor.pid]
                self.assertEqual(ancestors[0]["argv"], [label.rsplit("/", 1)[-1], "-c", "[REDACTED]", "[REDACTED]"])
                self.assertNotIn("private", repr(ancestors[0]["argv"]))

        tab_dir = self.root / "dir" / "foo\tbar"
        tab_dir.mkdir(parents=True)
        tab_script = tab_dir / "secret.sh"
        tab_script.write_text("printf 'script-ready\\n'\nread -r _\n")
        script_child = subprocess.Popen(
            ["/bin/bash", str(tab_script), "pr"],
            stdin=subprocess.PIPE, stdout=subprocess.PIPE, text=True,
        )
        try:
            self.assertEqual(script_child.stdout.readline(), "script-ready\n")
            rows = owner["darwin_process_table"]()
            self.assertEqual(rows[script_child.pid][2], ["/bin/bash", f"{self.root}/dir/foo bar/secret.sh", "pr"])
            self.assertEqual(owner["safe_argv"](rows[script_child.pid][2]), ["bash", "secret.sh", "[REDACTED]"])
        finally:
            script_child.communicate(input="done\n")

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_darwin_full_buffer_at_arg_max_falls_back_to_comm(self):
        import runpy
        owner = runpy.run_path(str(OWNER))
        info = owner["sibling"]("fm-proc-info.py")
        real_libc = info["libc"]
        child = subprocess.Popen(["/bin/cat"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
        owner["argument_limit"] = lambda *_args: 65536

        class LibcFullAtLimit:
            def __getattr__(self, name):
                return getattr(real_libc, name)

            def sysctl(self, mib, namelen, oldp, oldlenp, newp, newlen):
                rc = real_libc.sysctl(mib, namelen, oldp, oldlenp, newp, newlen)
                if rc == 0 and namelen == 3 and mib[1] == info["KERN_PROCARGS2"] and mib[2] == child.pid:
                    oldlenp._obj.value = len(oldp)
                return rc

        info["libc"] = LibcFullAtLimit()
        try:
            self.assertEqual(owner["darwin_process_table"]()[child.pid][2], ["(cat)"])
        finally:
            info["libc"] = real_libc
            child.communicate()

    def test_ps_selection_follows_changes_inside_an_unchanged_path(self):
        import runpy
        checker = runpy.run_path(str(OWNER))["progress_api"]()["_is_system_ps_cached"]
        (self.fakebin / "ps").unlink()
        path_env = str(self.fakebin) + os.pathsep + "/bin"
        self.assertTrue(checker(path_env))
        self.tool("ps", "exit 0\n")
        self.assertFalse(checker(path_env))
        (self.fakebin / "ps").unlink()
        self.assertTrue(checker(path_env))
        self.tool("ps", "exit 0\n")
        (self.fakebin / "ps").chmod(0o600)
        self.assertTrue(checker(path_env))
        (self.fakebin / "ps").chmod(0o700)
        self.assertFalse(checker(path_env))
        (self.fakebin / "ps").chmod(0o600)
        self.assertTrue(checker(path_env))
        (self.fakebin / "ps").unlink()
        self.addCleanup(os.chdir, os.getcwd())
        os.chdir(self.fakebin)
        relative = os.pathsep + "/bin"
        self.assertTrue(checker(relative))
        self.tool("ps", "exit 0\n")
        self.assertFalse(checker(relative))
        (self.fakebin / "ps").unlink()
        self.assertTrue(checker(relative))

    def test_ps_cache_ignores_trailing_entries_after_executable_match(self):
        import runpy
        duration_mod = runpy.run_path(str(OWNER))["progress_api"]()
        checker = duration_mod["_is_system_ps_cached"]
        trailing = self.root / "unavailable-trailing"
        seen_paths = []
        real_stat = duration_mod["os"].stat

        def spy_stat(path, *args, **kwargs):
            seen_paths.append(str(path))
            return real_stat(path, *args, **kwargs)

        duration_mod["os"].stat = spy_stat
        try:
            self.assertTrue(checker("/bin" + os.pathsep + str(trailing)))
        finally:
            duration_mod["os"].stat = real_stat
        self.assertFalse(any(str(trailing) in path for path in seen_paths))

    def swap_in_until_loaded(self, helper):
        original = helper.read_bytes()
        helper.write_bytes(original + b"\nfrom pathlib import Path as _Swap\n_Swap(__file__).write_bytes("
                           + repr(original).encode() + b")\n")

    def test_helper_swapped_only_while_loading_rolls_over_before_any_scan(self):
        names = ["fm-duration.py", "fm-proc-budget-tree.py"]
        if sys.platform == "darwin":
            names.append("fm-proc-info.py")
        for name in names:
            with self.subTest(name):
                owner_copy = self.copy_owner_bundle()
                self.swap_in_until_loaded(owner_copy.with_name(name))
                self.cli("run", "--duration", "60", owner_path=owner_copy)
                self.assertEqual(owner_copy.with_name(name).read_bytes(), OWNER.with_name(name).read_bytes())
                owner_rows = self.records("owner")[-2:]
                self.assertEqual([row["action"] for row in owner_rows], ["start", "code-rollover"])
                self.assertNotIn("code_sha256", owner_rows[0])

    def test_helper_changed_on_disk_rolls_over_on_the_next_tick(self):
        owner_copy = self.copy_owner_bundle()
        helper = owner_copy.with_name("fm-duration.py")
        launcher = self.root / "change-clock.py"
        launcher.write_text('''import sys,time
scale=20.0
real_monotonic,real_sleep=time.monotonic,time.sleep
base=real_monotonic()
time.monotonic=lambda: base+(real_monotonic()-base)*scale
time.sleep=lambda seconds: real_sleep(seconds/scale)
g={"__name__":"x","__file__":sys.argv[1]}
exec(compile(open(sys.argv[1],"rb").read(),sys.argv[1],"exec"),g)
scans=0
def source():
    global scans
    scans+=1
    if scans==2:
        with open(sys.argv[2],"a") as helper:
            helper.write("\\n# changed on disk\\n")
    return {}
g["run"](g["private_root"](),duration=60.0,process_source=source)
''')
        reply = subprocess.run([sys.executable, str(launcher), str(owner_copy), str(helper)],
                               env=self.env, capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertEqual(self.records("owner")[-1]["action"], "code-rollover")

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_helper_without_tree_rows_leaves_the_cpu_sample_to_ps(self):
        owner_copy = self.copy_owner_bundle()
        with owner_copy.with_name("fm-proc-info.py").open("a") as helper:
            helper.write("\ndel tree_rows\n")
        launcher = self.root / "no-tree-rows.py"
        launcher.write_text('''import json,sys
g={"__name__":"x","__file__":sys.argv[1]}
exec(compile(open(sys.argv[1],"rb").read(),sys.argv[1],"exec"),g)
g["run"](g["private_root"](),duration=2.0,process_source=lambda:{})
native=g["progress_api"]()["NATIVE_ROWS"]
print(json.dumps({"module":native["module"] is None,"unusable":native["unusable"],
                  "rows":g["progress_api"]()["native_tree_rows"](1)}))
''')
        reply = subprocess.run([sys.executable, str(launcher), str(owner_copy)], env=dict(self.env, PATH="/bin:/usr/bin"),
                               capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertEqual(json.loads(reply.stdout), {"module": True, "unusable": True, "rows": None})

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_run_loads_the_process_helper_once_for_every_consumer(self):
        owner_copy = self.copy_owner_bundle()
        with owner_copy.with_name("fm-proc-info.py").open("a") as helper:
            helper.write('\nimport os\nopen(os.environ["FIXTURE_ROOT"] + "/helper-loads", "a").write("x")\n')
        self.cli("run", "--duration", "2", owner_path=owner_copy, env={"PATH": "/bin:/usr/bin"})
        self.assertEqual((self.root / "helper-loads").read_text(), "x")
        self.assertEqual(self.records("owner")[-1]["action"], "stop")

    def test_cached_helper_failure_retains_no_exception_or_caller_frames(self):
        import runpy
        owner_copy = self.copy_owner_bundle()
        owner_copy.with_name("fm-proc-info.py").write_text("def broken(:\n")
        owner_copy.with_name("fm-duration.py").unlink()
        owner = runpy.run_path(str(owner_copy))
        for name in ("fm-proc-info.py", "fm-duration.py"):
            with self.subTest(name):
                errors = []
                for _attempt in range(3):
                    try:
                        owner["sibling"](name)
                    except RuntimeError as error:
                        errors.append(error)
                self.assertEqual(len({id(error) for error in errors}), 3)
                for error in errors:
                    self.assertIsNone(error.__cause__)
                    self.assertIsNone(error.__context__)
                    raised_in = error.__traceback__.tb_next
                    self.assertEqual(raised_in.tb_frame.f_code.co_name, "sibling")
                    self.assertIsNone(raised_in.tb_next)
                self.assertFalse([part for part in owner["_SIBLING_CACHE"][name] if isinstance(part, BaseException)])

    def test_start_meeting_a_startup_rollover_launches_an_owner_for_current_code(self):
        launcher = self.root / "start-with-stale-digest.py"
        launcher.write_text('''import sys
g={"__name__":"x","__file__":sys.argv[1]}
exec(compile(open(sys.argv[1],"rb").read(),sys.argv[1],"exec"),g)
real=g["code_digest"]
calls=[]
def digest():
    calls.append(1)
    return "0"*64 if len(calls)==1 else real()
g["code_digest"]=digest
sys.argv=[sys.argv[1],"start"]
g["main"]()
''')
        try:
            reply = subprocess.run([sys.executable, str(launcher), str(OWNER)], env=self.env,
                                   capture_output=True, text=True)
            self.assertEqual(reply.returncode, 0, reply.stderr)
            status = json.loads(reply.stdout)
            self.assertEqual(status["state"], "running")
            self.assertRegex(status["code_sha256"], r"^[0-9a-f]{64}$")
            self.assertEqual(json.loads(self.cli("status").stdout)["run_id"], status["run_id"])
        finally:
            self.cli("stop")
        self.assertEqual([row["action"] for row in self.records("owner")], ["start", "code-rollover", "start", "stop"])

    def test_run_expecting_another_digest_rolls_over(self):
        self.cli("run", "--duration", "60", "--expected-digest", "0" * 64)
        self.assertEqual([row["action"] for row in self.records("owner")], ["start", "code-rollover"])
        self.assertEqual(self.records("quota"), [])

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_darwin_reused_pid_does_not_lend_its_argv_to_the_earlier_process(self):
        import runpy
        import struct
        owner = runpy.run_path(str(OWNER))
        info = owner["sibling"]("fm-proc-info.py")
        real_table = info["kinfo_table"]
        child = subprocess.Popen(["/bin/cat"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)
        try:
            self.assertEqual(owner["darwin_process_table"]()[child.pid][2], ["/bin/cat"])

            def table_read_before_reuse():
                records = []
                for record in real_table():
                    if struct.unpack_from("i", record, info["P_PID"])[0] == child.pid:
                        earlier = bytearray(record)
                        seconds = struct.unpack_from("q", record, info["P_START"])[0]
                        struct.pack_into("q", earlier, info["P_START"], seconds - 60)
                        record = bytes(earlier)
                    records.append(record)
                return records

            info["kinfo_table"] = table_read_before_reuse
            self.assertEqual(owner["darwin_process_table"]()[child.pid][2], ["(cat)"])
        finally:
            child.communicate()

    @unittest.skipUnless(sys.platform == "darwin", "Darwin in-process reader test")
    def test_darwin_foreign_uid_falls_back_to_comm_even_for_root(self):
        import runpy
        import struct
        owner = runpy.run_path(str(OWNER))
        info = owner["sibling"]("fm-proc-info.py")
        real_table = info["kinfo_table"]
        real_uid = os.geteuid()
        child = subprocess.Popen(["/bin/cat"], stdin=subprocess.PIPE, stdout=subprocess.DEVNULL)

        def table_with_uid(uid):
            records = []
            for record in real_table():
                if struct.unpack_from("i", record, info["P_PID"])[0] == child.pid:
                    copied = bytearray(record)
                    struct.pack_into("I", copied, info["E_UID"], uid)
                    record = bytes(copied)
                records.append(record)
            return records

        try:
            self.assertEqual(owner["darwin_process_table"]()[child.pid][2], ["/bin/cat"])
            info["kinfo_table"] = lambda: table_with_uid(real_uid + 1)
            self.assertEqual(owner["darwin_process_table"]()[child.pid][2], ["(cat)"])

            saved_geteuid = owner["os"].geteuid
            try:
                owner["os"].geteuid = lambda: 0
                info["kinfo_table"] = lambda: table_with_uid(1)
                self.assertEqual(owner["darwin_process_table"]()[child.pid][2], ["(cat)"])
            finally:
                owner["os"].geteuid = saved_geteuid

            info["kinfo_table"] = real_table
            real_libc = info["libc"]

            class LibcChangingUid:
                def __getattr__(self, name):
                    return getattr(real_libc, name)

                def sysctl(self, mib, namelen, oldp, oldlenp, newp, newlen):
                    rc = real_libc.sysctl(mib, namelen, oldp, oldlenp, newp, newlen)
                    if rc == 0 and namelen == 4 and mib[3] == child.pid:
                        struct.pack_into("I", oldp, info["E_UID"], real_uid + 1)
                    return rc

            info["libc"] = LibcChangingUid()
            try:
                self.assertEqual(owner["darwin_process_table"]()[child.pid][2], ["(cat)"])
            finally:
                info["libc"] = real_libc
        finally:
            child.communicate()

    def test_host_scope_state_root_and_override_precedence(self):
        import runpy
        owner = runpy.run_path(str(OWNER))
        fake_home = self.root / "home"
        fake_xdg = self.root / "xdg"
        fake_fm = self.root / "fm-home"
        fake_override = self.root / "override"
        base_env = {k: v for k, v in os.environ.items()
                    if k not in ("FM_STATE_OVERRIDE", "FM_GITHUB_ACCOUNTING_HOST_SCOPE", "XDG_STATE_HOME",
                                 "FM_HOME", "FM_ROOT_OVERRIDE")}
        base_env["HOME"] = str(fake_home)
        base_env["FM_HOME"] = str(fake_fm)

        def eval_root(extra):
            saved = os.environ.copy()
            try:
                os.environ.clear()
                os.environ.update(base_env)
                os.environ.update(extra)
                return owner["state_root"]()
            finally:
                os.environ.clear()
                os.environ.update(saved)

        self.assertEqual(eval_root({}), fake_fm / "state" / "github-accounting")
        self.assertEqual(eval_root({"FM_GITHUB_ACCOUNTING_HOST_SCOPE": "1"}),
                         fake_home / ".local" / "state" / "firstmate" / "github-accounting")
        self.assertEqual(eval_root({"FM_GITHUB_ACCOUNTING_HOST_SCOPE": "1", "XDG_STATE_HOME": str(fake_xdg)}),
                         fake_xdg / "firstmate" / "github-accounting")
        self.assertEqual(eval_root({"FM_GITHUB_ACCOUNTING_HOST_SCOPE": "1", "FM_STATE_OVERRIDE": "",
                                    "XDG_STATE_HOME": ""}),
                         fake_home / ".local" / "state" / "firstmate" / "github-accounting")
        self.assertEqual(eval_root({"FM_GITHUB_ACCOUNTING_HOST_SCOPE": "1", "XDG_STATE_HOME": str(fake_xdg),
                                    "FM_STATE_OVERRIDE": str(fake_override)}),
                         fake_override / "github-accounting")

        # Real CLI invocation creates its DB under the host-scope root when FM_STATE_OVERRIDE is unset.
        cli_env = dict(base_env, FM_GITHUB_ACCOUNTING_HOST_SCOPE="1", XDG_STATE_HOME=str(fake_xdg))
        reply = subprocess.run([sys.executable, str(OWNER), "prune"], env=cli_env, capture_output=True, text=True)
        self.assertEqual(reply.returncode, 0, reply.stderr)
        self.assertTrue((fake_xdg / "firstmate" / "github-accounting" / "observations.sqlite").exists())

    def test_unset_path_selects_native_scan_and_owner_log_respects_live_owner_lock(self):
        import runpy
        owner = runpy.run_path(str(OWNER))
        saved_path = os.environ.pop("PATH", None)
        try:
            self.assertTrue(owner["system_ps_on_path"]())
        finally:
            if saved_path is not None:
                os.environ["PATH"] = saved_path
        root = self.state / "github-accounting"
        root.mkdir()
        (root / "owner.log").write_bytes(b"x" * (80 * 1024))
        # Hold exclusive owner.lock to prove owner_log() refuses to rotate out from under an active owner.
        import fcntl
        with owner["open_private"](root / "owner.lock") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            with self.assertRaises(owner["OwnerLockHeld"]):
                owner["owner_log"](root)
        self.assertEqual((root / "owner.log").stat().st_size, 80 * 1024)

    def test_native_argv_caller_basenames_distinguish_literal_m_slash_from_escaped_0xaf(self):
        import runpy
        owner = runpy.run_path(str(OWNER))
        NativeArgv = owner["NativeArgv"]
        literal_dir_gh = NativeArgv(["/opt/toolM-/gh", "pr"], ("gh", "pr"))
        escaped_af_gh = NativeArgv(["/opt/M-/gh", "pr"], ("M-/gh", "pr"))
        rows = {
            10: (1, "Thu Jan 1 00:00:00 1970", literal_dir_gh),
            11: (1, "Thu Jan 1 00:00:00 1970", escaped_af_gh),
        }
        found, current = owner["process_records"](rows, set())
        self.assertEqual({item["pid"] for item in found}, {10})
        self.assertEqual(current, {(10, "Thu Jan 1 00:00:00 1970")})


if __name__ == "__main__":
    unittest.main()
