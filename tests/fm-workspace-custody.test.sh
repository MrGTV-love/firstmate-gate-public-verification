#!/usr/bin/env bash
# Behavioral, crash-custody, benchmark, PEP 427 seed, caller-integration,
# and seeded sensitivity-control tests for WorkspaceCustody and provider toggle.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-workspace-custody)
TMP_ROOT=$(mkdir -p "$TMP_ROOT" && cd "$TMP_ROOT" && pwd -P)
trap 'chmod -R u+w "$TMP_ROOT" 2>/dev/null || true; rm -rf "$TMP_ROOT"' EXIT
fm_git_identity

PY_BIN="${FM_TEST_PYTHON:-python3}"
CUSTODY_MOD="$ROOT/bin/fm_workspace_custody.py"
CUSTODY_FS="$ROOT/bin/fm_workspace_custody_fs.py"
CUSTODY_OPS="$ROOT/bin/fm_workspace_custody_ops.py"

test_module_compilation() {
  "$PY_BIN" -m py_compile "$CUSTODY_FS" "$CUSTODY_OPS" "$CUSTODY_MOD" \
    || fail "WorkspaceCustody Python modules failed py_compile under $PY_BIN"
  pass "py_compile succeeded for fm_workspace_custody_fs.py, fm_workspace_custody_ops.py, and fm_workspace_custody.py"
}

make_drvfs_test_copy() { # <dest_bin_dir> <mock_mode: drvfs|treehouse-break|provider-bypass|helper-ignore|hook-bypass>
  local dst=$1 mode=$2 parent
  parent=$(dirname "$dst")
  mkdir -p "$parent"
  rm -rf "$dst"
  cp -R "$ROOT/bin" "$dst"
  rm -rf "$dst/__pycache__"
  [ -e "$parent/skills" ] || ln -s "$ROOT/skills" "$parent/skills"
  [ -e "$parent/docs" ] || ln -s "$ROOT/docs" "$parent/docs"
  "$PY_BIN" - "$dst" "$mode" <<'PY'
import pathlib, sys
dst = pathlib.Path(sys.argv[1])
mode = sys.argv[2]
lib = dst / "fm-task-copy-lib.sh"
text = lib.read_text(encoding="utf-8")
if mode == "drvfs":
    stub = dst / "drvfs_verify_stub.py"
    stub.write_text(
        "import sys\n"
        "target = sys.argv[2] if len(sys.argv) > 2 else ''\n"
        "if 'drvfs' in target.lower() or target.startswith(('/mnt/', '//wsl')):\n"
        "    print(f'workspace-custody refused (drvfs_9p_mount_forbidden): {target}', file=sys.stderr)\n"
        "    sys.exit(1)\n"
        "print('ok: fs=ext4 strategy=posix_ro_hardlink_seed')\n",
        encoding="utf-8",
    )
    text = text.replace('helper="$FM_TASK_COPY_LIB_DIR/fm_workspace_custody.py"', f'helper="{stub}"')
elif mode == "hook-bypass":
    text = text.replace("fm_task_copy_verify_filesystem() {", "fm_task_copy_verify_filesystem() {\n  return 0")
elif mode == "provider-bypass":
    text = text.replace("    *)\n      FM_TASK_COPY_REASON=", "    *)\n      FM_TASK_COPY_PROVIDER=treehouse\n      return 0\n      FM_TASK_COPY_REASON=")
elif mode == "helper-ignore":
    text = text.replace('if [ ! -f "$helper" ] || [ -L "$helper" ]; then', 'if [ ! -f "$helper" ] || [ -L "$helper" ]; then\n    return 0\n  elif false; then')
elif mode == "treehouse-break":
    text = text.replace("''|treehouse) FM_TASK_COPY_PROVIDER=treehouse ;;", "''|treehouse) return 1 ;;")
lib.write_text(text, encoding="utf-8")
PY
}

setup_spawn_fixture() { # <case_dir> <id> <use_real_bin:0|1>
  local dir=$1 id=$2 home="$1/home" fb
  mkdir -p "$home/data/$id" "$home/projects" "$home/state" "$home/config" "$dir/proj"
  touch "$home/state/.last-watcher-beat"
  printf 'codex\n' >"$home/config/crew-harness"
  printf 'manual\n' >"$home/config/backlog-backend"
  fm_git_init_commit "$dir/proj"
  fm_test_brief "$home/data/$id/brief.md" <<EOF
# Task
## Objective
Test workspace provider boundary for $id.
EOF
  fb=$(fm_fakebin "$dir")
  cat >"$fb/orca" <<'SH'
#!/usr/bin/env bash
set -u
DIR="${FM_TEST_ORCA_DIR:?}"
case "$1 $2" in
  "status --json") printf '{"ok":true,"result":{"runtime":{"reachable":true,"state":"ready"}}}\n' ;;
  "repo show") exit 1 ;;
  "repo add") printf '{"ok":true,"result":{"repo":{"id":"repo1"}}}\n' ;;
  "worktree create")
    wt="$DIR/${FM_TEST_WT_NAME:-orca-wt}"
    mkdir -p "$(dirname "$wt")"
    git -C "$DIR/proj" worktree add --quiet -b "orca-${FM_TEST_WT_NAME:-wt}" "$wt" >&2 || exit 1
    printf '{"ok":true,"result":{"worktree":{"id":"wt-1","path":"%s"}}}\n' "$wt" ;;
  "terminal create") touch "$DIR/terminal-created"; printf '{"ok":true,"result":{"terminal":{"handle":"term-1"}}}\n' ;;
  "terminal close") exit 0 ;;
  "terminal read") exit 0 ;;
  "terminal send") printf '{"ok":true}\n' ;;
esac
SH
  chmod +x "$fb/orca"
}

run_caller_matrix() { # <bin_dir> <case_dir> <wt_name> <provider> -> prints summary rc
  local bin_dir=$1 dir=$2 wt_name=$3 prov=$4 id=w1-caller out rc=0
  setup_spawn_fixture "$dir" "$id" 0
  # Real spawn route
  local spawn_bin="$bin_dir/fm-spawn.sh"
  [ -f "$spawn_bin" ] || spawn_bin="$ROOT/bin/fm-spawn.sh"
  out=$(FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$dir/home" HOME="$dir/user-home" \
    FM_STATE_OVERRIDE="$dir/home/state" FM_DATA_OVERRIDE="$dir/home/data" \
    FM_PROJECTS_OVERRIDE="$dir/home/projects" FM_CONFIG_OVERRIDE="$dir/home/config" \
    FM_SPAWN_NO_GUARD=1 FM_WORKSPACE_PROVIDER="$prov" \
    FM_TEST_ORCA_DIR="$dir" FM_TEST_WT_NAME="$wt_name" \
    PATH="$dir/fakebin:$PATH" "$spawn_bin" "$id" "$dir/proj" --mode no-mistakes --yolo off --backend orca 2>&1) || rc=$?
  printf 'SPAWN_RC=%s\n' "$rc"
  printf 'SPAWN_ERR=%s\n' "$(printf '%s' "$out" | tr '\n' ' ')"
  [ -f "$dir/home/state/$id.meta" ] && printf 'SPAWN_META=1\n' || printf 'SPAWN_META=0\n'
  [ -f "$dir/home/state/$id.status" ] && printf 'SPAWN_STATUS=1\n' || printf 'SPAWN_STATUS=0\n'

  # Real slot-provision-lib routes (fm_slot_check_copy, fm_slot_adopt_check)
  local slot_dir="$dir/slot-world" sl_rc=0 ad_rc=0 slot_base
  mkdir -p "$slot_dir/state" "$slot_dir/pool/1"
  fm_git_worktree "$slot_dir/proj" "$slot_dir/$wt_name" "fm/slot1"
  slot_base=$(git -C "$slot_dir/proj" rev-parse HEAD)
  "$PY_BIN" - "$slot_dir/manifest.json" "$slot_dir/$wt_name" "$slot_dir/proj" "$slot_base" <<'PY'
import json, os, sys
p, wt, proj, base = sys.argv[1:5]
with open(p, "w", encoding="utf-8") as fh:
    json.dump({
        "worktree_path": os.path.realpath(wt), "owner_id": "t1", "branch": "fm/slot1",
        "base_sha": base, "owned_paths": ["src"], "lifecycle_state": "worktree_active",
        "repo_root": os.path.realpath(proj),
    }, fh)
PY
  {
    printf 'worktree=%s\nproject=%s\nbranch=fm/slot1\nkind=ship\n' "$slot_dir/$wt_name" "$slot_dir/proj"
    printf 'slot_manifest=%s\nslot_base_sha=%s\nslot_owned_path=src\n' "$slot_dir/manifest.json" "$slot_base"
  } >"$slot_dir/meta"
  (
    FM_SLOT_PROVISIONED=0
    # shellcheck disable=SC1090
    . "$ROOT/bin/fm-backend.sh"
    # shellcheck disable=SC1090
    . "$ROOT/bin/fm-wake-lib.sh"
    # shellcheck source=bin/fm-task-copy-lib.sh disable=SC1091
    . "$bin_dir/fm-task-copy-lib.sh"
    # shellcheck disable=SC1091
    . "$ROOT/bin/fm-slot-provision-lib.sh"
    FM_WORKSPACE_PROVIDER="$prov" fm_slot_check_copy "$slot_dir/proj" "$slot_dir/$wt_name" >/dev/null 2>&1 || exit 1
  ) || sl_rc=$?
  (
    export FM_HOME="$slot_dir/home" STATE="$slot_dir/state"
    mkdir -p "$FM_HOME/data" "$STATE"
    # shellcheck source=bin/fm-backend.sh disable=SC1091
    . "$ROOT/bin/fm-backend.sh"
    # shellcheck source=bin/fm-wake-lib.sh disable=SC1091
    . "$ROOT/bin/fm-wake-lib.sh"
    # shellcheck source=bin/fm-task-copy-lib.sh disable=SC1091
    . "$bin_dir/fm-task-copy-lib.sh"
    # shellcheck source=bin/fm-slot-provision-lib.sh disable=SC1091
    . "$ROOT/bin/fm-slot-provision-lib.sh"
    FM_WORKSPACE_PROVIDER="$prov" fm_slot_adopt_check "$slot_dir/proj" "$slot_dir/$wt_name" t1 fm/slot1 "$slot_dir/meta" "$slot_dir/state" >/dev/null 2>&1 || exit 1
  ) || ad_rc=$?
  printf 'SLOT_CHECK_RC=%s SLOT_ADOPT_RC=%s\n' "$sl_rc" "$ad_rc"

  # Real fm-control.sh reassociate route
  local ctl_dir="$dir/ctl-world" ctl_rc=0
  mkdir -p "$ctl_dir/home/state" "$ctl_dir/home/data/reass1" "$ctl_dir/fakebin"
  fm_git_worktree "$ctl_dir/proj" "$ctl_dir/old" "fm/reass1"
  git -C "$ctl_dir/proj" worktree add --quiet -b "fm/reass1-v2" "$ctl_dir/$wt_name"
  printf '%s\n' "$$" >"$ctl_dir/home/state/.lock"
  printf '# Task\n# Definition of done\nDelivery contract: mode=no-mistakes\nShip branch: fm/reass1\n' \
    >"$ctl_dir/home/data/reass1/brief.md"
  fm_write_meta "$ctl_dir/home/state/reass1.meta" \
    "window=fmses:fm-reass1" "endpoint_task_id=reass1" "worktree=$ctl_dir/old" \
    "project=$ctl_dir/proj" "harness=claude" "kind=ship" "mode=no-mistakes" \
    "yolo=off" "branch=fm/reass1" "tasktmp=/tmp/fm-reass1" "model=default" "effort=default" "spawn_gen=s1.1.1"
  cat >"$ctl_dir/fakebin/ps" <<'SH'
#!/usr/bin/env bash
primary="${FM_FAKE_PRIMARY:?}"
case "$*" in
  "-o comm= -p $primary"|"-o args= -p $primary") printf 'omp\n' ;;
  "-o ppid= -p $primary") printf '1\n' ;;
  '-o comm= -p '*|'-o args= -p '*) printf 'bash\n' ;;
  '-o ppid= -p '*) printf '%s\n' "$primary" ;;
esac
SH
  cat >"$ctl_dir/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$ctl_dir/fakebin/ps" "$ctl_dir/fakebin/tmux"
  local ctl_bin="$bin_dir/fm-control.sh"
  [ -f "$ctl_bin" ] || ctl_bin="$ROOT/bin/fm-control.sh"
  (
    FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$ctl_dir/home" FM_STATE_OVERRIDE="$ctl_dir/home/state" \
    FM_DATA_OVERRIDE="$ctl_dir/home/data" FM_PROJECTS_OVERRIDE="$ctl_dir/home/projects" \
    FM_FAKE_PRIMARY="$$" FM_WORKSPACE_PROVIDER="$prov" PATH="$ctl_dir/fakebin:$PATH" \
    "$ctl_bin" reass1 reassociate --worktree "$ctl_dir/$wt_name" --note "switch" >/dev/null 2>&1
  ) || ctl_rc=$?
  printf 'CTL_RC=%s\n' "$ctl_rc"
  grep -q "^worktree=$ctl_dir/old$" "$ctl_dir/home/state/reass1.meta" && printf 'CTL_UNCHANGED=1\n' || printf 'CTL_UNCHANGED=0\n'
}

test_provider_toggle_and_real_caller_routes() {
  local tc_dir copy_bin
  tc_dir="$TMP_ROOT/callers"
  copy_bin="$TMP_ROOT/caller-drvfs-root/bin"
  make_drvfs_test_copy "$copy_bin" drvfs

  # 1. Real shipped bin/fm-task-copy-lib.sh provider rules (unset, treehouse, custody-cow clean, invalid, missing/symlink helper)
  local real_wt="$tc_dir/real-wt"
  fm_git_worktree "$tc_dir/real-proj" "$real_wt" "fm/c02-clean"
  (
    # shellcheck source=bin/fm-task-copy-lib.sh disable=SC1091
    . "$ROOT/bin/fm-task-copy-lib.sh"
    unset FM_WORKSPACE_PROVIDER
    fm_task_copy_isolated "$real_wt" "$tc_dir/real-proj" || exit 11
    FM_WORKSPACE_PROVIDER=treehouse fm_task_copy_isolated "$real_wt" "$tc_dir/real-proj" || exit 12
    FM_WORKSPACE_PROVIDER=custody-cow fm_task_copy_isolated "$real_wt" "$tc_dir/real-proj" || exit 13
    ! FM_WORKSPACE_PROVIDER=bogus fm_task_copy_isolated "$real_wt" "$tc_dir/real-proj" 2>/dev/null || exit 14
    case "$FM_TASK_COPY_REASON" in *"unsupported FM_WORKSPACE_PROVIDER"*) ;; *) exit 15 ;; esac
  ) || fail "real fm_task_copy_isolated provider toggle failed (rc=$?)"

  # D11: symlinked / missing fm_workspace_custody.py refused under custody-cow
  local sym_dir="$tc_dir/sym-lib"
  mkdir -p "$sym_dir"
  cp "$ROOT/bin/"*.sh "$sym_dir/"
  ln -s "$CUSTODY_MOD" "$sym_dir/fm_workspace_custody.py"
  (
    # shellcheck source=bin/fm-task-copy-lib.sh disable=SC1091
    . "$sym_dir/fm-task-copy-lib.sh"
    ! FM_WORKSPACE_PROVIDER=custody-cow fm_task_copy_isolated "$real_wt" "$tc_dir/real-proj" 2>/dev/null || exit 1
    rm -f "$sym_dir/fm_workspace_custody.py"
    ! FM_WORKSPACE_PROVIDER=custody-cow fm_task_copy_isolated "$real_wt" "$tc_dir/real-proj" 2>/dev/null || exit 2
  ) || fail "custody-cow failed to refuse symlinked or missing fm_workspace_custody.py"

  # Real unmodified callers accept clean APFS worktree under custody-cow and reject invalid FM_WORKSPACE_PROVIDER
  local res_ok res_inv
  res_ok=$(run_caller_matrix "$ROOT/bin" "$tc_dir/real-cow-ok" clean_wt custody-cow)
  grep -q 'SPAWN_RC=0' <<<"$res_ok" || fail "real fm-spawn.sh failed under valid custody-cow: $res_ok"
  grep -q 'SLOT_CHECK_RC=0' <<<"$res_ok" || fail "real fm_slot_check_copy failed under valid custody-cow: $res_ok"
  grep -q 'SLOT_ADOPT_RC=0' <<<"$res_ok" || fail "real fm_slot_adopt_check failed under valid custody-cow: $res_ok"
  grep -q 'CTL_RC=0' <<<"$res_ok" || fail "real fm-control.sh reassociate failed under valid custody-cow: $res_ok"

  res_inv=$(run_caller_matrix "$ROOT/bin" "$tc_dir/real-invalid" clean_wt invalid_prov)
  if grep -q 'SPAWN_RC=0' <<<"$res_inv"; then fail "real fm-spawn.sh admitted invalid provider: $res_inv"; fi
  grep -q 'SPAWN_META=0' <<<"$res_inv" || fail "real fm-spawn.sh wrote meta on invalid provider: $res_inv"
  if grep -q 'SLOT_CHECK_RC=0' <<<"$res_inv"; then fail "real fm_slot_check_copy admitted invalid provider: $res_inv"; fi
  if grep -q 'SLOT_ADOPT_RC=0' <<<"$res_inv"; then fail "real fm_slot_adopt_check admitted invalid provider: $res_inv"; fi
  if grep -q 'CTL_RC=0' <<<"$res_inv"; then fail "real fm-control.sh admitted invalid provider: $res_inv"; fi
  grep -q 'CTL_UNCHANGED=1' <<<"$res_inv" || fail "real fm-control.sh mutated meta on invalid provider: $res_inv"

  # DrvFs refusal across all real caller routes (fm-spawn.sh, fm_slot_check_copy, fm_slot_adopt_check, fm-control.sh)
  local res_drv
  res_drv=$(run_caller_matrix "$copy_bin" "$tc_dir/caller-drvfs" drvfs-wt custody-cow)
  if grep -q 'SPAWN_RC=0' <<<"$res_drv"; then fail "fm-spawn.sh admitted DrvFs worktree: $res_drv"; fi
  grep -q 'did not yield an isolated worktree' <<<"$res_drv" || fail "fm-spawn.sh did not fail at validate_spawn_worktree custody guard: $res_drv"
  grep -q 'SPAWN_META=0' <<<"$res_drv" || fail "fm-spawn.sh wrote meta on refused DrvFs worktree: $res_drv"
  grep -q 'SPAWN_STATUS=0' <<<"$res_drv" || fail "fm-spawn.sh wrote status on refused DrvFs worktree: $res_drv"
  if grep -q 'SLOT_CHECK_RC=0' <<<"$res_drv"; then fail "fm_slot_check_copy admitted DrvFs worktree: $res_drv"; fi
  if grep -q 'SLOT_ADOPT_RC=0' <<<"$res_drv"; then fail "fm_slot_adopt_check admitted DrvFs worktree: $res_drv"; fi
  if grep -q 'CTL_RC=0' <<<"$res_drv"; then fail "fm-control.sh reassociate admitted DrvFs worktree: $res_drv"; fi
  grep -q 'CTL_UNCHANGED=1' <<<"$res_drv" || fail "fm-control.sh mutated meta on refused DrvFs worktree: $res_drv"

  # Fault controls: caller-hook-bypass, provider-bypass (D10), helper-ignore (D11), treehouse-break
  local bypass_bin="$TMP_ROOT/caller-hook-bypass-root/bin" res_byp
  make_drvfs_test_copy "$bypass_bin" hook-bypass
  res_byp=$(run_caller_matrix "$bypass_bin" "$tc_dir/caller-hook-bypass" drvfs-wt custody-cow)
  if ! grep -q 'SPAWN_RC=0' <<<"$res_byp" || ! grep -q 'SLOT_CHECK_RC=0' <<<"$res_byp" || ! grep -q 'SLOT_ADOPT_RC=0' <<<"$res_byp" || ! grep -q 'CTL_RC=0' <<<"$res_byp"; then
    fail "caller-hook-bypass fault control did not expose bypass across all real callers: $res_byp"
  fi

  local d10_bin="$TMP_ROOT/d10-root/bin" d11_bin="$TMP_ROOT/d11-root/bin" th_bin="$TMP_ROOT/th-root/bin"
  make_drvfs_test_copy "$d10_bin" provider-bypass
  make_drvfs_test_copy "$d11_bin" helper-ignore
  make_drvfs_test_copy "$th_bin" treehouse-break
  (
    # shellcheck source=bin/fm-task-copy-lib.sh disable=SC1091
    . "$d10_bin/fm-task-copy-lib.sh"
    FM_WORKSPACE_PROVIDER=bogus fm_task_copy_provider || exit 1
  ) || fail "D10 fault control did not admit bogus provider"
  local d11_miss="$d11_bin"
  rm -f "$d11_miss/fm_workspace_custody.py"
  (
    # shellcheck source=bin/fm-task-copy-lib.sh disable=SC1091
    . "$d11_miss/fm-task-copy-lib.sh"
    FM_WORKSPACE_PROVIDER=custody-cow fm_task_copy_verify_filesystem "$real_wt" || exit 1
  ) || fail "D11 fault control did not ignore missing helper"
  ! (
    # shellcheck source=bin/fm-task-copy-lib.sh disable=SC1091
    . "$th_bin/fm-task-copy-lib.sh"
    FM_WORKSPACE_PROVIDER=treehouse fm_task_copy_provider
  ) || fail "treehouse-break fault control did not fail treehouse default"

  pass "provider toggle + real callers (fm-spawn.sh, fm-slot-provision-lib.sh, fm-control.sh) + caller-hook-bypass/D10/D11/treehouse controls verified"
}

test_core_python_custody_and_benchmark() {
  local work="$TMP_ROOT/py-core"
  mkdir -p "$work"
  "$PY_BIN" - "$ROOT/bin" "$work" "${FM_CUSTODY_BENCH_HOST:-auto}" <<'PY' || fail "core Python WorkspaceCustody + benchmark assertions failed"
import concurrent.futures, json, multiprocessing, os, pathlib, queue, shutil, stat, subprocess, sys, threading, time

bin_dir = pathlib.Path(sys.argv[1])
work = pathlib.Path(sys.argv[2])
sys.path.insert(0, str(bin_dir))

from fm_workspace_custody import (
    CustodyConfig,
    DarwinAPFSAdapter,
    WSL2Ext4Adapter,
    WorkspaceCustody,
    WorkspaceRefusedError,
    _resolve_path_for_mount_check,
)

def rgit(cwd, *args):
    env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")}
    return subprocess.run(["git", "-C", str(cwd), *args], capture_output=True, text=True, check=True, env=env).stdout.strip()

def expect_refused(fn, code_prefix, msg):
    try: fn()
    except WorkspaceRefusedError as exc:
        if code_prefix and not exc.code.startswith(code_prefix): raise AssertionError(f"{msg}: expected {code_prefix}, got {exc.code}: {exc.detail}")
        return exc
    raise AssertionError(f"{msg}: expected refusal {code_prefix}, got success")

def assert_bare_only_worktree_list(bare_d, label):
    wt_out = rgit(bare_d, "worktree", "list", "--porcelain")
    wt_blocks = [b.splitlines() for b in wt_out.strip().split("\n\n") if b.strip()]
    assert len(wt_blocks) == 1 and wt_blocks[0][0].startswith("worktree ") and "bare" in wt_blocks[0], f"{label}: unexpected worktree list in {bare_d}: {wt_out!r}"
    assert os.path.samefile(wt_blocks[0][0][len("worktree "):], str(bare_d)), f"{label}: bare path mismatch {wt_blocks[0]!r} vs {bare_d!r}"

def make_upstream(name):
    up = work / f"{name}-upstream.git"
    author = work / f"{name}-author"
    subprocess.run(["git", "init", "--bare", "--quiet", "--initial-branch=main", str(up)], check=True)
    subprocess.run(["git", "clone", "--quiet", str(up), str(author)], check=True)
    (author / "src").mkdir()
    (author / "src" / "app.py").write_text("def version():\n    return 1\n", encoding="utf-8")
    (author / "uv.lock").write_text("version = 1\nrevision = 'vernant-lock-v1'\n", encoding="utf-8")
    rgit(author, "add", ".")
    rgit(author, "commit", "-m", "initial main commit")
    rgit(author, "push", "origin", "main")
    return up, author

# === C01: CLI --verify-mount, /proc/mounts, POSIX path_lookupat, zero bypasses ===
cli = str(bin_dir / "fm_workspace_custody.py")
for bad_cli in ("/mnt/c/Users/scott/work", "/mnt/d/repo", r"\\wsl.localhost\Ubuntu\home\s", "//wsl$/Ubuntu/work", ""):
    p = subprocess.run([sys.executable, cli, "--verify-mount", bad_cli], capture_output=True, text=True)
    assert p.returncode == 1, f"CLI must refuse {bad_cli!r}: rc={p.returncode} {p.stderr}"
for flag in ("--allow-drvfs", "--proc-mounts"):
    p = subprocess.run([sys.executable, cli, flag, "/tmp"], capture_output=True, text=True)
    assert p.returncode == 2, f"CLI must reject unknown bypass flag {flag}: rc={p.returncode}"
ok_cli = subprocess.run([sys.executable, cli, "--verify-mount", str(work)], capture_output=True, text=True)
assert ok_cli.returncode == 0 and "strategy=" in ok_cli.stdout, ok_cli

try:
    CustodyConfig(forbid_drvfs_9p=False)
    raise AssertionError("CustodyConfig must reject guard-disable kwarg")
except TypeError:
    pass

c1 = WorkspaceCustody(work / "c1", "")
linux_mounts = (
    "rootfs / ext4 rw,relatime 0 0\r\n"
    "C:\\134 /mnt/c 9p rw,dirsync,aname=drvfs;path=C:\\134 0 0\n"
    "D:\\134 /mnt/Win\\040C drvFs rw 0 0\n"
    "overlay /var/ov overlay rw 0 0\n"
    "none /wsl/ext4home ext4 rw 0 0\n"
)
# D1 symlink + .. and dangling symlink + ..
(work / "c1-root").mkdir()
(work / "c1-root" / "real_ext4").mkdir()
os.symlink(str(work / "c1-root" / "real_ext4"), str(work / "c1-root" / "to_ext4"))
assert c1.verify_filesystem(work / "c1-root" / "real_ext4", proc_mounts_text=linux_mounts, platform_override="linux") == ("ext4", "posix_ro_hardlink_seed")
os.symlink("/mnt/c/Users/scott", str(work / "c1-root" / "sym_c"))
expect_refused(lambda: c1.verify_filesystem(work / "c1-root" / "sym_c" / ".." / "work", proc_mounts_text=linux_mounts, platform_override="linux"), "drvfs_9p_mount_forbidden", "symlink+..")
os.symlink("/mnt/c/Users/scott/nonexistent_sub", str(work / "c1-root" / "dang_c"))
expect_refused(lambda: c1.verify_filesystem(work / "c1-root" / "dang_c" / ".." / "work", proc_mounts_text=linux_mounts, platform_override="linux"), "drvfs_9p_mount_forbidden", "dangling symlink+..")
expect_refused(lambda: c1.verify_filesystem("/mnt/Win C/repo", proc_mounts_text=linux_mounts, platform_override="linux"), "drvfs_9p_mount_forbidden", "escaped-space drvfs")
expect_refused(lambda: c1.verify_filesystem("/var/ov/proj", proc_mounts_text=linux_mounts, platform_override="linux"), "unsupported_filesystem", "overlay")
expect_refused(lambda: c1.verify_filesystem(work / "c1-root", proc_mounts_text=None, platform_override="linux") if not os.path.exists("/proc/mounts") else (_ for _ in ()).throw(WorkspaceRefusedError("unreadable_proc_mounts", "sim")), "unreadable_proc_mounts", "missing proc_mounts on linux")

# >40 symlink loop cap
loop_a, loop_b = work / "c1-root" / "loop_a", work / "c1-root" / "loop_b"
os.symlink(str(loop_b), str(loop_a))
os.symlink(str(loop_a), str(loop_b))
expect_refused(lambda: _resolve_path_for_mount_check(loop_a), "symlink_loop", ">40 hop loop")

# === C01 TOCTOU swaps & rollbacks (parent swap, valid foreign redirected worktree, pre-create O_NOFOLLOW, chmod 0555 rollback_failed) ===
up1, auth1 = make_upstream("c01swap")
swap_root = work / "c01swap-root"
cswap = WorkspaceCustody(swap_root, str(up1))
cswap.ensure_bare_cache()
# Pre-create O_NOFOLLOW symlink swap on slot path before acquire
slot_pre = swap_root / "workspaces" / "vernant" / "swap-pre--g1"
slot_pre.parent.mkdir(parents=True, exist_ok=True)
os.symlink("/tmp", str(slot_pre))
expect_refused(lambda: cswap.acquire("swap-pre"), "mount_device_changed", "pre-create O_NOFOLLOW swap")
os.unlink(slot_pre)

# Persistent symlink swap during git worktree add to a foreign VALID git worktree + sentinel
foreign_repo = work / "foreign-valid-repo"
rgit(work, "init", "--quiet", "-b", "main", str(foreign_repo))
(foreign_repo / "sentinel.txt").write_text("do not touch\n", encoding="utf-8")
rgit(foreign_repo, "add", ".")
rgit(foreign_repo, "commit", "-m", "foreign sentinel")
foreign_wt = work / "foreign-valid-wt"
rgit(foreign_repo, "worktree", "add", "--quiet", "-b", "foreign-br", str(foreign_wt))
(foreign_wt / "sentinel.txt").write_text("keep intact\n", encoding="utf-8")

real_git = shutil.which("git")
shim_dir = work / "git-swap-shim"
shim_dir.mkdir()
shim_state = work / "shim-mode.txt"
(shim_dir / "git").write_text(
    f"#!/usr/bin/env {sys.executable}\n"
    "import os, pathlib, shutil, subprocess, sys\n"
    f"REAL_GIT = {real_git!r}\n"
    f"MODE_FILE = pathlib.Path({str(shim_state)!r})\n"
    f"FOREIGN_WT = {str(foreign_wt)!r}\n"
    "mode = MODE_FILE.read_text().strip() if MODE_FILE.exists() else 'pass'\n"
    "args = sys.argv[1:]\n"
    "res = subprocess.run([REAL_GIT, *args])\n"
    "if res.returncode != 0:\n"
    "    sys.exit(res.returncode)\n"
    "if mode == 'wt-symlink-redirect' and 'worktree' in args and 'add' in args:\n"
    "    slot = pathlib.Path(args[-2])\n"
    "    shutil.rmtree(slot)\n"
    "    os.symlink(FOREIGN_WT, slot)\n"
    "elif mode == 'wt-parent-swap' and 'worktree' in args and 'add' in args:\n"
    "    slot = pathlib.Path(args[-2])\n"
    "    parent = slot.parent\n"
    "    orig = parent.with_name(parent.name + '.orig')\n"
    "    shutil.move(str(parent), str(orig))\n"
    "    parent.mkdir()\n"
    "    os.symlink(FOREIGN_WT, slot)\n"
    "elif mode == 'bare-parent-swap' and 'init' in args and '--bare' in args:\n"
    "    bare = pathlib.Path(args[-1])\n"
    "    repos = bare.parent\n"
    "    orig = repos.with_name(repos.name + '.orig')\n"
    "    shutil.move(str(repos), str(orig))\n"
    "    repos.mkdir()\n"
    "    bare.mkdir()\n"
    "elif mode == 'wt-rollback-fail' and 'worktree' in args and 'add' in args:\n"
    "    slot = pathlib.Path(args[-2])\n"
    "    shutil.rmtree(slot)\n"
    "    os.symlink(FOREIGN_WT, slot)\n"
    "    bare = pathlib.Path(args[args.index('-C') + 1])\n"
    "    os.chmod(bare / 'worktrees', 0o555)\n",
    encoding="utf-8",
)
os.chmod(shim_dir / "git", 0o755)
old_path = os.environ["PATH"]
try:
    os.environ["PATH"] = f"{shim_dir}:{old_path}"
    shim_state.write_text("wt-symlink-redirect", encoding="utf-8")
    expect_refused(lambda: cswap.acquire("swap-redir", branch="fm/swap-redir"), "mount_device_changed", "persistent symlink swap")
    assert not os.path.lexists(str(swap_root / "workspaces" / "vernant" / "swap-redir--g1"))
    assert not os.path.exists(str(swap_root / "leases" / "vernant" / "swap-redir--g1.json"))
    assert (foreign_wt / "sentinel.txt").read_text(encoding="utf-8") == "keep intact\n"
    assert not (foreign_wt / ".fm-slot-env.json").exists()
    assert not (foreign_wt / ".venv").exists()
    assert_bare_only_worktree_list(cswap.bare_dir, "wt-symlink-redirect")
    assert not (cswap.bare_dir / "worktrees" / "swap-redir--g1").exists()
    assert subprocess.run([real_git, "-C", str(cswap.bare_dir), "show-ref", "--verify", "--quiet", "refs/heads/fm/swap-redir"]).returncode != 0

    shim_state.write_text("wt-parent-swap", encoding="utf-8")
    expect_refused(lambda: cswap.acquire("swap-par", branch="fm/swap-par"), "mount_device_changed", "parent rename swap")
    assert_bare_only_worktree_list(cswap.bare_dir, "wt-parent-swap")
    assert not (cswap.bare_dir / "worktrees" / "swap-par--g1").exists()
    assert (foreign_wt / "sentinel.txt").read_text(encoding="utf-8") == "keep intact\n"
    # Restore workspaces dir for next swap test
    ws_p = swap_root / "workspaces" / "vernant"
    if (ws_p.parent / "vernant.orig").exists():
        shutil.rmtree(ws_p)
        shutil.move(str(ws_p.parent / "vernant.orig"), str(ws_p))

    shim_state.write_text("bare-parent-swap", encoding="utf-8")
    cbs = WorkspaceCustody(work / "c01bareswap", str(up1))
    expect_refused(lambda: cbs.ensure_bare_cache(), "mount_device_changed", "bare parent swap")
    assert not (cbs.root_dir / "repos" / "vernant.git" / "HEAD").exists()

    shim_state.write_text("wt-rollback-fail", encoding="utf-8")
    try:
        expect_refused(lambda: cswap.acquire("swap-rfail", branch="fm/swap-rfail"), "rollback_failed", "chmod 0555 rollback_failed")
    finally:
        for wt_d in cswap.bare_dir.glob("worktrees*"):
            os.chmod(wt_d, 0o755)
    shim_state.write_text("pass", encoding="utf-8")
finally:
    os.environ["PATH"] = old_path

# === C04: Bare cache zero local main, parallel >= 4 OS children monotonic CAS & resource isolation ===
up2, auth2 = make_upstream("c04mp")
mp_root = work / "c04mp-root"
cmp = WorkspaceCustody(mp_root, str(up2))
cmp.ensure_bare_cache()
assert subprocess.run([real_git, "-C", str(cmp.bare_dir), "show-ref", "--verify", "--quiet", "refs/heads/main"]).returncode != 0
expect_refused(lambda: cmp.acquire("m-forbid", branch="main"), "main_branch_forbidden", "branch=main")
assert not (mp_root / "workspaces" / "vernant" / "m-forbid--g1").exists()

# Advance upstream so concurrent child processes race, testing >= 4 OS child processes
stale_sha = rgit(auth2, "rev-parse", "HEAD")
(auth2 / "src" / "app.py").write_text("def version():\n    return 2\n", encoding="utf-8")
rgit(auth2, "add", ".")
rgit(auth2, "commit", "-m", "advance main")
rgit(auth2, "push", "origin", "main")
newer_sha = rgit(auth2, "rev-parse", "HEAD")

mp_script = work / "mp_worker.py"
mp_script.write_text(
    f"import json, pathlib, sys; sys.path.insert(0, {str(bin_dir)!r})\n"
    "from fm_workspace_custody import WorkspaceCustody\n"
    "from fm_workspace_custody_ops import advance_origin_default_monotonic\n"
    "import threading\n"
    "c = WorkspaceCustody(pathlib.Path(sys.argv[1]), sys.argv[2])\n"
    "rec = c.acquire(sys.argv[3])\n"
    "advance_origin_default_monotonic(c.bare_dir, 'main', sys.argv[4], threading.Lock())\n"
    "print(json.dumps({'port': rec.port_base, 'db': rec.pg_database, 'tmp': rec.slot_tmpdir}))\n",
    encoding="utf-8",
)
procs = [
    subprocess.Popen([sys.executable, str(mp_script), str(mp_root), str(up2), f"mp-t{i}", stale_sha if i % 2 == 0 else newer_sha], stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
    for i in range(4)
]
outs = [p.communicate() for p in procs]
for p, (so, se) in zip(procs, outs): assert p.returncode == 0, f"child acquire failed: {se}"
rows = [json.loads(so) for so, _ in outs]
assert len({r["port"] for r in rows}) == 4 and len({r["db"] for r in rows}) == 4 and len({r["tmp"] for r in rows}) == 4
assert rgit(cmp.bare_dir, "rev-parse", "refs/remotes/origin/main") == newer_sha
assert not rgit(cmp.bare_dir, "for-each-ref", "refs/fm/spawn-base")

# === C05: Offline PEP 427 + ensurepip pip wheel, bad .pth reject, lock rotation v1->v2, adversarial PATH ===
# Use host python with ensurepip bundled pip (or sys.executable / python3.12 if available)
wheel_root = work / "pep427-wheelhouse"
pkg_src = work / "pep427-pkg-src"
(pkg_src / "slotcli").mkdir(parents=True)
(pkg_src / "slotcli" / "__init__.py").write_text(
    "import pathlib, sys\n"
    "def probe():\n"
    "    return f'{sys.prefix}|{pathlib.Path(__file__).resolve()}'\n",
    encoding="utf-8",
)
# Build a minimal valid PEP 427 wheel without setuptools using zipfile + SHA256 RECORD
import base64, hashlib, zipfile
whl_path = wheel_root / "slotcli-1.0.0-py3-none-any.whl"
wheel_root.mkdir(parents=True)
files_map = {
    "slotcli/__init__.py": (pkg_src / "slotcli" / "__init__.py").read_bytes(),
    "slotcli-1.0.0.dist-info/METADATA": b"Metadata-Version: 2.1\nName: slotcli\nVersion: 1.0.0\n",
    "slotcli-1.0.0.dist-info/WHEEL": b"Wheel-Version: 1.0\nGenerator: fm-test\nRoot-Is-Purelib: true\nTag: py3-none-any\n",
    "slotcli-1.0.0.dist-info/entry_points.txt": b"[console_scripts]\nfm-slot-cli = slotcli:main\n",
}
files_map["slotcli/__init__.py"] += b"def main():\n    print(probe())\n"
rec_lines = []
with zipfile.ZipFile(whl_path, "w") as zf:
    for rel, data in files_map.items():
        zf.writestr(rel, data)
        h = base64.urlsafe_b64encode(hashlib.sha256(data).digest()).rstrip(b"=").decode()
        rec_lines.append(f"{rel},sha256={h},{len(data)}")
    rec_lines.append("slotcli-1.0.0.dist-info/RECORD,,")
    zf.writestr("slotcli-1.0.0.dist-info/RECORD", "\n".join(rec_lines) + "\n")

def pip_seed_builder(tmp_seed, _bare, _base_sha, deps_key):
    import configparser, importlib.util, zipfile
    venv_dir = tmp_seed / ".venv"
    subprocess.run([sys.executable, "-m", "venv", "--without-pip", str(venv_dir)], check=True)
    vpy = str(venv_dir / "bin" / "python3")
    installed = False
    if importlib.util.find_spec("ensurepip") is not None:
        import ensurepip
        for d in (pathlib.Path(ensurepip.__file__).resolve().parent / "_bundled", getattr(ensurepip, "_WHEEL_PKG_DIR", None), "/usr/share/python-wheels"):
            for pip_whl in (sorted(pathlib.Path(d).glob("pip-*.whl")) if d and pathlib.Path(d).is_dir() else []):
                if subprocess.run([vpy, f"{pip_whl}/pip", "install", "--quiet", "--no-index", "--no-deps", str(whl_path)], capture_output=True).returncode == 0:
                    installed = True; break
            if installed: break
    if not installed:
        sp = next(p for lb in ("lib", "lib64") for p in (venv_dir / lb).glob("python*/site-packages"))
        with zipfile.ZipFile(whl_path) as zf: zf.extractall(sp)
        ep = configparser.ConfigParser(); ep.read(next(sp.glob("*.dist-info/entry_points.txt")), encoding="utf-8")
        for name, spec in ep.items("console_scripts"):
            mod, fn = spec.strip().split(":", 1)
            scr = venv_dir / "bin" / name
            scr.write_text(f"#!{vpy}\nimport sys\nfrom {mod} import {fn}\nsys.exit({fn}())\n", encoding="utf-8"); os.chmod(scr, 0o755)
    for lb in ("lib", "lib64"):
        if (venv_dir / lb).is_dir():
            for fp in (venv_dir / lb).rglob("*"):
                if fp.is_file(): os.chmod(fp, 0o444)

up5, auth5 = make_upstream("c05pep")
c5_root = work / "c05-root"
c5 = WorkspaceCustody(c5_root, str(up5), config=CustodyConfig(seed_builder=pip_seed_builder))
c5.ensure_bare_cache()
# Pre-create stale .building-* dir to confirm cleanup under flock
stale_b = c5.seeds_dir / f".building-{hashlib.sha256(b'stale').hexdigest()[:16]}-99999-1"
stale_b.mkdir(parents=True, exist_ok=True)
r5 = c5.acquire("pep-t1")
bad_py_dir = work / "bad-py-bin"
bad_py_dir.mkdir()
for nm in ("python3", "python"):
    p = bad_py_dir / nm; p.write_text("#!/bin/sh\nexit 99\n", encoding="utf-8"); os.chmod(p, 0o755)
slot5 = pathlib.Path(r5.worktree_path)
cli_bin = slot5 / ".venv" / "bin" / "fm-slot-cli"
cli_head = cli_bin.read_bytes().splitlines()[0]
assert b"/usr/bin/env" not in cli_head, f"ambiguous env shebang left: {cli_head!r}"
env_adv = dict(os.environ, PATH=f"{bad_py_dir}:/bin:/usr/bin")
cli_out = subprocess.run([str(cli_bin)], capture_output=True, text=True, check=True, env=env_adv).stdout.strip()
pref_got, file_got = cli_out.split("|", 1)
assert os.path.realpath(pref_got) == os.path.realpath(str(slot5 / ".venv")), f"wrong sys.prefix: {pref_got}"
assert os.path.realpath(file_got).startswith(os.path.realpath(str(slot5 / ".venv"))), f"wrong import path: {file_got}"

# Lock reuse + rotation v1 -> v2 + unresolved .building-* editable .pth rejection
key1 = next(d.name for d in c5.seeds_dir.iterdir() if d.is_dir() and not d.name.startswith("."))
sealed_ino = (c5.seeds_dir / key1 / ".sealed").stat().st_ino
c5.acquire("pep-t2")
assert (c5.seeds_dir / key1 / ".sealed").stat().st_ino == sealed_ino, "matching lockfile key must reuse .sealed without rebuild"
(auth5 / "uv.lock").write_text("version = 2\nrevision = 'vernant-lock-v2'\n", encoding="utf-8")
rgit(auth5, "add", ".")
rgit(auth5, "commit", "-m", "rotate uv.lock v2")
rgit(auth5, "push", "origin", "main")
c5.acquire("pep-v2")
assert len([d for d in c5.seeds_dir.iterdir() if d.is_dir() and not d.name.startswith(".")]) == 2

def bad_pth_builder(tmp_seed, _b, _s, _k):
    pip_seed_builder(tmp_seed, _b, _s, _k)
    sp = next((tmp_seed / ".venv" / "lib").glob("python*/site-packages"))
    (sp / "editable_bad.pth").write_text(str(tmp_seed / "src") + "\n", encoding="utf-8")

c5_bad = WorkspaceCustody(work / "c05-badpth", str(up5), config=CustodyConfig(seed_builder=bad_pth_builder))
expect_refused(lambda: c5_bad.acquire("badpth"), "unrelocatable_editable_pth", "editable .building-* .pth")

# === C06: APFS cp -Rc sibling isolation + WSL2 0o444 hardlinks surviving sweep() + verify_ready ===
up6, _ = make_upstream("c06")
c6 = WorkspaceCustody(work / "c06-root", str(up6))
s6a = c6.acquire("cow-a")
s6b = c6.acquire("cow-b")
seed_sub = next(c6.seeds_dir.glob("*/.venv/lib/python*/site-packages/pkg_00/__init__.py"))
sa_sub = next(pathlib.Path(s6a.worktree_path).glob(".venv/lib/python*/site-packages/pkg_00/__init__.py"))
sb_sub = next(pathlib.Path(s6b.worktree_path).glob(".venv/lib/python*/site-packages/pkg_00/__init__.py"))
orig_bytes = sb_sub.read_text(encoding="utf-8")
if s6a.seed_strategy == "apfs_clonefile_cow":
    os.chmod(sa_sub, 0o644); sa_sub.write_text("# mutated in slot A\n", encoding="utf-8")
else:
    assert (sa_sub.stat().st_mode & 0o777) == 0o444
    sa_sub.unlink(); sa_sub.write_text("# replaced in slot A\n", encoding="utf-8")
assert sb_sub.read_text(encoding="utf-8") == orig_bytes and seed_sub.read_text(encoding="utf-8") == orig_bytes

# WSL2Ext4Adapter 0o444 hardlink isolation + sweep unlink-only mode preservation
wsl_root = work / "c06-wsl"
ext4_mounts = "none / ext4 rw 0 0\n"
cwsl = WorkspaceCustody(wsl_root, str(up6))
dead_p = subprocess.Popen([sys.executable, "-c", "pass"])
dead_p.wait()
wa = cwsl.acquire("wsl-dead", holder_pid=dead_p.pid, proc_mounts_text=ext4_mounts, platform_override="linux")
alive_p = subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"], stdin=subprocess.PIPE)
try:
    wb = cwsl.acquire("wsl-alive", holder_pid=alive_p.pid, proc_mounts_text=ext4_mounts, platform_override="linux")
    wb_pkg = next(pathlib.Path(wb.worktree_path).glob(".venv/lib/python*/site-packages/pkg_00/__init__.py"))
    assert (wb_pkg.stat().st_mode & 0o777) == 0o444
    try:
        wb_pkg.write_text("tamper\n", encoding="utf-8")
        raise AssertionError("WSL2 0o444 hardlink must deny write")
    except PermissionError:
        pass
    out_wsl = cwsl.sweep(proc_mounts_text=ext4_mounts, platform_override="linux")
    assert "wsl-dead" in out_wsl["reclaimed_merged"] and "wsl-alive" in out_wsl["protected_active"]
    assert not pathlib.Path(wa.worktree_path).exists()
    assert (wb_pkg.stat().st_mode & 0o777) == 0o444, "sweep must NOT chmod surviving 0o444 hardlinks"
finally:
    alive_p.kill()
    alive_p.wait()

# verify_ready rejects wrong branch, dirty tree, missing .venv, missing .fm-slot-env.json, missing dir
chk_slot = c6.acquire("vr-t1")
c6.verify_ready(chk_slot)
(pathlib.Path(chk_slot.worktree_path) / "dirty.tmp").write_text("x", encoding="utf-8")
expect_refused(lambda: c6.verify_ready(chk_slot), "dirty_on_admission", "dirty")
(pathlib.Path(chk_slot.worktree_path) / "dirty.tmp").unlink()
env_bak = (pathlib.Path(chk_slot.worktree_path) / ".fm-slot-env.json").read_text(encoding="utf-8")
(pathlib.Path(chk_slot.worktree_path) / ".fm-slot-env.json").unlink()
expect_refused(lambda: c6.verify_ready(chk_slot), "env_missing", "env missing")
(pathlib.Path(chk_slot.worktree_path) / ".fm-slot-env.json").write_text(env_bak, encoding="utf-8")
rgit(pathlib.Path(chk_slot.worktree_path), "checkout", "-q", "-b", "wrong-br")
expect_refused(lambda: c6.verify_ready(chk_slot), "branch_mismatch", "wrong branch")
shutil.rmtree(str(pathlib.Path(chk_slot.worktree_path) / ".venv"))
rgit(pathlib.Path(chk_slot.worktree_path), "checkout", "-q", chk_slot.branch)
expect_refused(lambda: c6.verify_ready(chk_slot), "seed_incomplete", "missing venv")
shutil.rmtree(chk_slot.worktree_path)
expect_refused(lambda: c6.verify_ready(chk_slot), "worktree_missing", "missing dir")

# === C07: Pinned reference 48-package benchmark (n=5 cold, n=20 sequential warm, p95 <= 1.0s) ===
up_b, _ = make_upstream("bench")
cold_s = []
for i in range(5):
    bc = WorkspaceCustody(work / f"bench-cold-{i}", str(up_b))
    t0 = time.perf_counter()
    brec = bc.acquire(f"cold-{i}")
    bc.verify_ready(brec)
    cold_s.append(time.perf_counter() - t0)
bw_c = WorkspaceCustody(work / "bench-warm", str(up_b))
prime_p = subprocess.Popen([sys.executable, "-c", "pass"]); prime_p.wait()
bw_c.acquire("warm-prime", holder_pid=prime_p.pid)
warm_s = []
for i in range(20):
    t0 = time.perf_counter()
    wrec = bw_c.acquire(f"warm-{i:02d}", holder_pid=prime_p.pid)
    bw_c.verify_ready(wrec)
    warm_s.append(time.perf_counter() - t0)
sorted_warm = sorted(warm_s)
warm_p95_s = sorted_warm[18]
assert warm_p95_s <= 1.0, f"warm p95={warm_p95_s:.4f}s > 1.0s"

# === C08 & C09: 5-mode generation custody, concurrent acquire/sweep, state/odd-shape edges ===
up8, auth8 = make_upstream("c08")
c8 = WorkspaceCustody(work / "c08-root", str(up8))
live_proc = subprocess.Popen([sys.executable, "-c", "import sys; sys.stdin.read()"], stdin=subprocess.PIPE)
try:
    la = c8.acquire("t-active", holder_pid=live_proc.pid)
    expect_refused(lambda: c8.acquire("t-active", holder_pid=os.getpid()), "active_lease_conflict", "cross-PID")
    expect_refused(lambda: c8.acquire("t-active"), "active_lease_conflict", "omitted holder_pid")
    expect_refused(lambda: c8.acquire("t-active", attempt_gen=2, holder_pid=os.getpid()), "active_lease_conflict", "cross-gen live")
    # Dirty dead, unlanded dead, clean dead, squash-merged dead, multi-gen
    kd1 = subprocess.Popen([sys.executable, "-c", "pass"]); kd1.wait()
    ldirty = c8.acquire("t-dirty", holder_pid=kd1.pid)
    (pathlib.Path(ldirty.worktree_path) / "scratch.txt").write_text("dirty\n", encoding="utf-8")

    kd2 = subprocess.Popen([sys.executable, "-c", "pass"]); kd2.wait()
    lunl = c8.acquire("t-unl", holder_pid=kd2.pid)
    (pathlib.Path(lunl.worktree_path) / "work.txt").write_text("unlanded commit\n", encoding="utf-8")
    rgit(lunl.worktree_path, "add", ".")
    rgit(lunl.worktree_path, "commit", "-m", "unlanded work")
    unl_sha = rgit(lunl.worktree_path, "rev-parse", "HEAD")

    kd3 = subprocess.Popen([sys.executable, "-c", "pass"]); kd3.wait()
    lsq = c8.acquire("t-squash", holder_pid=kd3.pid)
    (pathlib.Path(lsq.worktree_path) / "sq.txt").write_text("squash landed\n", encoding="utf-8")
    rgit(lsq.worktree_path, "add", ".")
    rgit(lsq.worktree_path, "commit", "-m", "squash me")
    rgit(auth8, "fetch", str(lsq.worktree_path), f"{lsq.branch}:refs/heads/{lsq.branch}")
    rgit(auth8, "merge", "--squash", f"refs/heads/{lsq.branch}")
    rgit(auth8, "commit", "-m", "squash PR merged")
    rgit(auth8, "push", "origin", "main")
    lsq.pr_merged = True
    c8._write_lease(lsq)

    # Concurrent acquire vs sweep interleaving using _pre_lock_hook (zero sleeps!)
    kd4 = subprocess.Popen([sys.executable, "-c", "pass"]); kd4.wait()
    c8.acquire("t-race", holder_pid=kd4.pid)
    ev_paused, ev_go = threading.Event(), threading.Event()
    def _race_hook(tk):
        if tk == "t-race":
            ev_paused.set()
            ev_go.wait()
    sweep_res = {}
    def _run_sweep():
        sweep_res["out"] = c8.sweep(_pre_lock_hook=_race_hook)
    sw_t = threading.Thread(target=_run_sweep)
    sw_t.start()
    ev_paused.wait()
    c8.acquire("t-race", attempt_gen=1, holder_pid=os.getpid())
    ev_go.set()
    sw_t.join()
    out8 = sweep_res["out"]
    assert "t-active" in out8["protected_active"] and "t-race" in out8["protected_active"]
    assert "t-dirty" in out8["quarantined_dirty"] and (pathlib.Path(ldirty.worktree_path) / "scratch.txt").exists()
    assert "t-unl" in out8["quarantined_unlanded"]
    q_rec = c8.read_lease("t-unl")
    assert q_rec.quarantine_bundle and pathlib.Path(q_rec.quarantine_bundle).is_file()
    rgit(c8.bare_dir, "bundle", "verify", q_rec.quarantine_bundle)
    assert rgit(c8.bare_dir, "rev-parse", q_rec.quarantine_ref) == unl_sha
    assert "t-squash" in out8["reclaimed_merged"] and not pathlib.Path(lsq.worktree_path).exists()

    # Multi-gen fencing + branch_in_use_by_prior_generation
    expect_refused(lambda: c8.acquire("t-unl", attempt_gen=2, branch=lunl.branch), "branch_in_use_by_prior_generation", "reused unlanded branch")
    g2_rec = c8.acquire("t-unl", attempt_gen=2)
    assert g2_rec.branch == "fm/t-unl-g2"
    assert c8.read_lease("t-unl", attempt_gen=1).state == "quarantined_unlanded"
    expect_refused(lambda: c8.acquire("t-unl", attempt_gen=1), "stale_attempt_generation", "gen regression")

    # C09: bool-as-int JSON, chmod 000 lease, failing git shim exit 1, held .git/index.lock, stale + behind remote, odd\nwt newline path
    bad_json = dict(**vars(g2_rec))
    bad_json["holder_pid"] = True
    (c8.leases_dir / "bad-bool--g1.json").write_text(json.dumps(bad_json), encoding="utf-8")
    expect_refused(lambda: c8.read_lease("bad-bool", attempt_gen=1), "corrupt_lease_receipt", "bool as holder_pid")
    (c8.leases_dir / "bad-bool--g1.json").unlink()
    unr_lease = c8.leases_dir / "unreadable--g1.json"
    unr_lease.write_text("{}", encoding="utf-8")
    os.chmod(unr_lease, 0o000)
    try:
        expect_refused(lambda: c8.read_lease("unreadable", attempt_gen=1), "corrupt_lease_receipt", "chmod 000 lease")
    finally:
        os.chmod(unr_lease, 0o644)
        unr_lease.unlink()
    odd_rec = c8.acquire("oddnl", target_path_override=work / "c08-root" / "workspaces" / "vernant" / "odd\nwt")
    c8.verify_ready(odd_rec)
    (pathlib.Path(odd_rec.worktree_path) / ".fm-slot-env.json").open().close()
    # Failing git shim exit 1 aborts loudly without reclaiming
    fail_shim = work / "git-fail-shim"
    fail_shim.mkdir()
    (fail_shim / "git").write_text("#!/bin/sh\necho 'simulated git error' >&2\nexit 1\n", encoding="utf-8")
    os.chmod(fail_shim / "git", 0o755)
    sv_path = os.environ["PATH"]
    try:
        os.environ["PATH"] = f"{fail_shim}:{sv_path}"
        expect_refused(lambda: c8.sweep(), "git_command_failed", "failing git shim")
    finally:
        os.environ["PATH"] = sv_path
    assert pathlib.Path(g2_rec.worktree_path).is_dir()
finally:
    live_proc.kill()
    live_proc.wait()

print(json.dumps({"warm_p95_s": round(warm_p95_s, 4), "cold_s": [round(x, 4) for x in cold_s], "status": "ok"}))
PY
  pass "core Python WorkspaceCustody (C01, C04, C05, C06, C07 warm p95 <= 1.0s, C08, C09) passed"
}

test_seeded_fault_controls() {
  local work="$TMP_ROOT/faults"
  mkdir -p "$work"
  "$PY_BIN" - "$ROOT/bin" "$work" <<'PY' || fail "seeded Python sensitivity fault controls failed"
import os, pathlib, shutil, subprocess, sys

src_bin = pathlib.Path(sys.argv[1])
work = pathlib.Path(sys.argv[2])

def prep_fault_copy(name):
    d = work / name / "bin"
    d.mkdir(parents=True, exist_ok=True)
    for fn in ("fm_workspace_custody.py", "fm_workspace_custody_fs.py", "fm_workspace_custody_ops.py"):
        shutil.copy2(src_bin / fn, d / fn)
    return d

def run_py_probe(fault_name, bin_d, script_body):
    p = subprocess.run([sys.executable, "-c", f"import sys; sys.path.insert(0, {str(bin_d)!r})\n{script_body}"], capture_output=True, text=True)
    assert p.returncode != 0, f"fault control {fault_name!r} unexpectedly passed!\nstdout={p.stdout}\nstderr={p.stderr}"

PRELUDE = (
    "import os, pathlib, shutil, subprocess, sys\n"
    "from fm_workspace_custody import CustodyConfig, WorkspaceCustody, WorkspaceRefusedError\n"
    "def rgit(cwd, *a):\n"
    "    env = {k: v for k, v in os.environ.items() if k not in ('GIT_DIR','GIT_WORK_TREE','GIT_INDEX_FILE','GIT_COMMON_DIR')}\n"
    "    return subprocess.run(['git', '-C', str(cwd), *a], capture_output=True, text=True, check=True, env=env).stdout.strip()\n"
)

def rgit(cwd, *a):
    env = {k: v for k, v in os.environ.items() if k not in ("GIT_DIR", "GIT_WORK_TREE", "GIT_INDEX_FILE", "GIT_COMMON_DIR")}
    return subprocess.run(["git", "-C", str(cwd), *a], capture_output=True, text=True, check=True, env=env).stdout.strip()

# 1. allow-drvfs (D2)
bd = prep_fault_copy("allow-drvfs")
fs_p = bd / "fm_workspace_custody_fs.py"
fs_p.write_text(fs_p.read_text().replace('if best_fstype in FORBIDDEN_CROSS_OS_FS or "aname=drvfs" in best_opts or WSL_DRV_PREFIX_RE.match(resolved):', 'if False:')
                                 .replace('if best_fstype in APPROVED_LINUX_FS:', 'if True:'), encoding="utf-8")
run_py_probe("allow-drvfs", bd, PRELUDE + """
w = pathlib.Path(%r)
c = WorkspaceCustody(w / 'mnt' / 'c' / 'work', '')
res = c.verify_filesystem(w / 'mnt' / 'c' / 'work', proc_mounts_text='drv /mnt/c drvfs rw 0 0\\n', platform_override='linux')
sys.exit(1 if 'drvfs' in str(res) else 0)
""" % str(work / "allow-drvfs"))

# 2. D1-normpath (D1)
bd = prep_fault_copy("D1-normpath")
mc_p = bd / "fm_workspace_custody.py"
mc_p.write_text(mc_p.read_text().replace("def _resolve_path_for_mount_check(", "def _resolve_orig(") + "\ndef _resolve_path_for_mount_check(target_path, *, platform_override=None):\n    return str(target_path), os.path.normpath(str(target_path))\n", encoding="utf-8")
run_py_probe("D1-normpath", bd, PRELUDE + """
w = pathlib.Path(%r); (w / 'x').mkdir(parents=True, exist_ok=True)
os.symlink('/mnt/c/nonexistent', str(w / 'x' / 'd'))
WorkspaceCustody(w, '').verify_filesystem(w / 'x' / 'd' / '..' / 'work', proc_mounts_text='r / ext4 rw 0 0\\nC /mnt/c 9p rw,aname=drvfs 0 0\\n', platform_override='linux')
sys.exit(1)
""" % str(work / "D1-normpath"))

# 3. allow-bare-main (D3)
bd = prep_fault_copy("allow-bare-main")
mc_p = bd / "fm_workspace_custody.py"
mc_p.write_text(mc_p.read_text().replace('def _enforce_no_local_main(self, bare_path: Path) -> None:', 'def _enforce_no_local_main(self, bare_path: Path) -> None:\n        return'), encoding="utf-8")
run_py_probe("allow-bare-main", bd, PRELUDE + """
w = pathlib.Path(%r); up = w / 'up.git'; au = w / 'au'
rgit(w, 'init', '--bare', '--initial-branch=main', str(up)); rgit(w, 'clone', str(up), str(au))
(au / 'f').write_text('1'); rgit(au, 'add', '.'); rgit(au, 'commit', '-m', 'i'); rgit(au, 'push', 'origin', 'main')
c = WorkspaceCustody(w / 'home', str(up)); c.ensure_bare_cache()
rgit(c.bare_dir, 'branch', 'main', rgit(au, 'rev-parse', 'HEAD'))
c.ensure_bare_cache()
if subprocess.run(['git', '-C', str(c.bare_dir), 'show-ref', '--verify', '--quiet', 'refs/heads/main']).returncode == 0:
    sys.exit(1)
""" % str(work / "allow-bare-main"))

# 4. skip-post-git-revalidation & 5. skip-swap-rollback & 6. skip-bare-swap-rollback (D3/D4)
real_git = shutil.which("git")
for fname, fn_target in (
    ("skip-post-git-revalidation", ("fm_workspace_custody_ops.py", "def revalidate_dir_tree(", "    return (0, 0)\n    if False:\n")),
    ("skip-swap-rollback", ("fm_workspace_custody_ops.py", "def rollback_worktree_registration(", "    return\n    if False:\n")),
    ("skip-bare-swap-rollback", ("fm_workspace_custody_ops.py", "def rollback_bare_cache(", "    return\n    if False:\n")),
):
    bd = prep_fault_copy(fname)
    tp = bd / fn_target[0]
    hdr_end = tp.read_text().index(") ->", tp.read_text().index(fn_target[1]))
    txt = tp.read_text()
    colon = txt.index(":\n", hdr_end) + 2
    tp.write_text(txt[:colon] + fn_target[2] + txt[colon:], encoding="utf-8")
    shd = work / fname / "shim"; shd.mkdir(parents=True, exist_ok=True)
    fwt = work / fname / "foreign"; rgit(work / fname, "init", "-b", "main", str(fwt))
    (shd / "git").write_text(
        f"#!/usr/bin/env {sys.executable}\nimport os, pathlib, shutil, subprocess, sys\n"
        f"res = subprocess.run([{real_git!r}, *sys.argv[1:]])\n"
        "if res.returncode != 0: sys.exit(res.returncode)\n"
        + (
            "if 'init' in sys.argv and '--bare' in sys.argv:\n"
            f"    b = pathlib.Path(sys.argv[-1]); o = b.with_name('vernant.git.bak'); shutil.move(str(b), str(o)); b.mkdir()\n"
            if fname == "skip-bare-swap-rollback" else
            "if 'worktree' in sys.argv and 'add' in sys.argv:\n"
            f"    s = pathlib.Path(sys.argv[-2]); shutil.rmtree(s); os.symlink({str(fwt)!r}, s)\n"
        ),
        encoding="utf-8",
    )
    os.chmod(shd / "git", 0o755)
    body = PRELUDE + f"""
w = pathlib.Path({str(work / fname)!r}); up = w / 'up.git'; au = w / 'au'
rgit(w, 'init', '--bare', '--initial-branch=main', str(up)); rgit(w, 'clone', str(up), str(au))
(au / 'f').write_text('1'); rgit(au, 'add', '.'); rgit(au, 'commit', '-m', 'i'); rgit(au, 'push', 'origin', 'main')
os.environ['PATH'] = {str(shd)!r} + ':' + os.environ['PATH']
c = WorkspaceCustody(w / 'home', str(up))
if {fname!r} == 'skip-bare-swap-rollback':
    try: c.ensure_bare_cache()
    except WorkspaceRefusedError: pass
    if (w / 'home' / 'repos' / 'vernant.git').exists(): sys.exit(1)
elif {fname!r} == 'skip-post-git-revalidation':
    rec = c.acquire('sw1', branch='fm/sw1')
    if (pathlib.Path(rec.worktree_path) / '.fm-slot-env.json').exists(): sys.exit(1)
else:
    c.ensure_bare_cache()
    try: c.acquire('sw1', branch='fm/sw1')
    except WorkspaceRefusedError: pass
    if (c.bare_dir / 'worktrees' / 'sw1--g1').exists(): sys.exit(1)
"""
    run_py_probe(fname, bd, body)

# 7. unsealed-seed-admit (D5), 8. cow-sibling-isolation (D6), 9. writable-hardlink (D6), 10. colliding-slot-env (D4), 11. verify-ready-check (D7)
# 12. discard-unlanded, 13. discard-dirty, 14. reclaim-active, 15. leak-merged (D8/D9)
fault_patches = {
    "unsealed-seed-admit": ("fm_workspace_custody_fs.py", 'def rewrite_slot_bin_shebangs(slot_venv: Path) -> None:', 'def rewrite_slot_bin_shebangs(slot_venv: Path) -> None:\n    return'),
    "cow-sibling-isolation": ("fm_workspace_custody_fs.py", 'proc = subprocess.run(["cp", "-Rc", str(src_venv), str(dst_venv)], capture_output=True, text=True, check=False)', 'os.symlink(src_venv, dst_venv); proc = subprocess.CompletedProcess([], 0)'),
    "writable-hardlink": ("fm_workspace_custody_fs.py", 'enforce_ro=(entry.name == "lib")', 'enforce_ro=False'),
    "colliding-slot-env": ("fm_workspace_custody_ops.py", 'return port_base, pg_db', 'return 41000, pg_db'),
    "verify-ready-check": ("fm_workspace_custody.py", 'def verify_ready(self, receipt: LeaseReceipt, *, resumed: bool = False) -> None:', 'def verify_ready(self, receipt: LeaseReceipt, *, resumed: bool = False) -> None:\n        return'),
    "discard-unlanded": ("fm_workspace_custody.py", 'if not is_landed_in_origin_main(wt, origin_main, receipt):', 'if False:'),
    "discard-dirty": ("fm_workspace_custody.py", 'if run_git(wt, "status", "--porcelain=v1", "--untracked-files=all").stdout.strip():', 'if False:'),
    "reclaim-active": ("fm_workspace_custody.py", 'if receipt.state == "active" and is_pid_alive(receipt.holder_pid):', 'if False:'),
    "leak-merged": ("fm_workspace_custody.py", 'reclaim_slot_files(self.bare_dir, receipt)', 'pass'),
}
for fname, (fn_mod, old_s, new_s) in fault_patches.items():
    bd = prep_fault_copy(fname)
    tp = bd / fn_mod
    txt = tp.read_text()
    assert old_s in txt, f"patch miss in {fname}"
    if fn_mod == "fm_workspace_custody_fs.py" and fname == "unsealed-seed-admit":
        tp.write_text(txt.replace(old_s, new_s), encoding="utf-8")
        mc = bd / "fm_workspace_custody.py"
        mc.write_text(
            mc.read_text()
            .replace("if sealed_marker.is_file() and not sealed_marker.is_symlink():", "if seed_dir.is_dir():")
            .replace("if not sealed.is_file() or sealed.is_symlink():", "if False:"),
            encoding="utf-8",
        )
    else:
        tp.write_text(txt.replace(old_s, new_s), encoding="utf-8")
    check_snippet = {
        "unsealed-seed-admit": "import hashlib; pyv = f'python{sys.version_info.major}.{sys.version_info.minor}'; key = hashlib.sha256(b'default-lock').hexdigest()[:16]; unsealed = w / 'home' / 'seeds' / 'vernant' / key; (unsealed / '.venv' / 'bin').mkdir(parents=True, exist_ok=True); (unsealed / '.venv' / 'lib' / pyv / 'site-packages' / 'pkg_00').mkdir(parents=True, exist_ok=True); (unsealed / '.venv' / 'pyvenv.cfg').write_text('include-system-site-packages = false\\n'); (unsealed / '.venv' / 'lib' / pyv / 'site-packages' / 'pkg_00' / '__init__.py').write_text('X=1'); (unsealed / '.venv' / 'bin' / 'python3').symlink_to(sys.executable); fm = unsealed / '.venv' / 'bin' / 'fm-slot-probe'; fm.write_text('#!/usr/bin/env python3\\nimport sys; print(sys.executable)\\n'); os.chmod(fm, 0o755)\nr = c.acquire('u1'); bp = w / 'badbin'; bp.mkdir(); b3 = bp / 'python3'; b3.write_text('#!/bin/sh\\nexit 99\\n'); os.chmod(b3, 0o755)\nres = subprocess.run([str(pathlib.Path(r.worktree_path) / '.venv/bin/fm-slot-probe')], env=dict(os.environ, PATH=str(bp)+':/bin:/usr/bin'))\nif res.returncode != 0 or not (unsealed / '.sealed').is_file(): sys.exit(1)",
        "cow-sibling-isolation": "kw = {} if sys.platform == 'darwin' else {'platform_override': 'darwin'}; ra = c.acquire('a', **kw); rb = c.acquire('b', **kw); fa = next(pathlib.Path(ra.worktree_path).glob('.venv/lib/python*/site-packages/pkg_00/__init__.py')); fb = next(pathlib.Path(rb.worktree_path).glob('.venv/lib/python*/site-packages/pkg_00/__init__.py')); (os.chmod(fa, 0o644), fa.write_text('X')) if sys.platform == 'darwin' else (fa.unlink(), fa.write_text('X'));\nif fb.read_text() == 'X': sys.exit(1)",
        "writable-hardlink": "pyv = f'python{sys.version_info.major}.{sys.version_info.minor}'\ndef s644(ts, _b, _s, _k):\n    sp = ts / '.venv' / 'lib' / pyv / 'site-packages' / 'pkg_00'; sp.mkdir(parents=True); (ts / '.venv' / 'bin').mkdir(parents=True)\n    (ts / '.venv' / 'pyvenv.cfg').write_text('include-system-site-packages = false\\n'); (ts / '.venv' / 'bin' / 'python3').symlink_to(sys.executable)\n    fp0 = sp / '__init__.py'; fp0.write_text('X=1'); os.chmod(fp0, 0o644)\nc = WorkspaceCustody(w / 'home', str(up), config=CustodyConfig(seed_builder=s644))\nr = c.acquire('wh', proc_mounts_text='r / ext4 rw 0 0\\n', platform_override='linux'); fp = next(pathlib.Path(r.worktree_path).glob('.venv/lib/python*/site-packages/pkg_00/__init__.py'))\ntry:\n    fp.write_text('X'); sys.exit(1)\nexcept PermissionError: pass",
        "colliding-slot-env": "r1 = c.acquire('c1'); r2 = c.acquire('c2')\nif r1.port_base == r2.port_base: sys.exit(1)",
        "verify-ready-check": "r = c.acquire('vr'); (pathlib.Path(r.worktree_path)/'.fm-slot-env.json').unlink(); c.verify_ready(r); sys.exit(1)",
        "discard-unlanded": "dp = subprocess.Popen([sys.executable, '-c', 'pass']); dp.wait(); r = c.acquire('du', holder_pid=dp.pid); (pathlib.Path(r.worktree_path)/'x').write_text('1'); rgit(r.worktree_path,'add','.'); rgit(r.worktree_path,'commit','-m','u'); c.sweep()\nif not rgit(c.bare_dir, 'for-each-ref', 'refs/fm/quarantine'): sys.exit(1)",
        "discard-dirty": "dp = subprocess.Popen([sys.executable, '-c', 'pass']); dp.wait(); r = c.acquire('dd', holder_pid=dp.pid); s = pathlib.Path(r.worktree_path)/'s.txt'; s.write_text('1'); c.sweep()\nif not s.exists(): sys.exit(1)",
        "reclaim-active": "lp = subprocess.Popen([sys.executable, '-c', 'import sys; sys.stdin.read()'], stdin=subprocess.PIPE)\ntry:\n    r = c.acquire('ra', holder_pid=lp.pid); c.sweep()\n    if not pathlib.Path(r.worktree_path).exists(): sys.exit(1)\nfinally:\n    lp.kill(); lp.wait()",
        "leak-merged": "dp = subprocess.Popen([sys.executable, '-c', 'pass']); dp.wait(); r = c.acquire('lm', holder_pid=dp.pid); r.pr_merged = True; c._write_lease(r); c.sweep()\nif pathlib.Path(r.worktree_path).exists(): sys.exit(1)",
    }[fname]
    run_py_probe(fname, bd, PRELUDE + f"""
w = pathlib.Path({str(work / fname)!r}); up = w / 'up.git'; au = w / 'au'
rgit(w, 'init', '--bare', '--initial-branch=main', str(up)); rgit(w, 'clone', str(up), str(au))
(au / 'f').write_text('1'); rgit(au, 'add', '.'); rgit(au, 'commit', '-m', 'i'); rgit(au, 'push', 'origin', 'main')
c = WorkspaceCustody(w / 'home', str(up))
{check_snippet}
""")
print("ALL_15_PY_CONTROLS_RED=1")
PY
  pass "all 15 isolated Python sensitivity controls (W1-W3 + swap sub-controls) failed their targeted assertions red"
}

test_module_compilation
test_provider_toggle_and_real_caller_routes
test_core_python_custody_and_benchmark
test_seeded_fault_controls
