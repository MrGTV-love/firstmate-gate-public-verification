#!/usr/bin/env bash
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
TMP_ROOT=$(fm_test_tmproot fm-home-summary-ownership)
command -v jq >/dev/null 2>&1 || { echo "skip: jq not found"; exit 0; }

ROOT="$ROOT" TMP_ROOT="$TMP_ROOT" python3 - <<'PY'
import json
import os
from pathlib import Path
import shutil
import signal
import subprocess
import time

root = Path(os.environ["ROOT"])
tmp = Path(os.environ["TMP_ROOT"])
writer = root / "bin/fm-home-summary-refresh.sh"
fakebin = tmp / "fakebin"
fakebin.mkdir()
real = {name: shutil.which(name) for name in ("jq", "mv", "rm")}
shim = '''#!/usr/bin/env bash
name=${0##*/}
match=0
for arg in "$@"; do
  case "$name:$arg" in
    jq:*/.home-summary.json.*) [ "${FM_TEST_GATE_PHASE:-}" != validation ] || match=1
      [ "${FM_TEST_FAIL_VALIDATE:-0}" != 1 ] || exit 7 ;;
    mv:*/home-summary.json) [ "${FM_TEST_GATE_PHASE:-}" != publication ] || match=1 ;;
    mv:*/.home-summary-refresh.streak) [ "${FM_TEST_GATE_PHASE:-}" != accounting ] || match=1 ;;
    rm:*/.home-summary-refresh.lock) [ "${FM_TEST_GATE_PHASE:-}" != release ] || match=1 ;;
    rm:*/.home-summary.json.leaked*|rm:*/.home-summary-error.leaked*|rm:*/.home-input.json.leaked*)
      [ "${FM_TEST_SKIP_STAGE_RM:-0}" != 1 ] || exit 0 ;;
  esac
done
if [ "$match" = 1 ]; then
  printf '%s %s\\n' "$$" "$PPID" > "$FM_TEST_GATE.entered"
  while [ -e "$FM_TEST_GATE" ]; do sleep 0.05; done
fi
case "$name" in
  jq) exec "$FM_TEST_REAL_JQ" "$@" ;;
  mv) exec "$FM_TEST_REAL_MV" "$@" ;;
  rm) exec "$FM_TEST_REAL_RM" "$@" ;;
esac
'''
for name in real:
    path = fakebin / name
    path.write_text(shim)
    path.chmod(0o755)
(fakebin / "tmux").write_text("#!/usr/bin/env bash\nexit 1\n")
(fakebin / "tmux").chmod(0o755)
processes = []
groups = set()
gates = []
outputs = []

def home(name):
    path = tmp / name
    for directory in ("state", "data", "config", "projects"):
        (path / directory).mkdir(parents=True)
    (path / "data/backlog.md").write_text("## In flight\n\n## Queued\n\n## Done\n")
    return path

def environment(path, generation="2026-08-28T10:02:00Z", **extra):
    result = dict(os.environ, PATH=f"{fakebin}:{os.environ['PATH']}",
                  FM_ROOT_OVERRIDE=str(root), FM_HOME=str(path),
                  FM_STATE_OVERRIDE=str(path / "state"), FM_DATA_OVERRIDE=str(path / "data"),
                  FM_CONFIG_OVERRIDE=str(path / "config"), FM_PROJECTS_OVERRIDE=str(path / "projects"),
                  FM_HOME_SUMMARY_IF_IDLE="0",
                  FM_SNAPSHOT_NOW=generation, FM_SNAPSHOT_NOW_EPOCH="1787911320",
                  FM_HOME_SUMMARY_TIMEOUT="30", FM_TIMEOUT_MECHANISM_OVERRIDE="bash")
    for name, executable in real.items():
        result[f"FM_TEST_REAL_{name.upper()}"] = executable
    result.update(extra)
    return result

def launch(path, args=(), stderr=None, **extra):
    output = (tmp / f"output-{len(processes)}").open("wb")
    outputs.append(output)
    process = subprocess.Popen([str(writer), *args], env=environment(path, **extra),
                               stdin=subprocess.DEVNULL, stdout=output,
                               stderr=output if stderr is None else stderr,
                               start_new_session=True)
    processes.append(process)
    return process

def finish(process):
    result = process.wait()
    assert result == 0, f"writer exited {result}"

def await_gate(gate, process):
    marker = Path(str(gate) + ".entered")
    while not marker.exists():
        assert process.poll() is None, "writer exited before controlled operation"
        time.sleep(0.05)
    pid, worker = map(int, marker.read_text().split())
    groups.add(os.getpgid(pid))
    return worker

def generation(path):
    return json.loads((path / "state/home-summary.json").read_text())["generated"]

def released(path):
    for suffix in (".lock", ".lock.steal"):
        lock = path / f"state/.home-summary-refresh{suffix}"
        assert not os.path.lexists(lock), f"refresh left {suffix} held"

def wake_count(path):
    queue = path / "state/.wake-queue"
    return sum(row.split("\t")[2:4] == ["check", "home-summary-refresh"]
               for row in queue.read_text().splitlines()) if queue.exists() else 0

try:
    for idle in ("0", "1"):
        path = home(f"stale-validation-{idle}")
        gate = tmp / f"validation-{idle}"
        gate.touch()
        gates.append(gate)
        old = launch(path, generation="2026-08-28T10:01:00Z",
                     FM_HOME_SUMMARY_IF_IDLE=idle, FM_TEST_GATE_PHASE="validation",
                     FM_TEST_GATE=str(gate))
        worker = await_gate(gate, old)
        old.kill()
        old.wait()
        finish(launch(path))
        finish(launch(path, ("--best-effort",), FM_TEST_FAIL_VALIDATE="1"))
        streak = path / "state/.home-summary-refresh.streak"
        before = streak.read_bytes()
        gate.unlink()
        while True:
            try:
                os.kill(worker, 0)
            except ProcessLookupError:
                break
            time.sleep(0.05)
        assert generation(path) == "2026-08-28T10:02:00Z", "stale worker overwrote new ledger"
        assert streak.read_bytes() == before, "stale worker erased newer failure streak"
        released(path)
    print("ok - parent cancellation fences both acquisition paths after validation", flush=True)

    for phase in ("publication", "accounting", "release"):
        path = home(f"fenced-{phase}")
        if phase == "accounting":
            for _ in range(2):
                finish(launch(path, ("--best-effort",), FM_TEST_FAIL_VALIDATE="1"))
        gate = tmp / phase
        gate.touch()
        gates.append(gate)
        extra = dict(generation="2026-08-28T10:01:00Z", FM_TEST_GATE_PHASE=phase,
                     FM_TEST_GATE=str(gate))
        args = ()
        if phase == "accounting":
            extra["FM_TEST_FAIL_VALIDATE"] = "1"
            args = ("--best-effort",)
        old = launch(path, args, **extra)
        await_gate(gate, old)
        old.kill()
        old.wait()
        newer = launch(path)
        time.sleep(0.8)
        assert newer.poll() is None, f"new writer bypassed active {phase} fence"
        gate.unlink()
        finish(newer)
        assert generation(path) == "2026-08-28T10:02:00Z", f"{phase} corrupted final ledger"
        assert not (path / "state/.home-summary-refresh.streak").exists(), "old streak survived success"
        assert wake_count(path) == (1 if phase == "accounting" else 0), "unexpected escalation"
        released(path)
    print("ok - reclaim waits for publication, accounting, and release critical sections", flush=True)

    path = home("blocked-logger")
    (path / "state/.home-summary-refresh.log").mkdir()
    read_fd, write_fd = os.pipe()
    try:
        os.set_blocking(write_fd, False)
        try:
            while True:
                os.write(write_fd, b"x" * 4096)
        except BlockingIOError:
            pass
        os.set_blocking(write_fd, True)
        # The product's bounded logging must let each refresh finish; a hang is
        # the runner's no-progress guard to stop, not a fixed test deadline.
        for count in range(1, 4):
            finish(launch(path, ("--best-effort",), stderr=write_fd,
                          FM_TEST_FAIL_VALIDATE="1"))
            streak = dict(line.split("=", 1) for line in
                          (path / "state/.home-summary-refresh.streak").read_text().splitlines())
            assert int(streak["count"]) == count, "logger timeout suppressed acquired failure"
            assert wake_count(path) == (1 if count == 3 else 0), "wrong three-failure escalation"
            released(path)
    finally:
        os.close(write_fd)
        os.close(read_fd)
    finish(launch(path))
    assert not (path / "state/.home-summary-refresh.streak").exists(), "success failed to clear streak"
    released(path)
    print("ok - three acquired failures escalate and release despite blocked logging", flush=True)

    path = home("removed-state")
    shutil.rmtree(path / "state")
    finish(launch(path, ("--best-effort",)))
    direct = launch(path, stderr=subprocess.PIPE)
    _, error = direct.communicate()
    assert direct.returncode != 0, "a refresh of a removed state directory reported success"
    assert b"state directory is unavailable" in error, f"unexpected refresh error: {error!r}"
    assert not os.path.lexists(path / "state"), "a refresh re-created a removed state directory"
    print("ok - a refresh never re-creates a removed state directory", flush=True)

    wake_lib = root / "bin/fm-wake-lib.sh"
    bash_bin = shutil.which("bash")
    assert bash_bin, "bash not found"
    def source_wake_lib(state_dir, require_existing=None, extra_env=None):
        env = dict(os.environ, FM_ROOT_OVERRIDE=str(root), FM_HOME=str(state_dir.parent),
                   FM_STATE_OVERRIDE=str(state_dir))
        if require_existing is None:
            env.pop("FM_WAKE_REQUIRE_EXISTING_STATE", None)
        else:
            env["FM_WAKE_REQUIRE_EXISTING_STATE"] = require_existing
        if extra_env:
            env.update(extra_env)
        return subprocess.run(
            [bash_bin, "-c", '. "$1" && declare -F fm_lock_try_acquire >/dev/null', "_", str(wake_lib)],
            env=env, capture_output=True,
        )

    guarded_missing_root = tmp / "wake-lib-guarded-missing"
    guarded_missing_state = guarded_missing_root / "state"
    res = source_wake_lib(guarded_missing_state, require_existing="1")
    assert res.returncode != 0, "guarded fm-wake-lib.sh succeeded on a missing state directory"
    assert b"state directory is unavailable" in res.stderr, f"unexpected guard stderr: {res.stderr!r}"
    assert not os.path.lexists(guarded_missing_state), "guarded fm-wake-lib.sh created missing state"
    assert not os.path.lexists(guarded_missing_root), "guarded fm-wake-lib.sh created missing parent"

    file_state = tmp / "wake-lib-file-state"
    file_state.write_text("not a directory\n")
    res = source_wake_lib(file_state, require_existing="1")
    assert res.returncode != 0, "guarded fm-wake-lib.sh accepted a regular file as state"
    assert b"state directory is unavailable" in res.stderr, f"unexpected file-state stderr: {res.stderr!r}"
    assert file_state.is_file(), "guarded fm-wake-lib.sh clobbered a non-directory state path"

    for unguarded_value in (None, "0"):
        label = "unset" if unguarded_value is None else unguarded_value
        baseline_state = tmp / f"wake-lib-unguarded-{label}" / "state"
        res = source_wake_lib(baseline_state, require_existing=unguarded_value)
        assert res.returncode == 0, f"unguarded baseline ({label}) failed: {res.stderr!r}"
        assert baseline_state.is_dir(), f"unguarded baseline ({label}) did not create missing state"

    existing_state = home("wake-lib-existing") / "state"
    res = source_wake_lib(existing_state, require_existing="1")
    assert res.returncode == 0, f"guarded fm-wake-lib.sh rejected an existing state dir: {res.stderr!r}"
    print("ok - fm-wake-lib.sh FM_WAKE_REQUIRE_EXISTING_STATE=1 prevents state resurrection and preserves existing-state callers", flush=True)

    real_uname = shutil.which("uname")
    assert real_uname, "uname not found"
    racebin = tmp / "racebin"
    racebin.mkdir()
    (racebin / "uname").write_text(
        "#!/usr/bin/env bash\n"
        'if [ -n "${FM_TEST_DELETE_ROOT:-}" ] && [ -e "$FM_TEST_DELETE_ROOT" ]; then\n'
        '  rm -rf -- "$FM_TEST_DELETE_ROOT"\n'
        '  printf "deleted\\n" > "$FM_TEST_RACE_FIRED"\n'
        "fi\n"
        'exec "$FM_TEST_REAL_UNAME" "$@"\n'
    )
    (racebin / "uname").chmod(0o755)

    race_home = home("mid-startup-vanish")
    race_fired = tmp / "mid-startup-vanish.fired"
    raced = launch(
        race_home, stderr=subprocess.PIPE,
        PATH=f"{racebin}:{fakebin}:{os.environ['PATH']}",
        FM_TEST_REAL_UNAME=real_uname,
        FM_TEST_DELETE_ROOT=str(race_home),
        FM_TEST_RACE_FIRED=str(race_fired),
    )
    _, race_err = raced.communicate()
    assert race_fired.exists(), "mid-startup uname race shim did not fire"
    assert raced.returncode != 0, "mid-startup vanish refresh reported success"
    assert b"state directory is unavailable" in race_err, f"unexpected mid-startup error: {race_err!r}"
    assert not os.path.lexists(race_home), "mid-startup vanish refresh resurrected removed home/state"

    unguarded_race_home = home("mid-startup-vanish-unguarded")
    unguarded_race_fired = tmp / "mid-startup-vanish-unguarded.fired"
    unguarded_res = source_wake_lib(
        unguarded_race_home / "state",
        require_existing=None,
        extra_env={
            "PATH": f"{racebin}:{os.environ['PATH']}",
            "FM_TEST_REAL_UNAME": real_uname,
            "FM_TEST_DELETE_ROOT": str(unguarded_race_home),
            "FM_TEST_RACE_FIRED": str(unguarded_race_fired),
        },
    )
    assert unguarded_race_fired.exists(), "unguarded mid-startup race shim did not fire"
    assert unguarded_res.returncode == 0, f"unguarded mid-startup baseline failed: {unguarded_res.stderr!r}"
    assert (unguarded_race_home / "state").is_dir(), "unguarded mid-startup baseline did not resurrect state"
    print("ok - mid-startup state disappearance cannot resurrect a removed home or state directory", flush=True)

    real_nohup = shutil.which("nohup")
    assert real_nohup, "nohup not found"
    detachbin = tmp / "detachbin"
    detachbin.mkdir()
    (detachbin / "nohup").write_text(
        "#!/usr/bin/env bash\n"
        'printf "%s\\n" "$$" > "$FM_TEST_DETACH_PID"\n'
        '"$FM_TEST_REAL_NOHUP" "$@"\n'
        "rc=$?\n"
        'printf "%s\\n" "$rc" > "$FM_TEST_DETACH_DONE"\n'
        'exit "$rc"\n'
    )
    (detachbin / "nohup").chmod(0o755)
    detach_home = home("detached-removed-state")
    shutil.rmtree(detach_home / "state")
    detach_pid_file = tmp / "detach.pid"
    detach_done_file = tmp / "detach.done"
    finish(launch(
        detach_home, ("--detach",),
        PATH=f"{detachbin}:{fakebin}:{os.environ['PATH']}",
        FM_TEST_REAL_NOHUP=real_nohup,
        FM_TEST_DETACH_PID=str(detach_pid_file),
        FM_TEST_DETACH_DONE=str(detach_done_file),
    ))
    while not detach_done_file.exists():
        if detach_pid_file.exists():
            try:
                groups.add(os.getpgid(int(detach_pid_file.read_text().strip())))
            except (ValueError, ProcessLookupError, OSError):
                pass
        time.sleep(0.05)
    assert detach_done_file.read_text().strip() == "0", f"detached best-effort worker exited {detach_done_file.read_text()!r}"
    assert not os.path.lexists(detach_home / "state"), "detached refresh re-created a removed state directory"
    print("ok - detached refresh never re-creates a removed state directory", flush=True)

    def staging_files(state_dir):
        prefixes = (".home-summary.json.", ".home-summary-error.", ".home-input.json.")
        return sorted(
            entry.name
            for entry in state_dir.iterdir()
            if not entry.is_symlink() and entry.is_file() and entry.name.startswith(prefixes)
        )

    sigkill_home = home("sigkill-staging-sweep")
    sigkill_state = sigkill_home / "state"
    sigkill_stage = sigkill_state / ".home-summary-stage"
    sigkill_gate = tmp / "sigkill-validation"
    sigkill_gate.touch()
    gates.append(sigkill_gate)
    killed = launch(sigkill_home, FM_TEST_GATE_PHASE="validation", FM_TEST_GATE=str(sigkill_gate))
    killed_worker = await_gate(sigkill_gate, killed)
    for victim in (killed_worker, killed.pid):
        try:
            os.killpg(os.getpgid(victim), signal.SIGKILL)
        except ProcessLookupError:
            pass
    killed.kill()
    killed.wait()
    sigkill_gate.unlink(missing_ok=True)
    assert staging_files(sigkill_stage), "SIGKILL fixture did not leave staging files behind"
    assert (sigkill_stage.stat().st_mode & 0o777) == 0o700
    assert not staging_files(sigkill_state), "refresh staged directly in state/"

    sentinel_target = tmp / "sigkill-symlink-target"
    sentinel_target.write_text("keep-target\n")
    prefixes = (".home-summary.json.", ".home-summary-error.", ".home-input.json.")
    symlinks = []
    for prefix in prefixes:
        (sigkill_stage / f"{prefix}leaked99").write_text("leaked\n")
        for directory in (sigkill_stage, sigkill_state):
            symlinks.append(directory / f"{prefix}sym")
            symlinks[-1].symlink_to(sentinel_target)
    (sigkill_stage / ".home-summary.json.dir").mkdir()
    kept = (".home-input.json.backup", ".home-summary.json.unrelated")
    for name in kept:
        (sigkill_state / name).write_text(f"keep {name}\n")
    (sigkill_state / "home-summary.json").write_text('{"prior":1}\n')
    (sigkill_state / ".home-input.json").write_text('{"prior":1}\n')

    sweep_gate = tmp / "sigkill-post-sweep"
    sweep_gate.touch()
    gates.append(sweep_gate)
    swept = launch(sigkill_home, FM_TEST_GATE_PHASE="validation", FM_TEST_GATE=str(sweep_gate))
    await_gate(sweep_gate, swept)
    assert not any((sigkill_stage / f"{prefix}leaked99").exists() for prefix in prefixes), "staging sweep missed files"
    assert json.loads((sigkill_state / "home-summary.json").read_text()) == {"prior": 1}
    assert json.loads((sigkill_state / ".home-input.json").read_text()) == {"prior": 1}
    sweep_gate.unlink()
    finish(swept)
    assert not staging_files(sigkill_stage), f"refresh left staging files: {staging_files(sigkill_stage)}"
    for sym in symlinks:
        assert sym.is_symlink() and sym.resolve() == sentinel_target.resolve(), f"sweep damaged symlink {sym}"
    assert sentinel_target.read_text() == "keep-target\n"
    assert (sigkill_stage / ".home-summary.json.dir").is_dir()
    for name in kept:
        assert (sigkill_state / name).read_text() == f"keep {name}\n", f"sweep damaged {name}"
    assert json.loads((sigkill_state / "home-summary.json").read_text())["schema"] == "fm-secondmate-home-summary.v1"
    assert json.loads((sigkill_state / ".home-input.json").read_text())["schema"] == "fm-fleet-home-input.v1"

    for prefix in prefixes:
        (sigkill_stage / f"{prefix}leaked99").write_text("leaked\n")
    finish(launch(sigkill_home, FM_TEST_SKIP_STAGE_RM="1"))
    assert len(staging_files(sigkill_stage)) == 3, f"sensitivity control did not retain leaked files: {staging_files(sigkill_stage)}"

    linked_home = home("linked-stage")
    linked_target = tmp / "linked-stage-target"
    linked_target.mkdir()
    (linked_target / ".home-input.json.leaked99").write_text("keep\n")
    (linked_home / "state/.home-summary-stage").symlink_to(linked_target)
    assert launch(linked_home).wait() != 0, "refresh accepted a symlinked staging directory"
    assert [entry.name for entry in linked_target.iterdir()] == [".home-input.json.leaked99"]
    assert not (linked_home / "state/home-summary.json").exists()
    released(linked_home)
    print("ok - SIGKILL staging sweep stays inside the private stage directory and trips sensitivity control", flush=True)

    shared_root = tmp / "shared-producer"
    shared_code = shared_root / "code"
    shared_home = home("shared-home")
    shared_bin = shared_root / "bin"
    shared_bin.mkdir(parents=True)
    shutil.copytree(root / "bin", shared_code / "bin")
    snapshot_log = shared_root / "snapshot-calls.log"
    snapshot_wrapper = shared_code / "bin/fm-fleet-snapshot.sh"
    snapshot_wrapper.write_text(
        "#!/usr/bin/env bash\n"
        'printf "%s\\n" "$*" >> "$FM_TEST_SNAPSHOT_LOG"\n'
        f'exec "{root / "bin/fm-fleet-snapshot.sh"}" "$@"\n'
    )
    snapshot_wrapper.chmod(0o755)
    tmux_stub = shared_bin / "tmux"
    tmux_stub.write_text(
        "#!/usr/bin/env bash\n"
        'case "${1:-}" in\n'
        '  list-windows) printf "fm-live-task\\n" ;;\n'
        '  display-message)\n'
        '    case "${*: -1}" in\n'
        '      *"pane_current_command"*) printf "claude\\n" ;;\n'
        '      *"pane_tty"*) ;;\n'
        '      *) printf "%%1\\n" ;;\n'
        '    esac ;;\n'
        '  capture-pane) printf "Working\\n" ;;\n'
        'esac\n'
        'exit 0\n'
    )
    tmux_stub.chmod(0o755)

    t0 = 1787911320
    gen_iso = "2026-08-28T10:02:00Z"
    wt_dir = shared_home / "projects/wt"
    wt_dir.mkdir(parents=True)
    for git_args in (["init", "-q", "-b", "main"],
                     ["-c", "user.name=Test", "-c", "user.email=test@example.invalid", "commit", "--allow-empty", "-qm", "init"]):
        subprocess.run(["git", "-C", str(wt_dir), *git_args], check=True)
    (shared_home / "data/backlog.md").write_text(
        "## In flight\n"
        "- [ ] live-task - Active work (repo: firstmate) (kind: ship) (since 2026-08-28)\n\n"
        "## Queued\n"
        "- [ ] queued-item - Needs pickup (repo: firstmate) (kind: ship) (since 2026-08-27)\n\n"
        "## Done\n"
    )
    (shared_home / "state/live-task.meta").write_text(
        f"spawn_gen=g1\nwindow=fmtest:fm-live-task\nkind=ship\nharness=claude\nbackend=tmux\nworktree={wt_dir}\n"
    )
    (shared_home / "state/live-task.status").write_text(f"working [at={t0 - 100}]: running\n")
    busy_gen = subprocess.check_output(
        [str(root / "bin/fm-busy-event.sh"), "arm", str(shared_home / "state"), "live-task"], text=True
    ).strip()
    subprocess.run(
        [str(root / "bin/fm-busy-event.sh"), "apply", str(shared_home / "state"), "live-task", "busy",
         "--gen", busy_gen, "--source", "claude-hook", "--event", "user_prompt_submit"],
        check=True,
    )
    shared_env = environment(shared_home, generation=gen_iso)
    shared_env["PATH"] = f"{shared_bin}:{shared_env['PATH']}"
    shared_env["FM_ROOT_OVERRIDE"] = str(shared_code)
    shared_env["FM_TEST_SNAPSHOT_LOG"] = str(snapshot_log)
    shared_env["FM_SNAPSHOT_NOW_EPOCH"] = str(t0)

    plain_snap = subprocess.run(
        [str(root / "bin/fm-fleet-snapshot.sh"), "--secondmate-home-summary"],
        env=shared_env, capture_output=True, text=True, check=True,
    )
    emit_dest = shared_root / "direct-home-input.json"
    emit_snap = subprocess.run(
        [str(root / "bin/fm-fleet-snapshot.sh"), "--secondmate-home-summary", "--emit-home-input", str(emit_dest)],
        env=shared_env, capture_output=True, text=True, check=True,
    )
    assert emit_snap.stdout == plain_snap.stdout, "--emit-home-input altered --secondmate-home-summary stdout"
    assert (emit_dest.stat().st_mode & 0o777) == 0o600
    emit_payload = json.loads(emit_dest.read_text())
    assert emit_payload["schema"] == "fm-fleet-home-input.v1" and emit_payload["generated_epoch"] == t0
    sym_emit = shared_root / "emit-symlink.json"
    sym_emit_target = shared_root / "emit-symlink-target.json"
    sym_emit_target.write_text("untouched\n")
    sym_emit.symlink_to(sym_emit_target)
    sym_emit_res = subprocess.run(
        [str(root / "bin/fm-fleet-snapshot.sh"), "--secondmate-home-summary", "--emit-home-input", str(sym_emit)],
        env=shared_env, capture_output=True, text=True,
    )
    assert sym_emit_res.returncode != 0 and sym_emit_target.read_text() == "untouched\n"

    subprocess.run([str(shared_code / "bin/fm-home-summary-refresh.sh")], env=shared_env, check=True)
    home_input_path = shared_home / "state/.home-input.json"
    assert home_input_path.is_file() and not home_input_path.is_symlink()
    assert (home_input_path.stat().st_mode & 0o777) == 0o600
    cached_doc = json.loads(home_input_path.read_text())
    assert cached_doc["schema"] == "fm-fleet-home-input.v1" and cached_doc["generated_epoch"] == t0

    def run_open_loops(ol_args, now_epoch, **extra_env):
        ol_env = dict(shared_env, FM_OPEN_LOOPS_NOW=str(now_epoch))
        ol_env.update(extra_env)
        done = subprocess.run(
            [str(shared_code / "bin/fm-open-loops.sh"), *ol_args],
            env=ol_env, capture_output=True, text=True,
        )
        assert done.returncode == 0, (ol_args, done.stdout, done.stderr)
        return json.loads(done.stdout)

    def reset_snap_log():
        snapshot_log.write_text("")
    def read_snap_log():
        return [line for line in snapshot_log.read_text().splitlines() if line.strip()]

    reset_snap_log()
    hb_hit = run_open_loops(["--heartbeat", "--json"], t0 + 60)
    assert read_snap_log() == [], f"--heartbeat spawned snapshot despite fresh cache: {read_snap_log()}"
    assert hb_hit["home_input_source"] == "cached" and hb_hit["home_input_generated_epoch"] == t0
    assert hb_hit["complete"] and {r["subject"] for r in hb_hit["rows"] if r["category"] == "ready_not_started"} == {"queued-item"}
    assert json.loads((shared_home / "state/open-loops.json").read_text()) == hb_hit

    reset_snap_log()
    hb_edge = run_open_loops(["--heartbeat", "--json"], t0 + 360)
    assert read_snap_log() == [] and hb_edge["home_input_source"] == "cached"

    reset_snap_log()
    json_bypass = run_open_loops(["--json"], t0 + 60)
    assert len(read_snap_log()) == 1 and read_snap_log()[0] == "--home-input"
    assert "home_input_source" not in json_bypass

    custom_doc = json.loads(home_input_path.read_text())
    custom_doc["backlog"]["records"].append(
        dict(id="cache-only-queued", structured=True, state="queued", since="2026-08-27")
    )
    home_input_path.write_text(json.dumps(custom_doc))
    reset_snap_log()
    hb_custom = run_open_loops(["--heartbeat", "--json"], t0 + 60)
    assert read_snap_log() == []
    assert "cache-only-queued" in {r["subject"] for r in hb_custom["rows"] if r["category"] == "ready_not_started"}
    home_input_path.write_text(json.dumps(cached_doc))

    fallback_mutations = [
        ("stale-default", t0 + 361, {}, lambda p: None),
        ("stale-override", t0 + 11, {"FM_OPEN_LOOPS_HOME_INPUT_MAX_AGE": "10"}, lambda p: None),
        ("future-clock", t0 - 1, {}, lambda p: None),
        ("wrong-home", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, fm_home=str(tmp / "other-home"))))),
        ("wrong-schema", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, schema="wrong.v1")))),
        ("bool-epoch", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, generated_epoch=True)))),
        ("bad-tasks", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, tasks=["bad"])))),
        ("missing-backlog-present", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, backlog={k: v for k, v in cached_doc["backlog"].items() if k != "present"})))),
        ("missing-record-id", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, backlog=dict(cached_doc["backlog"], records=[{"structured": True, "state": "queued"}]))))),
        ("bad-record-state", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, backlog=dict(cached_doc["backlog"], records=[{"id": "x", "structured": True, "state": 1}]))))),
        ("bad-record-hold-until", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, backlog=dict(cached_doc["backlog"], records=[{"id": "x", "structured": True, "state": "queued", "hold_until": 123}]))))),
        ("bad-task-pr", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, tasks=[dict(cached_doc["tasks"][0], pr="bad")])))),
        ("bad-task-paths", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, tasks=[dict(cached_doc["tasks"][0], paths={})])))),
        ("bad-record-structured", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, backlog=dict(cached_doc["backlog"], records=[{"id": "x", "structured": "yes", "state": "queued"}]))))),
        ("bad-record-blockers", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, backlog=dict(cached_doc["backlog"], records=[{"id": "x", "structured": True, "state": "queued", "unresolved_blocker_ids": [None]}]))))),
        ("bad-record-links", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, backlog=dict(cached_doc["backlog"], records=[{"id": "x", "structured": True, "state": "queued", "links": [1]}]))))),
        ("bad-record-hold-kind", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, backlog=dict(cached_doc["backlog"], records=[{"id": "x", "structured": True, "state": "queued", "hold_kind": 1}]))))),
        ("bad-record-requires-meta", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, backlog=dict(cached_doc["backlog"], records=[{"id": "x", "structured": True, "state": "queued", "requires_child_metadata": "yes"}]))))),
        ("bad-task-current-state", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, tasks=[dict(cached_doc["tasks"][0], current_state={"state": 1})])))),
        ("bad-task-endpoint-exists", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, tasks=[dict(cached_doc["tasks"][0], endpoint={"exists": "yes"})])))),
        ("bad-task-worktree-path", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, tasks=[dict(cached_doc["tasks"][0], paths={"worktree": {"path": 123}})])))),
        ("bad-task-remote", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, tasks=[dict(cached_doc["tasks"][0], remote="bad")])))),
        ("bad-record-since", t0 + 60, {}, lambda p: p.write_text(json.dumps(dict(cached_doc, backlog=dict(cached_doc["backlog"], records=[{"id": "x", "structured": True, "state": "queued", "since": float("inf")}]))))),
        ("corrupt-json", t0 + 60, {}, lambda p: p.write_text("{corrupt")),
        ("missing", t0 + 60, {}, lambda p: p.unlink(missing_ok=True)),
    ]
    for label, now_val, extra, mutate in fallback_mutations:
        home_input_path.write_text(json.dumps(cached_doc))
        mutate(home_input_path)
        reset_snap_log()
        res = run_open_loops(["--heartbeat", "--json"], now_val, **extra)
        assert read_snap_log() == ["--home-input"], f"{label} did not fall back to fresh snapshot: {read_snap_log()}"
        assert res["home_input_source"] == "fresh" and res["complete"], (label, res)
        assert "cache-only-queued" not in {r["subject"] for r in res["rows"] if r["category"] == "ready_not_started"}

    for label, change, gap in (
        ("null-detail", dict(current_state={"state": "unknown", "detail": None}, endpoint={"exists": True, "agent_alive": "dead"}), "observation unavailable"),
        ("null-home", dict(kind="secondmate", paths={"worktree": {}, "home": None}), "secondmate home is unavailable"),
    ):
        home_input_path.write_text(json.dumps(dict(cached_doc, tasks=[dict(cached_doc["tasks"][0], **change)])))
        reset_snap_log()
        res = run_open_loops(["--heartbeat", "--json"], t0 + 60)
        assert read_snap_log() == [] and res["home_input_source"] == "cached", (label, res)
        assert gap in json.dumps(res), (label, res)

    meta_path = shared_home / "state/live-task.meta"
    meta_text = meta_path.read_text()
    added_meta = shared_home / "state/added-task.meta"
    other_data = shared_root / "other-data"
    other_data.mkdir()
    shutil.copy(shared_home / "data/backlog.md", other_data / "backlog.md")
    identity_mutations = [
        ("relaunch", {}, lambda: meta_path.write_text(meta_text.replace("spawn_gen=g1", "spawn_gen=g2")),
         lambda: meta_path.write_text(meta_text)),
        ("task-added", {}, lambda: added_meta.write_text(meta_text), added_meta.unlink),
        ("task-removed", {}, meta_path.unlink, lambda: meta_path.write_text(meta_text)),
        ("data-override", {"FM_DATA_OVERRIDE": str(other_data)}, lambda: None, lambda: None),
    ]
    for label, extra, mutate, restore in identity_mutations:
        home_input_path.write_text(json.dumps(cached_doc))
        mutate()
        reset_snap_log()
        res = run_open_loops(["--heartbeat", "--json"], t0 + 60, **extra)
        restore()
        assert read_snap_log() == ["--home-input"] and res["home_input_source"] == "fresh", (label, read_snap_log())

    home_input_path.write_text(json.dumps(cached_doc))
    reset_snap_log()
    subprocess.run(
        [str(shared_code / "bin/fm-open-loops.sh"), "--heartbeat", "--check-in", "queued-item"],
        env=dict(shared_env, FM_OPEN_LOOPS_NOW=str(t0 + 60)), capture_output=True, text=True,
    )
    assert read_snap_log() == ["--home-input"], f"--check-in reused the cache: {read_snap_log()}"

    home_input_path.unlink(missing_ok=True)
    sym_input_target = shared_root / "valid-cache-copy.json"
    sym_input_target.write_text(json.dumps(cached_doc))
    home_input_path.symlink_to(sym_input_target)
    reset_snap_log()
    sym_res = run_open_loops(["--heartbeat", "--json"], t0 + 60)
    assert read_snap_log() == ["--home-input"] and sym_res["home_input_source"] == "fresh"
    sym_input_target.write_text("keep-symlink-dest\n")
    subprocess.run([str(shared_code / "bin/fm-home-summary-refresh.sh")], env=shared_env, check=True)
    assert home_input_path.is_symlink() and sym_input_target.read_text() == "keep-symlink-dest\n"
    print("ok - shared home-input producer avoids snapshot forks on heartbeat and falls back safely on all invalid/bypass paths", flush=True)

    py_probe_log = tmp / "py-probes.log"
    real_py = shutil.which("python3")
    assert real_py
    def make_py_dir(dirname, label, rc):
        d = tmp / dirname
        d.mkdir()
        (d / "bash").symlink_to(bash_bin)
        p = d / "python3"
        p.write_text(f'#!{bash_bin}\nprintf "%s\\n" "{label}" >> "{py_probe_log}"\nexit {rc}\n')
        p.chmod(0o755)
        return d, p
    posix_a, posix_a_py = make_py_dir("py-posix-a", "posix_a", 0)
    posix_b, posix_b_py = make_py_dir("py-posix-b", "posix_b", 0)
    win_py_dir, win_py_bin = make_py_dir("py-win", "win", 1)
    empty_py_dir = tmp / "py-empty"
    empty_py_dir.mkdir()
    (empty_py_dir / "bash").symlink_to(bash_bin)
    py_probe_log.write_text("")
    timeout_lib = root / "bin/fm-timeout-lib.sh"
    cache_script = '''
      . "$1"
      fm_posix_python || exit 11
      [ "$_FM_POSIX_PYTHON" = yes ] && [ "$_FM_POSIX_PYTHON_BIN" = "$2" ] || exit 12
      # Same PATH in child bash subshell must hit cache with 0 python3 spawns.
      bash -c '. "$1"; fm_posix_python && fm_posix_python' _ "$1" || exit 13
      # Changing PATH to a different posix python3 must invalidate and re-probe.
      PATH="$3" bash -c '. "$1"; fm_posix_python && [ "$_FM_POSIX_PYTHON_BIN" = "$2" ]' _ "$1" "$4" || exit 14
      # Changing PATH to a non-POSIX python3 must invalidate, probe once, and cache negative across children.
      PATH="$5" bash -c '
        . "$1"
        ! fm_posix_python || exit 21
        [ "$_FM_POSIX_PYTHON" = no ] && [ "$_FM_POSIX_PYTHON_BIN" = "$2" ] || exit 22
        bash -c ". \"\\$1\"; ! fm_posix_python" _ "$1" || exit 23
      ' _ "$1" "$6" || exit 15
      # PATH with no python3 clears _FM_POSIX_PYTHON_BIN and re-enables when PATH restores posix_a.
      PATH="$7" bash -c '
        . "$1"
        ! fm_posix_python || exit 31
        [ "$_FM_POSIX_PYTHON" = no ] && [ -z "$_FM_POSIX_PYTHON_BIN" ] || exit 32
        PATH="$2" bash -c ". \"\\$1\"; fm_posix_python" _ "$1" || exit 33
      ' _ "$1" "$8" || exit 16
    '''
    py_res = subprocess.run(
        [bash_bin, "-c", cache_script, "_", str(timeout_lib), str(posix_a_py),
         str(posix_b), str(posix_b_py), str(win_py_dir), str(win_py_bin), str(empty_py_dir), str(posix_a)],
        env=dict(os.environ, PATH=str(posix_a)), capture_output=True, text=True,
    )
    assert py_res.returncode == 0, (py_res.returncode, py_res.stdout, py_res.stderr)
    assert py_probe_log.read_text().splitlines() == ["posix_a", "posix_b", "win", "posix_a"], py_probe_log.read_text()
    # Sensitivity control: unsetting _FM_POSIX_PYTHON in the same-PATH child forces a new probe.
    sens_res = subprocess.run(
        [bash_bin, "-c", '. "$1"; fm_posix_python && bash -c "unset _FM_POSIX_PYTHON; . \\"$1\\"; fm_posix_python"', "_", str(timeout_lib)],
        env=dict(os.environ, PATH=str(posix_a)), capture_output=True, text=True,
    )
    assert sens_res.returncode == 0
    assert py_probe_log.read_text().splitlines() == ["posix_a", "posix_b", "win", "posix_a", "posix_a", "posix_a"]
    for name, rc in (("rel-posix", 0), ("rel-win", 1)):
        (tmp / name).mkdir()
        make_py_dir(f"{name}/tools", name, rc)
    py_probe_log.write_text("")
    rel_res = subprocess.run(
        [bash_bin, "-c", 'cd "$2" && . "$1" && fm_posix_python && cd "$3" && ! fm_posix_python', "_",
         str(timeout_lib), str(tmp / "rel-posix"), str(tmp / "rel-win")],
        env=dict(os.environ, PATH="tools"), capture_output=True, text=True,
    )
    assert rel_res.returncode == 0, (rel_res.returncode, rel_res.stdout, rel_res.stderr)
    assert py_probe_log.read_text().splitlines() == ["rel-posix", "rel-win"], py_probe_log.read_text()
    print("ok - fm_posix_python exports PATH-keyed cache across child shells and invalidates on PATH changes", flush=True)
    wbin = tmp / "wbin"
    shutil.copytree(root / "bin", wbin)
    wrapper = wbin / "fm-fleet-snapshot.sh"

    def run_wrapped(path, body, **extra):
        wrapper.write_text("#!/usr/bin/env bash\n" + body)
        wrapper.chmod(0o755)
        return subprocess.run([str(wbin / "fm-home-summary-refresh.sh")], env=environment(path, **extra),
                              stdin=subprocess.DEVNULL, capture_output=True, text=True)

    real_snap = root / "bin/fm-fleet-snapshot.sh"
    path = home("emit-enospc")
    finish(launch(path))
    seeded = path / "state/.home-input.json"
    seeded.write_text('{"seed":1}\n')
    old_generation = generation(path)
    result = run_wrapped(path, f'"{real_snap}" --secondmate-home-summary\nexit 6\n',
                         generation="2026-08-28T10:09:00Z")
    assert result.returncode == 0, (result.returncode, result.stderr)
    assert generation(path) == "2026-08-28T10:09:00Z" != old_generation
    assert seeded.read_text() == '{"seed":1}\n'
    assert not list((path / "state/.home-summary-stage").iterdir())
    direct = subprocess.run([str(real_snap), "--secondmate-home-summary", "--emit-home-input",
                             str(tmp / "no-such-parent/input.json")], env=environment(path),
                            capture_output=True, text=True)
    assert direct.returncode == 6, direct.returncode
    assert json.loads(direct.stdout)["schema"] == "fm-secondmate-home-summary.v1"

    path = home("emit-dir-collision")
    finish(launch(path))
    seeded = path / "state/.home-input.json"
    seeded.write_text('{"seed":2}\n')
    result = run_wrapped(path, f'''for a in "$@"; do last=$a; done
rm -f -- "$last"; mkdir "$last"; : > "$last/x"
exec "{real_snap}" --secondmate-home-summary\n''', generation="2026-08-28T10:09:00Z")
    assert generation(path) == "2026-08-28T10:09:00Z", result.stderr
    assert seeded.is_file() and seeded.read_text() == '{"seed":2}\n'

    cwd = tmp / "dash-cwd"
    cwd.mkdir()
    (cwd / "target.json").write_text("untouched")
    os.symlink("target.json", cwd / "-dash-symlink.json")
    for name, expect_ok in (("-dash-home-input.json", True), ("-dash-symlink.json", False)):
        res = subprocess.run([str(real_snap), "--secondmate-home-summary", "--emit-home-input", name],
                             env=environment(path), cwd=cwd, capture_output=True, text=True)
        assert (res.returncode == 0) == expect_ok, (name, res.returncode, res.stderr)
    dashed = cwd / "-dash-home-input.json"
    assert dashed.stat().st_mode & 0o777 == 0o600
    assert json.loads(dashed.read_text())["schema"] == "fm-fleet-home-input.v1"
    assert (cwd / "target.json").read_text() == "untouched"
    print("ok - refresh publishes the summary when only the home-input write fails and refuses bad targets", flush=True)
finally:
    for gate in gates:
        gate.unlink(missing_ok=True)
    for process in processes:
        if process.poll() is None:
            process.kill()
            process.wait()
    for group in groups:
        try:
            os.killpg(group, signal.SIGKILL)
        except ProcessLookupError:
            pass
    for output in outputs:
        output.close()
PY
