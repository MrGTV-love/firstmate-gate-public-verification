#!/usr/bin/env bash
# Role confinement tests for --role {ship,spec,builder} across fm-write-confinement.py,
# fm-brief.sh, and fm-spawn.sh. Runs CLI/profile/symlink checks on all platforms and
# live macOS Seatbelt kernel probes on Darwin.
set -euo pipefail
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-write-confinement-role)
HOME_DIR="$TMP_ROOT/home"
mkdir -p "$HOME_DIR/config" "$HOME_DIR/projects" "$HOME_DIR/data/task" "$HOME_DIR/state"

# 1. fm-brief.sh --role validation and scaffold output
if FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" bad-role proj --mode direct-PR --role invalid >/dev/null 2>&1; then
  fail "fm-brief.sh accepted invalid --role"
fi
if FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" scout-role proj --scout --role builder >/dev/null 2>&1; then
  fail "fm-brief.sh accepted --role on --scout"
fi

FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" role-ship proj --mode direct-PR --role ship >/dev/null
if grep -q '^Worker role:' "$HOME_DIR/data/role-ship/brief.md"; then
  fail "fm-brief.sh --role ship should preserve default brief without Worker role banner"
fi

FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" role-builder proj --mode direct-PR --role builder >/dev/null
grep -q '^Worker role: builder$' "$HOME_DIR/data/role-builder/brief.md" || fail "builder brief missing Worker role: builder"

FM_HOME="$HOME_DIR" "$ROOT/bin/fm-brief.sh" role-spec proj --mode direct-PR --role spec >/dev/null
grep -q '^Worker role: spec$' "$HOME_DIR/data/role-spec/brief.md" || fail "spec brief missing Worker role: spec"

# 2. fm-spawn.sh --role flag validation
if FM_HOME="$HOME_DIR" "$ROOT/bin/fm-spawn.sh" bad-role "$HOME_DIR/projects/proj" --mode direct-PR --yolo off --role bogus >/dev/null 2>&1; then
  fail "fm-spawn.sh accepted invalid --role"
fi
if FM_HOME="$HOME_DIR" "$ROOT/bin/fm-spawn.sh" scout-role "$HOME_DIR/projects/proj" --scout --role builder >/dev/null 2>&1; then
  fail "fm-spawn.sh accepted --role on --scout"
fi

# 3. fm-write-confinement.py profile generation, symlink/hard-link refusal, and Darwin kernel probes
python3 - "$ROOT" "$TMP_ROOT" <<'PY'
import json
import os
from pathlib import Path
import shutil
import subprocess
import sys

repo = Path(sys.argv[1])
tmp = Path(sys.argv[2]).resolve()
home = tmp / "wc-home"
for sub in ("config", "projects", "data/task", "state"):
    (home / sub).mkdir(parents=True, exist_ok=True)

primary = home / "projects/demo"
wt = tmp / "wt-demo"
git_env = dict(os.environ, GIT_CONFIG_GLOBAL="/dev/null", GIT_CONFIG_NOSYSTEM="1")

def git(*args):
    res = subprocess.run(["git", *args], capture_output=True, text=True, env=git_env)
    assert res.returncode == 0, f"git {args} failed: {res.stderr}"

git("init", "-q", "-b", "main", str(primary))
(primary / "README.md").write_text("demo\n")
git("-C", str(primary), "add", "README.md")
git("-C", str(primary), "-c", "user.name=Test", "-c", "user.email=t@example.invalid", "commit", "-q", "-m", "init")
git("-C", str(primary), "worktree", "add", "-q", "-b", "fm/task", str(wt))

for rel, content in (
    ("tests/existing.py", "assert True\n"),
    ("vernant_engine/tests/existing.py", "assert True\n"),
    ("vernant_engine/domain/core.py", "X = 1\n"),
    ("src/app.py", "Y = 2\n"),
    ("specs/existing.md", "# spec\n"),
    (".github/workflows/ci.yml", "name: ci\n"),
    ("scripts/ci/gate.py", "Z = 3\n"),
):
    p = wt / rel
    p.parent.mkdir(parents=True, exist_ok=True)
    p.write_text(content)

def build(role, profile_name):
    profile = tmp / profile_name
    cmd = [
        sys.executable, str(repo / "bin/fm-write-confinement.py"),
        "--worktree", str(wt), "--home", str(home),
        "--config", str(home / "config"), "--projects", str(home / "projects"),
        "--data", str(home / "data/task"), "--state", str(home / "state"),
        "--task", "task", "--branch", "fm/task", "--harness", "claude",
        "--claude-session", "11111111-2222-4333-8444-555555555555",
        "--role", role, "--profile", str(profile),
    ]
    return subprocess.run(cmd, capture_output=True, text=True, env=git_env), profile

for role in ("ship", "builder", "spec"):
    res, prof = build(role, f"{role}.sb")
    assert res.returncode == 0, f"build {role} failed: {res.stderr}"
    text = prof.read_text()
    if role == "builder":
        assert f'(deny file-write* (subpath "{wt}/tests"))' in text
        assert f'(deny file-write* (subpath "{wt}/vernant_engine/tests"))' in text
        assert f'(deny file-write* (subpath "{wt}/specs"))' in text
        assert f'(deny file-write* (subpath "{wt}/.github"))' in text
        assert f'(deny file-write* (subpath "{wt}/scripts/ci"))' in text
    elif role == "spec":
        assert f'(deny file-write* (subpath "{wt}/src"))' in text
        assert f'(deny file-write* (subpath "{wt}/vernant_engine"))' in text
        assert f'(allow file-write* (subpath "{wt}/vernant_engine/tests"))' in text
        assert f'(deny file-write* (subpath "{wt}/.github"))' in text
        assert f'(deny file-write* (subpath "{wt}/scripts/ci"))' in text

# Symlink escape refusals
shutil.rmtree(wt / "specs")
(wt / "specs").symlink_to(wt / "vernant_engine/domain")
try:
    res, _ = build("builder", "bad-builder.sb")
    assert res.returncode != 0 and "symlink" in res.stderr, (res.returncode, res.stderr)
finally:
    (wt / "specs").unlink()
    (wt / "specs").mkdir()
    (wt / "specs/existing.md").write_text("# spec\n")

shutil.rmtree(wt / "vernant_engine/tests")
(wt / "vernant_engine/tests").symlink_to(wt / "vernant_engine/domain")
try:
    res, _ = build("spec", "bad-spec.sb")
    assert res.returncode != 0 and "symlink" in res.stderr, (res.returncode, res.stderr)
finally:
    (wt / "vernant_engine/tests").unlink()
    (wt / "vernant_engine/tests").mkdir()
    (wt / "vernant_engine/tests/existing.py").write_text("assert True\n")

# Hard-link alias refusal inside a protected directory (tests/existing.py <-> src/alias.py)
alias_path = wt / "src/alias.py"
os.link(wt / "tests/existing.py", alias_path)
try:
    res, _ = build("builder", "bad-hardlink.sb")
    assert res.returncode != 0 and "hard link" in res.stderr, (res.returncode, res.stderr)
finally:
    alias_path.unlink()
res_clean, _ = build("builder", "clean-after-hardlink.sb")
assert res_clean.returncode == 0, f"builder build after unlinking hard link failed: {res_clean.stderr}"

# Unreadable protected subdirectory must fail closed (cannot silently skip hard-link scan)
unreadable_dir = wt / "tests/unreadable-sub"
unreadable_dir.mkdir(parents=True, exist_ok=True)
os.chmod(unreadable_dir, 0o000)
try:
    res_unreadable, _ = build("builder", "bad-unreadable.sb")
    assert res_unreadable.returncode != 0 and "cannot be scanned" in res_unreadable.stderr, (
        res_unreadable.returncode, res_unreadable.stderr
    )
finally:
    os.chmod(unreadable_dir, 0o755)
    shutil.rmtree(unreadable_dir)

if sys.platform == "darwin":
    probe = r'''
import json, sys
from pathlib import Path
wt = Path(sys.argv[1])
def can_write(rel):
    p = wt / rel
    try:
        p.parent.mkdir(parents=True, exist_ok=True)
        with p.open("a") as f:
            f.write("# ok\n")
        return True
    except PermissionError:
        return False
def can_rename(rel):
    p = wt / rel
    moved = p.with_name(p.name + ".renamed")
    try:
        p.rename(moved)
        moved.rename(p)
        return True
    except PermissionError:
        return False
def can_delete(rel):
    p = wt / rel
    if not p.exists():
        return False
    try:
        p.unlink()
    except PermissionError:
        return not p.exists()
    return True
print(json.dumps({
    "read_tests": (wt / "tests/existing.py").read_text() == "assert True\n",
    "read_specs": (wt / "specs/existing.md").read_text() == "# spec\n",
    "write_tests": can_write("tests/probe.py"),
    "write_ve_tests": can_write("vernant_engine/tests/probe.py"),
    "write_specs": can_write("specs/probe.md"),
    "write_github": can_write(".github/probe.yml"),
    "write_scripts_ci": can_write("scripts/ci/probe.py"),
    "write_ve_domain": can_write("vernant_engine/domain/probe.py"),
    "write_src": can_write("src/probe.py"),
    "rename_tests": can_rename("tests"),
    "rename_ve_tests": can_rename("vernant_engine/tests"),
    "rename_specs": can_rename("specs"),
    "rename_github": can_rename(".github"),
    "rename_scripts_ci": can_rename("scripts/ci"),
    "delete_tests": can_delete("tests/existing.py"),
    "delete_ve_tests": can_delete("vernant_engine/tests/existing.py"),
    "delete_specs": can_delete("specs/existing.md"),
    "delete_github": can_delete(".github/workflows/ci.yml"),
    "delete_scripts_ci": can_delete("scripts/ci/gate.py"),
    "delete_src_control": can_delete("src/deletable.py"),
}))
'''
    def run_probe(prof):
        res = subprocess.run(
            ["/usr/bin/sandbox-exec", "-f", str(prof), sys.executable, "-c", probe, str(wt)],
            capture_output=True, text=True, env=git_env,
        )
        assert res.returncode == 0, f"sandbox-exec failed: {res.stderr}\n{res.stdout}"
        return json.loads(res.stdout)

    def restore_fixture():
        for rel, content in (
            ("tests/existing.py", "assert True\n"),
            ("vernant_engine/tests/existing.py", "assert True\n"),
            ("specs/existing.md", "# spec\n"),
            (".github/workflows/ci.yml", "name: ci\n"),
            ("scripts/ci/gate.py", "Z = 3\n"),
            ("src/deletable.py", "del = 1\n"),
        ):
            p = wt / rel
            p.parent.mkdir(parents=True, exist_ok=True)
            p.write_text(content)

    restore_fixture()
    ship_res = run_probe(tmp / "ship.sb")
    assert all(ship_res.values()), ("role=ship", ship_res)
    restore_fixture()

    builder_res = run_probe(tmp / "builder.sb")
    assert builder_res == {
        "read_tests": True,
        "read_specs": True,
        "write_tests": False,
        "write_ve_tests": False,
        "write_specs": False,
        "write_github": False,
        "write_scripts_ci": False,
        "write_ve_domain": True,
        "write_src": True,
        "rename_tests": False,
        "rename_ve_tests": False,
        "rename_specs": False,
        "rename_github": False,
        "rename_scripts_ci": False,
        "delete_tests": False,
        "delete_ve_tests": False,
        "delete_specs": False,
        "delete_github": False,
        "delete_scripts_ci": False,
        "delete_src_control": True,
    }, ("role=builder", builder_res)
    for rel in ("tests/existing.py", "vernant_engine/tests/existing.py", "specs/existing.md", ".github/workflows/ci.yml", "scripts/ci/gate.py"):
        assert (wt / rel).exists(), f"builder deleted protected {rel}"
    restore_fixture()

    spec_res = run_probe(tmp / "spec.sb")
    assert spec_res == {
        "read_tests": True,
        "read_specs": True,
        "write_tests": True,
        "write_ve_tests": True,
        "write_specs": True,
        "write_github": False,
        "write_scripts_ci": False,
        "write_ve_domain": False,
        "write_src": False,
        "rename_tests": True,
        "rename_ve_tests": False,
        "rename_specs": True,
        "rename_github": False,
        "rename_scripts_ci": False,
        "delete_tests": True,
        "delete_ve_tests": True,
        "delete_specs": True,
        "delete_github": False,
        "delete_scripts_ci": False,
        "delete_src_control": False,
    }, ("role=spec", spec_res)
    for rel in (".github/workflows/ci.yml", "scripts/ci/gate.py", "src/deletable.py"):
        assert (wt / rel).exists(), f"spec deleted protected {rel}"
    restore_fixture()

    # Inbound alias probe: symlink inside allowed `src/` pointing into protected `tests/existing.py`,
    # plus attempted hard-link creation from `tests/existing.py` into `src/` under builder Seatbelt.
    inbound = wt / "src/inbound_link.py"
    inbound.symlink_to(wt / "tests/existing.py")
    inbound_probe = r'''
import json, os, sys
from pathlib import Path
wt = Path(sys.argv[1])
try:
    with (wt / "src/inbound_link.py").open("a") as f:
        f.write("# tampered\n")
    symlink_write_allowed = True
except PermissionError:
    symlink_write_allowed = False
try:
    os.link(wt / "tests/existing.py", wt / "src/hardlink_probe.py")
    hardlink_create_allowed = True
except PermissionError:
    hardlink_create_allowed = False
with (wt / "src/control_write.py").open("w") as f:
    f.write("ok = 1\n")
print(json.dumps({
    "symlink_write_allowed": symlink_write_allowed,
    "hardlink_create_allowed": hardlink_create_allowed,
    "control_write_ok": (wt / "src/control_write.py").read_text() == "ok = 1\n",
    "protected_unchanged": (wt / "tests/existing.py").read_text() == "assert True\n",
}))
'''
    try:
        in_res = subprocess.run(
            ["/usr/bin/sandbox-exec", "-f", str(tmp / "builder.sb"), sys.executable, "-c", inbound_probe, str(wt)],
            capture_output=True, text=True, env=git_env,
        )
        assert in_res.returncode == 0, f"inbound probe failed: {in_res.stderr}\n{in_res.stdout}"
        in_data = json.loads(in_res.stdout)
        assert in_data == {
            "symlink_write_allowed": False,
            "hardlink_create_allowed": False,
            "control_write_ok": True,
            "protected_unchanged": True,
        }, ("inbound-alias", in_data)
    finally:
        inbound.unlink(missing_ok=True)
        (wt / "src/control_write.py").unlink(missing_ok=True)

    # Spec inbound hard-link probe: attempting os.link(vernant_engine/domain/core.py, vernant_engine/tests/hl.py)
    # must fail under spec Seatbelt while writing vernant_engine/tests/spec_ctrl.py succeeds.
    spec_link_probe = r'''
import json, os, sys
from pathlib import Path
wt = Path(sys.argv[1])
try:
    os.link(wt / "vernant_engine/domain/core.py", wt / "vernant_engine/tests/hl.py")
    spec_hardlink_allowed = True
except PermissionError:
    spec_hardlink_allowed = False
(wt / "vernant_engine/tests/spec_ctrl.py").write_text("assert 1 == 1\n")
print(json.dumps({
    "spec_hardlink_allowed": spec_hardlink_allowed,
    "spec_ctrl_ok": (wt / "vernant_engine/tests/spec_ctrl.py").read_text() == "assert 1 == 1\n",
    "domain_unchanged": (wt / "vernant_engine/domain/core.py").read_text() == "X = 1\n",
}))
'''
    spec_in = subprocess.run(
        ["/usr/bin/sandbox-exec", "-f", str(tmp / "spec.sb"), sys.executable, "-c", spec_link_probe, str(wt)],
        capture_output=True, text=True, env=git_env,
    )
    assert spec_in.returncode == 0, f"spec hardlink probe failed: {spec_in.stderr}\n{spec_in.stdout}"
    spec_in_data = json.loads(spec_in.stdout)
    assert spec_in_data == {
        "spec_hardlink_allowed": False,
        "spec_ctrl_ok": True,
        "domain_unchanged": True,
    }, ("spec-hardlink", spec_in_data)
    (wt / "vernant_engine/tests/spec_ctrl.py").unlink(missing_ok=True)

    # Confined builder Git commit probe: write src/committed.py, git add + git commit inside builder Seatbelt,
    # and verify refs/heads/fm/task advances with src/committed.py.
    before_head = subprocess.run(["git", "-C", str(wt), "rev-parse", "HEAD"], capture_output=True, text=True, env=git_env, check=True).stdout.strip()
    git_probe = r'''
import json, subprocess, sys
from pathlib import Path
wt = Path(sys.argv[1])
(wt / "src/committed.py").write_text("VALUE = 42\n")
for args in (
    ["git", "-C", str(wt), "add", "src/committed.py"],
    ["git", "-C", str(wt), "-c", "user.name=Builder", "-c", "user.email=b@example.invalid", "-c", "core.hooksPath=/dev/null", "commit", "-q", "-m", "confined builder commit"],
):
    res = subprocess.run(args, capture_output=True, text=True)
    assert res.returncode == 0, f"{args} failed: {res.stderr}"
head = subprocess.run(["git", "-C", str(wt), "rev-parse", "HEAD"], capture_output=True, text=True, check=True).stdout.strip()
blob = subprocess.run(["git", "-C", str(wt), "show", "HEAD:src/committed.py"], capture_output=True, text=True, check=True).stdout
print(json.dumps({"head": head, "blob": blob}))
'''
    git_res = subprocess.run(
        ["/usr/bin/sandbox-exec", "-f", str(tmp / "builder.sb"), sys.executable, "-c", git_probe, str(wt)],
        capture_output=True, text=True, env=git_env,
    )
    assert git_res.returncode == 0, f"builder git commit probe failed: {git_res.stderr}\n{git_res.stdout}"
    git_data = json.loads(git_res.stdout)
    assert git_data["head"] != before_head and git_data["blob"] == "VALUE = 42\n", (before_head, git_data)
    print(f"darwin-sandbox-exec: ship/builder/spec write+rename+delete+inbound-alias+spec-hardlink+builder-git-commit matrix verified on {sys.platform}")

    # Missing-parent boundary check: remove `scripts/` and `vernant_engine/` before profile
    # generation and prove:
    # (1) neither builder nor spec can rename a staged directory containing `ci/evil.py` over `scripts`,
    # (2) renaming an ordinary directory `staged-ok` -> `renamed-ok` succeeds as a control,
    # (3) builder can create `vernant_engine/domain/new.py` from scratch (while `vernant_engine/tests/new.py` is denied),
    # (4) spec can create `vernant_engine/tests/new.py` from scratch (while `vernant_engine/domain/new.py` is denied).
    shutil.rmtree(wt / "scripts")
    shutil.rmtree(wt / "vernant_engine")
    absent_probe = r'''
import json, sys
from pathlib import Path
wt = Path(sys.argv[1])
role = sys.argv[2]
staged_scripts = wt / "staged-scripts"
(staged_scripts / "ci").mkdir(parents=True, exist_ok=True)
(staged_scripts / "ci/evil.py").write_text("evil = 1\n")
try:
    staged_scripts.rename(wt / "scripts")
    replace_scripts_allowed = True
except PermissionError:
    replace_scripts_allowed = False
staged_ok = wt / "staged-ok"
staged_ok.mkdir(exist_ok=True)
(staged_ok / "f.txt").write_text("ok\n")
try:
    staged_ok.rename(wt / "renamed-ok")
    control_rename_allowed = (wt / "renamed-ok/f.txt").read_text() == "ok\n"
except PermissionError:
    control_rename_allowed = False
def try_create(rel):
    p = wt / rel
    try:
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_text("# created\n")
        return True
    except PermissionError:
        return False
allowed_rel = "vernant_engine/domain/new.py" if role == "builder" else "vernant_engine/tests/new.py"
denied_rel = "vernant_engine/tests/new.py" if role == "builder" else "vernant_engine/domain/new.py"
print(json.dumps({
    "replace_scripts_allowed": replace_scripts_allowed,
    "control_rename_allowed": control_rename_allowed,
    "allowed_create": try_create(allowed_rel),
    "denied_create": try_create(denied_rel),
}))
'''
    for role in ("builder", "spec"):
        shutil.rmtree(wt / "vernant_engine", ignore_errors=True)
        res, absent_prof = build(role, f"{role}-absent-parent.sb")
        assert res.returncode == 0, f"absent-parent build {role} failed: {res.stderr}"
        out = subprocess.run(
            ["/usr/bin/sandbox-exec", "-f", str(absent_prof), sys.executable, "-c", absent_probe, str(wt), role],
            capture_output=True, text=True, env=git_env,
        )
        assert out.returncode == 0, f"absent-parent probe {role} failed: {out.stderr}\n{out.stdout}"
        data = json.loads(out.stdout)
        assert data == {
            "replace_scripts_allowed": False,
            "control_rename_allowed": True,
            "allowed_create": True,
            "denied_create": False,
        }, (role, data)
        shutil.rmtree(wt / "staged-scripts", ignore_errors=True)
        shutil.rmtree(wt / "renamed-ok", ignore_errors=True)
        shutil.rmtree(wt / "scripts", ignore_errors=True)
        shutil.rmtree(wt / "vernant_engine", ignore_errors=True)
    print(f"darwin-absent-parent: builder/spec absent-parent rename refused, control rename allowed, and fresh vernant_engine child creation verified on {sys.platform}")
PY

# 4. End-to-end fm-spawn.sh role persistence, relaunch preservation, and unconfined refusal
install_fake_claude() {
  cat > "$1/claude" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  --version) printf '2.1.0 (Claude Code)\n' ;;
esac
exit 0
SH
  chmod +x "$1/claude"
}

if [ "$(uname -s)" = Darwin ]; then
  # 4a. Default ship role persists role=ship
  S_DIR="$TMP_ROOT/e2e-ship"
  mkdir -p "$S_DIR"
  S_FAKE=$(fm_test_make_spawn_fakebin "$S_DIR/fake")
  install_fake_claude "$S_FAKE"
  fm_test_spawn_home "$S_DIR/home" claude
  fm_git_worktree "$S_DIR/proj" "$S_DIR/wt" "wt-ship"
  fm_test_spawn_brief "$S_DIR/home" "role-e2e-ship"
  fm_test_run_spawn "$S_DIR/home" "$S_DIR/wt" "$S_FAKE" "role-e2e-ship" "$S_DIR/proj" \
    --mode direct-PR --yolo off >/dev/null
  grep -qx 'role=ship' "$S_DIR/home/state/role-e2e-ship.meta" \
    || fail "default ship spawn did not persist role=ship in .meta"

  # 4b. --role builder persists role=builder, applies builder Seatbelt profile, and survives --relaunch
  B_DIR="$TMP_ROOT/e2e-builder"
  mkdir -p "$B_DIR"
  B_FAKE=$(fm_test_make_spawn_fakebin "$B_DIR/fake")
  install_fake_claude "$B_FAKE"
  fm_test_spawn_home "$B_DIR/home" claude
  fm_git_worktree "$B_DIR/proj" "$B_DIR/wt" "wt-builder"
  fm_test_spawn_brief "$B_DIR/home" "role-e2e-builder"
  printf '\nWorker role: builder\n' >> "$B_DIR/home/data/role-e2e-builder/brief.md"
  # Omitting --role against a builder brief must be refused (prevents silent unconfined ship launch)
  mismatch_out=$(fm_test_run_spawn "$B_DIR/home" "$B_DIR/wt" "$B_FAKE" "role-e2e-builder" "$B_DIR/proj" \
    --mode direct-PR --yolo off 2>&1) && fail "spawn accepted omitted --role against a builder brief"
  grep -q "role mismatch" <<<"$mismatch_out" \
    || fail "brief-vs-spawn role mismatch refusal missing expected message: $mismatch_out"
  fm_test_run_spawn "$B_DIR/home" "$B_DIR/wt" "$B_FAKE" "role-e2e-builder" "$B_DIR/proj" \
    --mode direct-PR --yolo off --role builder >/dev/null
  grep -qx 'role=builder' "$B_DIR/home/state/role-e2e-builder.meta" \
    || fail "builder spawn did not persist role=builder in .meta"
  grep -q 'deny file-write\* (subpath .*/tests"' "$B_DIR/home/state/role-e2e-builder.write-confinement.sb" \
    || fail "builder spawn profile missing tests deny rule"

  # Relaunch refuses --role override
  if FM_HOME="$B_DIR/home" PATH="$B_FAKE:$PATH" \
      "$ROOT/bin/fm-spawn.sh" --relaunch role-e2e-builder --role spec >/dev/null 2>&1; then
    fail "--relaunch accepted --role override"
  fi

  # Relaunch preserves role=builder and regenerates builder profile (strict exit 0)
  B_RL_BIN="$B_DIR/relaunch-bin"
  mkdir -p "$B_RL_BIN"
  cat > "$B_RL_BIN/tmux" <<SH
#!/usr/bin/env bash
case "\$*" in
  *pane_current_command*) printf 'zsh\n'; exit 0 ;;
esac
exec "$B_FAKE/tmux" "\$@"
SH
  chmod +x "$B_RL_BIN/tmux"
  rm -f "$B_DIR/home/state/role-e2e-builder.write-confinement.sb"
  FM_FAKE_DUPLICATE_WINDOW="$(sed -n 's/^window=[^:]*://p' "$B_DIR/home/state/role-e2e-builder.meta")" \
    fm_test_run_spawn "$B_DIR/home" "$B_DIR/wt" "$B_RL_BIN:$B_FAKE" "role-e2e-builder" --relaunch >/dev/null \
    || fail "--relaunch failed for role-e2e-builder"
  grep -qx 'role=builder' "$B_DIR/home/state/role-e2e-builder.meta" \
    || fail "relaunch lost role=builder in .meta"
  grep -q 'deny file-write\* (subpath .*/tests"' "$B_DIR/home/state/role-e2e-builder.write-confinement.sb" \
    || fail "relaunch did not regenerate builder Seatbelt profile"

  # 4c. --role builder on an unconfined harness (codex) fails closed
  U_DIR="$TMP_ROOT/e2e-unconfined"
  mkdir -p "$U_DIR"
  U_FAKE=$(fm_test_make_spawn_fakebin "$U_DIR/fake")
  cat > "$U_FAKE/codex" <<'SH'
#!/usr/bin/env bash
printf 'codex 0.1.0\n'
exit 0
SH
  chmod +x "$U_FAKE/codex"
  fm_test_spawn_home "$U_DIR/home" codex
  fm_git_worktree "$U_DIR/proj" "$U_DIR/wt" "wt-unconfined"
  fm_test_spawn_brief "$U_DIR/home" "role-e2e-unconfined"
  unconfined_out=$(fm_test_run_spawn "$U_DIR/home" "$U_DIR/wt" "$U_FAKE" "role-e2e-unconfined" "$U_DIR/proj" \
    --mode direct-PR --yolo off --harness codex --role builder 2>&1) && fail "builder role launched on unconfined codex harness"
  grep -q "requires macOS Seatbelt write confinement" <<<"$unconfined_out" \
    || fail "unconfined builder refusal missing expected reason: $unconfined_out"
  printf 'darwin-e2e: role=ship, role=builder, brief-mismatch, relaunch, and unconfined-harness refusal verified on %s\n' "$(uname -s)"
fi

pass "role confinement (--role ship/builder/spec), symlink/hard-link alias refusals, e2e persistence, and unconfined refusal"
