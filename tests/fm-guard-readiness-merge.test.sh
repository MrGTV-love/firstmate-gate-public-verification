#!/usr/bin/env bash
# Guard-readiness integration tests for bin/fm-pr-auto-review.py and
# bin/fm-pr-lib.sh (extracted from tests/fm-pr-merge.test.sh to respect the
# 1,000-line test file cap).
# Shared fixtures: tests/fm-pr-merge-helpers.sh.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

AUTO_URL=https://github.com/example/repo/pull/9
AUTO_TERRA=openai-codex/gpt-6.1-terra
AUTO_SONNET='claude-sonnet-5-5[1m]'
AUTO_DEEPSEEK=deepseek/deepseek-v4-flash

auto_slug() { printf '%s' "$1" | tr -c 'A-Za-z0-9._-' '_'; }

auto_write_runner() {
  cat > "$1/fake-runner.sh" <<'SH'
#!/usr/bin/env bash
D=$1; URL=$2; H=$3; DIFF=$4; PROJECT=$5; MODEL=${6:-default}
C=$FM_AUTO_CASE
printf 'argv: %s|%s|%s|%s|%s|%s contract=%s ci=%s diff=%s\n' "$D" "$URL" "$H" "$DIFF" "$PROJECT" "$MODEL" \
  "$(wc -c < "$D/contract.md" | tr -d ' ')" "$(wc -c < "$D/ci-evidence.md" | tr -d ' ')" "$(wc -c < "$D/$DIFF" | tr -d ' ')" >> "$C/runner.calls"
slug=$(printf '%s' "$MODEL" | tr -c 'A-Za-z0-9._-' '_')
mode=$(cat "$C/runner/$slug.mode" 2>/dev/null || cat "$C/runner/default.mode" 2>/dev/null || echo pass)
word=PASS; case $mode in fail) word=FAIL ;; esac
{
  printf 'VERDICT: %s head=%s\n' "$word" "$H"
  printf 'Reader %s read the pack.\n' "$MODEL"
  printf -- '- Loosens a deny or allow list: no - fixture\n'
  printf -- '- Widens what a guard permits: no - fixture\n'
  printf -- '- Touches customer data, billing or spend: no - fixture\n'
  while read -r _tier _stage id; do printf 'DoD %s: Passed - fixture\n' "$id"; done < "$D/dod-items.txt"
  printf 'Protected class: no - fixture\n'
  printf 'VERDICT: %s\n' "$word"
} > "$D/review.md"
echo "served-model: $MODEL"
echo "rc=0 report=$D/review.md"
exit 0
SH
  chmod +x "$1/fake-runner.sh"
}

auto_publish_head() {
  git -C "$1/wt" push -q -f origin "HEAD:refs/pull/9/head"
  git -C "$1/wt" rev-parse HEAD > "$1/$2"
  write_github_live_json "$1" "$(cat "$1/$2")"
}
auto_push() {
  printf 'more\n' >> "$1/wt/changed.txt"
  git -C "$1/wt" commit -q -am 'ship change 2'
  auto_publish_head "$1" h2
}
auto_sha() { cat "$1/$2"; }

auto_case() {
  local name=$1 author=${2:-gpt-5.1-codex} case_dir
  case_dir=$(make_case "auto-$name")
  : > "$case_dir/explicit-review"
  fm_git_init_commit "$case_dir/project"
  git -C "$case_dir/project" branch -M main
  git -C "$case_dir/wt" checkout -q -B fm/fixture
  printf 'change\n' > "$case_dir/wt/changed.txt"
  git -C "$case_dir/wt" add changed.txt
  git -C "$case_dir/wt" commit -q -m 'ship change'
  git -C "$case_dir/wt" branch -f main "$(cat "$case_dir/github-base")"
  git init -q --bare "$case_dir/origin.git"
  git -C "$case_dir/wt" remote add origin "$case_dir/origin.git"
  git -C "$case_dir/wt" push -q origin main fm/fixture
  add_gh_mocks "$case_dir" "$(git -C "$case_dir/wt" rev-parse HEAD)"
  : > "$case_dir/gh-axi.log"
  auto_publish_head "$case_dir" h1
  fm_write_meta "$case_dir/state/task-x1.meta" "window=fm-task-x1" "worktree=$case_dir/wt" \
    "project=$case_dir/project" "kind=ship" "model=$author" "branch=fm/fixture" "mode=no-mistakes" "pr=$AUTO_URL"
  mkdir -p "$case_dir/home/data/task-x1" "$case_dir/runner"
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.')"
  mkdir -p "$case_dir/state/task-x1.inbox/handled"
  printf 'schema=fm-task-inbox.v1\nat=x\n--\nMain ruling fixture.\n' > "$case_dir/state/task-x1.inbox/handled/001.msg"
  cat > "$case_dir/home/config/crew-dispatch.json" <<JSON
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"$AUTO_TERRA"},{"harness":"claude","model":"$AUTO_SONNET"}],"fallback":[{"harness":"dsh","model":"$AUTO_DEEPSEEK"}]}]}
JSON
  auto_write_runner "$case_dir"
  auto_block_harnesses "$case_dir"
  printf '%s\n' "$case_dir/fake-runner.sh" > "$case_dir/home/config/review-runner"
  : > "$case_dir/runner.calls"
  printf '%s\n' "$case_dir"
}

auto_mode() { mkdir -p "$1/runner"; printf '%s\n' "$3" > "$1/runner/$(auto_slug "$2").mode"; }

auto_write_brief() {
  {
    printf '# Brief\n## Captain'\''s intent\nFixture intent.\n'
    [ $# -lt 2 ] || printf '\n## Definition Of Done (task)\n%s\n\n## How You'\''re Graded\nGraded by the fixture.\n' "$2"
  } > "$1/home/data/task-x1/brief.md"
}

auto_helper() {
  local case_dir=$1 verb=$2 saved=$PR_MERGE rc=0
  shift 2
  PR_MERGE=${AUTO_BIN:-$ROOT/bin}/fm-pr-auto-review.py
  FM_AUTO_CASE="$case_dir" FM_PR_AUTO_REVIEW_INTERVAL=0 \
    run_pr_merge "$case_dir" "$verb" "${AUTO_TASK:-task-x1}" > "$case_dir/helper.out" 2> "$case_dir/helper.err" || rc=$?
  PR_MERGE=$saved
  return "$rc"
}
auto_state() { auto_helper "$1" state; cat "$1/helper.out"; }
auto_step() {
  auto_helper "$1" step || fail "$1: the review step must exit 0: $(cat "$1/helper.err")"
}
auto_reads_returned() {  # <case_dir>: every requested read has a result or was killed
  local dir
  for dir in "$1"/state/.pr-auto-review/task-x1.d/*.run; do
    [ -f "$dir/request.json" ] && [ ! -f "$dir/result.json" ] && [ ! -f "$dir/killed" ] && return 1
  done
  return 0
}
auto_wait() {
  local case_dir=$1 dir
  local -a runs=()
  for dir in "$case_dir"/state/.pr-auto-review/task-x1.d/*.run; do [ ! -d "$dir" ] || runs+=(--progress-file "$dir"); done
  [ "${#runs[@]}" -gt 0 ] || return 0
  fm_test_wait_until "${runs[@]}" -- auto_reads_returned "$case_dir" || fail "$case_dir: a fake read never returned"
}
auto_count() { local n; n=$(grep -cF -- "$1" "$2" 2>/dev/null) || n=0; printf '%s' "${n:-0}"; }
auto_calls() { auto_count 'argv:' "$1/runner.calls"; }

auto_write_strict_readiness() {  # <case_dir> <cfg> <base> <head> <author_model> <reviewer_model>
  local case_dir=$1 cfg=$2 base=$3 head=$4 author=$5 reviewer=$6
  local rec="$case_dir/home/data/task-x1" plan_sha design_sha cfg_sha
  cfg_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$cfg")
  printf '# Design\nHarm: irreversible.\n' > "$rec/design.md"
  printf '# Case plan\nR1 covers C1.\n' > "$rec/case-plan.md"
  cat > "$rec/case-plan.json" <<JSON
{
  "schema": "fm-case-plan.v1",
  "callers": ["bin/demo.py"], "routes": ["demo CLI"], "states": ["absent input"],
  "contract_criteria": [{"id": "C1", "description": "Guard change tested"}],
  "required_cases": [{"id": "R1", "source": "C1", "description": "Fixture case"}],
  "decision_points": [{"id": "D1", "location": "changed.txt::change", "branch": "Fixture guard token"}]
}
JSON
  plan_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$rec/case-plan.json")
  design_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$rec/design.md")
  printf '%s  case-plan.json\n' "$plan_sha" > "$rec/case-plan.sha256"
  cat > "$rec/pre-code-check.md" <<MD
Model: $reviewer
Verdict: PASS
Plan-SHA256: $plan_sha
Design-SHA256: $design_sha

PRE_CODE_SECRET_SENTINEL
MD
  python3 - "$rec/case-plan.json" "$rec/case-plan.sha256" "$rec/design.md" "$rec/pre-code-check.md" <<'PY'
import os, sys
for p in sys.argv[1:]:
    os.utime(p, (1600000000, 1600000000))
PY
  cat > "$rec/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1",
  "tier": "strict",
  "base_sha": "$base",
  "head_sha": "$head",
  "plan_sha256": "$plan_sha",
  "config_sha256": "$cfg_sha",
  "harm_record": "design.md:2",
  "author_models": ["$author"],
  "late_plan": false,
  "late_reason": "",
  "pre_code_probe": {"command": "true", "observed": "READINESS_SECRET_SENTINEL"},
  "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "bash t.sh", "observed": "ok - passed", "result": "pass"}],
  "decision_point_faults": [{
    "decision_id": "D1",
    "location": "changed.txt::change",
    "branch": "Fixture guard token",
    "fault_kind": "malformed",
    "test_command": "bash t.sh",
    "observed": "refused malformed input",
    "result": "pass",
    "control_command": "bash t-ctrl.sh",
    "control_observed": "failed on bypass"
  }]
}
JSON
  local pre_sha sess_file sess_sha
  pre_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$rec/pre-code-check.md")
  sess_file="$case_dir/state/task-x1.pre-code-session-r1.jsonl"
  python3 - "$sess_file" "task-x1" "$plan_sha" "$design_sha" "$reviewer" <<'PY'
import json, sys
p, tid, psha, dsha, rev = sys.argv[1:6]
rows = [
    {"type": "user", "message": {"role": "user", "content": f"task={tid} Plan-SHA256: {psha} Design-SHA256: {dsha}"}},
    {"type": "assistant", "message": {"role": "assistant", "model": rev, "content": [{"type": "text", "text": "Verdict: PASS"}]}},
]
open(p, "w", encoding="utf-8").write("\n".join(json.dumps(r) for r in rows) + "\n")
PY
  sess_sha=$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$sess_file")
  cat > "$case_dir/state/task-x1.pre-code-seal.json" <<JSON
{
  "schema": "fm-pre-code-seal.v1",
  "task_id": "task-x1",
  "seal_kind": "pre-code",
  "base_sha_at_seal": "$base",
  "head_commits_at_seal": 0,
  "pre_code_clean_worktree": true,
  "sealed_epoch": 1600000600,
  "case_plan_sha256": "$plan_sha",
  "eval_plan_sha256": "",
  "design_sha256": "$design_sha",
  "pre_code_check_sha256": "$pre_sha",
  "round": 1,
  "pre_code_verdict": "PASS",
  "authenticated_served_models": ["$reviewer"],
  "session_receipt_path": "$sess_file",
  "session_receipt_sha256": "$sess_sha"
}
JSON
}

test_auto_review_guard_readiness_gate() {
  # R1, R2, R3, R11, R17(b), R17(c), R13(f) sensitivity control, hard-link alias, mtime, FIFO, and unreadable steering fail-closed.
  local case_dir cfg base h1 scenario contract rec explicit target want AUTO_BIN="" rc=0
  # R1 & R17(b): Strict meta scope without readiness holds; adding valid readiness clears hold and dispatches without leaking into contract.md.
  case_dir=$(auto_case gr-r1)
  cfg="$case_dir/guard-cfg.md"
  printf '# guard-design fixture\n' > "$cfg"
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.')"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "R1: Strict meta without readiness must dispatch 0 readers"
  case $(auto_state "$case_dir") in "held: review pack not built: guard readiness gate failed:"*) ;;
    *) fail "R1: expected readiness hold, got: $(auto_state "$case_dir")" ;; esac
  base=$(cat "$case_dir/github-base")
  h1=$(auto_sha "$case_dir" h1)
  auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "gpt-5.1-codex" "claude-sonnet-5-5"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "R17(b): fixing readiness artifacts must clear hold and dispatch reader"
  contract=$(cat "$case_dir"/state/.pr-auto-review/task-x1.d/*/contract.md)
  ! printf '%s' "$contract" | grep -qF 'READINESS_SECRET_SENTINEL' || fail "R1: readiness.json leaked into contract.md"
  ! printf '%s' "$contract" | grep -qF 'PRE_CODE_SECRET_SENTINEL' || fail "R1: pre-code-check.md leaked into contract.md"

  # No-mistakes pipeline runs (one in the pre-code reviewer's family, one with no recorded model) never count against pre-code independence.
  case_dir=$(auto_case gr-pipeline-families)
  cfg="$case_dir/guard-cfg.md"
  printf '# guard-design fixture\n' > "$cfg"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  auto_write_strict_readiness "$case_dir" "$cfg" "$(cat "$case_dir/github-base")" "$(auto_sha "$case_dir" h1)" "gpt-5.1-codex" "claude-sonnet-5-5"
  python3 -c 'import sqlite3, sys; db = sqlite3.connect(sys.argv[1]); db.execute("INSERT INTO runs VALUES (?, ?, ?, ?)", ("r1", "", "", sys.argv[2])); db.executemany("INSERT INTO agent_invocations VALUES (?, ?, ?, ?)", [("r1", "claude", "claude-sonnet-5-5", ""), ("r1", "codex", "", "")]); db.commit()' \
    "$case_dir/user-home/.no-mistakes/state.sqlite" "$AUTO_URL"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  auto_wait "$case_dir"
  case $(auto_state "$case_dir") in *"guard readiness"*) fail "pipeline families must not hold readiness: $(auto_state "$case_dir")" ;; esac
  [ "$(auto_calls "$case_dir")" -ge 1 ] || fail "pipeline families: expected a dispatched reader, got: $(auto_state "$case_dir")"

  # R2: non-guard, standard + bare case-plan.md, and exempt-p12 (even on read-only record dir!) all pass untouched.
  for scenario in non-guard standard-plan exempt-p12-readonly; do
    case_dir=$(auto_case "gr-r2-$scenario")
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    case $scenario in
      non-guard) ;;
      standard-plan)
        printf 'guard_design_scope=standard\n' >> "$case_dir/state/task-x1.meta"
        printf '# Standard plan\n' > "$case_dir/home/data/task-x1/case-plan.md" ;;
      exempt-p12-readonly)
        printf 'guard_design_scope=exempt-p12\n' >> "$case_dir/state/task-x1.meta"
        chmod 500 "$case_dir/home/data/task-x1" ;;
    esac
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
    auto_wait "$case_dir"
    chmod 700 "$case_dir/home/data/task-x1"
    expect_code 1 "$(auto_calls "$case_dir")" "R2($scenario): out-of-scope task must dispatch normally"
  done

  # R3: Closure re-review (prior_fail present) is NOT blocked by pre-review readiness gate.
  case_dir=$(auto_case gr-r3-closure)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  auto_mode "$case_dir" "$AUTO_SONNET" fail
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"; auto_wait "$case_dir"; FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  auto_mode "$case_dir" "$AUTO_SONNET" pass
  auto_push "$case_dir"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 2 "$(auto_calls "$case_dir")" "R3: closure re-review must not be blocked by pre-review readiness gate"

  # R11: Corrupt stdout from fm-guard-readiness.py fails closed.
  case_dir=$(auto_case gr-r11-corrupt)
  AUTO_BIN="$case_dir/corrupt-bin"
  cp -R "$ROOT/bin" "$AUTO_BIN"
  cat > "$AUTO_BIN/fm-guard-readiness.py" <<'PY'
#!/usr/bin/env python3
print("not valid json")
PY
  chmod +x "$AUTO_BIN/fm-guard-readiness.py"
  auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "R11: corrupt readiness output must dispatch 0 readers"
  case $(auto_state "$case_dir") in "held: review pack not built: guard readiness gate failed: unparseable output"*) ;;
    *) fail "R11: expected fail-closed unparseable output hold, got: $(auto_state "$case_dir")" ;; esac
  AUTO_BIN=""

  # Duplicate or conflicting guard_design_scope lines in the task's own meta hold instead of resolving last-wins.
  for scenario in strict:exempt-p12 exempt-p12: standard:standard; do
    case_dir=$(auto_case "gr-dup-scope-${scenario//:/-}")
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    printf 'guard_design_scope=%s\nguard_design_scope=%s\n' "${scenario%%:*}" "${scenario#*:}" >> "$case_dir/state/task-x1.meta"
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
    expect_code 0 "$(auto_calls "$case_dir")" "duplicate local scope $scenario must dispatch 0 readers"
    case $(auto_state "$case_dir") in "held: review pack not built: guard readiness gate failed: task metadata has duplicate or conflicting guard_design_scope"*) ;;
      *) fail "duplicate local scope $scenario: expected hold, got: $(auto_state "$case_dir")" ;; esac
  done

  # R17(c) & R13(f): a mid-pack mutation of any watched readiness input (or a guard_design_scope flip) aborts dispatch with 0 readers.
  # File rows then restore the bytes and mtime and rerun with check_guard_readiness pinned to its first result,
  # so only the live pre-dispatch digest check can catch the mutation, and it must name the exact input key.
  for scenario in readiness flip-scope-strict case_plan_md case_plan case_plan_sha design config default-config; do
    case_dir=$(auto_case "gr-r17c-${scenario//_/-}")
    rec="$case_dir/home/data/task-x1"; cfg="$case_dir/guard-cfg.md"; explicit=$cfg
    if [ "$scenario" = default-config ]; then
      cfg="$case_dir/user-home/.agents/skills/guard-design/SKILL.md"; explicit=""; mkdir -p "${cfg%/*}"
    fi
    printf '# cfg\n' > "$cfg"
    base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1)
    case $scenario in
      readiness) target=$rec/readiness.json ;; case_plan_md) target=$rec/case-plan.md ;; case_plan) target=$rec/case-plan.json ;;
      case_plan_sha) target=$rec/case-plan.sha256 ;; design) target=$rec/design.md ;; *config) target=$cfg ;; *) target="" ;;
    esac
    if [ -n "$target" ]; then
      printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
      auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "gpt-5.1-codex" "claude-sonnet-5-5"
      cp -p "$target" "$case_dir/pristine"
    fi
    AUTO_BIN="$case_dir/toctou-bin"
    cp -R "$ROOT/bin" "$AUTO_BIN"
    mv "$AUTO_BIN/fm-review-diff.sh" "$AUTO_BIN/fm-review-diff.real.sh"
    cat > "$AUTO_BIN/fm-review-diff.sh" <<SH
#!/usr/bin/env bash
if [ -n "$target" ]; then
  printf ' ' >> "$target"
else
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
fi
exec "$AUTO_BIN/fm-review-diff.real.sh" "\$@"
SH
    chmod +x "$AUTO_BIN/fm-review-diff.sh"
    FM_GUARD_READINESS_CONFIG="$explicit" auto_step "$case_dir"
    expect_code 0 "$(auto_calls "$case_dir")" "R17(c) $scenario: mid-pack mutation must abort dispatch (0 readers)"
    want="held: review pack not built: guard readiness"
    case $(auto_state "$case_dir") in
      "$want"*) ;;
      *) fail "R17(c) $scenario: expected '$want' hold, got: $(auto_state "$case_dir")" ;;
    esac
    if [ "$scenario" = case_plan_md ]; then
      case $(auto_state "$case_dir") in
        *"inputs changed while the review pack was built"*|*"live data input case-plan.md changed after readiness snapshot was frozen"*) ;;
        *) fail "R17(c) $scenario: expected case-plan.md change hold, got: $(auto_state "$case_dir")" ;;
      esac
    fi
    if [ -n "$target" ]; then
      cp -p "$case_dir/pristine" "$target"
      # R13(f) behavioral sensitivity control (no source-byte pinning, quote-safe sibling path lookup):
      # pinning check_guard_readiness leaves only _verify_live_readiness_digests; also overriding it flips abort to dispatch.
      mv "$AUTO_BIN/fm-pr-auto-review.py" "$AUTO_BIN/fm-pr-auto-review.real.py"
      cat > "$AUTO_BIN/fm-pr-auto-review.py" <<'PY2'
#!/usr/bin/env python3
import importlib.util, pathlib, sys
real_path = pathlib.Path(__file__).with_name("fm-pr-auto-review.real.py")
spec = importlib.util.spec_from_file_location("fm_ar_real", real_path)
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
orig_rg = mod.check_guard_readiness
first_res = []
def stable_rg(*args, **kwargs):
    if not first_res:
        first_res.append(orig_rg(*args, **kwargs))
    return first_res[0]
mod.check_guard_readiness = stable_rg
if not pathlib.Path(__file__).with_name("keep-live").exists():
    mod._verify_live_readiness_digests = lambda *_a, **_kw: None
sys.exit(mod.main(sys.argv))
PY2
      chmod +x "$AUTO_BIN/fm-pr-auto-review.py"
      [ "$scenario" = readiness ] || : > "$AUTO_BIN/keep-live"
      FM_GUARD_READINESS_CONFIG="$explicit" auto_step "$case_dir"
      if [ "$scenario" = readiness ]; then
        auto_wait "$case_dir"
        expect_code 1 "$(auto_calls "$case_dir")" "R13(f) control: bypassing readiness freshness check must flip abort to dispatch"
      else
        expect_code 0 "$(auto_calls "$case_dir")" "R17(c) $scenario pinned: live digest check must abort dispatch (0 readers)"
        want="held: review pack not built: guard readiness inputs changed before dispatch: ${scenario#default-}"
        [ "$(auto_state "$case_dir")" = "$want" ] || fail "R17(c) $scenario pinned: expected '$want', got: $(auto_state "$case_dir")"
      fi
    fi
    AUTO_BIN=""
  done
  # Hard-link brief alias via contract= pointer must be refused by (st_dev, st_ino) check (Review 4 Finding 3).
  case_dir=$(auto_case gr-hardlink-alias)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  mkdir -p "$case_dir/home/data/dod"
  cat > "$case_dir/home/data/task-x1/brief.md" <<MD
# Task
## Definition Of Done (task)
contract=$case_dir/home/data/dod/alias.md
## How You're Graded
Graded.
MD
  ln "$case_dir/home/data/task-x1/brief.md" "$case_dir/home/data/dod/alias.md"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "hard-link DoD alias to brief.md must refuse pack build (0 readers)"
  case $(auto_state "$case_dir") in "held: review pack not built: contract source missing:"*"cannot alias brief.md"*) ;;
    *) fail "expected hard-link brief alias hold, got: $(auto_state "$case_dir")" ;; esac

  # Post-second-check readiness truncation AND pre-code-check.md mtime-only mutation both abort before Popen.
  for mut_kind in truncate-readiness touch-mtime; do
    case_dir=$(auto_case "gr-post-$mut_kind")
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1)
    printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
    auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "gpt-5.1-codex" "claude-sonnet-5-5"
    AUTO_BIN="$case_dir/post-bin"
    cp -R "$ROOT/bin" "$AUTO_BIN"
    mv "$AUTO_BIN/fm-guard-readiness.py" "$AUTO_BIN/fm-guard-readiness.real.py"
    cat > "$AUTO_BIN/fm-guard-readiness.py" <<SH
#!/usr/bin/env python3
import os, subprocess, sys
from pathlib import Path
res = subprocess.run([sys.executable, "$AUTO_BIN/fm-guard-readiness.real.py", *sys.argv[1:]], capture_output=True, text=True)
cnt_file = Path("$case_dir/c.count")
n = int(cnt_file.read_text()) + 1 if cnt_file.exists() else 1
cnt_file.write_text(str(n))
if n == 2:
    if "$mut_kind" == "truncate-readiness":
        Path("$case_dir/home/data/task-x1/readiness.json").write_text("")
    else:
        os.utime("$case_dir/home/data/task-x1/pre-code-check.md", (1900000000, 1900000000))
sys.stdout.write(res.stdout)
sys.stderr.write(res.stderr)
sys.exit(res.returncode)
SH
    chmod +x "$AUTO_BIN/fm-guard-readiness.py"
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
    expect_code 0 "$(auto_calls "$case_dir")" "post-check $mut_kind must abort dispatch (0 readers)"
    case $(auto_state "$case_dir") in "held: review pack not built: guard readiness inputs changed before dispatch"*) ;;
      *) fail "post-check $mut_kind: expected pre-dispatch live digest hold, got: $(auto_state "$case_dir")" ;; esac
    AUTO_BIN=""
  done

  # Out-of-scope task with a FIFO at optional case-plan.json must NOT hang and dispatches normally.
  case_dir=$(auto_case gr-fifo-nonblock)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  mkfifo "$case_dir/home/data/task-x1/case-plan.json"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "FIFO at optional case-plan.json on out-of-scope task must not hang or block dispatch"

  # Unreadable steering message fails closed (raises instead of silently omitting ruling; Review 4 P1).
  if [ "$(id -u)" -ne 0 ]; then
    case_dir=$(auto_case gr-unreadable-msg)
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    mkdir -p "$case_dir/state/task-x1.inbox"
    printf 'header\n--\nRuling text\n' > "$case_dir/state/task-x1.inbox/001.msg"
    chmod 000 "$case_dir/state/task-x1.inbox/001.msg"
    rc=0
    FM_GUARD_READINESS_CONFIG="$cfg" auto_helper "$case_dir" step || rc=$?
    chmod 600 "$case_dir/state/task-x1.inbox/001.msg"
    if [ "$rc" -eq 0 ]; then
      fail "unreadable steering message must fail closed (nonzero exit)"
    fi
    expect_code 0 "$(auto_calls "$case_dir")" "unreadable steering message must never dispatch reader"
  fi

  # Unreadable existing implicit DoD (data/dod/<task>.md) OR unsearchable parent dir (chmod 000 data/dod) fails closed (Review 6/7 P1).
  if [ "$(id -u)" -ne 0 ]; then
    case_dir=$(auto_case gr-unreadable-implicit-dod)
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    mkdir -p "$case_dir/home/data/dod"
    printf 'Mandatory implicit criterion.\n' > "$case_dir/home/data/dod/task-x1.md"
    chmod 000 "$case_dir/home/data/dod/task-x1.md"
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
    chmod 600 "$case_dir/home/data/dod/task-x1.md"
    expect_code 0 "$(auto_calls "$case_dir")" "unreadable implicit DoD must hold pack (0 readers)"
    case $(auto_state "$case_dir") in "held: review pack not built: contract source missing:"*"dod/task-x1.md is unreadable"*) ;;
      *) fail "expected unreadable implicit DoD hold, got: $(auto_state "$case_dir")" ;; esac

    case_dir=$(auto_case gr-unsearchable-dod-parent)
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    mkdir -p "$case_dir/home/data/dod"
    printf 'Mandatory implicit criterion.\n' > "$case_dir/home/data/dod/task-x1.md"
    chmod 000 "$case_dir/home/data/dod"
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
    chmod 700 "$case_dir/home/data/dod"
    expect_code 0 "$(auto_calls "$case_dir")" "unsearchable implicit DoD parent dir must hold pack (0 readers)"
    case $(auto_state "$case_dir") in "held: review pack not built: contract source missing:"*"dod/task-x1.md is unreadable"*) ;;
      *) fail "expected unsearchable implicit DoD parent hold, got: $(auto_state "$case_dir")" ;; esac

    # Regular file at optional data/dod (NotADirectoryError) leaves valid inline DoD accepted (Review 8 P2).
    case_dir=$(auto_case gr-file-at-dod-parent)
    cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
    printf 'not a dir\n' > "$case_dir/home/data/dod"
    FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"; auto_wait "$case_dir"
    expect_code 1 "$(auto_calls "$case_dir")" "regular file at optional data/dod must not break inline DoD dispatch"
  fi

  # Registered-PR metadata parser (bin/fm-pr-lib.sh) accepts spawn-time guard_design_scope= recorded before pr= (pre-PR allowlist untouched).
  local meta_probe="$TMP_ROOT/meta-scope-probe.meta" scope_val
  for scope_val in strict standard exempt-p12 STRICT " STRICT "; do
    printf 'kind=ship\nguard_design_scope=%s\npr=https://github.com/o/r/pull/42\n' "$scope_val" > "$meta_probe"
    # shellcheck disable=SC2016 # positional params expand in the child shell.
    bash -c '. "$1/bin/fm-pr-lib.sh" && fm_pr_metadata_identity_parse "$2"' _ "$ROOT" "$meta_probe" \
      || fail "fm_pr_metadata_identity_parse must accept spawn-time guard_design_scope=$scope_val before pr="
  done

  # Single-open FD identity check: swapping a distinct contract to a hard link to brief.md right at os.open is caught by fstat(fd) (Review 5 P1).
  case_dir=$(auto_case gr-dod-swap-fd)
  printf 'Explicit DoD text.\n' > "$case_dir/home/data/explicit-dod.md"
  auto_write_brief "$case_dir" "contract=$case_dir/home/data/explicit-dod.md"
  python3 - "$ROOT/bin/fm-pr-auto-review.py" "$case_dir/home" "$case_dir/state" "$case_dir/home/data" "$case_dir/home/data/explicit-dod.md" "$case_dir/home/data/task-x1/brief.md" <<'PY' || fail "FD-level brief alias swap must be rejected"
import importlib.util, os, sys
spec = importlib.util.spec_from_file_location("fm_ar", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
os.environ["FM_HOME"] = sys.argv[2]
os.environ["FM_STATE_OVERRIDE"] = sys.argv[3]
os.environ["FM_DATA_OVERRIDE"] = sys.argv[4]
home = mod.Home()
dod_path, brief_path = sys.argv[5], sys.argv[6]
orig_open = os.open
swapped = [False]
def swap_on_dod_open(path, *args, **kwargs):
    if not swapped[0] and os.path.realpath(path) == os.path.realpath(dod_path):
        swapped[0] = True
        os.unlink(dod_path)
        os.link(brief_path, dod_path)
    return orig_open(path, *args, **kwargs)
os.open = swap_on_dod_open
try:
    _text, absent, _sha = mod.contract_text_with_brief(home, "task-x1")
finally:
    os.open = orig_open
if not swapped[0]:
    raise SystemExit("interposition did not trigger")
if not any("cannot alias brief.md" in item for item in absent):
    raise SystemExit(f"expected alias refusal, got absent={absent}")
PY

  # A pre-recorded cross-family PASS outside kernel-denied readiness-verified/ stays held even once readiness.json exists;
  # a supervisor-committed snapshot PASS in state/task-x1.readiness-verified/ auto-merges cleanly with 0 extra readers.
  case_dir=$(auto_case gr-prerecorded-strict claude-opus-4-6)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1)
  printf 'VERDICT: PASS head=%s\n- Loosens a deny or allow list: no\n- Widens what a guard permits: no\n- Touches customer data, billing or spend: no\nProtected class: no - routine\nVERDICT: PASS\n' \
    "$h1" > "$case_dir/ext-pass.md"
  review_record_command "$case_dir" review --pr "$AUTO_URL" --head "$h1" --verdict PASS --reader-model gpt-5.4 \
    --author-groups '{"ship":["claude-opus-4-6"]}' --covered-groups '["ship"]' --loosens-deny-allow-list no \
    --widens-guard no --customer-data-billing-spend no --dod-grades-verified \
    --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 \
    --report "$case_dir/ext-pass.md" >/dev/null || fail "prerecorded strict: could not record PASS"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "prerecorded strict hold without readiness must dispatch 0 readers"
  case $(auto_state "$case_dir") in "held: review pack not built: guard readiness gate failed:"*) ;;
    *) fail "prerecorded strict hold expected readiness hold, got: $(auto_state "$case_dir")" ;; esac
  auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "claude-opus-4-6" "gpt-5.4"
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "uncommitted external PASS must still dispatch 0 readers and refuse merge"
  case $(auto_state "$case_dir") in "held: review pack not built: guard readiness gate failed:"*) ;;
    *) fail "uncommitted external PASS expected readiness hold even with readiness.json, got: $(auto_state "$case_dir")" ;; esac

  case_dir=$(auto_case gr-prerecorded-committed claude-opus-4-6)
  cfg="$case_dir/guard-cfg.md"; printf '# cfg\n' > "$cfg"
  printf 'guard_design_scope=strict\n' >> "$case_dir/state/task-x1.meta"
  base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1)
  auto_write_strict_readiness "$case_dir" "$cfg" "$base" "$h1" "claude-opus-4-6" "gpt-5.4"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_DATA_OVERRIDE="$case_dir/home/data" \
    FM_PR_GH_BIN="$case_dir/fakebin/gh" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_TEST_GH_VIEW_JSON="$case_dir/github-view.json" FM_TEST_GH_VIEW_CURRENT="$case_dir/github-view-current.json" \
    FM_TEST_GH_HEAD="$case_dir/github-head" FM_TEST_GH_LOG="$case_dir/gh.log" PATH="$case_dir/fakebin:$PATH" \
    python3 - "$ROOT" "$case_dir" "$cfg" "$base" "$h1" "$AUTO_URL" <<'PY' || fail "failed to commit supervisor PASS fixture"
import importlib.util, json, os, sys
from pathlib import Path
root, cdir, cfg, base, h1, url = sys.argv[1:7]
spec = importlib.util.spec_from_file_location("ar", os.path.join(root, "bin/fm-pr-auto-review.py"))
ar = importlib.util.module_from_spec(spec); spec.loader.exec_module(ar)
home = ar.Home()
meta = ar.read_meta(home, "task-x1")
side = ar.Sidecar(home, "task-x1", url)
snap = ar.verify_non_repair_readiness(home, "task-x1", url, h1, base, side, meta, freeze=True)
assert snap["ok"] and snap["in_scope"], snap
nonce, snap_sha = snap["snapshot_nonce"], snap["snapshot_sha256"]
rep_path = home.state / "task-x1.readiness-verified" / h1 / f"review-gpt-5.4-{nonce}.md"
rep_bytes = (
    f"VERDICT: PASS head={h1}\n"
    f"<!-- verified-snapshot: {snap_sha} nonce={nonce} -->\n"
    "- Loosens a deny or allow list: no\n"
    "- Widens what a guard permits: no\n"
    "- Touches customer data, billing or spend: no\n"
    "Protected class: no - routine\n"
    "VERDICT: PASS\n"
).encode("utf-8")
ok_tx, status_tx, detail_tx = ar._commit_snapshot_pass_review(
    home, "task-x1", url, h1, base, meta["worktree"], snap, rep_path, rep_bytes,
    lambda fp: [[
        sys.executable, os.path.join(root, "bin/fm-review-record.py"), "review",
        "--pr", url, "--head", h1, "--verdict", "PASS", "--reader-model", "gpt-5.4",
        "--author-groups", json.dumps({"ship": ["claude-opus-4-6"]}),
        "--covered-groups", json.dumps(["ship"]), "--report", fp,
        "--loosens-deny-allow-list", "no", "--widens-guard", "no", "--customer-data-billing-spend", "no",
        "--dod-grades-verified", "--skill-receipt-sha256", "1" * 64,
    ]]
)
assert ok_tx, (status_tx, detail_tx)
PY
  FM_GUARD_READINESS_CONFIG="$cfg" auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "supervisor-committed strict merge after readiness must still dispatch 0 additional readers"
  [ "$(auto_state "$case_dir")" = "merged $AUTO_URL" ] \
    || fail "supervisor-committed strict merge expected merged, got: $(auto_state "$case_dir")"

  pass "R1/R2/R3/R11/R17(b,c)/R13(f) auto-review readiness gate, exemptions, closure preservation, fail-closed and TOCTOU hold"
}

test_zero_diff_and_symbolic_head_shortcircuit() {
  local case_dir cdir base h1 wt out rc ls_n reg_n rev_n cfg real_git
  real_git=$(command -v git)
  case_dir=$(auto_case gr-zero-diff claude-opus-4-6)
  base=$(cat "$case_dir/github-base"); h1=$(auto_sha "$case_dir" h1); wt="$case_dir/wt"
  cdir="$TMP_ROOT/gr-zero-matrix"; mkdir -p "$cdir" "$cdir/wrapbin" "$cdir/faildiff" "$cdir/failtree"
  cfg="$cdir/guard-cfg.md"; printf '# cfg\n' > "$cfg"

  # 1. C1/C2: Wrapper logging all git subcommands around fm_fake_ship_review_history symbolic-SHA fixture.
  cat > "$cdir/wrapbin/git" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GIT_CALLS"
exec "$FM_TEST_NEXT_GIT" "$@"
SH
  chmod +x "$cdir/wrapbin/git"
  : > "$cdir/git.calls"
  out=$(PATH="$cdir/wrapbin:$case_dir/fakebin:$BASE_PATH" FM_TEST_GIT_CALLS="$cdir/git.calls" \
    FM_TEST_NEXT_GIT="$case_dir/fakebin/git" \
    python3 "$ROOT/bin/fm-guard-readiness.py" classify-diff \
      --repo-dir "$wt" --base 0000000000000000000000000000000000000000 --head "$h1" --json) || fail "C1 symbolic classify-diff failed: $out"
  "$JQ_BIN" -e '.ok == true and (.rows | length) == 0 and .strict_registry_diff == false' >/dev/null <<<"$out" \
    || fail "C1 unexpected classify-diff json: $out"
  ls_n=$(grep -c 'ls-tree' "$cdir/git.calls" || true); reg_n=$(grep -c 'docs/guards/registry.json' "$cdir/git.calls" || true)
  expect_code 0 "$ls_n" "C1 zero-diff classify-diff must run 0 ls-tree calls"
  expect_code 0 "$reg_n" "C1 zero-diff classify-diff must run 0 registry diff calls"

  : > "$cdir/git.calls"
  out=$(PATH="$cdir/wrapbin:$case_dir/fakebin:$BASE_PATH" FM_TEST_GIT_CALLS="$cdir/git.calls" \
    FM_TEST_NEXT_GIT="$case_dir/fakebin/git" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    python3 "$ROOT/bin/fm-guard-readiness.py" check --auto --json \
      --record-dir "$case_dir/home/data/task-x1" --repo-dir "$wt" \
      --base 0000000000000000000000000000000000000000 --head "$h1") || fail "C1/C2 symbolic check --auto failed: $out"
  "$JQ_BIN" -e '.ok == true and .in_scope == false' >/dev/null <<<"$out" || fail "C1/C2 unexpected check --auto: $out"
  ls_n=$(grep -c 'ls-tree' "$cdir/git.calls" || true); rev_n=$(grep -c '\^{tree}' "$cdir/git.calls" || true)
  expect_code 0 "$ls_n" "C1 check --auto zero-diff must run 0 ls-tree calls"
  expect_code 0 "$rev_n" "C2 out-of-scope check --auto must run 0 head^{tree} calls"

  # Real equal commits (HEAD..HEAD) also short-circuit with 0 ls-tree / registry diff calls; legacy verify passes.
  : > "$cdir/git.calls"
  out=$(PATH="$cdir/wrapbin:$BASE_PATH" FM_TEST_GIT_CALLS="$cdir/git.calls" FM_TEST_NEXT_GIT="$real_git" \
    python3 "$ROOT/bin/fm-guard-readiness.py" classify-diff --repo-dir "$wt" --base "$h1" --head "$h1" --json) \
    || fail "C1 real equal-commit classify-diff failed: $out"
  ls_n=$(grep -c 'ls-tree' "$cdir/git.calls" || true); reg_n=$(grep -c 'docs/guards/registry.json' "$cdir/git.calls" || true)
  expect_code 0 "$ls_n" "C1 equal-commit classify-diff must run 0 ls-tree calls"
  expect_code 0 "$reg_n" "C1 equal-commit classify-diff must run 0 registry diff calls"

  local sym_dir sym_err
  sym_dir=$(make_case gr-sym-legacy)
  printf 'VERDICT: PASS head=%s\nProtected class: no - routine\nVERDICT: PASS\n' "$FJ_HEAD" > "$cdir/sym-pass.md"
  review_record_command "$sym_dir" review --pr "$FJ_URL" --head "$FJ_HEAD" --verdict PASS --reader-model "$AUTO_SONNET" \
    --author-groups '{"all":["gpt-5.1-codex"]}' --loosens-deny-allow-list no --widens-guard no \
    --customer-data-billing-spend no --dod-grades-verified \
    --skill-receipt-sha256 "1111111111111111111111111111111111111111111111111111111111111111" \
    --report "$cdir/sym-pass.md" >/dev/null || fail "C2 record review failed"
  : > "$cdir/git.calls"
  sym_err=$(PATH="$cdir/wrapbin:$sym_dir/fakebin:$BASE_PATH" FM_TEST_GIT_CALLS="$cdir/git.calls" \
    FM_TEST_NEXT_GIT="$sym_dir/fakebin/git" FM_GUARD_READINESS_CONFIG="$cfg" \
    FM_HOME="$sym_dir/home" FM_STATE_OVERRIDE="$sym_dir/state" \
    python3 "$ROOT/bin/fm-review-record.py" verify --pr "$FJ_URL" --head "$FJ_HEAD" --task task-x1 \
      --base 0000000000000000000000000000000000000000 2>&1) || fail "C2 symbolic verify failed: $sym_err"
  rev_n=$(grep -c '\^{tree}' "$cdir/git.calls" || true)
  expect_code 0 "$rev_n" "C2 symbolic fm-review-record.py verify must run 0 head^{tree} calls"

  # C1 negative: failing git diff shim (rc=128, empty stdout) fails closed in classify-diff and check --auto.
  printf '#!/usr/bin/env bash\nREAL_GIT=%q\n' "$real_git" > "$cdir/faildiff/git"
  cat >> "$cdir/faildiff/git" <<'SH'
if [ "${GIT_NO_REPLACE_OBJECTS:-}" = 1 ] && [ "${3:-} ${4:-}" = "diff --name-only" ]; then echo "fatal: diff error" >&2; exit 128; fi
exec "$REAL_GIT" "$@"
SH
  chmod +x "$cdir/faildiff/git"
  rc=0; out=$(PATH="$cdir/faildiff:$BASE_PATH" python3 "$ROOT/bin/fm-guard-readiness.py" classify-diff --repo-dir "$wt" --base "$base" --head "$h1" --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && case $out in *"git diff failed"*) ;; *) fail "C1 expected git diff failed, got: $out" ;; esac
  rc=0; out=$(PATH="$cdir/faildiff:$BASE_PATH" FM_GUARD_READINESS_CONFIG="$cfg" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    python3 "$ROOT/bin/fm-guard-readiness.py" check --auto --json --record-dir "$case_dir/home/data/task-x1" --repo-dir "$wt" --base "$base" --head "$h1" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "C1 check --auto must fail closed on failing git diff: $out"

  # 2. C1 Row 1-3 unready diffs, C2 custody/dangling-symlink/direct verify_readiness_snapshot, and C5 D3 shared-worktree matrix.
  python3 - "$ROOT" "$cdir" "$cfg" "$AUTO_URL" "$AUTO_SONNET" <<'PY' || fail "zero-diff/C2/C5 Python regression matrix failed"
import importlib.util, json, os, shutil, subprocess, sys
root, cdir, cfg, url, sonnet = sys.argv[1:6]
spec = importlib.util.spec_from_file_location("gr", os.path.join(root, "bin/fm-guard-readiness.py"))
gr = importlib.util.module_from_spec(spec); spec.loader.exec_module(gr)

def run_git(repo, *a):
    p = subprocess.run(["git", "-C", str(repo), *a], capture_output=True, text=True, check=False)
    assert p.returncode == 0, (a, p.stdout, p.stderr)
    return p.stdout.strip()

def mkrepo(path, fname, content="ok\n"):
    os.makedirs(path, exist_ok=True)
    run_git(path, "init", "-q", "-b", "main")
    run_git(path, "config", "user.name", "fmtest")
    run_git(path, "config", "user.email", "fmtest@example.invalid")
    open(os.path.join(path, "README.md"), "w").write("base\n")
    run_git(path, "add", "README.md")
    run_git(path, "commit", "-q", "-m", "base")
    b = run_git(path, "rev-parse", "HEAD")
    full = os.path.join(path, fname)
    os.makedirs(os.path.dirname(full), exist_ok=True)
    open(full, "w").write(content)
    run_git(path, "add", fname)
    run_git(path, "commit", "-q", "-m", "chg")
    h = run_git(path, "rev-parse", "HEAD")
    return b, h

def run_check(repo, rec, st, base, head, home=None, task_id=None, auto=True, extra_args=()):
    env = {k: v for k, v in os.environ.items() if k not in ("FM_HOME", "FM_STATE_OVERRIDE", "FM_DATA_OVERRIDE", "FM_TASK_ID")}
    env["FM_GUARD_READINESS_CONFIG"] = cfg
    if home: env["FM_HOME"] = home
    if st: env["FM_STATE_OVERRIDE"] = st
    cmd = [sys.executable, os.path.join(root, "bin/fm-guard-readiness.py"), "check",
           *(["--auto"] if auto else []), "--json", "--config-file", cfg,
           "--record-dir", rec, "--repo-dir", repo, "--base", base, "--head", head]
    if task_id: cmd += ["--task-id", task_id]
    cmd.extend(extra_args)
    p = subprocess.run(cmd, capture_output=True, text=True, env=env, check=False)
    return p.returncode, p.stdout + p.stderr

# C1 negative: non-empty Row 1, Row 2, and Row 3 diffs without readiness.json must fail closed.
for row_i, rel in enumerate((".github/workflows/ci.yml", "evals/score.py", ".claude/hooks.json"), 1):
    rp = os.path.join(cdir, f"row{row_i}")
    rb, rh = mkrepo(rp, rel, "{}\n" if rel.endswith(".json") else "name: x\n")
    hm = os.path.join(cdir, f"row{row_i}-home")
    os.makedirs(os.path.join(hm, "state"), exist_ok=True); os.makedirs(os.path.join(hm, "data", f"t-r{row_i}"), exist_ok=True)
    open(os.path.join(hm, "state", f"t-r{row_i}.meta"), "w").write(f"kind=ship\nworktree={rp}\n")
    rc, out = run_check(rp, os.path.join(hm, "data", f"t-r{row_i}"), os.path.join(hm, "state"), rb, rh, home=hm)
    assert rc != 0, f"Row {row_i} diff {rel} passed without readiness: {out}"

# C2 custody: active strict task with PR + PASS row & NO .readiness-verified fails with custody error;
# out-of-scope task WITH .readiness-verified (dangling symlink, missing snapshot, bad head^{tree}) fails closed.
rp2 = os.path.join(cdir, "c2-custody"); cb, ch = mkrepo(rp2, "docs/note.md", "hi\n")
hm2 = os.path.join(cdir, "c2-home"); st2 = os.path.join(hm2, "state"); rec2 = os.path.join(hm2, "data", "t-c2")
os.makedirs(st2, exist_ok=True); os.makedirs(rec2, exist_ok=True)
open(os.path.join(st2, "t-c2.meta"), "w").write(f"kind=ship\nworktree={rp2}\nguard_design_scope=strict\npr={url}\n")
open(os.path.join(st2, "review-records.jsonl"), "w").write(json.dumps({"kind": "review", "pr": url, "head": ch, "verdict": "PASS"}) + "\n")
# Build valid strict readiness.json + seal for real commit rp2 using direct check helper fixtures:
import hashlib, time
cfg_sha = hashlib.sha256(open(cfg, "rb").read()).hexdigest()
open(os.path.join(rec2, "design.md"), "w").write("# Design\nHarm: x\n")
open(os.path.join(rec2, "case-plan.md"), "w").write("# Plan\n")
plan = {"schema": "fm-case-plan.v1", "callers": ["a"], "routes": ["b"], "states": ["c"],
        "contract_criteria": [{"id": "C1", "description": "d"}], "required_cases": [{"id": "R1", "source": "C1"}],
        "decision_points": [{"id": "D1", "location": "docs/note.md::hi", "branch": "hi"}]}
open(os.path.join(rec2, "case-plan.json"), "w").write(json.dumps(plan))
psha = hashlib.sha256(open(os.path.join(rec2, "case-plan.json"), "rb").read()).hexdigest()
dsha = hashlib.sha256(open(os.path.join(rec2, "design.md"), "rb").read()).hexdigest()
open(os.path.join(rec2, "case-plan.sha256"), "w").write(f"{psha}  case-plan.json\n")
open(os.path.join(rec2, "pre-code-check.md"), "w").write(f"Model: {sonnet}\nVerdict: PASS\nPlan-SHA256: {psha}\nDesign-SHA256: {dsha}\n")
for fn in ("case-plan.json", "case-plan.sha256", "design.md", "pre-code-check.md"):
    os.utime(os.path.join(rec2, fn), (1600000000, 1600000000))
presha = hashlib.sha256(open(os.path.join(rec2, "pre-code-check.md"), "rb").read()).hexdigest()
sf = os.path.join(st2, "t-c2.pre-code-session-r1.jsonl")
open(sf, "w").write(json.dumps({"type": "user", "message": {"role": "user", "content": f"t-c2 {psha} {dsha}"}}) + "\n" +
                    json.dumps({"type": "assistant", "message": {"role": "assistant", "model": sonnet, "content": [{"type": "text", "text": "PASS"}]}}) + "\n")
open(os.path.join(st2, "t-c2.pre-code-seal.json"), "w").write(json.dumps({
    "schema": "fm-pre-code-seal.v1", "task_id": "t-c2", "seal_kind": "pre-code", "base_sha_at_seal": cb,
    "head_commits_at_seal": 0, "pre_code_clean_worktree": True, "sealed_epoch": 1600000000,
    "case_plan_sha256": psha, "eval_plan_sha256": "", "design_sha256": dsha, "pre_code_check_sha256": presha,
    "round": 1, "pre_code_verdict": "PASS", "authenticated_served_models": [sonnet],
    "session_receipt_path": sf, "session_receipt_sha256": hashlib.sha256(open(sf, "rb").read()).hexdigest()}))
open(os.path.join(rec2, "readiness.json"), "w").write(json.dumps({
    "schema": "fm-guard-readiness.v1", "tier": "strict", "base_sha": cb, "head_sha": ch, "plan_sha256": psha,
    "config_sha256": cfg_sha, "harm_record": "design.md:2", "author_models": ["google/gemini-3.1-pro"], "late_plan": False, "late_reason": "",
    "pre_code_probe": {"command": "true", "observed": "ok"},
    "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "true", "observed": "ok", "result": "pass"}],
    "decision_point_faults": [{"decision_id": "D1", "location": "docs/note.md::hi", "branch": "hi", "fault_kind": "absent",
                               "test_command": "true", "observed": "ok", "result": "pass", "control_command": "false", "control_observed": "fail"}]}))
rc, out = run_check(rp2, rec2, st2, cb, ch, home=hm2, auto=True)
assert rc != 0 and "readiness-verified custody error" in out, f"C2(b) expected custody error, got ({rc}): {out}"

# C2(c): out-of-scope task WITH .readiness-verified (dangling symlink, missing snapshot, bad head^{tree}) fails closed.
st_oos = os.path.join(cdir, "oos-home", "state"); rec_oos = os.path.join(cdir, "oos-home", "data", "t-oos")
os.makedirs(st_oos, exist_ok=True); os.makedirs(rec_oos, exist_ok=True)
open(os.path.join(st_oos, "t-oos.meta"), "w").write(f"kind=ship\nworktree={rp2}\n")
rv_oos = os.path.join(st_oos, "t-oos.readiness-verified")
os.symlink(os.path.join(cdir, "nonexistent-rv-target"), rv_oos)
rc, out = run_check(rp2, rec_oos, st_oos, cb, ch, home=os.path.join(cdir, "oos-home"), auto=True)
assert rc != 0 and "readiness-verified custody error" in out, f"C2(c) dangling symlink must fail: {out}"
os.unlink(rv_oos); os.makedirs(rv_oos)
rc, out = run_check(rp2, rec_oos, st_oos, cb, ch, home=os.path.join(cdir, "oos-home"), auto=True)
assert rc != 0 and "missing frozen readiness snapshot" in out, f"C2(c) missing snapshot must fail: {out}"
bad_ctx = {"state_dir": gr.Path(st_oos), "task_id": "t-oos"}
res_bad_tree = gr.verify_readiness_snapshot(bad_ctx, rp2, gr.Path(rec_oos), cb, cb, "deadbeef" * 5, set(), {})
assert res_bad_tree == ["cannot resolve surface_tree_sha at head"], res_bad_tree

# C2(d) & R5 direct verify_readiness_snapshot checks.
assert gr.verify_readiness_snapshot({"state_dir": None, "task_id": "t"}, rp2, gr.Path(rec_oos), cb, cb, "deadbeef" * 5, {"guard"}, {}) == []
assert gr.verify_readiness_snapshot({"state_dir": gr.Path(st_oos), "task_id": ""}, rp2, gr.Path(rec_oos), cb, cb, "deadbeef" * 5, {"guard"}, {}) == []
assert gr.verify_readiness_snapshot({"state_dir": None, "task_id": "t"}, rp2, gr.Path(rec_oos), cb, cb, "deadbeef" * 5, {"guard"}, {}, freeze_path=os.path.join(cdir, "s.json")) == ["cannot resolve surface_tree_sha at head"]
assert gr.verify_readiness_snapshot({"state_dir": gr.Path(st2), "task_id": "t-c2"}, rp2, gr.Path(rec2), cb, cb, "deadbeef" * 5, {"guard"}, {}) == ["cannot resolve surface_tree_sha at head"]
assert gr.verify_readiness_snapshot({"state_dir": gr.Path(st_oos), "task_id": "t-oos-pre"}, rp2, gr.Path(rec_oos), cb, cb, ch, {"guard"}, {}) == []

# C5 (D3): shared-worktree positives & negatives (without --require-scope).
from pathlib import Path as _P
sh_repo = os.path.join(cdir, "shared-repo"); sb, sh = mkrepo(sh_repo, "docs/a.md", "hi\n")
row1_repo = os.path.join(cdir, "shared-r1"); r1b, r1h = mkrepo(row1_repo, ".github/workflows/ci.yml", "name: z\n")
def setup_home(tag, files, repo=sh_repo):
    h = os.path.join(cdir, f"d3-{tag}"); st = os.path.join(h, "state")
    shutil.rmtree(h, ignore_errors=True); os.makedirs(st, exist_ok=True)
    for k, body in files.items():
        os.makedirs(os.path.join(h, "data", k), exist_ok=True)
        open(os.path.join(st, f"{k}.meta"), "w").write(body.format(repo=repo))
    return h, st

h, st = setup_home("pos", {"t1": "kind=ship\nworktree={repo}\n", "t2": "kind=ship\nworktree={repo}\n", "td": "kind=docs\nworktree={repo}\n"})
for probe in ("t1", "t2"):
    rc, out = run_check(sh_repo, os.path.join(h, "data", probe), st, sb, sh, home=h)
    assert rc == 0, f"D3 positive {probe} failed: {out}"
h1, st1 = setup_home("docs-r1", {"t1": "kind=ship\nworktree={repo}\n", "td": "kind=docs\nworktree={repo}\n"}, repo=row1_repo)
rc, out = run_check(row1_repo, os.path.join(h1, "data", "td"), st1, r1b, r1h, home=h1)
assert rc != 0 and "readiness.json" in out, f"docs probe on Row 1 diff must fail custody: {out}"

for seg in (".pool", ".treehouse"):
    ph = os.path.join(cdir, f"conf-{seg[1:]}"); pwt = os.path.join(ph, seg, "slot1")
    os.makedirs(os.path.join(ph, "state"), exist_ok=True); os.makedirs(os.path.join(ph, "data", "a"), exist_ok=True)
    pb, phead = mkrepo(pwt, "docs/p.md", "p\n")
    open(os.path.join(ph, "state", "a.meta"), "w").write(f"kind=ship\nworktree={pwt}\n")
    open(os.path.join(ph, "state", "b.meta"), "w").write(f"kind=ship\nworktree={pwt}\n")
    rc, out = run_check(pwt, os.path.join(ph, "data", "a"), os.path.join(ph, "state"), pb, phead, home=ph, task_id="a")
    assert rc != 0 and "multiple state/*.meta entries claim worktree" in out, f"{seg} collision failed: {out}"

ch_a, st_a = setup_home("cross-a", {"a": "kind=ship\nworktree={repo}\n"})
ch_b, st_b = setup_home("cross-b", {"b": "kind=ship\nworktree={repo}\n"})
rc, out = run_check(sh_repo, os.path.join(ch_b, "data", "b"), None, sb, sh, home=ch_a)
assert rc != 0, f"cross-home collision must fail: {out}"

neg_cases = [
    ("scout", {"a": "kind=scout\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\n"}, "a", "multiple state/*.meta"),
    ("r1-std", {"a": "kind=ship\nworktree={repo}\nguard_design_scope=standard\n", "b": "kind=ship\nworktree={repo}\nguard_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r1-p12", {"a": "kind=ship\nworktree={repo}\nguard_design_scope=exempt-p12\n", "b": "kind=ship\nworktree={repo}\nguard_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r1-omit", {"a": "kind=ship\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\nguard_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("docs-strict", {"a": "kind=docs\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\nguard_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r2-std", {"a": "kind=ship\nworktree={repo}\neval_design_scope=standard\n", "b": "kind=ship\nworktree={repo}\neval_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r2-omit", {"a": "kind=ship\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\neval_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r3-omit", {"a": "kind=ship\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\nhook_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("r3-xrow", {"a": "kind=ship\nworktree={repo}\nguard_design_scope=strict\n", "b": "kind=ship\nworktree={repo}\nhook_design_scope=strict\n"}, "a", "multiple state/*.meta"),
    ("p12-ship", {"a": "kind=ship\nworktree={repo}\nguard_design_scope=exempt-p12\n", "b": "kind=ship\nworktree={repo}\n"}, "a", "multiple state/*.meta"),
    ("dup-key", {"a": "kind=ship\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\nguard_design_scope=strict\nguard_design_scope=standard\n"}, "a", "has duplicate or conflicting"),
]
for tag, files, ptid, msg in neg_cases:
    nh, nst = setup_home(tag, files)
    rc, out = run_check(sh_repo, os.path.join(nh, "data", ptid), nst, sb, sh, home=nh)
    assert rc != 0 and msg in out, f"C5 negative {tag} expected {msg!r}, got ({rc}): {out}"

# Empty probe_tid on >1 meta and symlinked meta.
eh, est = setup_home("empty-probe", {"a": "kind=ship\nworktree={repo}\n", "b": "kind=ship\nworktree={repo}\n"})
rec_plain = os.path.join(eh, "plain-rec"); os.makedirs(rec_plain, exist_ok=True)
rc, out = run_check(sh_repo, rec_plain, est, sb, sh, home=eh)
assert rc != 0 and "multiple state/*.meta" in out, f"empty probe_tid must fail: {out}"

sh_sym, sst_sym = setup_home("sym", {"a": "kind=ship\nworktree={repo}\n"})
sym_t = os.path.join(sh_sym, "target.meta"); open(sym_t, "w").write(f"kind=ship\nworktree={sh_repo}\n")
os.symlink(sym_t, os.path.join(sst_sym, "b.meta"))
rc, out = run_check(sh_repo, os.path.join(sh_sym, "data", "a"), sst_sym, sb, sh, home=sh_sym)
assert rc != 0 and "must not be a symlink" in out, f"symlink co-resident must fail: {out}"
sh_sym2, sst_sym2 = setup_home("sym-probe", {"b": "kind=ship\nworktree={repo}\n"})
os.makedirs(os.path.join(sh_sym2, "data", "a"), exist_ok=True)
os.symlink(os.path.join(cdir, "dangling-meta-target"), os.path.join(sst_sym2, "a.meta"))
rc, out = run_check(sh_repo, os.path.join(sh_sym2, "data", "a"), sst_sym2, sb, sh, home=sh_sym2)
assert rc != 0 and "must not be a symlink" in out, f"symlink probe_tid must fail: {out}"

# Unreadable chmod 000 checks (root-uid-safe).
if os.geteuid() != 0:
    uh, ust = setup_home("unr-pos", {"a": "kind=ship\nworktree={repo}\n", "r9": "kind=docs\nworktree={repo}\n"})
    os.chmod(os.path.join(ust, "r9.meta"), 0o000)
    try:
        rc, out = run_check(sh_repo, os.path.join(uh, "data", "a"), ust, sb, sh, home=uh)
        assert rc == 0, f"unrelaxed ship alongside unreadable r9.meta must pass (r9-reads parity): {out}"
    finally:
        os.chmod(os.path.join(ust, "r9.meta"), 0o600)

    for tag, pmeta in (("probe", "kind=ship\nworktree={repo}\n"), ("scout", "kind=scout\nworktree={repo}\n"),
                       ("std", "kind=ship\nworktree={repo}\nguard_design_scope=standard\n"),
                       ("p12", "kind=ship\nworktree={repo}\nguard_design_scope=exempt-p12\n"),
                       ("docs", "kind=docs\nworktree={repo}\n")):
        chm, cst = setup_home(f"unr-{tag}", {"a": pmeta, "locked": "kind=ship\nworktree={repo}\n"})
        target_m = os.path.join(cst, ("a.meta" if tag == "probe" else "locked.meta"))
        os.chmod(target_m, 0o000)
        try:
            rc, out = run_check(sh_repo, os.path.join(chm, "data", "a"), cst, sb, sh, home=chm)
            assert rc != 0 and "unavailable" in out and os.path.basename(target_m) in out, f"chmod000 {tag} failed ({rc}): {out}"
        finally:
            os.chmod(target_m, 0o600)
else:
    print("note - skipped chmod 000 checks under uid 0", file=sys.stderr)
PY

  pass "C1/C2/C5 zero-diff short-circuit, snapshot custody deferral, and shared-worktree matrix hold"
}

pr_merge_test_cases=(
test_auto_review_guard_readiness_gate
test_zero_diff_and_symbolic_head_shortcircuit
)
pr_merge_run "$@"
