#!/usr/bin/env bash
# Regression and edge-boundary behavior tests for D1, D2, D3, and D6:
#   D1: fm-pr-merge partition inventory completeness & standalone manifest wiring.
#   D2: fail-closed plan-policy wiring (fm-fast-guards + test_pr_gate.py),
#       FM_TEST_ONLY neutralization, pre-push bare-remote halt, and depth-2
#       detached shallow linear + 2-parent merge PR checkouts.
#   D3: --repair-lane caller provenance (PPID + .pr-auto-review flock), zero
#       label waiver, 100% gate-owner diff, zero unrelated additions across all
#       files, same-hunk-grounded literal sentinels, and genuine gate removal.
#   D6: Scope: parser template/prose/punctuation reconciliation with strict=True
#       enforcement preserved on all protected files, dirs, dynamic workflow
#       gates, and Excluded: overrides.
# shellcheck disable=SC2016,SC2034
set -euo pipefail

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

DA_EP="$ROOT/bin/fm-enforcement-plane.py"
DA_CONTROL="$ROOT/bin/fm-control.sh"
DA_PR_GATE="$ROOT/ci/pr-gate.py"
DA_FAST="$ROOT/bin/fm-fast-guards.sh"
DA_HOOK="$ROOT/bin/fm-prepush-hook.sh"
URL="https://github.com/example/project/pull/632"

da_sha() { shasum -a 256 "$1" | awk '{print $1}'; }

da_ep_make_repo() {
  local dir=$1 mode=${2:-vernant} base
  mkdir -p "$dir/src" "$dir/docs" "$dir/scripts/git-stability"
  git -C "$dir" init -q -b main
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
  else
    mkdir -p "$dir/.github/workflows" "$dir/bin" "$dir/docs/guards"
    printf 'name: ci\n' > "$dir/.github/workflows/ci.yml"
    for f in bin/fm-pr-merge.sh bin/fm-pr-auto-review.py bin/fm-pr-check.sh bin/fm-fast-guards.sh bin/fm-test-size-guard.sh docs/guards/registry.json; do
      mkdir -p "$dir/$(dirname "$f")"
      [ "$f" = docs/guards/registry.json ] && printf '{"guards":[]}\n' > "$dir/$f" || printf '#!/usr/bin/env bash\nexit 0\n' > "$dir/$f"
    done
  fi
  git -C "$dir" add .
  git -C "$dir" -c user.name=da -c user.email=da@example.invalid commit -q -m init
  base=$(git -C "$dir" rev-parse HEAD)
  git -C "$dir" update-ref refs/remotes/origin/main "$base"
}

da_write_contract() {
  local path=$1 scope_line=$2
  mkdir -p "$(dirname "$path")"
  fm_test_contract "$path"
  python3 - "$path" "$scope_line" <<'PY'
import sys
p, sline = sys.argv[1], sys.argv[2]
lines = open(p, encoding="utf-8").read().splitlines()
open(p, "w", encoding="utf-8").write("\n".join(sline if l.startswith("- Scope:") else l for l in lines) + "\n")
PY
}

da_pin_meta() {
  local meta=$1 contract=$2 sha
  sha=$(da_sha "$contract")
  python3 - "$meta" "$contract@$sha" <<'PY'
import sys
meta, pin = sys.argv[1], sys.argv[2]
lines = [l for l in open(meta, encoding="utf-8").read().splitlines() if not l.startswith("contract=")]
lines.append("contract=" + pin)
open(meta, "w", encoding="utf-8").write("\n".join(lines) + "\n")
PY
}

da_setup_spawn_env() {
  local dir=$1 id=$2 mode=${3:-vernant}
  local home="$dir/home" proj="$dir/proj" wt="$dir/wt" store="$dir/store" fakebin="$dir/fakebin"
  da_ep_make_repo "$proj" "$mode"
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

da_pr_case() {
  local name=$1 repo_mode=${2:-firstmate} scope_line=${3:-'- Scope: `src/app.py`.'} yolo=${4:-off} extra_meta=${5:-}
  local case_dir sha
  case_dir=$(make_case "$name")
  rm -rf "$case_dir/wt" "$case_dir/project" "$case_dir/fakebin/git"
  da_ep_make_repo "$case_dir/wt" "$repo_mode"
  git -C "$case_dir/wt" checkout -q -B fm/fixture
  git -C "$case_dir/wt" branch -f main refs/remotes/origin/main
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/wt" remote remove origin >/dev/null 2>&1 || true
  git -C "$case_dir/wt" remote add origin "$case_dir/origin.git"
  git -C "$case_dir/wt" push -q origin main fm/fixture
  git clone -q "$case_dir/origin.git" "$case_dir/project"
  git -C "$case_dir/wt" rev-parse main > "$case_dir/github-base"
  mkdir -p "$case_dir/home/data/task-x1" "$case_dir/runner"
  da_write_contract "$case_dir/home/data/task-x1/contract.md" "$scope_line"
  sha=$(da_sha "$case_dir/home/data/task-x1/contract.md")
  fm_write_meta "$case_dir/state/task-x1.meta" \
    "window=fm-task-x1" "endpoint_task_id=task-x1" "worktree=$case_dir/wt" "project=$case_dir/project" \
    "kind=ship" "model=gpt-5.1-codex" "branch=fm/fixture" "mode=direct-PR" "yolo=$yolo" \
    "pr=$AUTO_URL" "contract=$case_dir/home/data/task-x1/contract.md@$sha" ${extra_meta:+"$extra_meta"}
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

da_commit_file() {
  local wt=$1 rel=$2 content=${3:-edited}
  mkdir -p "$wt/$(dirname "$rel")"
  printf '%s\n' "$content" > "$wt/$rel"
  git -C "$wt" add "$rel"
  git -C "$wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "change $rel"
}

da_publish_pr() {
  local case_dir=$1 out_file=$2
  git -C "$case_dir/wt" push -q -f origin HEAD:refs/pull/9/head HEAD:refs/heads/fm/fixture main:refs/heads/main
  [ ! -d "$case_dir/project/.git" ] || git -C "$case_dir/project" fetch -q origin --prune || true
  git -C "$case_dir/wt" rev-parse HEAD > "$out_file"
  write_github_live_json "$case_dir" "$(cat "$out_file")"
}

da_write_agg_fixture() {
  local dir=$1 plan_path=$2 vdir=$3
  local head tree base expected_json
  head=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["git"]["pr_head_sha"])' "$plan_path")
  tree=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["git"]["tested_tree"])' "$plan_path")
  base=$(python3 -c 'import json,sys; p=json.load(open(sys.argv[1])); print(p["git"]["base_sha"])' "$plan_path")
  expected_json='{"workflow_path":".github/workflows/pr-gate.yml","run_id":777,"integration_id":15368}'
  python3 - "$vdir" "$dir/manifest.json" "$expected_json" "$head" "$tree" "$base" <<'PY'
import hashlib, json, pathlib, sys
vdir = pathlib.Path(sys.argv[1])
manifest_path = pathlib.Path(sys.argv[2])
expected = json.loads(sys.argv[3])
head, tree, base = sys.argv[4:7]
for lane in ("contracts-linux", "contracts-macos"):
    payload = {
        "schema": "fm-ci-verdict.v1",
        "generated_at": "2026-12-11T00:00:00Z",
        "os": "Linux" if "linux" in lane else "Darwin",
        "lane": lane,
        "merge_eligible": True,
        "class": "PASS",
        "exit_code": 0,
        "duration_ms": 1,
        "git": {"head_commit": head, "pr_head_sha": head, "tested_tree": tree, "base_sha": base, "merge_base": base, "is_merge_commit": "false"},
        "counts": {"PASS": 1, "PRODUCT_DEFECT": 0, "POLICY_REFUSAL": 0, "CI_OUTAGE": 0},
        "checks": [{"id": f"chk:{lane}", "contract": "CC1", "class": "PASS", "duration_ms": 1, "command": "ok", "message": "ok", "remediation": "", "output_tail": ""}],
    }
    (vdir / f"verdict-{lane}.json").write_text(json.dumps(payload), encoding="utf-8")
lanes = {}
for vf in sorted(vdir.glob("verdict-*.json")):
    lane = vf.name[len("verdict-"):-len(".json")]
    lanes[lane] = {**expected, "filename": vf.name, "sha256": hashlib.sha256(vf.read_bytes()).hexdigest()}
manifest_path.write_text(json.dumps({"lanes": lanes}), encoding="utf-8")
PY
  printf '%s\n' "$expected_json"
}

da_run_agg() {
  local plan_path=$1 vdir=$2 manifest=$3 expected_json=$4 out_json=$5 rc=0
  python3 "$DA_PR_GATE" aggregate \
    --plan "$plan_path" \
    --verdicts-dir "$vdir" \
    --producer-manifest "$manifest" \
    --expected-producer-json "$expected_json" \
    --out "$out_json" >/dev/null 2>&1 || rc=$?
  return "$rc"
}

da_assert_merge_eligible() {
  local json_path=$1 expected=$2
  python3 - "$json_path" "$expected" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
want = sys.argv[2] == "true"
assert bool(d.get("merge_eligible")) is want, f"expected merge_eligible={want}, got {d}"
PY
}

da_seed_plan_policy_repo() {
  local dst=$1
  mkdir -p "$dst/bin" "$dst/ci/tests" "$dst/tests/manifests" "$dst/.agents/skills" "$dst/.claude" "$dst/docs/guards" "$dst/docs/defaults"
  cp "$ROOT/CLAUDE.md" "$ROOT/AGENTS.md" "$dst/"
  [ ! -f "$ROOT/.no-mistakes.yaml" ] || cp "$ROOT/.no-mistakes.yaml" "$dst/"
  ln -s "../.agents/skills" "$dst/.claude/skills"
  cp "$DA_PR_GATE" "$dst/ci/pr-gate.py"
  cp "$ROOT/ci/tests/test_pr_gate.py" "$dst/ci/tests/test_pr_gate.py"
  cp "$ROOT/bin/fm-fast-guards.sh" "$ROOT/bin/fm-pr-guards.sh" \
    "$ROOT/bin/fm-tool.sh" "$ROOT/bin/fm-tools.tsv" "$ROOT/bin/fm-tools-lib.sh" \
    "$ROOT/bin/fm-duration.py" \
    "$ROOT/bin/fm-defaults-lint.py" "$ROOT/bin/fm-correct-lint.py" "$ROOT/bin/fm-sweep-config-lint.py" \
    "$ROOT/bin/fm-test-size-guard.sh" \
    "$ROOT/bin/fm-guard-sites.py" "$ROOT/bin/fm-guard-registry-lib.sh" \
    "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" \
    "$dst/bin/"
  for f in bin/fm-lint-workflows.sh bin/fm-guard-lint.sh bin/fm-guard-refcheck.sh bin/fm-doc-audience-check.sh bin/fm-test-run.sh tests/fm-test-run-splits.test.sh; do
    printf '#!/usr/bin/env bash\nexit 0\n' > "$dst/$f"
  done
  printf '{"schema_version":1,"defaults":[]}\n' > "$dst/docs/defaults/registry.json"
  cp "$ROOT/docs/guards/registry.json" "$dst/docs/guards/registry.json"
  cat > "$dst/bin/stub-actionlint.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "-version" ]; then echo "1.7.12"; fi
exit 0
SH
  cat > "$dst/bin/fm-tool.sh" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = "version" ]; then echo "1.7.12"; exit 0; fi
SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
printf '%s\n' "$SELF_DIR/stub-actionlint.sh"
SH
  chmod +x "$dst/bin/"*.sh "$dst/bin/"*.py "$dst/ci/pr-gate.py" "$dst/tests/fm-test-run-splits.test.sh"
  mkdir -p "$dst/.github/workflows"
  printf 'name: pr\n"on": pull_request\n' > "$dst/.github/workflows/pr-gate.yml"
  git -C "$dst" init -q -b main
  git -C "$dst" config user.name da
  git -C "$dst" config user.email da@example.invalid
  git -C "$dst" add -A
  git -C "$dst" commit -q -m "base policy repo"
  git -C "$dst" checkout -q -b topic
}

da_make_rl_case() {
  local name=$1 case_dir
  case_dir=$(make_case "$name")
  : > "$case_dir/explicit-review"
  rm -rf "$case_dir/fakebin/git"
  mkdir -p "$case_dir/wt/bin" "$case_dir/wt/.github/workflows" "$case_dir/wt/docs/guards" "$case_dir/wt/src"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$case_dir/wt/bin/fm-fast-guards.sh"
  printf '#!/usr/bin/env bash\nset -eu\necho "checking"\nexit 1\n' > "$case_dir/wt/bin/fm-test-size-guard.sh"
  printf '#!/usr/bin/env bash\nset -eu\nmode=enforce\nif [ "$mode" = enforce ]; then\n  echo "checking extra"\nfi\nexit 1\n' > "$case_dir/wt/bin/fm-extra-guard.sh"
  printf '#!/usr/bin/env bash\necho "debug"\nvar=1\nreturn 0 2>/dev/null || exit 0\n' > "$case_dir/wt/bin/fm-multi-guard.sh"
  printf '#!/usr/bin/env bash\nset -eu\nlog() { printf '\''%%s\\n'\'' "$*" >&2; }\nlog "refuse"\nexit 1\n' > "$case_dir/wt/bin/fm-demo-guard.sh"
  cat > "$case_dir/wt/.github/workflows/ci.yml" <<'YAML'
name: ci
jobs:
  plan-policy:
    runs-on: ubuntu-latest
    steps:
      - run: bash bin/fm-fast-guards.sh --ci
  extra:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v6
      - uses: actions/github-script@v7
        with:
          script: console.log("hi")
      - if: github.event_name == 'push'
        run: echo "test"
YAML
  printf 'print("ok")\n' > "$case_dir/wt/src/app.py"
  chmod +x "$case_dir/wt/bin/"*.sh
  git -C "$case_dir/wt" checkout -q -B fm/fixture
  git -C "$case_dir/wt" add -A
  git -C "$case_dir/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "base guards"
  git -C "$case_dir/wt" branch -f main HEAD
  git -C "$case_dir/wt" update-ref refs/remotes/origin/main HEAD
  git -C "$case_dir/wt" rev-parse HEAD > "$case_dir/github-base"
  printf '%s\n' "$case_dir"
}

da_publish_rl() {
  local case_dir=$1 labels_json=${2:-[]} head
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  git -C "$case_dir/wt" update-ref refs/remotes/origin/fm/fixture "$head"
  add_gh_mocks "$case_dir" "$head"
  if [ "$labels_json" != "omit" ]; then
    python3 - "$case_dir/github-view.json" "$labels_json" <<'PY'
import json, sys
p = sys.argv[1]
d = json.load(open(p, encoding="utf-8"))
d["labels"] = json.loads(sys.argv[2])
open(p, "w", encoding="utf-8").write(json.dumps(d))
PY
  fi
}

test_T01_d1_partition_and_manifest_green() {
  bash "$ROOT/tests/fm-test-run-splits.test.sh" test_pr_merge_groups_partition_one_inventory >/dev/null \
    || fail "T01 live test_pr_merge_groups_partition_one_inventory failed"
  bash "$ROOT/bin/fm-test-run.sh" --check-coverage >/dev/null \
    || fail "T01 fm-test-run.sh --check-coverage failed"
  local listed
  listed=$(bash "$ROOT/bin/fm-test-run.sh" --list --family standalone)
  assert_contains "$listed" "tests/fm-deployment-assessment-fixes.test.sh" "T01 standalone manifest registration missing"

  local repo="$TMP_ROOT/t01-red/repo" f
  mkdir -p "$repo/tests" "$repo/bin"
  cp "$ROOT/tests/lib.sh" "$ROOT/tests/git-config-helpers.sh" "$ROOT/tests/fm-test-run-helpers.sh" "$ROOT/tests/fm-test-run-splits.test.sh" "$repo/tests/"
  cp -R "$ROOT/tests/manifests" "$repo/tests/"
  cp "$ROOT/bin/fm-test-run.sh" "$ROOT/bin/fm-duration.py" "$ROOT/bin/fm-cpu-pass.sh" "$ROOT/bin/fm-cpu-pass.py" "$repo/bin/"
  cp "$ROOT/tests/fm-enforcement-plane-owned-paths.test.sh" "$repo/tests/"
  for f in fm-pr-merge fm-pr-merge-forges fm-pr-merge-checks fm-pr-merge-taskless fm-pr-merge-mixed-family fm-guard-readiness-merge fm-pr-auto-review-defaults; do
    cp "$ROOT/tests/$f.test.sh" "$repo/tests/"
  done
  python3 - "$repo/tests/fm-test-run-splits.test.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace(" fm-enforcement-plane-owned-paths", ""), encoding="utf-8")
PY
  local rc=0
  bash "$repo/tests/fm-test-run-splits.test.sh" test_pr_merge_groups_partition_one_inventory >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "T01 omitted partition group must fail"
  pass "T01 D1 partition inventory, standalone manifest coverage, and omitted-group refusal pass"
}

test_T02_d2_fast_guards_and_plan_policy_wiring() {
  local remote="$TMP_ROOT/t02-push/remote.git" work="$TMP_ROOT/t02-push/work"
  mkdir -p "$remote" "$work"
  git init -q --bare "$remote"
  git -C "$work" init -q -b main
  cp -R "$ROOT/bin" "$work/"
  cp -R "$ROOT/tests" "$work/"
  cat > "$work/bin/fm-pr-guards.sh" <<'SH'
#!/usr/bin/env bash
exit 0
SH
  cat > "$work/bin/fm-test-run.sh" <<'SH'
#!/usr/bin/env bash
[ "${1:-}" = "--check-coverage" ] && exit 0
exit 0
SH
  printf '#!/usr/bin/env bash\nexit 0\n' > "$work/bin/fm-doc-audience-check.sh"
  chmod +x "$work/bin/"*.sh
  git -C "$work" add -A
  git -C "$work" -c user.name=da -c user.email=da@example.invalid commit -q -m init
  git -C "$work" remote add origin "$remote"
  git -C "$work" push -q -u origin main
  bash "$work/bin/fm-prepush-hook.sh" install --repo "$work" >/dev/null

  git -C "$work" checkout -q -b topic
  python3 - "$work/tests/fm-test-run-splits.test.sh" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text(encoding="utf-8").replace(" fm-enforcement-plane-owned-paths", ""), encoding="utf-8")
PY
  git -C "$work" add tests/fm-test-run-splits.test.sh
  git -C "$work" -c user.name=da -c user.email=da@example.invalid commit -q -m "break partition"
  local rc=0
  FM_TEST_ONLY=test_split_suites_stay_selectable_in_their_families git -C "$work" push origin topic >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "T02 broken partition push with FM_TEST_ONLY must fail"
  ! git -C "$remote" show-ref --verify --quiet refs/heads/topic || fail "T02 bare remote advanced despite broken partition"

  git -C "$work" rm -q tests/fm-test-run-splits.test.sh
  git -C "$work" -c user.name=da -c user.email=da@example.invalid commit -q -m "delete splits"
  rc=0; git -C "$work" push origin topic >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "T02 deleted splits test must fail closed"
  ! git -C "$remote" show-ref --verify --quiet refs/heads/topic || fail "T02 bare remote advanced despite missing splits test"

  cp "$ROOT/tests/fm-test-run-splits.test.sh" "$work/tests/"
  git -C "$work" add tests/fm-test-run-splits.test.sh
  git -C "$work" -c user.name=da -c user.email=da@example.invalid commit -q -m "restore splits"
  git -C "$work" push -q origin topic || fail "T02 clean topic push must succeed"
  git -C "$remote" show-ref --verify --quiet refs/heads/topic || fail "T02 clean push did not update bare remote"

  local stub="$TMP_ROOT/t02-stub"
  mkdir -p "$stub/bin"
  cp "$DA_FAST" "$stub/bin/fm-fast-guards.sh"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$stub/bin/fm-pr-guards.sh"
  chmod +x "$stub/bin/"*.sh
  git -C "$stub" init -q -b main && git -C "$stub" add -A
  git -C "$stub" -c user.name=da -c user.email=da@example.invalid commit -q -m stub
  bash "$stub/bin/fm-fast-guards.sh" --root "$stub" --base main --skip-lint >/dev/null \
    || fail "T02 minimal non-CI stub repo without test-runner must pass"
  bash "$stub/bin/fm-fast-guards.sh" --root "$stub" --base main --ci >/dev/null \
    || fail "T02 minimal 2-file CI stub with fm-pr-guards.sh must pass"
  chmod -x "$stub/bin/fm-pr-guards.sh"
  rc=0; bash "$stub/bin/fm-fast-guards.sh" --root "$stub" --base main --ci >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "T02 minimal CI stub with non-executable fm-pr-guards.sh must fail"
  rm "$stub/bin/fm-pr-guards.sh"
  rc=0; bash "$stub/bin/fm-fast-guards.sh" --root "$stub" --base main --ci >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "T02 minimal CI stub missing fm-pr-guards.sh must fail"

  local pol="$TMP_ROOT/t02-policy/repo" vdir="$TMP_ROOT/t02-policy/verdicts" exp_json
  da_seed_plan_policy_repo "$pol"
  mkdir -p "$vdir"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$pol/bin/fm-fast-guards.sh"
  chmod +x "$pol/bin/fm-fast-guards.sh"
  cat > "$pol/ci/tests/test_pr_gate.py" <<'PY'
import unittest
class S(unittest.TestCase):
    def test_ok(self):
        self.assertTrue(True)
PY
  git -C "$pol" add -A && git -C "$pol" -c user.name=da -c user.email=da@example.invalid commit -q -m "green policy"
  python3 "$pol/ci/pr-gate.py" plan --repo "$pol" --base main --out "$TMP_ROOT/t02-policy/plan.json" >/dev/null
  exp_json=$(da_write_agg_fixture "$TMP_ROOT/t02-policy" "$TMP_ROOT/t02-policy/plan.json" "$vdir")
  local pol_out=''
  rc=0; pol_out=$(python3 "$pol/ci/pr-gate.py" run --repo "$pol" --lane plan-policy --base main --plan "$TMP_ROOT/t02-policy/plan.json" --out "$vdir/verdict-plan-policy.json" 2>&1) || rc=$?
  [ "$rc" -eq 0 ] || fail "T02 clean plan-policy failed (rc=$rc): $pol_out"
  exp_json=$(da_write_agg_fixture "$TMP_ROOT/t02-policy" "$TMP_ROOT/t02-policy/plan.json" "$vdir")
  da_run_agg "$TMP_ROOT/t02-policy/plan.json" "$vdir" "$TMP_ROOT/t02-policy/manifest.json" "$exp_json" "$TMP_ROOT/t02-policy/agg-ok.json" \
    || fail "T02 clean plan-policy must aggregate to PASS"
  da_assert_merge_eligible "$TMP_ROOT/t02-policy/agg-ok.json" true

  rm "$pol/bin/fm-fast-guards.sh"
  rc=0; pol_out=$(python3 "$pol/ci/pr-gate.py" run --repo "$pol" --lane plan-policy --base main --plan "$TMP_ROOT/t02-policy/plan.json" --out "$vdir/verdict-plan-policy.json" 2>&1) || rc=$?
  [ "$rc" -eq 30 ] || fail "T02 missing fm-fast-guards must return 30 CI_OUTAGE, got $rc: $pol_out"
  exp_json=$(da_write_agg_fixture "$TMP_ROOT/t02-policy" "$TMP_ROOT/t02-policy/plan.json" "$vdir")
  rc=0; da_run_agg "$TMP_ROOT/t02-policy/plan.json" "$vdir" "$TMP_ROOT/t02-policy/manifest.json" "$exp_json" "$TMP_ROOT/t02-policy/agg-fg.json" || rc=$?
  [ "$rc" -eq 30 ] || fail "T02 missing fm-fast-guards aggregate must exit 30, got $rc"
  da_assert_merge_eligible "$TMP_ROOT/t02-policy/agg-fg.json" false

  cp "$DA_FAST" "$pol/bin/fm-fast-guards.sh"
  chmod +x "$pol/bin/fm-fast-guards.sh"
  for req_dep in bin/fm-pr-guards.sh bin/fm-doc-audience-check.sh; do
    chmod -x "$pol/$req_dep"
    rc=0; bash "$pol/bin/fm-fast-guards.sh" --root "$pol" --base main --ci >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "T02 non-executable $req_dep must fail fm-fast-guards --ci"
    rc=0; pol_out=$(python3 "$pol/ci/pr-gate.py" run --repo "$pol" --lane plan-policy --base main --plan "$TMP_ROOT/t02-policy/plan.json" --out "$vdir/verdict-plan-policy.json" 2>&1) || rc=$?
    [ "$rc" -eq 20 ] || fail "T02 non-executable $req_dep must fail plan-policy with 20, got $rc: $pol_out"
    cp "$pol/$req_dep" "$TMP_ROOT/t02-policy/saved_dep"
    rm "$pol/$req_dep"
    rc=0; bash "$pol/bin/fm-fast-guards.sh" --root "$pol" --base main --ci >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "T02 missing $req_dep must fail fm-fast-guards --ci"
    rc=0; pol_out=$(python3 "$pol/ci/pr-gate.py" run --repo "$pol" --lane plan-policy --base main --plan "$TMP_ROOT/t02-policy/plan.json" --out "$vdir/verdict-plan-policy.json" 2>&1) || rc=$?
    [ "$rc" -eq 20 ] || fail "T02 missing $req_dep must fail plan-policy with 20, got $rc: $pol_out"
    mv "$TMP_ROOT/t02-policy/saved_dep" "$pol/$req_dep" && chmod +x "$pol/$req_dep"
  done

  assert_policy_fault() {
    local want_rc=$1 label=$2 tmp_tag=$3 p_out='' g_rc=0
    python3 "$pol/ci/pr-gate.py" plan --repo "$pol" --base main --out "$TMP_ROOT/t02-policy/plan.json" >/dev/null
    p_out=$(python3 "$pol/ci/pr-gate.py" run --repo "$pol" --lane plan-policy --base main --plan "$TMP_ROOT/t02-policy/plan.json" --out "$vdir/verdict-plan-policy.json" 2>&1) || g_rc=$?
    [ "$g_rc" -eq "$want_rc" ] || fail "T02 $label must exit $want_rc, got $g_rc: $p_out"
    exp_json=$(da_write_agg_fixture "$TMP_ROOT/t02-policy" "$TMP_ROOT/t02-policy/plan.json" "$vdir")
    g_rc=0; da_run_agg "$TMP_ROOT/t02-policy/plan.json" "$vdir" "$TMP_ROOT/t02-policy/manifest.json" "$exp_json" "$TMP_ROOT/t02-policy/$tmp_tag.json" || g_rc=$?
    [ "$g_rc" -eq "$want_rc" ] || fail "T02 $label aggregate must exit $want_rc, got $g_rc"
    da_assert_merge_eligible "$TMP_ROOT/t02-policy/$tmp_tag.json" false
  }

  printf '#!/usr/bin/env bash\nFM_TIMEOUT_SECS=${FM_TIMEOUT_SECS:-99}\n' > "$pol/bin/fm-dummy.sh"
  git -C "$pol" add bin/fm-dummy.sh && git -C "$pol" -c user.name=da -c user.email=da@example.invalid commit -q -m "unratified default"
  assert_policy_fault 20 "unratified defaults fault" "agg-def"

  git -C "$pol" rm -q bin/fm-dummy.sh && git -C "$pol" -c user.name=da -c user.email=da@example.invalid commit -q -m "clean dummy"
  printf '#!/usr/bin/env bash\nset -eu\nitems=()\necho "${items[@]}"\n' > "$pol/bin/fm-bad-correct.sh"
  chmod +x "$pol/bin/fm-bad-correct.sh"
  git -C "$pol" add bin/fm-bad-correct.sh && git -C "$pol" -c user.name=da -c user.email=da@example.invalid commit -q -m "bad bash32 array"
  assert_policy_fault 20 "correct-lint fault" "agg-cor"

  git -C "$pol" rm -q bin/fm-bad-correct.sh && git -C "$pol" -c user.name=da -c user.email=da@example.invalid commit -q -m "clean bad correct"
  printf 'commands:\n  test: bash bin/fm-test-run.sh --all\n' > "$pol/.no-mistakes.yaml"
  git -C "$pol" add .no-mistakes.yaml && git -C "$pol" -c user.name=da -c user.email=da@example.invalid commit -q -m "bad sweep config"
  assert_policy_fault 20 "sweep-config-lint fault" "agg-swp"

  git -C "$pol" rm -q .no-mistakes.yaml && git -C "$pol" -c user.name=da -c user.email=da@example.invalid commit -q -m "restore nm"
  printf '#!/usr/bin/env bash\necho "broken partition" >&2\nexit 1\n' > "$pol/tests/fm-test-run-splits.test.sh"
  chmod +x "$pol/tests/fm-test-run-splits.test.sh"
  assert_policy_fault 20 "partition-check fault" "agg-part"
  printf '#!/usr/bin/env bash\nexit 0\n' > "$pol/tests/fm-test-run-splits.test.sh"
  chmod +x "$pol/tests/fm-test-run-splits.test.sh"
  printf 'import unittest\nclass Bad(unittest.TestCase):\n    def test_x(self):\n        self.fail("boom")\n' > "$pol/ci/tests/test_pr_gate.py"
  assert_policy_fault 10 "failing test_pr_gate" "agg-test"

  rm "$pol/ci/tests/test_pr_gate.py"
  rc=0; pol_out=$(python3 "$pol/ci/pr-gate.py" run --repo "$pol" --lane plan-policy --base main --plan "$TMP_ROOT/t02-policy/plan.json" --out "$vdir/verdict-plan-policy.json" 2>&1) || rc=$?
  [ "$rc" -eq 30 ] || fail "T02 deleted test_pr_gate must exit 30 CI_OUTAGE, got $rc: $pol_out"
  pass "T02 D2 fast-guards pre-push bare-remote halt, FM_TEST_ONLY neutralization, and fail-closed plan-policy pass"
}

test_T03_d2_shallow_detached_linear_and_merge() {
  local base="$TMP_ROOT/t03-shallow" origin="$TMP_ROOT/t03-shallow/origin.git" src="$TMP_ROOT/t03-shallow/src"
  mkdir -p "$base" "$src"
  python3 - "$ROOT" "$src" <<'PY'
import os, pathlib, shutil, subprocess, sys
src_root, dst_root = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
raw = subprocess.check_output(["git", "-C", str(src_root), "ls-files", "-z", "--cached", "--others", "--exclude-standard"])
for chunk in raw.split(b"\x00"):
    if not chunk:
        continue
    rel = chunk.decode("utf-8")
    sp, dp = src_root / rel, dst_root / rel
    dp.parent.mkdir(parents=True, exist_ok=True)
    if os.path.islink(sp):
        if not dp.exists() and not os.path.islink(dp):
            os.symlink(os.readlink(sp), dp)
    elif sp.is_file():
        shutil.copy2(sp, dp)
PY
  cp "$src/README.md" "$base/orig_README.md"
  cp "$src/CONTRIBUTING.md" "$base/orig_CONTRIBUTING.md"
  git -C "$src" init -q -b _snap && git -C "$src" config user.name da && git -C "$src" config user.email da@example.invalid
  git -C "$src" add -f -A && git -C "$src" commit -q -m "delivered snapshot"
  local expected_tree root_head_tree dirty_tracked dirty_untracked
  expected_tree=$(git -C "$src" rev-parse "HEAD^{tree}")
  dirty_tracked=$(git -C "$ROOT" status --porcelain --untracked-files=no)
  dirty_untracked=$(git -C "$ROOT" ls-files --others --exclude-standard)
  if [ -z "$dirty_tracked" ] && [ -z "$dirty_untracked" ]; then
    root_head_tree=$(git -C "$ROOT" rev-parse "HEAD^{tree}")
    [ "$expected_tree" = "$root_head_tree" ] || fail "T03 snapshot tree $expected_tree != ROOT HEAD^{tree} $root_head_tree"
  fi
  git -C "$src" checkout -q --orphan main
  printf '<!-- t03 base contributing marker -->\n' >> "$src/CONTRIBUTING.md"
  git -C "$src" add -f -A && git -C "$src" commit -q -m "c1 root"
  printf '<!-- t03 base readme marker -->\n' >> "$src/README.md"
  git -C "$src" add README.md && git -C "$src" commit -q -m "c2 base"
  git -C "$src" branch -D _snap >/dev/null
  git -C "$src" checkout -q -b linear main
  cp "$base/orig_README.md" "$src/README.md"
  cp "$base/orig_CONTRIBUTING.md" "$src/CONTRIBUTING.md"
  git -C "$src" add README.md CONTRIBUTING.md && git -C "$src" commit -q -m "c3 linear exact tree"
  git -C "$src" checkout -q -b feat main
  cp "$base/orig_CONTRIBUTING.md" "$src/CONTRIBUTING.md"
  git -C "$src" add CONTRIBUTING.md && git -C "$src" commit -q -m "c4 feat exact contributing"
  git -C "$src" checkout -q -b merge main
  cp "$base/orig_README.md" "$src/README.md"
  git -C "$src" add README.md && git -C "$src" commit -q -m "c4 side exact readme"
  git -C "$src" merge -q --no-ff feat -m "c5 merge exact tree"
  [ "$(git -C "$src" rev-parse "linear^{tree}")" = "$expected_tree" ] || fail "T03 linear source tree mismatch"
  [ "$(git -C "$src" rev-parse "merge^{tree}")" = "$expected_tree" ] || fail "T03 merge source tree mismatch"
  git init -q --bare "$origin"
  git -C "$src" push -q "$origin" linear:refs/heads/linear merge:refs/heads/merge

  local shape sha
  for shape in linear merge; do
    local clone="$base/clone-$shape" vdir="$base/verdicts-$shape" out="$base/out-$shape"
    mkdir -p "$vdir" "$out"
    git clone -q --depth=2 --branch "$shape" "file://$origin" "$clone"
    sha=$(git -C "$clone" rev-parse HEAD)
    git -C "$clone" checkout -q --detach "$sha"
    while IFS= read -r ref; do
      [ -n "$ref" ] || continue
      git -C "$clone" update-ref -d "$ref"
    done < <(git -C "$clone" for-each-ref --format='%(refname)')
    local rc_main=0 rc_orig=0 rc_sym=0 clone_tree fg_rc=0 fg_out=''
    local show_refs rev_count want_count roots boundary verdict_summary
    show_refs=$(git -C "$clone" show-ref || true)
    [ -z "$show_refs" ] || fail "T03 $shape show-ref must be empty, got: $show_refs"
    git -C "$clone" rev-parse --verify "main^{commit}" >/dev/null 2>&1 || rc_main=$?
    [ "$rc_main" -eq 128 ] || fail "T03 $shape main ref must be absent (rc=128), got $rc_main"
    git -C "$clone" rev-parse --verify "origin/main^{commit}" >/dev/null 2>&1 || rc_orig=$?
    [ "$rc_orig" -eq 128 ] || fail "T03 $shape origin/main ref must be absent (rc=128), got $rc_orig"
    git -C "$clone" symbolic-ref -q HEAD >/dev/null 2>&1 || rc_sym=$?
    [ "$rc_sym" -eq 1 ] || fail "T03 $shape HEAD must be detached (rc=1), got $rc_sym"
    expect_code "true" "$(git -C "$clone" rev-parse --is-shallow-repository)" "T03 $shape must be shallow"
    clone_tree=$(git -C "$clone" rev-parse "HEAD^{tree}")
    [ "$clone_tree" = "$expected_tree" ] || fail "T03 $shape HEAD^{tree} ($clone_tree) != delivered ($expected_tree)"
    want_count=2
    boundary=$(git -C "$clone" rev-parse HEAD^1)
    if [ "$shape" = merge ]; then
      want_count=3
      boundary=$(printf '%s\n%s\n' "$(git -C "$clone" rev-parse HEAD^1)" "$(git -C "$clone" rev-parse HEAD^2)" | sort | paste -sd, -)
    fi
    rev_count=$(git -C "$clone" rev-list --count HEAD)
    [ "$rev_count" -eq "$want_count" ] || fail "T03 $shape rev-list --count HEAD expected $want_count, got $rev_count"
    roots=$(git -C "$clone" rev-list --max-parents=0 HEAD | sort | paste -sd, -)
    [ "$roots" = "$boundary" ] || fail "T03 $shape shallow roots ($roots) != boundary ($boundary)"

    fg_out=$(bash "$clone/bin/fm-fast-guards.sh" --root "$clone" --base HEAD^1 --ci 2>&1) || fg_rc=$?
    [ "$fg_rc" -eq 0 ] || fail "T03 $shape standalone fm-fast-guards --ci failed (rc=$fg_rc): $fg_out"
    assert_contains "$fg_out" "failed=0" "T03 $shape fast-guards missing failed=0"
    (cd "$clone" && python3 -m unittest ci/tests/test_pr_gate.py >/dev/null) \
      || fail "T03 $shape unittest ci/tests/test_pr_gate.py failed"
    python3 "$clone/ci/pr-gate.py" plan --repo "$clone" --base HEAD^1 --out "$out/plan.json" >/dev/null
    local want_merge="false"
    [ "$shape" = merge ] && want_merge="true"
    python3 - "$out/plan.json" "$want_merge" "$expected_tree" "$(git -C "$clone" rev-parse HEAD^1)" <<'PY'
import json, sys
p = json.load(open(sys.argv[1]))
assert p["git"]["is_merge_commit"] == sys.argv[2], f"is_merge_commit mismatch: {p['git']}"
assert p["git"]["tested_tree"] == sys.argv[3], f"tested_tree mismatch: {p['git']}"
assert p["git"]["merge_base"] == sys.argv[4], f"merge_base mismatch: {p['git']}"
PY
    local pp_out='' pp_rc=0
    pp_out=$(python3 "$clone/ci/pr-gate.py" run --repo "$clone" --lane plan-policy --base HEAD^1 --plan "$out/plan.json" --out "$vdir/verdict-plan-policy.json" 2>&1) || pp_rc=$?
    [ "$pp_rc" -eq 0 ] || fail "T03 $shape plan-policy failed (rc=$pp_rc): $pp_out"
    verdict_summary=$(python3 - "$vdir/verdict-plan-policy.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1], encoding="utf-8"))
assert d["class"] == "PASS" and d["merge_eligible"] is True, f"bad verdict: {d}"
by_id = {c["id"]: c["class"] for c in d.get("checks", [])}
req = ("policy:repo-invariants", "static:workflow-actionlint", "policy:fast-guards", "policy:pr-gate-self-tests")
for cid in req:
    assert by_id.get(cid) == "PASS", f"{cid} class={by_id.get(cid)}"
print(f"class={d['class']} merge_eligible={d['merge_eligible']} checks=" + ",".join(f"{k}={v}" for k, v in sorted(by_id.items())))
PY
)
    local exp_json
    exp_json=$(da_write_agg_fixture "$out" "$out/plan.json" "$vdir")
    da_run_agg "$out/plan.json" "$vdir" "$out/manifest.json" "$exp_json" "$out/agg.json" || fail "T03 $shape aggregate failed"
    da_assert_merge_eligible "$out/agg.json" true
    printf 'T03_SHALLOW_RECEIPT shape=%s head=%s tree=%s shallow=true show_ref_empty=true rev_count=%s roots=%s boundary=%s detached_rc=%s main_rc=%s origin_main_rc=%s is_merge=%s fast_guards_rc=%s plan_policy_rc=%s %s\n' \
      "$shape" "$sha" "$clone_tree" "$rev_count" "$roots" "$boundary" "$rc_sym" "$rc_main" "$rc_orig" "$want_merge" "$fg_rc" "$pp_rc" "$verdict_summary"

    if [ "$shape" = linear ]; then
      python3 - "$clone/ci/tests/test_pr_gate.py" <<'PY'
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
txt = re.sub(
    r'def test_plan_schema_and_flags_on_real_repo\(self\):.*?plan = pr_gate\.build_plan\([^\n]+\)',
    'def test_plan_schema_and_flags_on_real_repo(self):\n        plan = pr_gate.build_plan(REPO_ROOT, "main", include_worktree=False)',
    p.read_text(encoding="utf-8"), count=1, flags=re.S,
)
p.write_text(txt, encoding="utf-8")
PY
      local rc_rev=0
      python3 "$clone/ci/pr-gate.py" run --repo "$clone" --lane plan-policy --base HEAD^1 --plan "$out/plan.json" --out "$vdir/verdict-plan-policy.json" >/dev/null 2>&1 || rc_rev=$?
      [ "$rc_rev" -eq 10 ] || fail "T03 reverted test_pr_gate.py must fail plan-policy with 10, got $rc_rev"
      exp_json=$(da_write_agg_fixture "$out" "$out/plan.json" "$vdir")
      rc_rev=0; da_run_agg "$out/plan.json" "$vdir" "$out/manifest.json" "$exp_json" "$out/agg-rev.json" || rc_rev=$?
      [ "$rc_rev" -eq 10 ] || fail "T03 reverted aggregate must exit 10, got $rc_rev"
      da_assert_merge_eligible "$out/agg-rev.json" false
    fi
  done
  pass "T03 detached fetch-depth: 2 linear and 2-parent merge PR checkouts pass plan-policy, unittest, and aggregate"
}

test_T04_d3_repair_lane_caller_label_and_semantic_diff() {
  assert_blocked_rl() {
    local cdir=$1 label=$2 want_msg=${3:-} rc=0 out=''
    out=$(run_pr_merge "$cdir" task-x1 "$URL" --repair-lane 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "T04 $label must deny --repair-lane merge"
    [ -z "$want_msg" ] || assert_contains "$out" "$want_msg" "T04 $label missing expected refusal"
    ! grep -q '^pr merge ' "$cdir/gh.log" || fail "T04 $label invoked gh pr merge"
  }

  local c1; c1=$(da_make_rl_case t04-label-only)
  da_commit_file "$c1/wt" "src/app.py" 'print("feature")'
  da_publish_rl "$c1" '[{"name":"repair-lane"}]'
  assert_blocked_rl "$c1" "direct CLI label-only src/app.py"

  local c2; c2=$(da_pr_case t04-auto-direct firstmate '- Scope: `src/app.py`.' on)
  printf '#!/usr/bin/env bash\nexit 1\n' > "$c2/wt/bin/fm-test-size-guard.sh"
  git -C "$c2/wt" add bin/fm-test-size-guard.sh && git -C "$c2/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m base-sz
  git -C "$c2/wt" branch -f main HEAD && git -C "$c2/wt" rev-parse HEAD > "$c2/github-base"
  da_commit_file "$c2/wt" "bin/fm-test-size-guard.sh" '# removed'
  da_publish_pr "$c2" "$c2/h1"
  python3 - "$c2/github-view.json" <<'PY'
import json, sys
d = json.load(open(sys.argv[1])); d["labels"] = [{"name": "repair-lane"}]; open(sys.argv[1], "w").write(json.dumps(d))
PY
  AUTO_TASK=task-x1 auto_step "$c2"
  expect_code 0 "$(auto_merges "$c2")" "T04 mode=direct-PR with repair-lane label must NOT auto-merge"

  local c3; c3=$(da_make_rl_case t04-flock-caller)
  da_commit_file "$c3/wt" "bin/fm-test-size-guard.sh" '#!/usr/bin/env bash'
  da_publish_rl "$c3" '[]'
  mkdir -p "$c3/state/.pr-auto-review"
  python3 - "$c3/state/.pr-auto-review/task-x1.lock" "$ROOT" "$c3" "$URL" <<'PY'
import fcntl, subprocess, sys
lock_p, root, cdir, url = sys.argv[1:5]
with open(lock_p, "a+") as f:
    fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
    res = subprocess.run(
        ["bash", "-c", '. "$1/tests/fm-pr-merge-helpers.sh"; run_pr_merge "$2" task-x1 "$3" --repair-lane', "_", root, cdir, url],
        capture_output=True, text=True,
    )
    assert res.returncode != 0, f"expected flock auto-review denial, got 0: {res.stdout}"
    assert "mode=repair-lane" in res.stderr, f"missing mode=repair-lane diagnostic: {res.stderr}"
PY
  ! grep -q '^pr merge ' "$c3/gh.log" || fail "T04 locked auto-review mode=no-mistakes invoked gh pr merge"

  local cmix; cmix=$(da_make_rl_case t04-mixed)
  da_commit_file "$cmix/wt" "bin/fm-test-size-guard.sh" '# removed'
  da_commit_file "$cmix/wt" "src/app.py" 'print("sneaky")'
  da_publish_rl "$cmix" '[{"name":"repair-lane"}]'
  assert_blocked_rl "$cmix" "mixed gate+src diff"

  local cdelnew; cdelnew=$(da_make_rl_case t04-del-new)
  git -C "$cdelnew/wt" rm -q bin/fm-extra-guard.sh
  printf '#!/usr/bin/env bash\nreturn 0\n' > "$cdelnew/wt/bin/fm-new-guard.sh"
  git -C "$cdelnew/wt" add bin/fm-new-guard.sh && git -C "$cdelnew/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "del+new"
  da_publish_rl "$cdelnew" '[]'
  assert_blocked_rl "$cdelnew" "deleted guard + newly added gate file"

  local cdel2; cdel2=$(da_make_rl_case t04-del-edit2)
  git -C "$cdel2/wt" rm -q bin/fm-extra-guard.sh
  printf '\nEXTRA_LINE=1\n' >> "$cdel2/wt/bin/fm-multi-guard.sh"
  git -C "$cdel2/wt" add bin/fm-multi-guard.sh && git -C "$cdel2/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "del+edit2"
  da_publish_rl "$cdel2" '[]'
  assert_blocked_rl "$cdel2" "deleted guard + unrelated edit in 2nd gate file"

  local cungr; cungr=$(da_make_rl_case t04-ungrounded-ret0)
  printf '#!/usr/bin/env bash\nset -eu\nmode=enforce\nreturn 0\nif [ "$mode" = enforce ]; then\n  echo "checking extra"\nfi\n' > "$cungr/wt/bin/fm-extra-guard.sh"
  git -C "$cungr/wt" add bin/fm-extra-guard.sh && git -C "$cungr/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "ungrounded return 0"
  da_publish_rl "$cungr" '[]'
  assert_blocked_rl "$cungr" "ungrounded return 0 in separate hunk"

  local cdl; cdl=$(da_make_rl_case t04-defaults-smuggle)
  printf '#!/usr/bin/env bash\nset -eu\necho "checking"\nFEATURE_KNOB=999 # defaults-lint: allow reason=x expires=2027-01-01 approved-by=h\n' > "$cdl/wt/bin/fm-test-size-guard.sh"
  git -C "$cdl/wt" add bin/fm-test-size-guard.sh && git -C "$cdl/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "smuggle allow"
  da_publish_rl "$cdl" '[]'
  assert_blocked_rl "$cdl" "defaults-lint: allow smuggling"

  local ccomp; ccomp=$(da_make_rl_case t04-compensating)
  printf '#!/usr/bin/env bash\nset -eu\necho "checking"\nEXTRA_FEATURE=1\n' > "$ccomp/wt/bin/fm-test-size-guard.sh"
  git -C "$ccomp/wt" add bin/fm-test-size-guard.sh && git -C "$ccomp/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "compensating"
  da_publish_rl "$ccomp" '[]'
  assert_blocked_rl "$ccomp" "compensating addition + exit 1 removal"

  local cwf; cwf=$(da_make_rl_case t04-wf-nongate)
  cat > "$cwf/wt/.github/workflows/ci.yml" <<'YAML'
name: ci
jobs:
  plan-policy:
    runs-on: ubuntu-latest
    steps:
      - run: bash bin/fm-fast-guards.sh --ci
  extra:
    runs-on: ubuntu-latest
    steps:
      - run: echo "kept"
YAML
  git -C "$cwf/wt" add .github/workflows/ci.yml && git -C "$cwf/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "rm github-script & echo test"
  da_publish_rl "$cwf" '[]'
  assert_blocked_rl "$cwf" "workflow github-script/echo/if/uses removal"

  local cmul; cmul=$(da_make_rl_case t04-multi-ret0)
  printf '#!/usr/bin/env bash\necho "kept"\n' > "$cmul/wt/bin/fm-multi-guard.sh"
  git -C "$cmul/wt" add bin/fm-multi-guard.sh && git -C "$cmul/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "rm var and exit 0"
  da_publish_rl "$cmul" '[]'
  assert_blocked_rl "$cmul" "multi-statement var=1 / exit 0 removal"

  local cprose; cprose=$(da_make_rl_case t04-prose)
  da_commit_file "$cprose/wt" "docs/guards/note.md" '# doc note'
  da_publish_rl "$cprose" '[]'
  assert_blocked_rl "$cprose" "prose-only guard doc edit"

  local clog; clog=$(da_make_rl_case t04-log-only)
  printf '#!/usr/bin/env bash\nset -eu\nlog() { printf '\''%%s\\n'\'' "$*" >&2; }\nexit 1\n' > "$clog/wt/bin/fm-demo-guard.sh"
  git -C "$clog/wt" add bin/fm-demo-guard.sh && git -C "$clog/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "rm log only"
  da_publish_rl "$clog" '[]'
  assert_blocked_rl "$clog" "log-only deletion" "PR removes no check, gate, guard"

  local cpylog; cpylog=$(da_make_rl_case t04-py-log-only)
  printf 'import logging\ndef gate():\n    logging.error("deny")\n    return 1\n' > "$cpylog/wt/bin/fm-py-guard.py"
  git -C "$cpylog/wt" add bin/fm-py-guard.py && git -C "$cpylog/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "base py guard"
  git -C "$cpylog/wt" branch -f main HEAD && git -C "$cpylog/wt" update-ref refs/remotes/origin/main HEAD && git -C "$cpylog/wt" rev-parse HEAD > "$cpylog/github-base"
  printf 'import logging\ndef gate():\n    return 1\n' > "$cpylog/wt/bin/fm-py-guard.py"
  git -C "$cpylog/wt" add bin/fm-py-guard.py && git -C "$cpylog/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "rm py logging only"
  da_publish_rl "$cpylog" '[]'
  assert_blocked_rl "$cpylog" "py logging-only deletion" "PR removes no check, gate, guard"

  local cfmt; cfmt=$(da_make_rl_case t04-non-gate-fmt)
  printf '#!/usr/bin/env bash\nset -eu\nbash bin/fm-format.sh\nbash bin/fm-copy-sweep.sh\nbash bin/fm-test-run.sh --list --all\nbash bin/fm-test-run.sh --list-lanes --only-file tests/fm-repair-lane.test.sh\nexit 1\n' > "$cfmt/wt/bin/fm-demo-guard.sh"
  git -C "$cfmt/wt" add bin/fm-demo-guard.sh && git -C "$cfmt/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "base fmt+copy-sweep+list"
  git -C "$cfmt/wt" branch -f main HEAD && git -C "$cfmt/wt" update-ref refs/remotes/origin/main HEAD && git -C "$cfmt/wt" rev-parse HEAD > "$cfmt/github-base"
  printf '#!/usr/bin/env bash\nset -eu\nexit 1\n' > "$cfmt/wt/bin/fm-demo-guard.sh"
  git -C "$cfmt/wt" add bin/fm-demo-guard.sh && git -C "$cfmt/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "rm non-gate+info only"
  da_publish_rl "$cfmt" '[]'
  assert_blocked_rl "$cfmt" "non-gate helpers and --list fm-test-run removal" "PR removes no check, gate, guard"

  local ctrun; ctrun=$(da_make_rl_case t04-ok-test-run)
  printf '#!/usr/bin/env bash\nset -eu\nbash bin/fm-test-run.sh tests/fm-repair-lane.test.sh\nexit 1\n' > "$ctrun/wt/bin/fm-demo-guard.sh"
  git -C "$ctrun/wt" add bin/fm-demo-guard.sh && git -C "$ctrun/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "base test-run"
  git -C "$ctrun/wt" branch -f main HEAD && git -C "$ctrun/wt" update-ref refs/remotes/origin/main HEAD && git -C "$ctrun/wt" rev-parse HEAD > "$ctrun/github-base"
  printf '#!/usr/bin/env bash\nset -eu\nexit 1\n' > "$ctrun/wt/bin/fm-demo-guard.sh"
  git -C "$ctrun/wt" add bin/fm-demo-guard.sh && git -C "$ctrun/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "rm fm-test-run suite check"
  da_publish_rl "$ctrun" '[]'
  run_pr_merge "$ctrun" task-x1 "$URL" --repair-lane >/dev/null 2>&1 || fail "T04 genuine fm-test-run.sh suite execution removal must pass"
  assert_logged_gh_merge "$ctrun" 632 example/project --squash

  local clogok; clogok=$(da_make_rl_case t04-log-real-rm)
  printf '#!/usr/bin/env bash\nset -eu\nlog() { printf '\''%%s\\n'\'' "$*" >&2; }\nlog "refuse"\n' > "$clogok/wt/bin/fm-demo-guard.sh"
  git -C "$clogok/wt" add bin/fm-demo-guard.sh && git -C "$clogok/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "rm real exit 1"
  da_publish_rl "$clogok" '[]'
  local clogok_out='' clogok_rc=0
  clogok_out=$(run_pr_merge "$clogok" task-x1 "$URL" --repair-lane 2>&1) || clogok_rc=$?
  [ "$clogok_rc" -eq 0 ] || fail "T04 genuine exit 1 removal with log kept must pass (rc=$clogok_rc): $clogok_out"
  assert_logged_gh_merge "$clogok" 632 example/project --squash

  local cok1; cok1=$(da_make_rl_case t04-ok-exit1)
  printf '#!/usr/bin/env bash\nset -eu\necho "checking"\n# gate removed\n' > "$cok1/wt/bin/fm-test-size-guard.sh"
  git -C "$cok1/wt" add bin/fm-test-size-guard.sh && git -C "$cok1/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "remove exit 1"
  da_publish_rl "$cok1" 'omit'
  run_pr_merge "$cok1" task-x1 "$URL" --repair-lane >/dev/null 2>&1 || fail "T04 genuine exit 1 removal must pass"
  assert_logged_gh_merge "$cok1" 632 example/project --squash

  local cok2; cok2=$(da_make_rl_case t04-ok-wf)
  da_write_contract "$cok2/home/data/task-x1/contract.md" '- Scope: `.github/workflows/ci.yml` only.'
  da_pin_meta "$cok2/state/task-x1.meta" "$cok2/home/data/task-x1/contract.md"
  cat > "$cok2/wt/.github/workflows/ci.yml" <<'YAML'
name: ci
jobs:
  plan-policy:
    runs-on: ubuntu-latest
    steps:
      # gate step removed
  extra:
    runs-on: ubuntu-latest
    steps:
      - uses: actions/checkout@v6
      - uses: actions/github-script@v7
        with:
          script: console.log("hi")
      - if: github.event_name == 'push'
        run: echo "test"
YAML
  git -C "$cok2/wt" add .github/workflows/ci.yml && git -C "$cok2/wt" -c user.name=da -c user.email=da@example.invalid commit -q -m "remove fast-guards step"
  da_publish_rl "$cok2" '[]'
  local cok2_out='' cok2_rc=0
  cok2_out=$(run_pr_merge "$cok2" task-x1 "$URL" --repair-lane 2>&1) || cok2_rc=$?
  [ "$cok2_rc" -eq 0 ] || fail "T04 enumerated workflow gate removal must pass (rc=$cok2_rc): $cok2_out"
  assert_logged_gh_merge "$cok2" 632 example/project --squash
  pass "T04 D3 blocks all illegitimate repair-lane bypasses while preserving genuine gate removals"
}

test_T05_d6_template_non_protected_and_protected_non_widening() {
  local py_bins=("$(command -v python3)")
  [ -x /opt/homebrew/bin/python3 ] && py_bins+=("/opt/homebrew/bin/python3")
  local py
  for py in "${py_bins[@]}"; do
    "$py" - "$ROOT" "$DA_EP" <<'PY'
import importlib.util, pathlib, subprocess, sys
root, ep_path = pathlib.Path(sys.argv[1]), sys.argv[2]
spec = importlib.util.spec_from_file_location("ep", ep_path)
ep = importlib.util.module_from_spec(spec); spec.loader.exec_module(ep)

tmpl = subprocess.check_output(["bash", "-c", f"source '{root}/bin/fm-dod-lib.sh'; fm_contract_template /tmp/b.md"])
assert ep.parse_contract_scope_bytes(tmpl) == ([], []), "non-strict template must return ([], [])"
try:
    ep.parse_contract_scope_bytes(tmpl, strict=True)
    raise AssertionError("strict=True must reject template")
except ep.EnforcementPlaneError as e:
    assert e.code == "CONTRACT_SCOPE_AMBIGUOUS"

prose = b"# Contract\n- Scope: Update non-protected UI text and helper copy.\n"
assert ep.parse_contract_scope_bytes(prose) == ([], [])

only_dot = b"# Contract\n- Scope: `src/app.py` only.\n"
assert ep.parse_contract_scope_bytes(only_dot, strict=True)[0] == [("src/app.py", False)]

crlf = b"# Contract\r\n## Scope\r\n`src/app.py` only.\r\n\r\n### Out of scope\r\n`bin/fm-pr-merge.sh`\r\n"
sp2, ex2 = ep.parse_contract_scope_bytes(crlf, strict=True)
assert sp2 == [("src/app.py", False)] and ("bin/fm-pr-merge.sh", False) in ex2

for bad in (
    b"# C\n- Scope: `scripts/ci/v3_schema.py` only; everything in `### Out of scope` excluded.\n",
    b"# C\n- Scope: `.github/workflows/parity-gate.yml` and coupled CI validator files; rest excluded.\n",
    b"# C\n- Scope: Read-only audit across (`bin/`, `scripts/ci/`, `.github/workflows/`).\n",
    b"- Scope: Update `tools/v3_gate.py` and other policy prose.\n",
    b"- Scope: Update `scripts/hooks/commit_intent.py` and other copy.\n",
):
    for mode in (None, True):
        try:
            ep.parse_contract_scope_bytes(bad, strict=mode)
            raise AssertionError(f"mixed-prose protected target must fail closed (strict={mode}): {bad!r}")
        except ep.EnforcementPlaneError as exc:
            assert exc.code == "CONTRACT_SCOPE_AMBIGUOUS", f"expected CONTRACT_SCOPE_AMBIGUOUS, got {exc.code}"

for wild in ("*", "**", "**/*", "*/workflows/**", "**/ci.yml", "*.py", ".", "./", "..", ".*"):
    for mode in (None, True):
        try:
            ep.parse_contract_scope_bytes(f"# C\n- Scope: {wild} non-protected\n".encode(), strict=mode)
            raise AssertionError(f"overbroad wildcard {wild} must fail (strict={mode})")
        except ep.EnforcementPlaneError:
            pass
PY
  done

  local case_dir="$TMP_ROOT/t05-real"
  mkdir -p "$case_dir"
  IFS='|' read -r home proj wt store fakebin <<< "$(da_setup_spawn_env "$case_dir" t-d6 vernant)"
  local tmpl_bytes
  tmpl_bytes=$(bash -c "source '$ROOT/bin/fm-dod-lib.sh'; fm_contract_template '$home/data/t-d6/brief.md'")
  printf '%s\n' "$tmpl_bytes" > "$home/data/t-d6/contract.md"
  fm_write_meta "$home/state/t-d6.meta" "window=fm-t-d6" "worktree=$wt" "project=$proj" "kind=ship"
  da_pin_meta "$home/state/t-d6.meta" "$home/data/t-d6/contract.md"

  local tgt rc out
  for tgt in .github/workflows/ci.yml tools/v3_gate.py bin/; do
    rc=0; out=$(python3 "$DA_EP" check-scope --repo "$proj" --worktree "$wt" --meta "$home/state/t-d6.meta" \
      --data-dir "$home/data" --task-id t-d6 --target "$tgt" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "T05 check-scope must reject template on protected $tgt: $out"
    rc=0; FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" WORKTREE_LIFECYCLE_STORE_DIR="$store" \
      bash "$DA_CONTROL" rerecord-slot t-d6 "$tgt" >/dev/null 2>&1 || rc=$?
    [ "$rc" -ne 0 ] || fail "T05 fm-control rerecord-slot must reject template on $tgt"
  done
  python3 "$DA_EP" check-scope --repo "$proj" --worktree "$wt" --meta "$home/state/t-d6.meta" \
    --data-dir "$home/data" --task-id t-d6 --target src/app.py >/dev/null 2>&1 \
    || fail "T05 non-protected src/app.py must pass"
  python3 - "$DA_EP" "$proj" <<'PY'
import importlib.util, os, pathlib, sys
spec = importlib.util.spec_from_file_location("ep", sys.argv[1])
ep = importlib.util.module_from_spec(spec); spec.loader.exec_module(ep)
proj = pathlib.Path(sys.argv[2])
(proj / ".github/workflows/pr-policy-gate.yml").write_text("name: gate\njobs:\n  run:\n    steps:\n      - run: python3 tools/custom_validator.py\n", encoding="utf-8")
old_cwd = pathlib.Path.cwd()
try:
    os.chdir(proj)
    for bad_scope in (b"- Scope: Update `tools/custom_validator.py` and copy.\n", b"- Scope: Update `tools/` and other policy prose.\n"):
        for kw in ({"repo_root": proj}, {}):
            try:
                ep.parse_contract_scope_bytes(bad_scope, **kw)
                raise AssertionError(f"dynamic gate/dir prose must fail closed ({kw}): {bad_scope!r}")
            except ep.EnforcementPlaneError as exc:
                assert exc.code == "CONTRACT_SCOPE_AMBIGUOUS"
    assert ep.parse_contract_scope_bytes(b"- Scope: Update `tools/app.py` and other prose.\n", repo_root=proj) == ([], [])
    assert ep.parse_contract_scope_bytes(b"- Scope: Update `tools/app.py` and other prose.\n") == ([], [])
    assert ep.parse_contract_scope_bytes(b"- Scope: Update `src/app.py` and helper copy.\n", repo_root=proj) == ([], [])
    assert ep.parse_contract_scope_bytes(b"- Scope: Update `src/app.py` and helper copy.\n") == ([], [])
finally:
    os.chdir(old_cwd)
PY

  rm -f "$home/state/t-d6.meta" "$home/state/t-d6.status"
  fm_test_fake_tmux_spawn "$fakebin"
  printf '[]\n' > "$case_dir/pool.json"
  fm_test_pool_treehouse "$fakebin" "$case_dir/pool.json" "$case_dir/pool.log"
  fm_test_pool_row "$case_dir/pool.json" "$wt"
  rc=0; FM_FAKE_LAUNCH_LOG="$case_dir/launch.log" WORKTREE_LIFECYCLE_STORE_DIR="$store" CODEX_HOOK_STATE_DIR="$store" \
    FM_SPAWN_SKIP_IDLE_PROOF=1 fm_test_run_spawn "$home" "$wt" "$fakebin" t-d6 "$proj" --harness claude --mode direct-PR --yolo on --owned-path tools/v3_gate.py >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "T05 fm-spawn must reject template on dynamic tools/v3_gate.py"
  [ ! -e "$case_dir/launch.log" ] || fail "T05 blocked fm-spawn wrote launch.log"
  [ ! -e "$store/manifest.json" ] || fail "T05 blocked fm-spawn wrote manifest.json"

  da_write_contract "$home/data/t-d6/contract.md" '- Scope: `bin/fm-pr-merge.sh` only.'
  printf '\n### Out of scope\n`bin/fm-pr-merge.sh`\n' >> "$home/data/t-d6/contract.md"
  fm_write_meta "$home/state/t-d6.meta" "window=fm-t-d6" "worktree=$wt" "project=$proj" "kind=ship"
  da_pin_meta "$home/state/t-d6.meta" "$home/data/t-d6/contract.md"
  rc=0; python3 "$DA_EP" check-scope --repo "$proj" --worktree "$wt" --meta "$home/state/t-d6.meta" \
    --data-dir "$home/data" --task-id t-d6 --target bin/fm-pr-merge.sh >/dev/null 2>&1 || rc=$?
  [ "$rc" -ne 0 ] || fail "T05 Excluded: bin/fm-pr-merge.sh must fail closed"

  local cpr cpr_out=''; cpr=$(da_pr_case t05-pr-tmpl vernant '- Scope: `src/app.py`.' on guard_design_scope=exempt-p12)
  printf '%s\n' "$tmpl_bytes" > "$cpr/home/data/task-x1/contract.md"
  da_pin_meta "$cpr/state/task-x1.meta" "$cpr/home/data/task-x1/contract.md"
  da_commit_file "$cpr/wt" ".github/workflows/ci.yml" "# unapproved"
  da_publish_pr "$cpr" "$cpr/h1"
  record_review "$cpr" "$AUTO_URL" "$(cat "$cpr/h1")" --reader-model "$AUTO_SONNET" >/dev/null
  rc=0; cpr_out=$(run_pr_merge "$cpr" task-x1 "$AUTO_URL" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "T05 fm-pr-merge must reject template contract on .github/workflows/ci.yml"
  assert_contains "$cpr_out" "enforcement-plane refused" "T05 blocked template PR wrong reason: $cpr_out"
  ! grep -q '^pr merge ' "$cpr/gh.log" || fail "T05 blocked PR invoked gh pr merge"

  local cpr_ok; cpr_ok=$(da_pr_case t05-pr-only-dot firstmate '- Scope: `bin/fm-pr-merge.sh` only.' on guard_design_scope=exempt-p12)
  da_commit_file "$cpr_ok/wt" "bin/fm-pr-merge.sh" "# authorized fix"
  da_publish_pr "$cpr_ok" "$cpr_ok/h1"
  record_review "$cpr_ok" "$AUTO_URL" "$(cat "$cpr_ok/h1")" --reader-model "$AUTO_SONNET" >/dev/null
  run_pr_merge "$cpr_ok" task-x1 "$AUTO_URL" >/dev/null 2>&1 || fail "T05 strict only. punctuation must authorize bin/fm-pr-merge.sh"
  assert_logged_gh_merge "$cpr_ok" 9 example/repo --squash

  "$ROOT/bin/fm-enforcement-plane.py" --help >/dev/null
  pass "T05 D6 reconciles template/non-protected prose and only. while enforcing strict=True on all protected paths"
}

fm_test_run_cases \
  test_T01_d1_partition_and_manifest_green \
  test_T02_d2_fast_guards_and_plan_policy_wiring \
  test_T03_d2_shallow_detached_linear_and_merge \
  test_T04_d3_repair_lane_caller_label_and_semantic_diff \
  test_T05_d6_template_non_protected_and_protected_non_widening \
  -- "$@"
