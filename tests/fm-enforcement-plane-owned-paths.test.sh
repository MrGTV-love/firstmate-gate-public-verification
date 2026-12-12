#!/usr/bin/env bash
# End-to-end behavior tests for the Vernant + Firstmate enforcement-plane guard.
# Drives real bin/fm-slot-provision-lib.sh, bin/fm-spawn.sh, bin/fm-promote.sh,
# bin/fm-control.sh, bin/fm-pr-auto-review.py, bin/fm-pr-merge.sh, and
# bin/fm-enforcement-plane.py against disposable git worktrees & forge mocks.
# shellcheck disable=SC2016,SC2034
set -euo pipefail

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

EP_BIN="$ROOT/bin/fm-enforcement-plane.py"
PROMOTE_BIN="$ROOT/bin/fm-promote.sh"
CONTROL_BIN="$ROOT/bin/fm-control.sh"

ep_make_repo() {
  local dir=$1 mode=${2:-vernant} base
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  mkdir -p "$dir/src" "$dir/docs" "$dir/scripts/git-stability"
  printf 'print("app")\n' > "$dir/src/app.py"
  printf '# notes\n' > "$dir/docs/notes.md"
  cat > "$dir/scripts/git-stability/provision_existing_slot.py" <<'PY'
import json, os, sys
from pathlib import Path
args = sys.argv[1:]
def val(flag): return args[args.index(flag) + 1]
owned = [args[i + 1] for i, a in enumerate(args) if a == "--owned-path"]
store = Path(os.environ.get("WORKTREE_LIFECYCLE_STORE_DIR") or (Path(val("--repo-root")) / ".slot-store"))
store.mkdir(parents=True, exist_ok=True)
manifest = store / "manifest.json"
rec = {
    "repo_root": os.path.realpath(val("--repo-root")),
    "worktree_path": os.path.realpath(val("--worktree-path")),
    "lifecycle_state": "worktree_active",
    "branch": val("--branch"),
    "base_sha": val("--base-sha"),
    "owner_id": val("--owner-id"),
    "owned_paths": owned,
}
manifest.write_text(json.dumps(rec) + "\n", encoding="utf-8")
print(json.dumps({"state": "PASS", "manifest_path": str(manifest), "worktree_path": rec["worktree_path"],
                  "owner_id": rec["owner_id"], "branch": rec["branch"], "base_sha": rec["base_sha"], "owned_paths": owned}))
PY
  if [ "$mode" = vernant ]; then
    mkdir -p "$dir/.github/workflows" "$dir/.github/v3" "$dir/scripts/ci" "$dir/tools"
    printf 'name: gate\njobs:\n  run:\n    steps:\n      - run: python3 tools/v3_gate.py\n' > "$dir/.github/workflows/pr-policy-gate.yml"
    printf 'name: ci\n' > "$dir/.github/workflows/ci.yml"
    printf '{"strict":true}\n' > "$dir/.github/v3/policy.json"
    printf 'print("gate")\n' > "$dir/scripts/ci/gate.py"
    printf 'print("v3")\n' > "$dir/tools/v3_gate.py"
    printf '{}\n' > "$dir/metrics-baseline.json"
    printf '{}\n' > "$dir/lint-allowlist.json"
  elif [ "$mode" = firstmate ]; then
    mkdir -p "$dir/.github/workflows" "$dir/bin" "$dir/docs/guards" "$dir/.agents/skills/agent-skill-trigger-index"
    printf 'name: ci\n' > "$dir/.github/workflows/ci.yml"
    for f in bin/fm-pr-merge.sh bin/fm-pr-auto-review.py bin/fm-pr-check.sh bin/fm-guard-refcheck.sh \
             bin/fm-guard-readiness.py bin/fm-dod-registry.py bin/fm-review-runner.py bin/fm-fast-guards.sh \
             bin/fm-test-size-guard.sh docs/guards/registry.json docs/cold-verifier-constitution.md \
             .agents/skills/agent-skill-trigger-index/triggers.json bin/a.py bin/b.py; do
      mkdir -p "$dir/$(dirname "$f")"
      case "$f" in
        docs/guards/registry.json) printf '{"guards":[]}\n' > "$dir/$f" ;;
        *.json) printf '{}\n' > "$dir/$f" ;;
        *) printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/$f" ;;
      esac
    done
  fi
  git -C "$dir" add .
  git -C "$dir" -c user.name=ep -c user.email=ep@example.invalid commit -q -m init
  base=$(git -C "$dir" rev-parse HEAD)
  git -C "$dir" update-ref refs/remotes/origin/main "$base"
}

ep_write_contract() {
  local path=$1 scope_line=$2 tmp
  mkdir -p "$(dirname "$path")"
  fm_test_contract "$path"
  python3 - "$path" "$scope_line" <<'PY'
import sys
p, sline = sys.argv[1], sys.argv[2]
lines = open(p, encoding="utf-8").read().splitlines()
out = [sline if line.startswith("- Scope:") else line for line in lines]
open(p, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
}

ep_sha() { shasum -a 256 "$1" | awk '{print $1}'; }

ep_pin_meta() {
  local meta=$1 contract=$2
  local sha; sha=$(ep_sha "$contract")
  python3 - "$meta" "$contract@$sha" <<'PY'
import sys
meta, pin = sys.argv[1], sys.argv[2]
lines = [l for l in open(meta, encoding="utf-8").read().splitlines() if not l.startswith("contract=")]
lines.append("contract=" + pin)
open(meta, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
}

ep_setup_spawn_env() {
  local dir=$1 id=$2 mode=${3:-vernant}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt" store="$dir/store" fakebin="$dir/fakebin"
  ep_make_repo "$proj" "$mode"
  git -C "$proj" worktree add -q -b "fm/$id" "$wt" refs/remotes/origin/main
  mkdir -p "$home/state" "$home/data/$id" "$home/config" "$home/projects" "$store" "$fakebin"
  fm_test_spawn_home "$home" claude >/dev/null
  fakebin=$(fm_test_make_spawn_fakebin "$dir" claude)
  cat > "$fakebin/git" <<SH
#!/usr/bin/env bash
exec "$(command -v git)" "\$@"
SH
  chmod +x "$fakebin/git"
  fm_test_fake_no_mistakes "$fakebin"
  fm_test_fake_gh "$fakebin"
  fm_test_fake_gh_axi "$fakebin"
  fm_test_contract_brief "$home/data/$id/brief.md" || true
  fm_test_spawn_brief "$home" "$id" "Update scoped targets cleanly."
  printf '%s\n' "$home/fake-launch.log" > "$home/.launch"
  printf '%s|%s|%s|%s|%s\n' "$home" "$proj" "$wt" "$store" "$fakebin"
}

ep_real_git_pr_case() {
  local name=$1 repo_mode=${2:-firstmate} scope_line=${3:-'- Scope: `src/app.py`.'} yolo=${4:-off} pr_url=${5:-$AUTO_URL}
  local case_dir sha
  case_dir=$(make_case "$name")
  rm -rf "$case_dir/wt" "$case_dir/project" "$case_dir/fakebin/git"
  ep_make_repo "$case_dir/wt" "$repo_mode"
  git -C "$case_dir/wt" checkout -q -B fm/fixture
  git -C "$case_dir/wt" branch -f main refs/remotes/origin/main
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/origin.git" symbolic-ref HEAD refs/heads/main
  git -C "$case_dir/wt" remote remove origin >/dev/null 2>&1 || true
  git -C "$case_dir/wt" remote add origin "$case_dir/origin.git"
  git -C "$case_dir/wt" push -q origin main fm/fixture
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/wt" rev-parse main > "$case_dir/github-base"
  mkdir -p "$case_dir/home/data/task-x1" "$case_dir/runner"
  ep_write_contract "$case_dir/home/data/task-x1/contract.md" "$scope_line"
  sha=$(ep_sha "$case_dir/home/data/task-x1/contract.md")
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "endpoint_task_id=task-x1" "worktree=$case_dir/wt" "project=$case_dir/project" \
    "kind=ship" "model=gpt-5.1-codex" "branch=fm/fixture" "mode=direct-PR" "yolo=$yolo" \
    "pr=$pr_url" "contract=$case_dir/home/data/task-x1/contract.md@$sha"
  auto_write_brief "$case_dir" "$(printf 'contract=%s/home/data/task-x1/contract.md\n### Mandatory items\n' "$case_dir"; auto_dod_item U1 'U1.' ; auto_dod_item C1 'C1.'; auto_dod_item C2 'C2.'; auto_dod_item C3 'C3.')"
  cat > "$case_dir/home/config/crew-dispatch.json" <<JSON
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"$AUTO_TERRA"},{"harness":"claude","model":"$AUTO_SONNET"}],"fallback":[{"harness":"dsh","model":"$AUTO_DEEPSEEK"}]}]}
JSON
  auto_write_runner "$case_dir"
  auto_block_harnesses "$case_dir"
  printf '%s\n' "$case_dir/fake-runner.sh" > "$case_dir/home/config/review-runner"
  mkdir -p "$case_dir/state/task-x1.inbox/handled"
  printf 'schema=fm-task-inbox.v1\nat=x\n--\nMain init.\n' > "$case_dir/state/task-x1.inbox/handled/001.msg"
  : > "$case_dir/runner.calls"
  : > "$case_dir/explicit-review"
  : > "$case_dir/gh-axi.log"
  add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  printf '%s\n' "$case_dir"
}

ep_publish_pr() {
  local case_dir=$1 out_file=$2
  git -C "$case_dir/wt" push -q -f origin HEAD:refs/pull/9/head HEAD:refs/heads/fm/fixture main:refs/heads/main
  [ ! -d "$case_dir/project/.git" ] || git -C "$case_dir/project" fetch -q origin --prune || true
  git -C "$case_dir/wt" rev-parse HEAD > "$out_file"
  write_github_live_json "$case_dir" "$(cat "$out_file")"
}

ep_commit_change() {
  local wt=$1 rel=$2 content=${3:-edited}
  mkdir -p "$wt/$(dirname "$rel")"
  printf '%s\n' "$content" > "$wt/$rel"
  git -C "$wt" add "$rel"
  git -C "$wt" -c user.name=ep -c user.email=ep@example.invalid commit -q -m "change $rel"
}

test_C01_vernant_provision_block() {
  local case_dir="$TMP_ROOT/c01"
  mkdir -p "$case_dir"
  IFS='|' read -r home proj wt store fakebin <<< "$(ep_setup_spawn_env "$case_dir" t-c01 vernant)"
  ep_write_contract "$home/data/t-c01/contract.md" '- Scope: `src/app.py`.'
  fm_write_meta "$home/state/t-c01.meta" "window=fm-t-c01" "worktree=$wt" "project=$proj" "kind=ship"
  ep_pin_meta "$home/state/t-c01.meta" "$home/data/t-c01/contract.md"

  local target out rc
  for target in .github/workflows/ci.yml .github/v3/policy.json scripts/ci/gate.py tools/v3_gate.py metrics-baseline.json lint-allowlist.json; do
    rc=0
    out=$(bash -c '
      source "$1/bin/fm-wake-lib.sh"; source "$1/bin/fm-backend.sh"; source "$1/bin/fm-control-lib.sh"
      source "$1/bin/fm-task-copy-lib.sh"; source "$1/bin/fm-slot-provision-lib.sh"
      STATE="$2" DATA="$3" FM_HOME="$4" WORKTREE_LIFECYCLE_STORE_DIR="$5" CODEX_HOOK_STATE_DIR="$5" \
        fm_slot_provision fm_slot_run_local "$6" "$7" t-c01 fm/t-c01 "$8/report.json" "" "" "$9"
    ' _ "$ROOT" "$home/state" "$home/data" "$home" "$store" "$proj" "$wt" "$case_dir" "$target" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "C01 direct provision must block $target"
    assert_contains "$out" "enforcement-plane refused" "C01 missing guard message on $target: $out"
    assert_contains "$out" "fm-captain-hold.sh hold" "C01 missing hold escalation hint on $target"
    [ ! -e "$store/manifest.json" ] || fail "C01 wrote manifest for blocked $target"
  done

  # Also test real fresh fm-spawn.sh on governed Vernant repo requesting .github/workflows/ci.yml.
  rm -f "$home/state/t-c01.meta" "$home/state/t-c01.status"
  local sp_rc=0 sp_out
  fm_test_fake_tmux_spawn "$fakebin"
  printf '[]\n' > "$case_dir/pool.json"
  fm_test_pool_treehouse "$fakebin" "$case_dir/pool.json" "$case_dir/pool.log"
  fm_test_pool_row "$case_dir/pool.json" "$wt"
  sp_out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" \
    FM_SPAWN_SKIP_IDLE_PROOF=1 fm_test_run_spawn "$home" "$wt" "$fakebin" t-c01 "$proj" --harness claude --mode direct-PR --yolo on --guard-design-scope exempt-p12 --owned-path .github/workflows/ci.yml 2>&1) || sp_rc=$?
  [ "$sp_rc" -ne 0 ] || fail "C01 fresh fm-spawn must block out-of-contract Vernant path: $sp_out"
  assert_contains "$sp_out" "enforcement-plane refused" "C01 spawn refusal missing message: $sp_out"
  [ ! -s "$case_dir/launch.log" ] || fail "C01 spawn launched worker on blocked path"
  pass "C01 Vernant protected owned_paths blocked across direct provision and fresh fm-spawn"
}

test_C02_firstmate_complete_inventory_and_parent_dir_block() {
  local case_dir="$TMP_ROOT/c02"
  mkdir -p "$case_dir"
  IFS='|' read -r home proj wt store fakebin <<< "$(ep_setup_spawn_env "$case_dir" t-c02 firstmate)"
  ep_write_contract "$home/data/t-c02/contract.md" '- Scope: `bin/fm-pr-merge.sh`.'
  fm_write_meta "$home/state/t-c02.meta" "window=fm-t-c02" "worktree=$wt" "project=$proj" "kind=ship"
  ep_pin_meta "$home/state/t-c02.meta" "$home/data/t-c02/contract.md"

  local target rc out
  for target in bin/fm-pr-auto-review.py bin/fm-pr-check.sh bin/fm-guard-refcheck.sh \
                bin/fm-dod-registry.py bin/fm-review-runner.py ci/pr-gate.py \
                ci/contracts/cc1_startup_platform.sh docs/guards/registry.json \
                docs/cold-verifier-constitution.md .agents/skills/agent-skill-trigger-index/triggers.json \
                . .github bin ci ci/contracts docs docs/guards .agents .agents/skills \
                BIN/FM-GUARD-READINESS.PY .GITHUB/WORKFLOWS/CI.YML; do
    rc=0
    out=$(python3 "$EP_BIN" check-scope --repo "$proj" --worktree "$wt" --meta "$home/state/t-c02.meta" \
      --data-dir "$home/data" --task-id t-c02 --target "$target" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "C02 must block $target: $out"
    assert_contains "$out" "enforcement-plane refused" "C02 missing refusal for $target"
  done

  # Partial dir authorization: docs/guards/ covers docs/guards, NOT parent docs.
  ep_write_contract "$home/data/t-c02/contract.md" '- Scope: `docs/guards/`.'
  ep_pin_meta "$home/state/t-c02.meta" "$home/data/t-c02/contract.md"
  python3 "$EP_BIN" check-scope --repo "$proj" --worktree "$wt" --meta "$home/state/t-c02.meta" \
    --data-dir "$home/data" --task-id t-c02 --target "docs/guards" >/dev/null 2>&1 || fail "C02 docs/guards/ should cover docs/guards"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --worktree "$wt" --meta "$home/state/t-c02.meta" \
    --data-dir "$home/data" --task-id t-c02 --target "docs" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C02 partial docs/guards/ must not widen to parent docs"

  # Vernant scripts parent dir check.
  local vproj="$case_dir/vproj"
  ep_make_repo "$vproj" vernant
  ep_write_contract "$home/data/t-c02/contract.md" '- Scope: `scripts/ci/gate.py`.'
  ep_pin_meta "$home/state/t-c02.meta" "$home/data/t-c02/contract.md"
  rc=0; python3 "$EP_BIN" check-scope --repo "$vproj" --worktree "$vproj" --meta "$home/state/t-c02.meta" \
    --data-dir "$home/data" --task-id t-c02 --target "scripts" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C02 Vernant scripts parent dir must require full scripts/ scope"

  # Finding 1: repo-wide tracked & local allowlist/baseline ancestors outside scripts/ and .github/.
  rc=0; python3 "$EP_BIN" check-scope --repo "$ROOT" --meta "$home/state/t-c02.meta" \
    --data-dir "$home/data" --task-id t-c02 --target "tests/fixtures/slack" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C02 repo-wide allowlist parent tests/fixtures/slack must be protected"
  python3 "$EP_BIN" check-scope --repo "$ROOT" --meta "$home/state/t-c02.meta" \
    --data-dir "$home/data" --task-id t-c02 --target "tests/fm-enforcement-plane-owned-paths.test.sh" >/dev/null 2>&1 \
    || fail "C02 unrelated test file in tests/ must remain non-protected"

  local al_dir="$TMP_ROOT/c02-anc"
  mkdir -p "$al_dir"
  IFS='|' read -r ahome aproj awt astore afake <<< "$(ep_setup_spawn_env "$al_dir" t-c02-anc nonprot)"
  mkdir -p "$aproj/policies/ratchets" "$aproj/policies/docs" "$awt/policies/ratchets" "$awt/policies/docs"
  printf '{}\n' > "$aproj/policies/ratchets/size_baseline.json"
  printf '{}\n' > "$aproj/policies/ratchets/allowlist.json"
  printf '# docs\n' > "$aproj/policies/docs/readme.md"
  printf '{}\n' > "$awt/policies/ratchets/size_baseline.json"
  printf '{}\n' > "$awt/policies/ratchets/allowlist.json"
  printf '# docs\n' > "$awt/policies/docs/readme.md"
  git -C "$aproj" add policies && git -C "$aproj" -c user.name=ep -c user.email=ep@example.invalid commit -q -m policies
  git -C "$aproj" update-ref refs/remotes/origin/main "$(git -C "$aproj" rev-parse HEAD)"
  git -C "$awt" add policies && git -C "$awt" -c user.name=ep -c user.email=ep@example.invalid commit -q -m policies
  ep_write_contract "$ahome/data/t-c02-anc/contract.md" '- Scope: `src/app.py`.'
  fm_write_meta "$ahome/state/t-c02-anc.meta" "window=fm-t-c02-anc" "worktree=$awt" "project=$aproj" "kind=ship"
  ep_pin_meta "$ahome/state/t-c02-anc.meta" "$ahome/data/t-c02-anc/contract.md"
  for target in policies policies/ratchets; do
    rc=0
    out=$(bash -c '
      source "$1/bin/fm-wake-lib.sh"; source "$1/bin/fm-backend.sh"; source "$1/bin/fm-control-lib.sh"
      source "$1/bin/fm-task-copy-lib.sh"; source "$1/bin/fm-slot-provision-lib.sh"
      STATE="$2" DATA="$3" FM_HOME="$4" WORKTREE_LIFECYCLE_STORE_DIR="$5" CODEX_HOOK_STATE_DIR="$5" \
        fm_slot_provision fm_slot_run_local "$6" "$7" t-c02-anc fm/t-c02-anc "$8/r.json" "" "" "$9"
    ' _ "$ROOT" "$ahome/state" "$ahome/data" "$ahome" "$astore" "$aproj" "$awt" "$al_dir" "$target" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "C02 direct provision must block allowlist/baseline parent $target"
    assert_contains "$out" "enforcement-plane refused" "C02 missing refusal for $target: $out"
  done
  # Fresh fm-spawn rejects policies/ratchets and allows non-protected sibling policies/docs.
  rm -f "$ahome/state/t-c02-anc.meta" "$ahome/state/t-c02-anc.status"
  fm_test_fake_tmux_spawn "$afake"
  printf '[]\n' > "$al_dir/pool.json"
  fm_test_pool_treehouse "$afake" "$al_dir/pool.json" "$al_dir/pool.log"
  fm_test_pool_row "$al_dir/pool.json" "$awt"
  rc=0
  out=$(FM_FAKE_LAUNCH_LOG="$al_dir/launch.log" WORKTREE_LIFECYCLE_STORE_DIR="$astore" CODEX_HOOK_STATE_DIR="$astore" \
    FM_SPAWN_SKIP_IDLE_PROOF=1 fm_test_run_spawn "$ahome" "$awt" "$afake" t-c02-anc "$aproj" --harness claude --mode direct-PR --yolo on --owned-path policies/ratchets 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C02 fm-spawn must reject out-of-contract policies/ratchets"
  assert_contains "$out" "enforcement-plane refused" "C02 spawn refusal missing for policies/ratchets: $out"
  # Also verify fm-promote blocks policies/ratchets when out-of-contract.
  mkdir -p "$ahome/data/t-c02-prom"
  fm_test_contract_brief "$ahome/data/t-c02-prom/brief.md" || true
  fm_test_spawn_brief "$ahome" "t-c02-prom" "Scout policies."
  ep_write_contract "$ahome/data/t-c02-prom/contract.md" '- Scope: `src/app.py`.'
  fm_write_meta "$ahome/state/t-c02-prom.meta" "window=fm-t-c02-prom" "endpoint_task_id=t-c02-prom" "worktree=$awt" "project=$aproj" "harness=claude" "kind=scout" "branch=fm/t-c02-prom"
  ep_pin_meta "$ahome/state/t-c02-prom.meta" "$ahome/data/t-c02-prom/contract.md"
  rc=0; out=$(FM_HOME="$ahome" FM_STATE_OVERRIDE="$ahome/state" FM_DATA_OVERRIDE="$ahome/data" FM_CONFIG_OVERRIDE="$ahome/config" \
    "$PROMOTE_BIN" t-c02-prom --mode direct-PR --yolo on --owned-path policies/ratchets 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C02 fm-promote must reject out-of-contract policies/ratchets"
  assert_contains "$out" "enforcement-plane refused" "C02 promote refusal missing for policies/ratchets: $out"

  local awt2="$al_dir/wt2"
  git -C "$aproj" worktree add -q -b "fm/t-c02-ok" "$awt2" HEAD
  fm_test_pool_row "$al_dir/pool.json" "$awt2"
  mkdir -p "$ahome/data/t-c02-ok"
  fm_test_contract_brief "$ahome/data/t-c02-ok/brief.md" || true
  fm_test_spawn_brief "$ahome" "t-c02-ok" "Update non-protected docs."
  ep_write_contract "$ahome/data/t-c02-ok/contract.md" '- Scope: `src/app.py`.'
  out=$(FM_FAKE_LAUNCH_LOG="$al_dir/launch-ok.log" WORKTREE_LIFECYCLE_STORE_DIR="$astore" CODEX_HOOK_STATE_DIR="$astore" \
    FM_SPAWN_SKIP_IDLE_PROOF=1 fm_test_run_spawn "$ahome" "$awt2" "$afake" t-c02-ok "$aproj" --harness claude --mode direct-PR --yolo on --owned-path policies/docs 2>&1) \
    || fail "C02 non-protected sibling policies/docs must pass fm-spawn: $out"
  # Non-git disk-walk fallback also blocks policies/ratchets and allows policies/docs.
  mkdir -p "$al_dir/nongit/policies/ratchets" "$al_dir/nongit/policies/docs"
  printf '{}\n' > "$al_dir/nongit/policies/ratchets/allowlist.json"
  printf '# docs\n' > "$al_dir/nongit/policies/docs/readme.md"
  rc=0; python3 "$EP_BIN" check-scope --repo "$al_dir/nongit" --target policies/ratchets >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C02 non-git fallback must block policies/ratchets"
  python3 "$EP_BIN" check-scope --repo "$al_dir/nongit" --target policies/docs >/dev/null 2>&1 \
    || fail "C02 non-git fallback must allow policies/docs"
  pass "C02 Firstmate #709 gate closure, parent dirs, partial scopes, and APFS case variants enforced"
}

test_C03_relaunch_adopt_block() {
  local case_dir="$TMP_ROOT/c03"
  mkdir -p "$case_dir"
  IFS='|' read -r home proj wt store fakebin <<< "$(ep_setup_spawn_env "$case_dir" t-c03 vernant)"
  ep_write_contract "$home/data/t-c03/contract.md" '- Scope: `src/app.py`. Excluded: `.github/workflows/**`.'
  local base; base=$(git -C "$proj" rev-parse refs/remotes/origin/main)
  cat > "$store/manifest.json" <<JSON
{"repo_root":"$(cd "$proj" && pwd -P)","worktree_path":"$(cd "$wt" && pwd -P)","lifecycle_state":"worktree_active","branch":"fm/t-c03","base_sha":"$base","owner_id":"t-c03","owned_paths":[".github/workflows/ci.yml"]}
JSON
  fm_write_meta "$home/state/t-c03.meta" \
    "window=fmses:fm-t-c03" "endpoint_task_id=t-c03" "worktree=$(cd "$wt" && pwd -P)" "project=$(cd "$proj" && pwd -P)" \
    "harness=claude" "kind=ship" "mode=direct-PR" "yolo=on" "branch=fm/t-c03" \
    "slot_manifest=$store/manifest.json" "slot_base_sha=$base" "slot_owned_path=.github/workflows/ci.yml"
  ep_pin_meta "$home/state/t-c03.meta" "$home/data/t-c03/contract.md"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"#{pane_current_command}"*) echo zsh; exit 0 ;;
  *"#{pane_current_path}"*) echo "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{pane_pid}"*) echo "$$"; exit 0 ;;
  *"#{pane_tty}"*) echo ""; exit 0 ;;
  *"#{pane_id}"*) echo "%1"; exit 0 ;;
esac
case "${1:-}" in
  display-message) echo "fmses:fm-t-c03"; exit 0 ;;
  list-windows) echo "fm-t-c03"; exit 0 ;;
  list-panes) echo "12345 zsh"; exit 0 ;;
  has-session|send-keys|set-window-option) exit 0 ;;
esac
exit 0
SH
  chmod +x "$fakebin/tmux"
  local rc=0 out
  out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" \
    fm_test_run_spawn "$home" "$wt" "$fakebin" t-c03 --relaunch --harness claude 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C03 fm-spawn --relaunch must refuse unapproved manifest adoption: $out"
  assert_contains "$out" "enforcement-plane refused" "C03 relaunch missing message: $out"
  [ ! -s "$case_dir/launch.log" ] || fail "C03 relaunch must not launch worker"

  rc=0
  out=$(bash -c '
    source "$1/bin/fm-wake-lib.sh"; source "$1/bin/fm-backend.sh"; source "$1/bin/fm-control-lib.sh"
    source "$1/bin/fm-task-copy-lib.sh"; source "$1/bin/fm-slot-provision-lib.sh"
    WORKTREE_LIFECYCLE_STORE_DIR="$2" CODEX_HOOK_STATE_DIR="$2" DATA="$3/data" \
      fm_slot_adopt_check "$4" "$5" t-c03 fm/t-c03 "$3/state/t-c03.meta" "$3/state"
  ' _ "$ROOT" "$store" "$home" "$proj" "$wt" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C03 fm_slot_adopt_check must reject excluded manifest"
  assert_contains "$out" "enforcement-plane refused" "C03 adopt check missing message: $out"

  # Also test ungoverned repo (SLOT_GOVERNED=0) where spawn_enforce_protected_scope is the sole guard.
  local ug="$TMP_ROOT/c03-ug"
  mkdir -p "$ug"
  IFS='|' read -r uhome uproj uwt ustore ufake <<< "$(ep_setup_spawn_env "$ug" t-c03-ug firstmate)"
  git -C "$uproj" rm -rq scripts/git-stability && git -C "$uproj" -c user.name=ep -c user.email=ep@example.invalid commit -q -m ungovern
  git -C "$uwt" rm -rq scripts/git-stability && git -C "$uwt" -c user.name=ep -c user.email=ep@example.invalid commit -q -m ungovern
  ep_write_contract "$uhome/data/t-c03-ug/contract.md" '- Scope: `src/app.py`.'
  fm_test_fake_tmux_spawn "$ufake"
  rc=0
  out=$(FM_FAKE_LAUNCH_LOG="$ug/launch.log" FM_SPAWN_SKIP_IDLE_PROOF=1 \
    fm_test_run_spawn "$uhome" "$uwt" "$ufake" t-c03-ug "$uproj" --harness claude --mode direct-PR --yolo on --guard-design-scope exempt-p12 --owned-path bin/fm-pr-merge.sh 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C03 ungoverned --owned-path bin/fm-pr-merge.sh must refuse: $out"
  assert_contains "$out" "enforcement-plane refused" "C03 ungoverned refusal missing: $out"
  [ ! -s "$ug/launch.log" ] || fail "C03 ungoverned launch must not run"

  # SLOT_GOVERNED=0 fm-spawn --relaunch where spawn_enforce_protected_scope is the sole guard.
  git -C "$uproj" update-ref refs/remotes/origin/main "$(git -C "$uproj" rev-parse HEAD)"
  local uwt_rel="$ug/wt-rel" ufake_rel="$ug/fakebin-rel"
  git -C "$uproj" worktree add -q -b "fm/t-c03-ug-rel" "$uwt_rel" refs/remotes/origin/main
  [ ! -e "$uwt_rel/scripts/git-stability/provision_existing_slot.py" ] || fail "C03 uwt_rel must be ungoverned"
  mkdir -p "$uhome/data/t-c03-ug-rel" "$ufake_rel"
  cp -a "$ufake/." "$ufake_rel/"
  cat > "$ufake_rel/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"#{pane_current_command}"*) echo zsh; exit 0 ;;
  *"#{pane_current_path}"*) echo "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{pane_pid}"*) echo "$$"; exit 0 ;;
  *"#{pane_tty}"*) echo ""; exit 0 ;;
  *"#{pane_id}"*) echo "%1"; exit 0 ;;
esac
case "${1:-}" in
  display-message) echo "fmses:fm-t-c03-ug-rel"; exit 0 ;;
  list-windows) echo "fm-t-c03-ug-rel"; exit 0 ;;
  list-panes) echo "12345 zsh"; exit 0 ;;
  capture-pane) exit 0 ;;
  send-keys)
    [ -z "${FM_FAKE_LAUNCH_LOG:-}" ] || printf '%s\n' "$*" >> "$FM_FAKE_LAUNCH_LOG"
    exit 0
    ;;
  has-session|set-window-option) exit 0 ;;
esac
exit 0
SH
  chmod +x "$ufake_rel/tmux"
  fm_test_contract_brief "$uhome/data/t-c03-ug-rel/brief.md" || true
  fm_test_spawn_brief "$uhome" "t-c03-ug-rel" "Relaunch ungoverned scope."
  ep_write_contract "$uhome/data/t-c03-ug-rel/contract.md" '- Scope: `src/app.py`.'
  fm_write_meta "$uhome/state/t-c03-ug-rel.meta" \
    "window=fmses:fm-t-c03-ug-rel" "endpoint_task_id=t-c03-ug-rel" "worktree=$(cd "$uwt_rel" && pwd -P)" \
    "project=$(cd "$uproj" && pwd -P)" "harness=claude" "kind=ship" "mode=direct-PR" "yolo=on" \
    "branch=fm/t-c03-ug-rel" "slot_owned_path=bin/fm-pr-merge.sh"
  ep_pin_meta "$uhome/state/t-c03-ug-rel.meta" "$uhome/data/t-c03-ug-rel/contract.md"
  rc=0
  out=$(FM_FAKE_LAUNCH_LOG="$ug/rel-launch.log" \
    fm_test_run_spawn "$uhome" "$uwt_rel" "$ufake_rel" t-c03-ug-rel --relaunch --harness claude 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C03 ungoverned --relaunch must refuse recorded protected slot_owned_path: $out"
  assert_contains "$out" "enforcement-plane refused" "C03 ungoverned --relaunch refusal missing: $out"
  [ ! -s "$ug/rel-launch.log" ] || fail "C03 ungoverned --relaunch launch must not run"

  # Compliant in-contract --relaunch control on SLOT_GOVERNED=0 repo succeeds.
  ep_write_contract "$uhome/data/t-c03-ug-rel/contract.md" '- Scope: `bin/fm-pr-merge.sh`.'
  ep_pin_meta "$uhome/state/t-c03-ug-rel.meta" "$uhome/data/t-c03-ug-rel/contract.md"
  out=$(FM_FAKE_LAUNCH_LOG="$ug/rel-launch-ok.log" \
    fm_test_run_spawn "$uhome" "$uwt_rel" "$ufake_rel" t-c03-ug-rel --relaunch --harness claude 2>&1) \
    || fail "C03 compliant in-contract ungoverned --relaunch must pass: $out"
  [ -s "$ug/rel-launch-ok.log" ] || fail "C03 compliant --relaunch did not launch"
  pass "C03 --relaunch adoption, adopt check, and ungoverned --owned-path / --relaunch block protected scope"
}

test_C04_promote_block() {
  local case_dir="$TMP_ROOT/c04"
  mkdir -p "$case_dir"
  IFS='|' read -r home proj wt store fakebin <<< "$(ep_setup_spawn_env "$case_dir" t-c04 firstmate)"
  ep_write_contract "$home/data/t-c04/contract.md" '- Scope: `docs/notes.md`.'
  fm_write_meta "$home/state/t-c04.meta" \
    "window=fm-t-c04" "endpoint_task_id=t-c04" "worktree=$wt" "project=$proj" \
    "harness=claude" "kind=scout" "branch=fm/t-c04"
  ep_pin_meta "$home/state/t-c04.meta" "$home/data/t-c04/contract.md"

  local rc=0 out
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$PROMOTE_BIN" t-c04 --mode direct-PR --yolo on --owned-path bin/fm-pr-check.sh 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C04 must block --owned-path bin/fm-pr-check.sh"
  assert_contains "$out" "enforcement-plane refused" "C04 --owned-path refusal missing: $out"
  grep -qx 'kind=scout' "$home/state/t-c04.meta" || fail "C04 corrupted kind on refusal"
  assert_absent "$home/data/t-c04/ship-instructions.md" "C04 wrote ship-instructions on refusal"

  # Dirty protected worktree file must also block promotion even without --owned-path.
  printf '# tampered\n' >> "$wt/bin/fm-guard-refcheck.sh"
  rc=0; out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    "$PROMOTE_BIN" t-c04 --mode direct-PR --yolo on 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C04 must block scout worktree diff on bin/fm-guard-refcheck.sh"
  assert_contains "$out" "enforcement-plane refused" "C04 worktree diff refusal missing: $out"
  grep -qx 'kind=scout' "$home/state/t-c04.meta" || fail "C04 worktree diff changed kind"
  pass "C04 fm-promote.sh blocks out-of-contract --owned-path and scout worktree protected diffs"
}

ep_mock_session_owner() {
  local state=$1 fakebin=$2 pid=$3 real_ps
  real_ps=$(command -v ps)
  printf '%s\n' "$pid" > "$state/.lock"
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
case "\$*" in
  "-o comm= -p $pid"|"-o args= -p $pid") printf 'omp\\n'; exit 0 ;;
esac
exec "$real_ps" "\$@"
SH
  chmod +x "$fakebin/ps"
}

test_C05_control_rerecord_and_relaunch_block() {
  local case_dir="$TMP_ROOT/c05"
  mkdir -p "$case_dir"
  IFS='|' read -r home proj wt store fakebin <<< "$(ep_setup_spawn_env "$case_dir" t-c05 vernant)"
  ep_write_contract "$home/data/t-c05/contract.md" '- Scope: `src/**`.'
  local m0 m1 sha_m1
  m0=$(git -C "$proj" rev-parse refs/remotes/origin/main)
  ep_commit_change "$proj" "src/app.py" "main moved"
  ep_commit_change "$proj" "scripts/ci/check.py" "ci check"
  m1=$(git -C "$proj" rev-parse HEAD)
  git -C "$proj" update-ref refs/remotes/origin/main "$m1"
  git -C "$proj" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$wt" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$wt" -c user.name=ep -c user.email=ep@example.invalid merge -q --no-edit "$m1"
  ep_commit_change "$wt" "scripts/ci/check.py" "widen check"
  cat > "$store/manifest.json" <<JSON
{"repo_root":"$(cd "$proj" && pwd -P)","worktree_path":"$(cd "$wt" && pwd -P)","lifecycle_state":"worktree_active","branch":"fm/t-c05","base_ref":"origin/main","base_sha":"$m1","owner_id":"t-c05","owned_paths":["src","scripts/ci/check.py"]}
JSON
  sha_m1=$(ep_sha "$store/manifest.json")
  fm_write_meta "$home/state/t-c05.meta" \
    "window=fmses:fm-t-c05" "endpoint_task_id=t-c05" "worktree=$(cd "$wt" && pwd -P)" "project=$(cd "$proj" && pwd -P)" \
    "harness=claude" "kind=ship" "mode=direct-PR" "yolo=on" "branch=fm/t-c05" \
    "slot_manifest=$store/manifest.json" "slot_base_sha=$m0" "slot_owned_path=src"
  ep_pin_meta "$home/state/t-c05.meta" "$home/data/t-c05/contract.md"
  cp "$home/state/t-c05.meta" "$case_dir/prior.meta"

  cat > "$fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"#{pane_current_command}"*) echo claude; exit 0 ;;
  *"#{pane_current_path}"*) echo "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{pane_pid}"*) echo "$$"; exit 0 ;;
  *"#{pane_tty}"*) echo ""; exit 0 ;;
esac
case "${1:-}" in
  list-windows) echo "fm-t-c05"; exit 0 ;;
  send-keys*) echo "$*" >> "${FM_CONTROL_KEYS_LOG:-/dev/null}"; exit 0 ;;
esac
echo "12345 claude"
SH
  chmod +x "$fakebin/tmux"

  ep_mock_session_owner "$home/state" "$fakebin" "$$"
  local rc=0 out
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" PATH="$fakebin:$PATH" \
    "$CONTROL_BIN" t-c05 rerecord-slot --check 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C05 rerecord-slot --check must refuse widened protected scope: $out"
  assert_contains "$out" "enforcement-plane refused" "C05 --check missing detail: $out"

  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" PATH="$fakebin:$PATH" \
    "$CONTROL_BIN" t-c05 rerecord-slot --manifest-sha "$sha_m1" --note "widen scope" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C05 rerecord-slot write must refuse widened protected scope"
  cmp -s "$case_dir/prior.meta" "$home/state/t-c05.meta" || fail "C05 rerecord-slot mutated meta on refusal"

  # Out-of-contract recorded slot_owned_path blocks pre-stop relaunch without sending /exit.
  python3 - "$home/state/t-c05.meta" <<'PY'
import sys
p = sys.argv[1]
t = open(p, encoding="utf-8").read().replace("slot_owned_path=src", "slot_owned_path=scripts/ci/check.py")
open(p, "w", encoding="utf-8").write(t)
PY
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" FM_CONFIG_OVERRIDE="$home/config" \
    WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" FM_CONTROL_KEYS_LOG="$case_dir/keys.log" PATH="$fakebin:$PATH" \
    "$CONTROL_BIN" t-c05 relaunch --note "retry" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C05 pre-stop relaunch must block out-of-contract scope"
  [ ! -s "$case_dir/keys.log" ] || fail "C05 pre-stop relaunch touched live worker!"
  pass "C05 fm-control.sh rerecord-slot (--check & write) and pre-stop relaunch block protected widening"
}

test_C06_tampered_symlink_parent_absent_meta_and_scope_grammar() {
  local case_dir="$TMP_ROOT/c06"
  mkdir -p "$case_dir/home/state" "$case_dir/home/data/t-c06" "$case_dir/outside"
  local proj="$case_dir/proj" data="$case_dir/home/data" meta="$case_dir/home/state/t-c06.meta"
  local contract="$data/t-c06/contract.md"
  ep_make_repo "$proj" firstmate

  # (a) Tampered SHA, missing, chmod 000, leaf symlink, symlinked parent dir, hard-link alias, conflicting meta.
  ep_write_contract "$contract" '- Scope: `bin/fm-pr-merge.sh`.'
  fm_write_meta "$meta" "window=fm-t-c06" "worktree=$proj" "project=$proj" "kind=ship"
  ep_pin_meta "$meta" "$contract"
  printf '\n<!-- edit -->\n' >> "$contract"
  local rc=0
  python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 post-spawn contract edit must mismatch SHA-256"

  ep_write_contract "$contract" '- Scope: `bin/fm-pr-merge.sh`.'
  ep_pin_meta "$meta" "$contract"
  chmod 000 "$contract"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  chmod 644 "$contract"
  [ "$rc" -ne 0 ] || fail "C06 chmod 000 contract must fail"

  cp "$contract" "$case_dir/outside/contract.md"
  rm -f "$contract"; ln -s "$case_dir/outside/contract.md" "$contract"
  ep_pin_meta "$meta" "$contract"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 leaf symlink contract must fail"

  # Symlinked parent directory under data/.
  rm -f "$contract"
  ln -s "$case_dir/outside" "$data/t-c06/esc"
  ep_write_contract "$case_dir/outside/sub.md" '- Scope: `bin/fm-pr-merge.sh`.'
  ep_pin_meta "$meta" "$data/t-c06/esc/sub.md"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 symlinked parent directory under data/ must fail"

  # Hard-link alias to brief.md + conflicting contract= lines.
  ep_write_contract "$contract" '- Scope: `bin/fm-pr-merge.sh`.'
  rm -f "$data/t-c06/brief.md"; ln "$contract" "$data/t-c06/brief.md"
  ep_pin_meta "$meta" "$contract"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  rm -f "$data/t-c06/brief.md"
  [ "$rc" -ne 0 ] || fail "C06 hard-link alias to brief.md must fail"

  printf 'contract=%s@%s\n' "$contract" "$(ep_sha "$contract")" >> "$meta"
  echo "contract=$data/t-c06/other.md@$(ep_sha "$contract")" >> "$meta"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 conflicting contract= lines must fail"

  # (b) Absent meta + forged --fresh-contract-pin + ambient FM_SLOT_CONTRACT_PIN.
  fm_write_meta "$meta" "window=fm-t-c06" "worktree=$proj" "project=$proj" "kind=ship"
  ep_pin_meta "$meta" "$contract"
  rc=0; python3 "$EP_BIN" check-scope --meta "$case_dir/home/state/missing.meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 absent meta must fail closed"
  rc=0; python3 "$EP_BIN" check-scope --meta "$case_dir/home/state/missing.meta" --fresh-contract-pin "$contract@$(ep_sha "$contract")" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 unknown --fresh-contract-pin must fail closed"
  rc=0; FM_SLOT_CONTRACT_PIN="$contract@$(ep_sha "$contract")" python3 "$EP_BIN" check-scope --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 ambient FM_SLOT_CONTRACT_PIN must fail closed"

  # Direct fm_slot_provision_run with absent meta must fail closed for protected paths.
  rc=0
  bash -c '
    source "$1/bin/fm-wake-lib.sh"; source "$1/bin/fm-backend.sh"; source "$1/bin/fm-control-lib.sh"
    source "$1/bin/fm-task-copy-lib.sh"; source "$1/bin/fm-slot-provision-lib.sh"
    STATE="$2/home/state" DATA="$2/home/data" FM_HOME="$2/home" FM_SLOT_CONTRACT_PIN="x@0" \
      fm_slot_provision_run true "$3" "$3" missing-id fm/missing "$2/r.json" "" "" bin/fm-pr-merge.sh
  ' _ "$ROOT" "$case_dir" "$proj" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 direct fm_slot_provision_run without meta must fail closed"

  # (c) Strict whitelist grammar negatives & valid forms.
  local bad_scope
  for bad_scope in \
    '- Scope: `bin/**`, but `bin/fm-pr-merge.sh` is prohibited.' \
    '- Scope: `.github/workflows/**` (do not modify ci.yml)' \
    '- Scope: `scripts/ci/**` unless ci.yml breaks' \
    '- Scope: all files under `bin/`' \
    '- Scope: a, b.' \
    '- Scope: *' '- Scope: **' '- Scope: **/*' '- Scope: */*' '- Scope: */**' \
    '- Scope: */workflows/**' '- Scope: **/ci.yml' '- Scope: *.py' '- Scope: .*' '- Scope: .' '- Scope: ./'
  do
    ep_write_contract "$contract" "$bad_scope"
    ep_pin_meta "$meta" "$contract"
    rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "C06 ambiguous/overbroad grammar must fail closed: $bad_scope"
  done

  # Fenced/HTML-commented/unclosed/multi-Scope checks.
  printf '# C\n```\n- Scope: `bin/fm-pr-merge.sh`.\n```\n## Context\n`bin/fm-pr-merge.sh`\n' > "$contract"
  ep_pin_meta "$meta" "$contract"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 fenced-only Scope must fail closed"

  printf '# C\n- Scope: `bin/fm-pr-merge.sh`.\n<!-- unclosed\n' > "$contract"
  ep_pin_meta "$meta" "$contract"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 unclosed HTML comment must fail closed"

  printf '# C\n- Scope: `bin/fm-pr-merge.sh`.\n- Scope: `bin/fm-pr-check.sh`.\n' > "$contract"
  ep_pin_meta "$meta" "$contract"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 multiple Scope blocks must fail closed"

  # Trailing period on src/app.py. allows src/app.py and rejects bin/fm-pr-merge.sh.
  ep_write_contract "$contract" '- Scope: src/app.py.'
  ep_pin_meta "$meta" "$contract"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 trailing dot src/app.py. must not match ."

  # Valid connector syntax ("Limited to ...") and inline "- Scope: bin/a.py, bin/b.py. Excluded: bin/b.py.".
  ep_write_contract "$contract" '- Scope: Limited to bin/fm-pr-merge.sh.'
  ep_pin_meta "$meta" "$contract"
  python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || fail "C06 Limited to form failed"

  ep_write_contract "$contract" '- Scope: bin/a.py, bin/b.py. Excluded: bin/b.py.'
  ep_pin_meta "$meta" "$contract"
  python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/a.py >/dev/null 2>&1 || fail "C06 non-excluded bin/a.py failed"

  ep_write_contract "$contract" '- Scope: bin/**. Excluded: bin/fm-pr-merge.sh.'
  ep_pin_meta "$meta" "$contract"
  python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-check.sh >/dev/null 2>&1 || fail "C06 non-excluded bin/ sibling failed"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 inline Excluded must block bin/fm-pr-merge.sh"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 partial exclusion inside bin must block parent dir bin"

  # Finding 2: wildcard exclusions on enclosing parent directories & compliant controls.
  ep_write_contract "$contract" '- Scope: `bin/**`. Excluded: `**/fm-pr-merge.sh`.'
  ep_pin_meta "$meta" "$contract"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 wildcard **/fm-pr-merge.sh must reject parent dir bin"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 wildcard **/fm-pr-merge.sh must reject bin/fm-pr-merge.sh"
  rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target 'bin/**' >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 wildcard **/fm-pr-merge.sh must reject glob target bin/**"
  python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-spawn.sh >/dev/null 2>&1 \
    || fail "C06 wildcard **/fm-pr-merge.sh must allow bin/fm-spawn.sh"

  ep_write_contract "$contract" '- Scope: `bin/**`. Excluded: `tests/**/helper.sh`.'
  ep_pin_meta "$meta" "$contract"
  python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin >/dev/null 2>&1 \
    || fail "C06 disjoint exclusion tests/**/helper.sh must allow bin"

  ep_write_contract "$contract" '- Scope: `bin/fm-spawn.sh`. Excluded: `**/fm-pr-merge.sh`.'
  ep_pin_meta "$meta" "$contract"
  python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin/fm-spawn.sh >/dev/null 2>&1 \
    || fail "C06 single file bin/fm-spawn.sh with **/fm-pr-merge.sh excluded must pass"

  local wc_excl
  for wc_excl in 'bin/*.py' '*allowlist*' 'bin/[a-z]*.sh'; do
    ep_write_contract "$contract" "- Scope: \`bin/**\`. Excluded: \`$wc_excl\`."
    ep_pin_meta "$meta" "$contract"
    rc=0; python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "C06 wildcard exclusion $wc_excl must reject parent dir bin"
  done
  ep_write_contract "$contract" '- Scope: `bin/**`. Excluded: `tests/[a-z]*.sh`.'
  ep_pin_meta "$meta" "$contract"
  python3 "$EP_BIN" check-scope --repo "$proj" --meta "$meta" --data-dir "$data" --target bin >/dev/null 2>&1 \
    || fail "C06 disjoint char-class exclusion tests/[a-z]*.sh must allow bin"

  local vproj2="$case_dir/vproj2"
  ep_make_repo "$vproj2" vernant
  ep_write_contract "$contract" '- Scope: `scripts/ci/**`. Excluded: `scripts/**/clean_sheet*`.'
  ep_pin_meta "$meta" "$contract"
  rc=0; python3 "$EP_BIN" check-scope --repo "$vproj2" --meta "$meta" --data-dir "$data" --target scripts/ci >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C06 scripts/**/clean_sheet* must reject parent dir scripts/ci"
  pass "C06 tampered/symlink/absent-meta/forged-override and strict whitelist grammar verified"
}

test_C07_in_contract_yolo_and_nonprotected_green() {
  local case_dir="$TMP_ROOT/c07"
  mkdir -p "$case_dir"
  IFS='|' read -r home proj wt store fakebin <<< "$(ep_setup_spawn_env "$case_dir" t-c07 vernant)"
  ep_write_contract "$home/data/t-c07/contract.md" '- Scope: `.github/workflows/ci.yml`, `bin/fm-pr-merge.sh`, `src/**`.'
  fm_test_fake_tmux_spawn "$fakebin"
  printf '[]\n' > "$case_dir/pool.json"
  fm_test_pool_treehouse "$fakebin" "$case_dir/pool.json" "$case_dir/pool.log"
  fm_test_pool_row "$case_dir/pool.json" "$wt"

  # Fresh fm-spawn.sh from NO pre-existing state/t-c07.meta with yolo=on & in-contract protected path.
  local sp_out
  sp_out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" \
    FM_SPAWN_SKIP_IDLE_PROOF=1 fm_test_run_spawn "$home" "$wt" "$fakebin" t-c07 "$proj" --harness claude --mode direct-PR --yolo on --guard-design-scope exempt-p12 --owned-path .github/workflows/ci.yml 2>&1) \
    || fail "C07 fresh in-contract yolo=on spawn failed: $sp_out"
  grep -qx 'yolo=on' "$home/state/t-c07.meta" || fail "C07 lost yolo=on"
  grep -q '^contract=' "$home/state/t-c07.meta" || fail "C07 lost contract pin"

  # Non-protected scripts fixture without contract= continues passing cleanly.
  local np="$TMP_ROOT/c07-nonprot"
  mkdir -p "$np/proj/scripts/git-stability"
  ep_make_repo "$np/proj" nonprot
  python3 "$EP_BIN" check-scope --repo "$np/proj" --worktree "$np/proj" --target scripts --target src/app.py >/dev/null 2>&1 \
    || fail "C07 non-Vernant scripts & non-protected targets must pass cleanly"

  # In-contract fm-promote.sh & fm-control.sh rerecord-slot also succeed under yolo=on.
  local dir2="$TMP_ROOT/c07-promote"
  mkdir -p "$dir2"
  IFS='|' read -r h2 p2 w2 s2 f2 <<< "$(ep_setup_spawn_env "$dir2" t-p07 firstmate)"
  ep_write_contract "$h2/data/t-p07/contract.md" '- Scope: `bin/fm-pr-merge.sh`.'
  fm_write_meta "$h2/state/t-p07.meta" "window=fmses:fm-t-p07" "endpoint_task_id=t-p07" "worktree=$w2" "project=$p2" "harness=claude" "kind=scout" "branch=fm/t-p07"
  ep_pin_meta "$h2/state/t-p07.meta" "$h2/data/t-p07/contract.md"
  FM_HOME="$h2" FM_STATE_OVERRIDE="$h2/state" FM_DATA_OVERRIDE="$h2/data" FM_CONFIG_OVERRIDE="$h2/config" \
    WORKTREE_LIFECYCLE_STORE_DIR="$s2" CODEX_HOOK_STATE_DIR="$s2" \
    "$PROMOTE_BIN" t-p07 --mode direct-PR --yolo on --owned-path bin/fm-pr-merge.sh >/dev/null 2>&1 \
    || fail "C07 in-contract promote failed"
  grep -qx 'yolo=on' "$h2/state/t-p07.meta" || fail "C07 promote lost yolo=on"

  # In-contract --relaunch adoption and fm-control rerecord-slot also succeed under yolo=on.
  local dir3="$TMP_ROOT/c07-adopt" m3
  mkdir -p "$dir3"
  IFS='|' read -r h3 p3 w3 s3 f3 <<< "$(ep_setup_spawn_env "$dir3" t-a07 firstmate)"
  ep_write_contract "$h3/data/t-a07/contract.md" '- Scope: `bin/fm-pr-merge.sh`.'
  m3=$(git -C "$p3" rev-parse refs/remotes/origin/main)
  cat > "$s3/manifest.json" <<JSON
{"repo_root":"$(cd "$p3" && pwd -P)","worktree_path":"$(cd "$w3" && pwd -P)","lifecycle_state":"worktree_active","branch":"fm/t-a07","base_ref":"origin/main","base_sha":"$m3","owner_id":"t-a07","owned_paths":["bin/fm-pr-merge.sh"]}
JSON
  fm_write_meta "$h3/state/t-a07.meta" "window=fmses:fm-t-a07" "endpoint_task_id=t-a07" \
    "worktree=$(cd "$w3" && pwd -P)" "project=$(cd "$p3" && pwd -P)" "harness=claude" "kind=ship" \
    "mode=direct-PR" "yolo=on" "branch=fm/t-a07" "slot_manifest=$s3/manifest.json" "slot_base_sha=$m3" \
    "slot_owned_path=bin/fm-pr-merge.sh"
  ep_pin_meta "$h3/state/t-a07.meta" "$h3/data/t-a07/contract.md"
  bash -c '
    source "$1/bin/fm-wake-lib.sh"; source "$1/bin/fm-backend.sh"; source "$1/bin/fm-control-lib.sh"
    source "$1/bin/fm-task-copy-lib.sh"; source "$1/bin/fm-slot-provision-lib.sh"
    WORKTREE_LIFECYCLE_STORE_DIR="$2" CODEX_HOOK_STATE_DIR="$2" DATA="$3/data" \
      fm_slot_adopt_check "$4" "$5" t-a07 fm/t-a07 "$3/state/t-a07.meta" "$3/state"
  ' _ "$ROOT" "$s3" "$h3" "$p3" "$w3" >/dev/null 2>&1 || fail "C07 in-contract adoption failed"
  ep_commit_change "$p3" "src/other.txt" "advance"
  local m3n sha3n
  m3n=$(git -C "$p3" rev-parse HEAD)
  git -C "$p3" update-ref refs/remotes/origin/main "$m3n"
  git -C "$p3" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$w3" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  git -C "$w3" -c user.name=ep -c user.email=ep@example.invalid merge -q --no-edit "$m3n"
  cat > "$s3/manifest.json" <<JSON
{"repo_root":"$(cd "$p3" && pwd -P)","worktree_path":"$(cd "$w3" && pwd -P)","lifecycle_state":"worktree_active","branch":"fm/t-a07","base_ref":"origin/main","base_sha":"$m3n","owner_id":"t-a07","owned_paths":["bin/fm-pr-merge.sh"]}
JSON
  sha3n=$(ep_sha "$s3/manifest.json")
  ep_mock_session_owner "$h3/state" "$f3" "$$"
  cat > "$f3/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *"#{pane_current_command}"*) echo zsh; exit 0 ;;
  *"#{pane_current_path}"*) echo "${FM_FAKE_PANE_PATH:-}"; exit 0 ;;
  *"#{pane_pid}"*) echo "$$"; exit 0 ;;
  *"#{pane_tty}"*) echo ""; exit 0 ;;
esac
case "${1:-}" in
  list-windows) echo "fm-t-a07"; exit 0 ;;
esac
exit 0
SH
  chmod +x "$f3/tmux"
  FM_HOME="$h3" FM_STATE_OVERRIDE="$h3/state" FM_DATA_OVERRIDE="$h3/data" FM_CONFIG_OVERRIDE="$h3/config" \
    WORKTREE_LIFECYCLE_STORE_DIR="$s3" CODEX_HOOK_STATE_DIR="$s3" PATH="$f3:$PATH" \
    "$CONTROL_BIN" t-a07 rerecord-slot --manifest-sha "$sha3n" --note "in-contract renewal" >/dev/null 2>&1 \
    || fail "C07 in-contract rerecord-slot failed"

  # Failed fresh spawn after provisional meta removes provisional state/<id>.meta cleanly on abort.
  local dir4="$TMP_ROOT/c07-abort"
  mkdir -p "$dir4"
  IFS='|' read -r h4 p4 w4 s4 f4 <<< "$(ep_setup_spawn_env "$dir4" t-ab07 firstmate)"
  ep_write_contract "$h4/data/t-ab07/contract.md" '- Scope: `bin/fm-pr-merge.sh`.'
  cat > "$f4/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in new-window) exit 1 ;; esac
exit 0
SH
  chmod +x "$f4/tmux"
  local ab_rc=0
  FM_SPAWN_SKIP_IDLE_PROOF=1 fm_test_run_spawn "$h4" "$w4" "$f4" t-ab07 "$p4" --harness claude --mode direct-PR --yolo on --guard-design-scope exempt-p12 --owned-path bin/fm-pr-merge.sh >/dev/null 2>&1 || ab_rc=$?
  [ "$ab_rc" -ne 0 ] || fail "C07 aborted spawn expected failure"
  [ ! -e "$h4/state/t-ab07.meta" ] || fail "C07 aborted spawn left orphaned provisional meta"
  pass "C07 fresh spawn (with provisional meta & abort rollback), adopt, promote, rerecord, and non-protected succeed"
}

test_C08_supervisor_contract_repin_allows_and_unpinned_answers_reject() {
  local case_dir
  case_dir=$(ep_real_git_pr_case c08 vernant '- Scope: `src/app.py`.' on)
  ep_commit_change "$case_dir/wt" "scripts/ci/gate.py" "modified gate"
  ep_publish_pr "$case_dir" "$case_dir/h1"
  record_review "$case_dir" "$AUTO_URL" "$(cat "$case_dir/h1")" --reader-model "$AUTO_SONNET" >/dev/null
  cat > "$case_dir/home/data/task-x1/hold.json" <<'JSON'
{"task":"task-x1","decision":"approve","answer":"yes allow scripts/ci/gate.py"}
JSON
  printf '{"task":"task-x1","answer":"yes"}\n' > "$case_dir/state/captain-hold-answers.jsonl"
  printf 'schema=fm-task-inbox.v1\nat=x\n--\nApprove scripts/ci/gate.py.\n' > "$case_dir/state/task-x1.inbox/handled/002.msg"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    python3 "$ROOT/bin/fm-review-record.py" captain-word --pr "$AUTO_URL" --head "$(cat "$case_dir/h1")" \
      --decision-file "$case_dir/home/data/task-x1/hold.json" >/dev/null 2>&1 || true

  local rc=0
  run_pr_merge "$case_dir" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C08 unpinned answers/captain-word/inbox must never bypass guard"
  ! grep -q '^pr merge ' "$case_dir/gh.log" || fail "C08 merged without supervisor contract re-pin"

  # Unpinned edit to contract.md without updating meta contract=<path>@<new_sha256> stays blocked.
  ep_write_contract "$case_dir/home/data/task-x1/contract.md" '- Scope: `src/app.py`, `scripts/ci/gate.py`.'
  rc=0; run_pr_merge "$case_dir" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C08 unpinned contract.md edit must still fail SHA verification"

  # Unconfined supervisor updates state/<id>.meta to new SHA-256 -> succeeds cleanly; sibling still blocked!
  ep_pin_meta "$case_dir/state/task-x1.meta" "$case_dir/home/data/task-x1/contract.md"
  printf 'guard_design_scope=exempt-p12\n' >> "$case_dir/state/task-x1.meta"
  rc=0; python3 "$EP_BIN" check-scope --repo "$case_dir/wt" --meta "$case_dir/state/task-x1.meta" \
    --data-dir "$case_dir/home/data" --target scripts/ci/other.py >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C08 unapproved sibling scripts/ci/other.py must still stay blocked"
  local m_out
  m_out=$(run_pr_merge "$case_dir" task-x1 "$AUTO_URL" 2>&1) \
    || fail "C08 supervisor-amended & re-pinned merge failed: $m_out"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  pass "C08 unpinned hold-answers/captain-word/inbox reject; supervisor re-pin allows exact scope"
}

test_C09_auto_review_diverged_rename_and_dod_carryover_boundary() {
  # 1. Diverged base-tip convergence + out-of-contract + partial scope + rename/delete + failed merge-base.
  local c1; c1=$(ep_real_git_pr_case c09-div firstmate '- Scope: `bin/fm-pr-merge.sh`.' on)
  local base_orig; base_orig=$(cat "$c1/github-base")
  ep_commit_change "$c1/wt" "bin/fm-pr-merge.sh" "# authorized scope change"
  ep_commit_change "$c1/wt" ".github/workflows/ci.yml" "converged-bytes"
  git -C "$c1/wt" push -q -f origin HEAD:refs/pull/9/head
  git -C "$c1/wt" rev-parse HEAD > "$c1/h1"
  git -C "$c1/wt" checkout -q -b base-adv "$base_orig"
  ep_commit_change "$c1/wt" ".github/workflows/ci.yml" "converged-bytes"
  git -C "$c1/wt" branch -f main HEAD
  git -C "$c1/wt" rev-parse main > "$c1/github-base"
  git -C "$c1/wt" checkout -q fm/fixture
  write_github_live_json "$c1" "$(cat "$c1/h1")"
  AUTO_TASK=task-x1 auto_step "$c1"
  expect_code 0 "$(auto_calls "$c1")" "C09 diverged convergence must hold before reader dispatch"
  expect_code 0 "$(auto_merges "$c1")" "C09 diverged convergence must not merge"
  case "$(AUTO_TASK=task-x1 auto_state "$c1")" in "held: enforcement-plane refused"*) ;; *) fail "C09 expected enforcement-plane held on diverged history" ;; esac

  # 2. Rename & delete of protected file caught with --no-renames.
  local c2; c2=$(ep_real_git_pr_case c09-ren firstmate '- Scope: `src/app.py`.' on)
  git -C "$c2/wt" mv bin/fm-pr-check.sh bin/moved.sh
  git -C "$c2/wt" -c user.name=ep -c user.email=ep@example.invalid commit -q -m rename
  git -C "$c2/wt" push -q -f origin HEAD:refs/pull/9/head
  git -C "$c2/wt" rev-parse HEAD > "$c2/h1"
  write_github_live_json "$c2" "$(cat "$c2/h1")"
  AUTO_TASK=task-x1 auto_step "$c2"
  expect_code 0 "$(auto_calls "$c2")" "C09 rename must hold before reader dispatch"
  case "$(AUTO_TASK=task-x1 auto_state "$c2")" in "held: enforcement-plane refused"*) ;; *) fail "C09 rename must hold at enforcement-plane" ;; esac

  # 3. dod-registry carryover block (both advance() AND direct try_dod_registry_carryover).
  local c3; c3=$(ep_real_git_pr_case c09-cov firstmate '- Scope: `src/app.py`.' on)
  ep_commit_change "$c3/wt" "bin/fm-guard-readiness.py" "# gate edit"
  ep_publish_pr "$c3" "$c3/h1"
  local h3 csha tsha bsha rec_sha
  h3=$(cat "$c3/h1")
  csha=$(ep_sha "$c3/home/data/task-x1/contract.md")
  tsha=$(git -C "$c3/wt" rev-parse "$h3^{tree}")
  bsha=$(git -C "$c3/wt" merge-base main "$h3")
  mkdir -p "$c3/rep"
  cat > "$c3/rep/review.md" <<EOF
VERDICT: PASS head=$tsha
DoD U1: Passed - ok
DoD C1: Passed - ok
DoD C2: Passed - ok
DoD C3: Passed - ok
Assumption A1: held - ok
Protected class: no - ok
- Loosens a deny or allow list: no - ok
- Widens what a guard permits: no - ok
- Touches customer data, billing or spend: no - ok
VERDICT: PASS
EOF
  python3 - "$c3/rep/session-record.jsonl" "$AUTO_SONNET" "$csha" "$tsha" <<'PY'
import json, sys
p, model, csha, tsha = sys.argv[1:]
rows = [
    {"type": "user", "message": {"content": f"contract={csha} target={tsha}"}},
    {"type": "assistant", "message": {"model": model, "content": [{"type": "tool_use", "id": "t1", "name": "Skill", "input": {"skill": "assess-done-and-grade"}}]}},
    {"type": "user", "sourceToolUseID": "t1", "message": {"content": "Base directory for this skill: /repo/.claude/skills/assess-done-and-grade\n"}},
]
open(p, "w", encoding="utf-8").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
  rec_sha=$(ep_sha "$c3/rep/session-record.jsonl")
  FM_HOME="$c3/home" FM_STATE_OVERRIDE="$c3/state" FM_CONFIG_OVERRIDE="$c3/home/config" \
    python3 "$ROOT/bin/fm-dod-registry.py" register \
      --dod-id DOD-X-r1 --contract "$c3/home/data/task-x1/contract.md" \
      --stage implementation --repo example/repo --repo-root "$c3/wt" >/dev/null
  FM_HOME="$c3/home" FM_STATE_OVERRIDE="$c3/state" FM_CONFIG_OVERRIDE="$c3/home/config" \
    python3 "$ROOT/bin/fm-dod-registry.py" record-outcome \
      --dod-id DOD-X-r1 --verdict PASS --repo example/repo --commit-sha "$tsha" \
      --base-sha "$bsha" --surface-tree-sha "$tsha" --reader-model "$AUTO_SONNET" \
      --author-families openai --isolated --skill-receipt-sha256 "$rec_sha" \
      --criteria-grades '{"U1":"Passed","C1":"Passed","C2":"Passed","C3":"Passed"}' \
      --report-path "$c3/rep/review.md" >/dev/null
  FM_HOME="$c3/home" FM_STATE_OVERRIDE="$c3/state" FM_DATA_OVERRIDE="$c3/home/data" FM_CONFIG_OVERRIDE="$c3/home/config" \
    python3 - "$ROOT" "$c3" "$AUTO_URL" "$h3" "$bsha" <<'PY'
import importlib.util, os, pathlib, sys
root, c3, url, h3, bsha = sys.argv[1:]
spec = importlib.util.spec_from_file_location("ar", os.path.join(root, "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
meta = ar.read_meta(home, "task-x1")
plan = {"groups": {"ship": [{"model": "gpt-5.1-codex", "family": "openai"}]}}
side = ar.Sidecar(home, "task-x1", url)
carried = ar.try_dod_registry_carryover(home, "task-x1", url, h3, bsha, meta, side, plan)
assert carried == "held", f"carryover must hold on out-of-contract protected diff, got {carried!r}"
assert not (pathlib.Path(c3) / "state" / "review-records.jsonl").exists()
PY
  AUTO_TASK=task-x1 auto_step "$c3"
  expect_code 0 "$(auto_calls "$c3")" "C09 carryover path must stay held"

  # 4. In-contract yolo=on auto-merges cleanly after cross-family PASS.
  local c4; c4=$(ep_real_git_pr_case c09-ok firstmate '- Scope: `bin/fm-pr-merge.sh`.' on)
  printf 'guard_design_scope=exempt-p12\n' >> "$c4/state/task-x1.meta"
  ep_commit_change "$c4/wt" "bin/fm-pr-merge.sh" "# authorized gate fix"
  ep_publish_pr "$c4" "$c4/h1"
  AUTO_TASK=task-x1 auto_step "$c4"; auto_wait "$c4"; AUTO_TASK=task-x1 auto_step "$c4"
  expect_code 1 "$(auto_merges "$c4")" "C09 in-contract verified yolo=on PR must auto-merge"
  pass "C09 fm-pr-auto-review.py blocks diverged/rename/carryover and auto-merges in-contract yolo=on"
}

test_C10_pr_merge_forges_diverged_taskless_repair_lane_and_overrides() {
  # 1. Task-backed GitHub --repair-lane: in-contract succeeds, out-of-contract & taskless fail!
  local rl_ok; rl_ok=$(ep_real_git_pr_case c10-rl-ok firstmate '- Scope: `bin/fm-pr-merge.sh`.' on)
  cat > "$rl_ok/wt/bin/fm-fast-guards.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$rl_ok/wt/bin/fm-fast-guards.sh"
  git -C "$rl_ok/wt" add bin/fm-fast-guards.sh
  git -C "$rl_ok/wt" -c user.name=ep -c user.email=ep@example.invalid commit -q -m base-fg
  git -C "$rl_ok/wt" branch -f main HEAD
  git -C "$rl_ok/wt" rev-parse HEAD > "$rl_ok/github-base"
  ep_commit_change "$rl_ok/wt" "bin/fm-pr-merge.sh" "# repair lane in contract"
  ep_publish_pr "$rl_ok" "$rl_ok/h1"
  local rl_out
  rl_out=$(run_pr_merge "$rl_ok" task-x1 "$AUTO_URL" --repair-lane 2>&1) \
    || fail "C10 in-contract task-backed --repair-lane failed to merge: $rl_out"
  assert_logged_gh_merge "$rl_ok" 9 example/repo --squash

  # Out-of-contract task-backed --repair-lane blocks.
  local rl_bad; rl_bad=$(ep_real_git_pr_case c10-rl-bad firstmate '- Scope: `bin/fm-pr-merge.sh`.' on)
  ep_commit_change "$rl_bad/wt" "bin/fm-pr-check.sh" "# unapproved"
  git -C "$rl_bad/wt" rev-parse HEAD > "$rl_bad/h1"
  add_gh_mocks "$rl_bad" "$(cat "$rl_bad/h1")"
  local rc=0
  run_pr_merge "$rl_bad" task-x1 "$AUTO_URL" --repair-lane >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C10 out-of-contract --repair-lane must refuse"
  ! grep -q '^pr merge ' "$rl_bad/gh.log" || fail "C10 out-of-contract --repair-lane merged!"

  # Taskless --repair-lane touching bin/fm-fast-guards.sh blocks.
  local tl; tl=$(make_case c10-tl-block); rm -f "$tl/fakebin/git"
  ep_make_repo "$tl/wt" firstmate
  git -C "$tl/wt" remote add origin https://github.com/example/repo.git
  ep_commit_change "$tl/wt" "bin/fm-fast-guards.sh" "# tampered fast guards"
  git -C "$tl/wt" rev-parse HEAD > "$tl/h1"
  git -C "$tl/wt" rev-parse refs/remotes/origin/main > "$tl/github-base"
  add_gh_mocks "$tl" "$(cat "$tl/h1")"
  landing_home_config "$tl/wt" github.com/example/repo
  rc=0
  FM_GUARD_EVENT_LOG="$tl/ev.jsonl" FM_TEST_CODE_ROOT="$tl/wt" FM_TEST_HOME="$tl/wt" FM_TEST_STATE="$tl/wt/state" \
    run_pr_merge "$tl" pr-github.com-example-repo-9 "$AUTO_URL" --repair-lane >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C10 taskless --repair-lane touching protected path must block"
  ! grep -q '^pr merge ' "$tl/gh.log" || fail "C10 taskless --repair-lane merged!"

  # GitLab & Forgejo real-diff enforcement (out-of-contract refused vs in-contract yolo=on merged).
  local gl_bad gl_head gl_base gl_out
  gl_bad=$(ep_real_git_pr_case c10-gl-bad vernant '- Scope: `src/app.py`.' on "$MR_URL")
  ep_commit_change "$gl_bad/wt" ".github/workflows/ci.yml" "# unapproved gl"
  git -C "$gl_bad/wt" push -q -f origin HEAD:refs/heads/fm/fixture
  git -C "$gl_bad/project" fetch -q origin --prune || true
  gl_head=$(git -C "$gl_bad/wt" rev-parse HEAD); gl_base=$(cat "$gl_bad/github-base")
  add_glab_mock "$gl_bad" "$gl_head"; : > "$gl_bad/glab.log"
  cat > "$gl_bad/mr.json" <<JSON
{"iid":7,"target_branch":"main","state":"opened","detailed_merge_status":"mergeable","has_conflicts":false,"blocking_discussions_resolved":true,"sha":"$gl_head","head_pipeline":{"sha":"$gl_head","status":"success"},"diff_refs":{"head_sha":"$gl_head","base_sha":"$gl_base"},"merge_when_pipeline_succeeds":false,"merge_after":null,"description":""}
JSON
  write_mr_json "$gl_bad/mr-post.json" state=merged
  record_review "$gl_bad" "$MR_URL" "$gl_head" --reader-model "$AUTO_SONNET" >/dev/null
  printf 'guard_design_scope=exempt-p12\n' >> "$gl_bad/state/task-x1.meta"
  rc=0; gl_out=$(run_pr_merge "$gl_bad" task-x1 "$MR_URL" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C10 GitLab out-of-contract protected diff must refuse"
  assert_contains "$gl_out" "enforcement-plane refused" "C10 GitLab refused for wrong reason: $gl_out"
  ! grep -q ' mr merge ' "$gl_bad/glab.log" || fail "C10 GitLab refused case called glab mr merge"

  ep_write_contract "$gl_bad/home/data/task-x1/contract.md" '- Scope: `.github/workflows/ci.yml`.'
  ep_pin_meta "$gl_bad/state/task-x1.meta" "$gl_bad/home/data/task-x1/contract.md"
  gl_out=$(run_pr_merge "$gl_bad" task-x1 "$MR_URL" 2>&1) || fail "C10 GitLab in-contract merge failed: $gl_out"
  grep -q ' mr merge ' "$gl_bad/glab.log" || fail "C10 GitLab in-contract did not invoke glab mr merge"

  local fj_bad fj_head fj_base fj_out
  fj_bad=$(ep_real_git_pr_case c10-fj-bad firstmate '- Scope: `src/app.py`.' on "$FJ_URL")
  ep_commit_change "$fj_bad/wt" "bin/fm-pr-check.sh" "# unapproved fj"
  git -C "$fj_bad/wt" push -q -f origin HEAD:refs/heads/fm/fixture
  git -C "$fj_bad/project" fetch -q origin --prune || true
  fj_head=$(git -C "$fj_bad/wt" rev-parse HEAD); fj_base=$(cat "$fj_bad/github-base")
  add_tea_mock "$fj_bad" "$fj_head"; : > "$fj_bad/tea.log"
  write_tea_logins_json "$fj_bad/tea-logins.json" "$FJ_LOGIN" "https://$FJ_HOST"
  cat > "$fj_bad/pr.json" <<JSON
{"number":9,"state":"open","mergeable":true,"merged":false,"draft":false,"head":{"sha":"$fj_head"},"base":{"ref":"main","sha":"$fj_base"},"body":""}
JSON
  write_forgejo_pr_json "$fj_bad/pr-post.json" state=closed mergeable=false merged=true head="$fj_head"
  write_forgejo_status_json "$fj_bad/tea-status.json"
  printf '%s\n' "$fj_head" > "$fj_bad/tea-expected-head"
  record_review "$fj_bad" "$FJ_URL" "$fj_head" --reader-model "$AUTO_SONNET" >/dev/null
  printf 'guard_design_scope=exempt-p12\n' >> "$fj_bad/state/task-x1.meta"
  rc=0; fj_out=$(run_pr_merge "$fj_bad" task-x1 "$FJ_URL" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C10 Forgejo out-of-contract protected diff must refuse"
  assert_contains "$fj_out" "enforcement-plane refused" "C10 Forgejo refused for wrong reason: $fj_out"
  ! grep -q 'POST /repos/.*pulls/9/merge' "$fj_bad/tea.log" || fail "C10 Forgejo refused case called POST merge"

  ep_write_contract "$fj_bad/home/data/task-x1/contract.md" '- Scope: `bin/fm-pr-check.sh`.'
  ep_pin_meta "$fj_bad/state/task-x1.meta" "$fj_bad/home/data/task-x1/contract.md"
  fj_out=$(run_pr_merge "$fj_bad" task-x1 "$FJ_URL" 2>&1) || fail "C10 Forgejo in-contract merge failed: $fj_out"
  grep -q 'POST /repos/.*pulls/9/merge' "$fj_bad/tea.log" || fail "C10 Forgejo in-contract did not merge"

  # Failed merge-base (unrelated orphan base commit) and failed git shim fail closed.
  git -C "$rl_bad/wt" checkout --orphan orphan-base >/dev/null 2>&1
  ep_commit_change "$rl_bad/wt" "orphan.txt" "orphan"
  local orphan_sha; orphan_sha=$(git -C "$rl_bad/wt" rev-parse HEAD)
  rc=0; python3 "$EP_BIN" check-diff --repo "$rl_bad/wt" --base "$orphan_sha" --head "$(cat "$rl_bad/h1")" \
    --meta "$rl_bad/state/task-x1.meta" --data-dir "$rl_bad/home/data" --no-fetch >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C10 unrelated-history failed merge-base must fail closed"

  # Failing git shim on PATH must fail closed in fm-pr-merge.sh.
  local rl_shim shim_out real_git
  real_git=$(command -v git)
  rl_shim=$(ep_real_git_pr_case c10-rl-git-shim firstmate '- Scope: `bin/fm-pr-merge.sh`.' on)
  ep_commit_change "$rl_shim/wt" "src/app.py" "# harmless change"
  ep_publish_pr "$rl_shim" "$rl_shim/h1"
  cat > "$rl_shim/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in *" diff "*) exit 1 ;; esac
exec "$real_git" "\$@"
SH
  chmod +x "$rl_shim/fakebin/git"
  rc=0; shim_out=$(run_pr_merge "$rl_shim" task-x1 "$AUTO_URL" --repair-lane 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C10 failing git diff shim must fail closed"
  assert_contains "$shim_out" "GIT_DIFF_FAILED" "C10 expected GIT_DIFF_FAILED: $shim_out"

  # Advisory non-protected bin/fm-test-size-guard.sh --repair-lane still merges without contract=.
  local adv; adv=$(ep_real_git_pr_case c10-adv firstmate '- Scope: `src/app.py`.' on)
  grep -v '^contract=' "$adv/state/task-x1.meta" > "$adv/state/task-x1.meta.tmp"
  mv "$adv/state/task-x1.meta.tmp" "$adv/state/task-x1.meta"
  cat > "$adv/wt/bin/fm-fast-guards.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  chmod +x "$adv/wt/bin/fm-fast-guards.sh"
  git -C "$adv/wt" add bin/fm-fast-guards.sh
  git -C "$adv/wt" -c user.name=ep -c user.email=ep@example.invalid commit -q -m fg
  git -C "$adv/wt" branch -f main HEAD
  git -C "$adv/wt" rev-parse HEAD > "$adv/github-base"
  ep_commit_change "$adv/wt" "bin/fm-test-size-guard.sh" "# size guard update"
  ep_publish_pr "$adv" "$adv/h1"
  local adv_out
  adv_out=$(run_pr_merge "$adv" task-x1 "$AUTO_URL" --repair-lane 2>&1) || fail "C10 advisory fm-test-size-guard --repair-lane should merge: $adv_out"
  assert_logged_gh_merge "$adv" 9 example/repo --squash
  pass "C10 fm-pr-merge.sh enforces scope across GitHub/repair-lane/taskless, GitLab, Forgejo, and git failures"
}

test_C11_moving_inputs_python315_and_new_forms() {
  local py_bin=/opt/homebrew/bin/python3
  [ -x "$py_bin" ] || py_bin=$(command -v python3)
  local case_dir="$TMP_ROOT/c11"
  mkdir -p "$case_dir/home/state" "$case_dir/home/data/t-c11" "$case_dir/repo/.github/workflows" "$case_dir/repo/scripts/gates"
  printf 'name: p\njobs:\n  g:\n    steps:\n      - run: python3 scripts/gates/custom_gate.py\n' \
    > "$case_dir/repo/.github/workflows/pr-policy-gate.yml"
  printf 'print("g")\n' > "$case_dir/repo/scripts/gates/custom_gate.py"
  "$py_bin" - "$case_dir/home/data/t-c11/contract.md" <<'PY'
import sys
open(sys.argv[1], "wb").write(
    b"# Contract\r\n"
    b"## FutureField\r\nignored: forward-compat\r\n"
    b"## Scope\r\n`src/app.py`\r\n`scripts/gates/custom_gate.py`\r\n\r\n"
    b"### Out of scope\r\n`bin/fm-pr-check.sh`\r\n"
)
PY
  fm_write_meta "$case_dir/home/state/t-c11.meta" "kind=ship"
  ep_pin_meta "$case_dir/home/state/t-c11.meta" "$case_dir/home/data/t-c11/contract.md"
  "$py_bin" "$EP_BIN" check-scope --repo "$case_dir/repo" --meta "$case_dir/home/state/t-c11.meta" \
    --data-dir "$case_dir/home/data" --target scripts/gates/custom_gate.py >/dev/null 2>&1 \
    || fail "C11 Python 3.15 moving-inputs CRLF ## Scope should authorize custom_gate.py"
  local rc=0
  "$py_bin" "$EP_BIN" check-scope --repo "$case_dir/repo" --meta "$case_dir/home/state/t-c11.meta" \
    --data-dir "$case_dir/home/data" --target bin/fm-pr-check.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "C11 ### Out of scope must block bin/fm-pr-check.sh"
  pass "C11 moving-inputs Python 3.15 CRLF/headings/pr-policy-gate checks pass"
}

test_C12_root_policy_gate_scripts_and_non_gate_counterpart() {
  # Finding 3: multiline run: | and root-level pr-policy-gate.yml scripts across assignment, auto-review, and pr-merge.
  local case_dir="$TMP_ROOT/c12"
  mkdir -p "$case_dir"
  IFS='|' read -r home proj wt store fakebin <<< "$(ep_setup_spawn_env "$case_dir" t-c12 vernant)"
  local gate_yml
  gate_yml=$(cat <<'YAML'
name: gate
jobs:
  run:
    steps:
      - run: |
          echo preparing
          # don't break on apostrophe comment
          if true; then python3 policy_gate.py; fi
          python3 second_gate.py
      - run: |
          (cd . && bash -e root_check.sh)
          echo done
      - run: uv run --frozen python root_gate.py --strict
      - run: bash gate.sh
      - run: sh ./dot_gate.sh
      - run: node check.mjs
      - run: python3 -m unittest discover
      - run: python3 -c "print('bad.py')"
      - run: curl -fsSL https://example.com/install.sh | bash
YAML
)
  printf '%s\n' "$gate_yml" > "$proj/.github/workflows/pr-policy-gate.yml"
  cp "$proj/.github/workflows/pr-policy-gate.yml" "$wt/.github/workflows/pr-policy-gate.yml"
  for f in policy_gate.py second_gate.py root_check.sh root_gate.py gate.sh dot_gate.sh check.mjs app.py; do
    printf '# %s\n' "$f" > "$proj/$f"
    printf '# %s\n' "$f" > "$wt/$f"
  done
  git -C "$proj" add . && git -C "$proj" -c user.name=ep -c user.email=ep@example.invalid commit -q -m rootgates
  git -C "$proj" update-ref refs/remotes/origin/main "$(git -C "$proj" rev-parse HEAD)"
  git -C "$wt" add . && git -C "$wt" -c user.name=ep -c user.email=ep@example.invalid commit -q -m rootgates
  ep_write_contract "$home/data/t-c12/contract.md" '- Scope: `src/app.py`.'
  fm_write_meta "$home/state/t-c12.meta" "window=fm-t-c12" "worktree=$wt" "project=$proj" "kind=ship"
  ep_pin_meta "$home/state/t-c12.meta" "$home/data/t-c12/contract.md"

  local rc out f
  for f in policy_gate.py second_gate.py root_check.sh root_gate.py gate.sh dot_gate.sh check.mjs; do
    rc=0
    out=$(python3 "$EP_BIN" check-scope --repo "$proj" --worktree "$wt" --meta "$home/state/t-c12.meta" \
      --data-dir "$home/data" --task-id t-c12 --target "$f" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "C12 root-level gate script $f must block out-of-contract assignment: $out"
    assert_contains "$out" "enforcement-plane refused" "C12 missing refusal for $f"
  done
  for f in app.py bad.py install.sh unittest; do
    python3 "$EP_BIN" check-scope --repo "$proj" --worktree "$wt" --meta "$home/state/t-c12.meta" \
      --data-dir "$home/data" --task-id t-c12 --target "$f" >/dev/null 2>&1 \
      || fail "C12 non-gate root file/token $f must remain non-protected"
  done

  # Fresh fm-spawn rejects out-of-contract policy_gate.py & second_gate.py, allows in-contract second_gate.py and non-gate app.py.
  rm -f "$home/state/t-c12.meta" "$home/state/t-c12.status"
  fm_test_fake_tmux_spawn "$fakebin"
  printf '[]\n' > "$case_dir/pool.json"
  fm_test_pool_treehouse "$fakebin" "$case_dir/pool.json" "$case_dir/pool.log"
  fm_test_pool_row "$case_dir/pool.json" "$wt"
  rc=0
  out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" \
    FM_SPAWN_SKIP_IDLE_PROOF=1 fm_test_run_spawn "$home" "$wt" "$fakebin" t-c12 "$proj" --harness claude --mode direct-PR --yolo on --owned-path policy_gate.py 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C12 fm-spawn must reject root policy_gate.py: $out"
  assert_contains "$out" "enforcement-plane refused" "C12 fm-spawn refusal missing for policy_gate.py"

  local wt_sec="$case_dir/wt-sec"
  git -C "$proj" worktree add -q -b "fm/t-c12-sec" "$wt_sec" HEAD
  fm_test_pool_row "$case_dir/pool.json" "$wt_sec"
  mkdir -p "$home/data/t-c12-sec"
  fm_test_contract_brief "$home/data/t-c12-sec/brief.md" || true
  fm_test_spawn_brief "$home" "t-c12-sec" "Reject out-of-contract second_gate.py."
  ep_write_contract "$home/data/t-c12-sec/contract.md" '- Scope: `src/app.py`.'
  rc=0
  out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch-sec.log" WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" \
    FM_SPAWN_SKIP_IDLE_PROOF=1 fm_test_run_spawn "$home" "$wt_sec" "$fakebin" t-c12-sec "$proj" --harness claude --mode direct-PR --yolo on --owned-path second_gate.py 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C12 fm-spawn must reject root second_gate.py: $out"
  assert_contains "$out" "enforcement-plane refused" "C12 fm-spawn refusal missing for second_gate.py"
  local wt_in="$case_dir/wt-in"
  git -C "$proj" worktree add -q -b "fm/t-c12-in" "$wt_in" HEAD
  fm_test_pool_row "$case_dir/pool.json" "$wt_in"
  mkdir -p "$home/data/t-c12-in"
  fm_test_contract_brief "$home/data/t-c12-in/brief.md" || true
  fm_test_spawn_brief "$home" "t-c12-in" "Update authorized second_gate.py."
  ep_write_contract "$home/data/t-c12-in/contract.md" '- Scope: `second_gate.py`, `policy_gate.py`.'
  out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch-in.log" WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" \
    FM_SPAWN_SKIP_IDLE_PROOF=1 fm_test_run_spawn "$home" "$wt_in" "$fakebin" t-c12-in "$proj" --harness claude --mode direct-PR --yolo on --owned-path second_gate.py 2>&1) \
    || fail "C12 authorized second_gate.py must pass fm-spawn: $out"

  local wt2="$case_dir/wt2"
  git -C "$proj" worktree add -q -b "fm/t-c12-ok" "$wt2" HEAD
  fm_test_pool_row "$case_dir/pool.json" "$wt2"
  mkdir -p "$home/data/t-c12-ok"
  fm_test_contract_brief "$home/data/t-c12-ok/brief.md" || true
  fm_test_spawn_brief "$home" "t-c12-ok" "Update non-gate app.py."
  ep_write_contract "$home/data/t-c12-ok/contract.md" '- Scope: `src/app.py`.'
  out=$(FM_FAKE_LAUNCH_LOG="$case_dir/launch-ok.log" WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" \
    FM_SPAWN_SKIP_IDLE_PROOF=1 fm_test_run_spawn "$home" "$wt2" "$fakebin" t-c12-ok "$proj" --harness claude --mode direct-PR --yolo on --owned-path app.py 2>&1) \
    || fail "C12 non-gate root file app.py must pass fm-spawn: $out"

  # Auto-review & pr-merge boundaries with multiline run: | block:
  # Block out-of-contract second_gate.py and policy_gate.py; allow in-contract PR and non-gate app.py PR.
  local pr_bad_name pr_bad
  for pr_bad_name in second_gate.py policy_gate.py; do
    pr_bad=$(ep_real_git_pr_case "c12-pr-bad-${pr_bad_name%.py}" vernant '- Scope: `src/app.py`.' on)
    printf '%s\n' "$gate_yml" > "$pr_bad/wt/.github/workflows/pr-policy-gate.yml"
    printf '# gate\n' > "$pr_bad/wt/policy_gate.py"
    printf '# second gate\n' > "$pr_bad/wt/second_gate.py"
    git -C "$pr_bad/wt" add .github/workflows/pr-policy-gate.yml policy_gate.py second_gate.py
    git -C "$pr_bad/wt" -c user.name=ep -c user.email=ep@example.invalid commit -q -m init-root-gate
    git -C "$pr_bad/wt" branch -f main HEAD
    git -C "$pr_bad/wt" rev-parse main > "$pr_bad/github-base"
    ep_commit_change "$pr_bad/wt" "$pr_bad_name" "# bypassed $pr_bad_name"
    ep_publish_pr "$pr_bad" "$pr_bad/h1"
    AUTO_TASK=task-x1 auto_step "$pr_bad"
    expect_code 0 "$(auto_calls "$pr_bad")" "C12 auto-review must hold root $pr_bad_name before reader dispatch"
    case "$(AUTO_TASK=task-x1 auto_state "$pr_bad")" in "held: enforcement-plane refused"*) ;; *) fail "C12 auto-review expected enforcement-plane hold for $pr_bad_name" ;; esac
    record_review "$pr_bad" "$AUTO_URL" "$(cat "$pr_bad/h1")" --reader-model "$AUTO_SONNET" >/dev/null
    rc=0; run_pr_merge "$pr_bad" task-x1 "$AUTO_URL" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "C12 fm-pr-merge must block out-of-contract $pr_bad_name PR"
    ! grep -q '^pr merge ' "$pr_bad/gh.log" || fail "C12 fm-pr-merge merged blocked $pr_bad_name PR"
  done

  local pr_in; pr_in=$(ep_real_git_pr_case c12-pr-in-contract vernant '- Scope: `second_gate.py`, `policy_gate.py`.' on)
  printf '%s\n' "$gate_yml" > "$pr_in/wt/.github/workflows/pr-policy-gate.yml"
  printf '# gate\n' > "$pr_in/wt/policy_gate.py"
  printf '# second gate\n' > "$pr_in/wt/second_gate.py"
  git -C "$pr_in/wt" add .github/workflows/pr-policy-gate.yml policy_gate.py second_gate.py
  git -C "$pr_in/wt" -c user.name=ep -c user.email=ep@example.invalid commit -q -m init-root-in
  git -C "$pr_in/wt" branch -f main HEAD
  git -C "$pr_in/wt" rev-parse main > "$pr_in/github-base"
  ep_commit_change "$pr_in/wt" "second_gate.py" "# authorized second_gate.py update"
  ep_commit_change "$pr_in/wt" "policy_gate.py" "# authorized policy_gate.py update"
  ep_publish_pr "$pr_in" "$pr_in/h1"
  AUTO_TASK=task-x1 auto_step "$pr_in"; auto_wait "$pr_in"; AUTO_TASK=task-x1 auto_step "$pr_in"
  expect_code 1 "$(auto_merges "$pr_in")" "C12 in-contract multiline second_gate.py & policy_gate.py PR must auto-merge under yolo=on"

  local pr_ok; pr_ok=$(ep_real_git_pr_case c12-pr-ok vernant '- Scope: `src/app.py`.' on)
  printf '%s\n' "$gate_yml" > "$pr_ok/wt/.github/workflows/pr-policy-gate.yml"
  printf '# gate\n' > "$pr_ok/wt/policy_gate.py"
  printf '# second gate\n' > "$pr_ok/wt/second_gate.py"
  printf '# app\n' > "$pr_ok/wt/app.py"
  git -C "$pr_ok/wt" add .github/workflows/pr-policy-gate.yml policy_gate.py second_gate.py app.py
  git -C "$pr_ok/wt" -c user.name=ep -c user.email=ep@example.invalid commit -q -m init-root-app
  git -C "$pr_ok/wt" branch -f main HEAD
  git -C "$pr_ok/wt" rev-parse main > "$pr_ok/github-base"
  ep_commit_change "$pr_ok/wt" "app.py" "# normal root app change"
  ep_publish_pr "$pr_ok" "$pr_ok/h1"
  AUTO_TASK=task-x1 auto_step "$pr_ok"; auto_wait "$pr_ok"; AUTO_TASK=task-x1 auto_step "$pr_ok"
  expect_code 1 "$(auto_merges "$pr_ok")" "C12 non-gate root app.py PR must auto-merge under yolo=on"
  pass "C12 multiline & root-level pr-policy-gate.yml scripts blocked out-of-contract and allowed in-contract while non-gate app.py passes"
}

pr_merge_test_cases=(
  test_C01_vernant_provision_block
  test_C02_firstmate_complete_inventory_and_parent_dir_block
  test_C03_relaunch_adopt_block
  test_C04_promote_block
  test_C05_control_rerecord_and_relaunch_block
  test_C06_tampered_symlink_parent_absent_meta_and_scope_grammar
  test_C07_in_contract_yolo_and_nonprotected_green
  test_C08_supervisor_contract_repin_allows_and_unpinned_answers_reject
  test_C09_auto_review_diverged_rename_and_dod_carryover_boundary
  test_C10_pr_merge_forges_diverged_taskless_repair_lane_and_overrides
  test_C11_moving_inputs_python315_and_new_forms
  test_C12_root_policy_gate_scripts_and_non_gate_counterpart
)
pr_merge_run "$@"
