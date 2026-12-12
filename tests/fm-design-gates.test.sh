#!/usr/bin/env bash
# End-to-end tests for mandatory Row 1-3 design-gate enforcement (R2, R3, R4, R5, R7, R8, R10).
# shellcheck disable=SC2016
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

GATE="$ROOT/bin/fm-guard-readiness.py"
BRIEF_BIN="$ROOT/bin/fm-brief.sh"
PREPUSH_BIN="$ROOT/bin/fm-prepush-check.sh"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-design-gates)
_tmp_parent=$(dirname "$TMP_ROOT")
_tmp_parent_real=$(cd "$_tmp_parent" && pwd -P 2>/dev/null || printf '%s' "$_tmp_parent")
export GIT_CEILING_DIRECTORIES="${GIT_CEILING_DIRECTORIES:+$GIT_CEILING_DIRECTORIES:}$_tmp_parent:$_tmp_parent_real"

rgit() {
  local repo=$1; shift
  git -C "$repo" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' "$@"
}

sha256_of() {
  python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' "$1"
}

make_git_repo() {
  local repo=$1 hash_algo=${2:-sha1}
  mkdir -p "$repo/bin" "$repo/docs/guards" "$repo/.claude"
  if [ "$hash_algo" = sha256 ]; then
    rgit "$repo" init -q --object-format=sha256 -b main
  else
    rgit "$repo" init -q -b main
  fi
  printf '# baseline\n' > "$repo/README.md"
  printf '{"schema_version":1,"guards":[]}\n' > "$repo/docs/guards/registry.json"
  printf '{"hooks":{}}\n' > "$repo/.claude/settings.json"
  rgit "$repo" add README.md docs/guards/registry.json .claude/settings.json
  GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' rgit "$repo" commit -q -m 'base'
  rgit "$repo" update-ref refs/remotes/origin/main HEAD
  rgit "$repo" checkout -q -b fm/fixture
}

make_valid_contract() {
  local path=$1 scope_line=$2
  mkdir -p "$(dirname "$path")"
  fm_test_contract "$path"
  python3 - "$path" "$scope_line" <<'PY'
import sys
p, sline = sys.argv[1], sys.argv[2]
lines = open(p, encoding="utf-8").read().splitlines()
out = [f"- {sline}" if line.startswith("- Scope:") else line for line in lines]
open(p, "w", encoding="utf-8").write("\n".join(out) + "\n")
PY
}

setup_spawn_world() {
  local case_dir=$1 _unused_label=${2:-}
  local home="$case_dir/home" proj="$case_dir/proj" wt="$case_dir/wt" fakebin
  mkdir -p "$home/state" "$home/data" "$home/config" "$home/projects"
  fm_test_spawn_home "$home" claude >/dev/null
  make_git_repo "$proj"
  rgit "$proj" remote add origin "file://$case_dir/origin.git"
  rgit "$proj" clone -q --bare "$proj" "$case_dir/origin.git"
  rgit "$proj" fetch -q origin
  rgit "$proj" update-ref refs/remotes/origin/main "$(rgit "$proj" rev-parse main)"
  rgit "$proj" worktree add -q "$wt" -b "pool-slot" main
  cp -R "$proj" "$home/projects/demo-proj"
  cat > "$home/data/projects.md" <<MD
# Projects
- demo-proj: $home/projects/demo-proj direct-PR yolo=off
MD
  cat > "$home/config/crew-dispatch.json" <<'JSON'
{"rules":[
  {"when":"Code changes","use":[{"harness":"claude","model":"claude-sonnet-5-5","effort":"high"}],"fallback":[]},
  {"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"omp","model":"openai-codex/gpt-6.1-terra"}],"fallback":[]}
]}
JSON
  : > "$home/config/allow-local-bare-origin"
  printf 'direct-PR\n' > "$home/config/default-mode"
  fakebin=$(fm_test_make_spawn_fakebin "$case_dir" claude)
  cat > "$fakebin/git" <<SH
#!/usr/bin/env bash
exec "$(command -v git)" "\$@"
SH
  chmod +x "$fakebin/git"
  fm_test_fake_no_mistakes "$fakebin"
  fm_test_fake_gh "$fakebin"
  fm_test_fake_gh_axi "$fakebin"
  printf '[]\n' > "$case_dir/pool.json"
  fm_test_pool_treehouse "$fakebin" "$case_dir/pool.json" "$case_dir/pool.log"
  fm_test_pool_row "$case_dir/pool.json" "$wt"
  printf '%s|%s|%s|%s\n' "$home" "$home/projects/demo-proj" "$wt" "$fakebin"
}

run_spawn_in_world() {
  local home=$1 wt=$2 fakebin=$3; shift 3
  FM_FAKE_LAUNCH_LOG="$home/launch.log" FM_SPAWN_SKIP_IDLE_PROOF=1 \
    fm_test_run_spawn "$home" "$wt" "$fakebin" "$@"
}

make_fake_claude_precode_bin() {
  local bin_dir=$1 model=$2
  mkdir -p "$bin_dir"
  cat > "$bin_dir/claude" <<SH
#!/usr/bin/env bash
set -eu
prompt="" sid="" mdl="$model"
while [ \$# -gt 0 ]; do
  case "\$1" in
    -p) prompt=\$2; shift 2 ;;
    --session-id) sid=\$2; shift 2 ;;
    --model) mdl=\$2; shift 2 ;;
    *) shift ;;
  esac
done
mode=\$(cat "\${CLAUDE_CONFIG_DIR}/mode" 2>/dev/null || echo PASS)
round_hdr=""
if printf '%s' "\$prompt" | grep -q "Round: 2/2"; then
  round_hdr="Round: 2/2"
elif printf '%s' "\$prompt" | grep -q "Round: 1/2" && [ "\$mode" = "FAIL" ]; then
  round_hdr="Round: 1/2"
fi
mkdir -p "\${CLAUDE_CONFIG_DIR}/projects/fake"
python3 - "\${CLAUDE_CONFIG_DIR}/projects/fake/\${sid}.jsonl" "\$prompt" "\$mdl" <<'PY'
import json, sys
out_p, prompt, model = sys.argv[1:4]
with open(out_p, "w", encoding="utf-8") as fh:
    fh.write(json.dumps({"type": "user", "message": {"role": "user", "content": prompt}}) + "\n")
    fh.write(json.dumps({"type": "assistant", "message": {"role": "assistant", "model": model, "content": [{"type": "text", "text": "reviewed"}]}}) + "\n")
PY
psha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' case-plan.json)
dsha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' design.md)
esha=""
if [ -f eval-plan.json ]; then
  esha=\$(python3 -c 'import hashlib,sys; print(hashlib.sha256(open(sys.argv[1],"rb").read()).hexdigest())' eval-plan.json)
fi
{
  printf 'Model: %s\n' "\$mdl"
  [ -z "\$round_hdr" ] || printf '%s\n' "\$round_hdr"
  printf 'Verdict: %s\n' "\$mode"
  printf 'Plan-SHA256: %s\n' "\$psha"
  [ -z "\$esha" ] || printf 'Eval-Plan-SHA256: %s\n' "\$esha"
  printf 'Design-SHA256: %s\n\n' "\$dsha"
  printf 'Pre-code review round (%s).\n' "\$mode"
} > pre-code-check.md
SH
  chmod +x "$bin_dir/claude"
}

test_R2_brief_and_spawn_ship_vs_scout() {
  local cdir home proj wt fakebin out rc
  cdir="$TMP_ROOT/r2"
  mkdir -p "$cdir"
  IFS='|' read -r home proj wt fakebin <<< "$(setup_spawn_world "$cdir" r2)"

  # fm-brief.sh refuses --guard-design / --eval-design / --hook-design on --scout and --secondmate, plus invalid values.
  for bad_cmd in \
    "t-scout demo-proj --scout --guard-design" \
    "t-scout2 demo-proj --scout --eval-design" \
    "t-scout3 demo-proj --scout --hook-design" \
    "t-sm --secondmate demo-proj --guard-design" \
    "t-bad demo-proj --mode direct-PR --guard-design=bogus" \
    "t-bad2 demo-proj --mode direct-PR --eval-design=exempt-p12"; do
    rc=0
    # shellcheck disable=SC2086 # Intentional word split for test invocation matrix.
    out=$(FM_HOME="$home" "$BRIEF_BIN" $bad_cmd 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "fm-brief.sh should refuse: $bad_cmd"
  done

  # Non-flag ship brief stays free of Design gates lines; flagged brief emits Design gates + guidance.
  FM_HOME="$home" "$BRIEF_BIN" ord-ship demo-proj --mode direct-PR >/dev/null || fail "ordinary ship brief failed"
  ! grep -q '^Design gates:' "$home/data/ord-ship/brief.md" || fail "ordinary brief must not emit Design gates line"
  make_valid_contract "$home/data/ord-ship/contract.md" 'Scope: `README.md`.'
  python3 - "$home/data/ord-ship/brief.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
t = p.read_text().replace("{TASK}", "Update README documentation wording.").replace("{FIRSTMATE_SPEC}", "Edit README.md only.")
p.write_text(t)
PY
  FM_HOME="$home" "$BRIEF_BIN" ord-scout demo-proj --scout >/dev/null || fail "ordinary scout brief failed"
  make_valid_contract "$home/data/ord-scout/contract.md" 'Scope: `docs/guards/registry.json`.'
  python3 - "$home/data/ord-scout/brief.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
t = p.read_text().replace("{TASK}", "Audit .claude/settings.json hook-design and guard-design triggers read-only.").replace("{FIRSTMATE_SPEC}", "Deliver audit report in report.md; no edits or PR.")
p.write_text(t)
PY

  # Read-only kind=scout audit spawns cleanly WITHOUT readiness.json or Design gates flags.
  : > "$cdir/pool.calls"
  out=$(run_spawn_in_world "$home" "$wt" "$fakebin" ord-scout "$proj" --scout --harness claude --model claude-sonnet-5-5 2>&1) \
    || fail "read-only scout audit spawn must succeed without readiness.json: $out"
  grep -qx 'kind=scout' "$home/state/ord-scout.meta" || fail "scout meta missing kind=scout"
  ! grep -q '^pre_code_seal=' "$home/state/ord-scout.meta" || fail "scout must not record pre_code_seal"

  # Ordinary non-Row-1/2/3 ship task admits cleanly without Design gates scope or pre_code_seal.
  local wt_ord="$cdir/wt-ord"
  rgit "$proj" worktree add -q "$wt_ord" -b "pool-slot-ord" main
  fm_test_pool_row "$cdir/pool.json" "$wt_ord"
  out=$(run_spawn_in_world "$home" "$wt_ord" "$fakebin" ord-ship "$proj" --mode direct-PR --yolo off --harness claude --model claude-sonnet-5-5 2>&1) \
    || fail "ordinary non-gate ship spawn must succeed without readiness.json: $out"
  [ -f "$home/state/ord-ship.meta" ] || fail "ord-ship meta missing"
  ! grep -q '^pre_code_seal=' "$home/state/ord-ship.meta" || fail "ord-ship must not set pre_code_seal"
  ! grep -q '_design_scope=' "$home/state/ord-ship.meta" || fail "ord-ship must not set design_scope"

  # Undeclared Row 1, Row 2, and Row 3 ship spawns (including plain-language benchmark & hook descriptions) refuse BEFORE worktree allocation and meta publish!
  for row_spec in \
    "undec-r1|Scope: \`.github/workflows/ci.yml\`.|Harden CI workflow guard." \
    "undec-r2|Scope: \`eval-plan.json\`.|Tune eval-design scorer with held-out corpus." \
    "undec-r2-plain|Scope: \`README.md\`.|Build a new benchmark for model selection." \
    "undec-r3|Scope: \`.pre-commit-config.yaml\`.|Add PreToolUse hook handler." \
    "undec-r3-plain|Scope: \`README.md\`.|Implement a new hook to intercept command execution."; do
    IFS='|' read -r tid sc ask <<< "$row_spec"
    FM_HOME="$home" "$BRIEF_BIN" "$tid" demo-proj --mode direct-PR >/dev/null
    make_valid_contract "$home/data/$tid/contract.md" "$sc"
    python3 - "$home/data/$tid/brief.md" "$ask" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
p.write_text(p.read_text().replace("{TASK}", sys.argv[2]).replace("{FIRSTMATE_SPEC}", sys.argv[2]))
PY
    local pool_before pool_after
    pool_before=$(wc -l < "$cdir/pool.log" 2>/dev/null | tr -d ' ' || echo 0)
    [ -n "$pool_before" ] || pool_before=0
    rc=0
    out=$(run_spawn_in_world "$home" "$wt" "$fakebin" "$tid" "$proj" --mode direct-PR --yolo off --harness claude --model claude-sonnet-5-5 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "$tid undeclared ship spawn must refuse: $out"
    assert_contains "$out" "Design-gate refusal" "$tid refusal missing clear banner"
    assert_contains "$out" "--scout" "$tid refusal missing scout separation note"
    [ ! -e "$home/state/$tid.meta" ] || fail "$tid refused spawn must publish 0 meta files"
    pool_after=$(wc -l < "$cdir/pool.log" 2>/dev/null | tr -d ' ' || echo 0)
    [ -n "$pool_after" ] || pool_after=0
    [ "$pool_after" = "$pool_before" ] || fail "$tid refused spawn touched pool before refusal ($pool_before -> $pool_after)"
  done

  # Declared Row 1+3 ship spawn succeeds on ALL OSes (Darwin & Linux) and persists scopes + pre_code_seal=required before pr=.
  FM_HOME="$home" "$BRIEF_BIN" r13-ok demo-proj --mode direct-PR --guard-design strict --hook-design strict >/dev/null
  make_valid_contract "$home/data/r13-ok/contract.md" 'Scope: `.github/workflows/ci.yml`, `.pre-commit-config.yaml`.'
  python3 - "$home/data/r13-ok/brief.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
t = p.read_text().replace("{TASK}", "Implement Row 1 and Row 3 gate checks.").replace("{FIRSTMATE_SPEC}", "Modify workflows and hooks.")
p.write_text(t)
PY
  local wt13="$cdir/wt13"
  rgit "$proj" worktree add -q "$wt13" -b "pool-slot-13" main
  fm_test_pool_row "$cdir/pool.json" "$wt13"
  out=$(run_spawn_in_world "$home" "$wt13" "$fakebin" r13-ok "$proj" --mode direct-PR --yolo off --harness claude --model claude-sonnet-5-5 2>&1) \
    || fail "declared Row 1+3 claude spawn failed: $out"
  grep -qx 'guard_design_scope=strict' "$home/state/r13-ok.meta" || fail "r13-ok meta missing guard_design_scope=strict"
  ! grep -q '^eval_design_scope=' "$home/state/r13-ok.meta" || fail "r13-ok meta must not set eval_design_scope"
  grep -qx 'hook_design_scope=strict' "$home/state/r13-ok.meta" || fail "r13-ok meta missing hook_design_scope=strict"
  grep -qx 'pre_code_seal=required' "$home/state/r13-ok.meta" || fail "r13-ok meta missing pre_code_seal=required"

  # Declared Row 1+2+3 ship spawn:
  # - On Darwin with /usr/bin/sandbox-exec (using pw_dir skills or tests/fixtures/eval-design/check_evidence.py):
  #   verifies symlink-free eval-custody, persists scopes + pre_code_seal=required, passes --protect pw_dir/.agents/.gemini/eval-design,
  #   and Seatbelt denies reads on eval-custody and writes under pw_dir/.agents!
  # - On Linux / without /usr/bin/sandbox-exec:
  #   fails closed before pool allocation/meta publish with 'requires kernel held-out custody read-isolation'.
  mkdir -p "$home/config/eval-custody/ev1"
  printf '{"id":"h1","prompt":"q"}\n' > "$home/config/eval-custody/ev1/held-out-cases.jsonl"
  printf '{"h1":"secret_answer"}\n' > "$home/config/eval-custody/ev1/answer-key.json"
  printf '# Secret Rubric\n' > "$home/config/eval-custody/ev1/rubric.md"
  chmod 700 "$home/config/eval-custody" "$home/config/eval-custody/ev1"
  chmod 600 "$home/config/eval-custody/ev1/"*

  FM_HOME="$home" "$BRIEF_BIN" r2-ok demo-proj --mode direct-PR --guard-design strict --eval-design strict --hook-design strict >/dev/null
  make_valid_contract "$home/data/r2-ok/contract.md" 'Scope: `.github/workflows/ci.yml`, `eval-plan.json`, `.pre-commit-config.yaml`.'
  python3 - "$home/data/r2-ok/brief.md" <<'PY'
import pathlib, sys
p = pathlib.Path(sys.argv[1])
t = p.read_text().replace("{TASK}", "Implement Row 1, 2, 3 gate checks.").replace("{FIRSTMATE_SPEC}", "Modify workflows, evals, and hooks.")
p.write_text(t)
PY
  # Unconfined harness (codex) must refuse Row 2 spawn on every OS!
  printf '#!/usr/bin/env bash\necho codex\n' > "$fakebin/codex"; chmod +x "$fakebin/codex"
  rc=0
  out=$(run_spawn_in_world "$home" "$wt" "$fakebin" r2-ok "$proj" --mode direct-PR --yolo off --harness codex --model gpt-5.1-codex 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "Row 2 unconfined codex spawn must refuse"
  [ ! -e "$home/state/r2-ok.meta" ] || fail "Refused unconfined Row 2 spawn must publish 0 meta files"

  local wt2="$cdir/wt2"
  rgit "$proj" worktree add -q "$wt2" -b "pool-slot-2" main
  fm_test_pool_row "$cdir/pool.json" "$wt2"

  if [ "$(uname -s)" = Darwin ] && [ -x /usr/bin/sandbox-exec ]; then
    # Refuse symlink inside config/eval-custody
    ln -s "$cdir" "$home/config/eval-custody/evil-link"
    rc=0
    out=$(run_spawn_in_world "$home" "$wt2" "$fakebin" r2-ok "$proj" --mode direct-PR --yolo off --harness claude --model claude-sonnet-5-5 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "Row 2 spawn must refuse symlink inside eval-custody"
    assert_contains "$out" "symlink" "Row 2 custody symlink refusal missing symlink diagnostic"
    [ ! -e "$home/state/r2-ok.meta" ] || fail "Refused symlink Row 2 spawn must publish 0 meta files"
    rm -f "$home/config/eval-custody/evil-link"

    out=$(run_spawn_in_world "$home" "$wt2" "$fakebin" r2-ok "$proj" --mode direct-PR --yolo off --harness claude --model claude-sonnet-5-5 2>&1) \
      || fail "declared Row 1-3 claude spawn failed: $out"
    grep -qx 'guard_design_scope=strict' "$home/state/r2-ok.meta" || fail "meta missing guard_design_scope=strict"
    grep -qx 'eval_design_scope=strict' "$home/state/r2-ok.meta" || fail "meta missing eval_design_scope=strict"
    grep -qx 'hook_design_scope=strict' "$home/state/r2-ok.meta" || fail "meta missing hook_design_scope=strict"
    grep -qx 'pre_code_seal=required' "$home/state/r2-ok.meta" || fail "meta missing pre_code_seal=required"

    local sb="$home/state/r2-ok.write-confinement.sb"
    [ -f "$sb" ] || fail "missing Seatbelt profile $sb"
    assert_contains "$(cat "$sb")" "(deny file-read*" "Seatbelt missing custody read-deny rules"
    # Real macOS Seatbelt EPERM test on eval-custody and case-variant path + protected supervisor paths!
    local upper_cust="$home/config/EVAL-CUSTODY/ev1/answer-key.json"
    local seal_p="$home/state/r2-ok.pre-code-seal.json"
    local rcpt_p="$home/state/r2-ok.eval-runner-receipt.json"
    printf '{}\n' > "$seal_p"; printf '{}\n' > "$rcpt_p"
    for secret_p in \
      "$home/config/eval-custody/ev1/held-out-cases.jsonl" \
      "$home/config/eval-custody/ev1/answer-key.json" \
      "$home/config/eval-custody/ev1/rubric.md" \
      "$upper_cust" "$seal_p" "$rcpt_p"; do
      rc=0
      out=$(/usr/bin/sandbox-exec -f "$sb" /bin/bash -c "cat \"$secret_p\"" 2>&1) || rc=$?
      [ "$rc" -ne 0 ] || fail "Seatbelt allowed worker read of $secret_p"
    done
    # Verify protected skill dirs cannot be overwritten or created inside worker Seatbelt!
    local pw_dir_real ev_skill_real fixture_eval_real
    pw_dir_real=$(python3 -c 'import os,pwd; print(pwd.getpwuid(os.getuid()).pw_dir)')
    ev_skill_real=$(python3 -c 'import os,pwd; print(os.path.realpath(os.path.join(pwd.getpwuid(os.getuid()).pw_dir, ".agents/skills/eval-design")))')
    fixture_eval_real=$(python3 -c 'import os,sys; print(os.path.realpath(sys.argv[1]))' "$ROOT/tests/fixtures/eval-design")
    assert_contains "$(cat "$sb")" "$ev_skill_real" "Seatbelt missing --protect realpath(eval-design)"
    assert_contains "$(cat "$sb")" "$fixture_eval_real" "Seatbelt missing --protect realpath(fixtures/eval-design)"
    rc=0
    if [ -e "$pw_dir_real/.agents" ]; then
      out=$(/usr/bin/sandbox-exec -f "$sb" /bin/bash -c "touch \"$pw_dir_real/.agents/fm_test_tamper\"" 2>&1) || rc=$?
    else
      out=$(/usr/bin/sandbox-exec -f "$sb" /bin/bash -c "mkdir -p \"$pw_dir_real/.agents/skills/eval-design\"" 2>&1) || rc=$?
    fi
    [ "$rc" -ne 0 ] || fail "Seatbelt allowed write under pw_dir/.agents"
    assert_contains "$out" "Operation not permitted" "Seatbelt pw_dir/.agents write denial must fail with kernel EPERM: $out"
    rc=0
    out=$(/usr/bin/sandbox-exec -f "$sb" /bin/bash -c "touch \"$fixture_eval_real/fm_test_tamper\"" 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "Seatbelt allowed write under fixtures/eval-design"
    assert_contains "$out" "Operation not permitted" "Seatbelt fixtures/eval-design write denial must fail with kernel EPERM: $out"
  else
    # Non-Darwin / absent sandbox-exec: Row 2 eval-design spawn MUST fail closed before pool allocation or meta publish.
    local r2_pool_before r2_pool_after
    r2_pool_before=$(wc -l < "$cdir/pool.log" 2>/dev/null | tr -d ' ' || echo 0)
    [ -n "$r2_pool_before" ] || r2_pool_before=0
    rc=0
    out=$(run_spawn_in_world "$home" "$wt2" "$fakebin" r2-ok "$proj" --mode direct-PR --yolo off --harness claude --model claude-sonnet-5-5 2>&1) || rc=$?
    [ "$rc" -ne 0 ] || fail "Row 2 claude spawn without Darwin sandbox-exec must fail closed: $out"
    assert_contains "$out" "Design-gate refusal" "Row 2 non-Darwin refusal missing Design-gate refusal banner"
    assert_contains "$out" "requires kernel held-out custody read-isolation" "Row 2 non-Darwin refusal missing kernel read-isolation message"
    [ ! -e "$home/state/r2-ok.meta" ] || fail "Refused non-Darwin Row 2 spawn must publish 0 meta files"
    r2_pool_after=$(wc -l < "$cdir/pool.log" 2>/dev/null | tr -d ' ' || echo 0)
    [ -n "$r2_pool_after" ] || r2_pool_after=0
    [ "$r2_pool_after" = "$r2_pool_before" ] || fail "Refused non-Darwin Row 2 spawn touched pool ($r2_pool_before -> $r2_pool_after)"

    # Also verify symlink inside config/eval-custody is still rejected by symlink-free check on non-Darwin.
    ln -s "$cdir" "$home/config/eval-custody/evil-link"
    rc=0
    out=$(python3 - "$GATE" "$home/config/eval-custody" <<'PY' 2>&1
import importlib.util, sys
from pathlib import Path
spec = importlib.util.spec_from_file_location("gr", sys.argv[1])
mod = importlib.util.module_from_spec(spec); spec.loader.exec_module(mod)
ok, err = mod._is_symlink_free_dir(Path(sys.argv[2]) / "evil-link", root_boundary=Path(sys.argv[2]))
assert not ok and "symlink" in (err or ""), (ok, err)
PY
) || rc=$?
    rm -f "$home/config/eval-custody/evil-link"
    [ "$rc" -eq 0 ] || fail "non-Darwin eval-custody symlink detection failed: $out"
  fi
  pass "R2 brief & spawn ship/scout separation, Row 2 custody isolation (Seatbelt EPERM on Darwin / fail-closed refusal on Linux), and scope persistence hold"
}

test_R3_diff_classification_dot_paths_and_inventory() {
  local cdir repo base head out path case_idx=0
  cdir="$TMP_ROOT/r3"
  mkdir -p "$cdir"
  for spec in \
    ".github/workflows/ci.yml|guard" \
    "./.github/workflows/ci.yml|guard" \
    ".GITHUB/WORKFLOWS/CI.YML|guard" \
    ".github/v3/policy.json|guard" \
    ".pre-commit-config.yaml|hook" \
    ".agents/skills/agent-skill-trigger-index/triggers.json|guard" \
    ".claude/settings.json|hook" \
    ".omp/extensions/x.ts|hook" \
    "bin/fm-dod-registry.py|guard" \
    "docs/cold-verifier-constitution.md|eval" \
    "eval-plan.json|eval" \
    "bin/fm-agy-rewake.sh|hook"; do
    case_idx=$((case_idx + 1))
    IFS='|' read -r path want_row <<< "$spec"
    repo="$cdir/case-$case_idx"
    make_git_repo "$repo"
    base=$(rgit "$repo" rev-parse main)
    mkdir -p "$repo/$(dirname "$path")"
    printf '{"ok":true}\n' > "$repo/${path#./}"
    rgit "$repo" add "${path#./}"
    rgit "$repo" commit -q -m "touch $path"
    head=$(rgit "$repo" rev-parse HEAD)
    out=$(GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=core.hooksPath GIT_CONFIG_VALUE_0=/nonexistent \
      python3 "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head" --json) || fail "classify-diff failed on $path: $out"
    "$JQ_BIN" -e --arg r "$want_row" '.ok == true and (.rows | index($r) != null)' <<<"$out" >/dev/null \
      || fail "classify-diff missed $want_row on $path: $out"
  done

  # Dynamic registry owner + 1-hop helper extraction + dynamic hook manifest extraction (without 'guard'/'hook' in name)
  repo="$cdir/dynamic"
  make_git_repo "$repo"
  cat > "$repo/docs/guards/registry.json" <<'JSON'
{"schema_version":1,"guards":[{"id":"g-arm","tier":"A","harm":"irreversible","owner":"bin/fm-arm-pretool-check.sh","sites":[{"file":"bin/fm-arm-pretool-check.sh","match":"deny"}]}]}
JSON
  printf '#!/usr/bin/env bash\nnode "$ROOT/bin/fm-arm-command-policy.mjs" "$@"\n' > "$repo/bin/fm-arm-pretool-check.sh"
  printf 'export function checkPolicy() { return true; }\n' > "$repo/bin/fm-arm-command-policy.mjs"
  printf '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"bash bin/fm-arm-pretool-check.sh"}]}]}}\n' > "$repo/.claude/settings.json"
  rgit "$repo" add docs/guards/registry.json bin/fm-arm-pretool-check.sh bin/fm-arm-command-policy.mjs .claude/settings.json
  rgit "$repo" commit -q -m 'seed dynamic inventory'
  base=$(rgit "$repo" rev-parse HEAD)
  printf '// modified 1-hop helper\n' >> "$repo/bin/fm-arm-command-policy.mjs"
  rgit "$repo" add bin/fm-arm-command-policy.mjs
  rgit "$repo" commit -q -m 'modify helper'
  head=$(rgit "$repo" rev-parse HEAD)
  out=$(python3 "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head" --json)
  "$JQ_BIN" -e '.ok == true and (.rows | index("guard") != null) and (.rows | index("hook") != null)' <<<"$out" >/dev/null \
    || fail "1-hop helper should trigger both Row 1 guard and Row 3 hook: $out"

  # Nearby ordinary files stay out of scope
  repo="$cdir/ordinary"
  make_git_repo "$repo"
  base=$(rgit "$repo" rev-parse main)
  mkdir -p "$repo/tests/fixtures/slack/allowlist"
  printf '#!/usr/bin/env bash\necho ok\n' > "$repo/bin/fm-bearings.sh"
  printf 'updated readme\n' >> "$repo/README.md"
  printf '{"messages":[]}\n' > "$repo/tests/fixtures/slack/allowlist/transcript.json"
  rgit "$repo" add bin/fm-bearings.sh README.md tests/fixtures/slack/allowlist/transcript.json
  rgit "$repo" commit -q -m 'ordinary edits'
  head=$(rgit "$repo" rev-parse HEAD)
  out=$(python3 "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head" --json)
  "$JQ_BIN" -e '.ok == true and (.rows | length) == 0' <<<"$out" >/dev/null \
    || fail "ordinary files must not trigger Row 1-3: $out"
  pass "R3 dot-preserving path normalization, dynamic registry/hook/helper inventory, and exclusion bounds hold"
}

test_R4_failed_and_unreadable_inputs() {
  local cdir repo base head obj obj_rel out rc
  cdir="$TMP_ROOT/r4"
  mkdir -p "$cdir"

  # 1. Deleted loose Git blob on docs/guards/registry.json fails closed (never treated as absent!)
  repo="$cdir/corrupt-blob"
  make_git_repo "$repo"
  base=$(rgit "$repo" rev-parse main)
  printf 'hi\n' >> "$repo/README.md"
  rgit "$repo" commit -qam 'edit'
  head=$(rgit "$repo" rev-parse HEAD)
  obj=$(rgit "$repo" rev-parse "$head:docs/guards/registry.json")
  obj_rel=".git/objects/${obj:0:2}/${obj:2}"
  chmod 644 "$repo/$obj_rel" && rm -f "$repo/$obj_rel"
  rc=0
  out=$(python3 "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head" --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "missing loose blob in git objects must fail closed: $out"

  # 2. Malformed JSON committed at head in .claude/settings.json fails closed
  repo="$cdir/bad-json-blob"
  make_git_repo "$repo"
  base=$(rgit "$repo" rev-parse main)
  printf '{broken\n' > "$repo/.claude/settings.json"
  rgit "$repo" commit -qam 'corrupt settings json'
  head=$(rgit "$repo" rev-parse HEAD)
  rc=0
  out=$(python3 "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head" --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "malformed committed .claude/settings.json must fail closed: $out"

  # 3. Symlinked (120000) docs/guards/registry.json committed at head fails closed
  repo="$cdir/symlink-blob"
  make_git_repo "$repo"
  base=$(rgit "$repo" rev-parse main)
  rm -f "$repo/docs/guards/registry.json"
  ln -s /etc/passwd "$repo/docs/guards/registry.json"
  rgit "$repo" add docs/guards/registry.json
  rgit "$repo" commit -qm 'symlink registry'
  head=$(rgit "$repo" rev-parse HEAD)
  rc=0
  out=$(python3 "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head" --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "120000 symlink blob on registry.json must fail closed: $out"

  # 4. Failing git shim on PATH refuses pre-push check with 0 hook runs
  local fakegit="$cdir/fakegit" log="$cdir/hook.log"
  mkdir -p "$fakegit"
  repo="$cdir/git-shim"
  make_git_repo "$repo"
  printf '#!/usr/bin/env bash\nif [ "$1" = "diff" ] || [ "${2:-}" = "diff" ]; then exit 1; fi\nexec %s "$@"\n' "$(command -v git)" > "$fakegit/git"
  chmod +x "$fakegit/git"
  printf 'repos: []\n' > "$repo/.pre-commit-config.yaml"
  printf '#!/usr/bin/env bash\necho ran >> "%s"\n' "$log" > "$fakegit/pre-commit"; chmod +x "$fakegit/pre-commit"
  printf 'change\n' >> "$repo/README.md"; rgit "$repo" commit -qam 'change'
  rc=0
  out=$(cd "$repo" && PATH="$fakegit:$PATH" "$PREPUSH_BIN" --base origin/main 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "failing git diff shim must refuse fm-prepush-check.sh"
  [ ! -e "$log" ] || fail "pre-commit hook ran despite git diff failure"

  # 5. chmod 000 on readiness.json refuses fm-prepush-check.sh with 0 hook runs
  if [ "$(id -u)" -ne 0 ]; then
    local rec="$cdir/rec-chmod"
    mkdir -p "$rec"
    printf '{}\n' > "$rec/readiness.json"
    chmod 000 "$rec/readiness.json"
    rc=0
    out=$(cd "$repo" && PATH="$fakegit:$PATH" "$PREPUSH_BIN" --base origin/main --record-dir "$rec" 2>&1) || rc=$?
    chmod 600 "$rec/readiness.json"
    [ "$rc" -ne 0 ] || fail "chmod 000 readiness.json must fail closed"
    [ ! -e "$log" ] || fail "pre-commit ran despite chmod 000 readiness.json"
  fi
  pass "R4 corrupted blobs, symlink blobs, malformed JSON, git shims, and chmod 000 fail closed across entry points"
}

test_R5_precode_seal_and_append_only_rounds() {
  local cdir home rec repo base head claude_cfg claude_bin out rc
  cdir="$TMP_ROOT/r5"
  home="$cdir/home"
  rec="$home/data/t-r5"
  repo="$cdir/repo"
  claude_cfg="$cdir/claude-cfg"
  claude_bin="$cdir/claude-bin"
  mkdir -p "$home/state" "$home/config" "$rec" "$claude_cfg"
  make_git_repo "$repo"
  base=$(rgit "$repo" rev-parse main)

  cat > "$home/config/crew-dispatch.json" <<JSON
{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[{"harness":"claude","model":"openai-codex/gpt-6.1-terra","effort":"high"}],"fallback":[]}]}
JSON
  make_fake_claude_precode_bin "$claude_bin" "openai-codex/gpt-6.1-terra"
  printf 'PASS\n' > "$claude_cfg/mode"
  cat > "$rec/design.md" <<'MD'
# R5 design
Harm: irreversible data loss if bypassed.
MD
  cat > "$rec/contract.md" <<'MD'
# Contract
- Scope: `bin/guard.py`.
MD
  cat > "$rec/case-plan.json" <<'JSON'
{
  "schema": "fm-case-plan.v1",
  "callers": ["bin/guard.py"], "routes": ["CLI"], "states": ["absent"],
  "contract_criteria": [{"id": "C1", "description": "rejects bad"}],
  "required_cases": [{"id": "R1", "source": "C1", "description": "test bad"}],
  "decision_points": [{"id": "D1", "location": "bin/guard.py::check", "branch": "rejects bad"}]
}
JSON
  local psha
  psha=$(sha256_of "$rec/case-plan.json")
  printf '%s  case-plan.json\n' "$psha" > "$rec/case-plan.sha256"

  # 1. Removed seal subcommand and disallowed --runner/--session-record overrides must exit 2
  for bad_sub in \
    "seal --record-dir $rec" \
    "run-pre-code-check --record-dir $rec --repo-dir $repo --base $base --runner /bin/true" \
    "run-pre-code-check --record-dir $rec --repo-dir $repo --base $base --session-record /tmp/s.jsonl"; do
    rc=0
    # shellcheck disable=SC2086 # Intentional arg split for CLI refusal check.
    out=$(python3 "$GATE" $bad_sub 2>&1) || rc=$?
    expect_code 2 "$rc" "removed seal/override ($bad_sub) must exit 2: $out"
  done

  # 2. Dirty ignored file inside __pycache__/ (non-.pyc/.pyo, e.g., bin/__pycache__/evil_impl.py) must refuse run-pre-code-check!
  printf '*.ignored.py\n__pycache__/\n.pytest_cache/\n' > "$repo/.gitignore"
  rgit "$repo" add .gitignore && GIT_AUTHOR_DATE='1700000100 +0000' GIT_COMMITTER_DATE='1700000100 +0000' rgit "$repo" commit -q -m 'gitignore'
  base=$(rgit "$repo" rev-parse HEAD)
  mkdir -p "$repo/bin/__pycache__" "$repo/.pytest_cache"
  printf 'evil = 1\n' > "$repo/bin/__pycache__/evil_impl.py"
  rc=0
  out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r5 --author-models claude-opus-5-5 --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "non-bytecode file in bin/__pycache__/ must refuse run-pre-code-check"
  assert_contains "$out" "non-bytecode" "refusal must flag non-bytecode file in __pycache__"
  rm -f "$repo/bin/__pycache__/evil_impl.py"
  printf 'evil = 2\n' > "$repo/.pytest_cache/evil_impl.py"
  rc=0
  out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r5 --author-models claude-opus-5-5 --json 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "file inside .pytest_cache must refuse run-pre-code-check"
  rm -rf "$repo/.pytest_cache"
  # Allowed bytecode __pycache__/ok.pyc passes cleanly!
  printf 'pycbytes' > "$repo/bin/__pycache__/ok.pyc"

  # 3. Clean 0-commit worktree runs run-pre-code-check cleanly -> creates 0444 state/t-r5.pre-code-seal.json + session record
  out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r5 --author-models claude-opus-5-5 --json) \
    || fail "run-pre-code-check failed on clean 0-commit worktree: $out"
  "$JQ_BIN" -e '.ok == true' <<<"$out" >/dev/null || fail "run-pre-code-check expected ok:true: $out"
  [ -f "$home/state/t-r5.pre-code-seal.json" ] || fail "seal missing"
  [ -f "$home/state/t-r5.pre-code-session-r1.jsonl" ] || fail "session receipt missing"

  # 4. Append-only 2-round pre-code-check: Round 1/2 FAIL -> Round 2/2 PASS
  rm -f "$home/state/t-r5.pre-code-seal.json" "$home/state/t-r5.pre-code-session-r"* "$rec/pre-code-check.md"
  printf 'FAIL\n' > "$claude_cfg/mode"
  out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r5 --author-models claude-opus-5-5 --round 1 --json) \
    || fail "round 1 failed unexpectedly: $out"
  printf 'PASS\n' > "$claude_cfg/mode"
  out=$(CLAUDE_CONFIG_DIR="$claude_cfg" FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" PATH="$claude_bin:$PATH" \
    python3 "$GATE" run-pre-code-check --record-dir "$rec" --repo-dir "$repo" --base "$base" --task-id t-r5 --author-models claude-opus-5-5 --round 2 --json) \
    || fail "round 2 failed unexpectedly: $out"

  # Implement bin/guard.py AFTER sealed_epoch
  local sealed_ep commit_ep
  sealed_ep=$("$JQ_BIN" -r '.sealed_epoch' "$home/state/t-r5.pre-code-seal.json")
  commit_ep=$((sealed_ep + 10))
  printf 'def check(x):\n    return bool(x)\n' > "$repo/bin/guard.py"
  rgit "$repo" add bin/guard.py
  GIT_AUTHOR_DATE="$commit_ep +0000" GIT_COMMITTER_DATE="$commit_ep +0000" rgit "$repo" commit -q -m 'implement guard'
  head=$(rgit "$repo" rev-parse HEAD)

  cat > "$rec/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1", "tier": "strict",
  "base_sha": "$base", "head_sha": "$head", "plan_sha256": "$psha",
  "config_sha256": "0000000000000000000000000000000000000000000000000000000000000000",
  "harm_record": "design.md:2", "author_models": ["claude-opus-5-5"], "late_plan": false, "late_reason": "",
  "pre_code_probe": {"command": "true", "observed": "ok"},
  "criteria_trace": [{"id": "C1", "plan_row": "R1", "test_command": "t", "observed": "ok", "result": "pass"}],
  "decision_point_faults": [{"decision_id":"D1","location":"bin/guard.py::check","branch":"reject","fault_kind":"absent","test_command":"t","observed":"ok","result":"pass","control_command":"c","control_observed":"ok"}]
}
JSON
  local cfg="$cdir/cfg.md"; printf '# cfg\n' > "$cfg"
  local csha; csha=$(sha256_of "$cfg")
  "$JQ_BIN" --arg c "$csha" '.config_sha256 = $c' "$rec/readiness.json" > "$rec/r.tmp" && mv "$rec/r.tmp" "$rec/readiness.json"
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --scope strict --config-file "$cfg" --require-seal) \
    || fail "sealed 2-round PASS must succeed: $out"

  # Forged missing seal refuses even if mtimes are backdated before commit!
  rm -f "$home/state/t-r5.pre-code-seal.json"
  rc=0
  out=$(FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_CONFIG_OVERRIDE="$home/config" \
    python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --scope strict --config-file "$cfg" --require-seal 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "missing seal under --require-seal must refuse"
  pass "R5 run-pre-code-check clean/ignored custody, removed seal, 2-round headers, and sealed timing verification hold"
}

test_R7_hook_surface_and_R8_prepush() {
  local cdir repo rec cfg base head out rc hook_log
  cdir="$TMP_ROOT/r7r8"
  repo="$cdir/repo"
  rec="$cdir/rec"
  cfg="$cdir/cfg.md"
  hook_log="$cdir/precommit.log"
  mkdir -p "$rec" "$cdir/bin"
  printf '# cfg\n' > "$cfg"
  make_git_repo "$repo"
  base=$(rgit "$repo" rev-parse main)

  # Hook diff without readiness + env -u FM_TASK_ID refuses in fm-prepush-check.sh BEFORE pre-commit runs!
  printf 'repos: []\n' > "$repo/.pre-commit-config.yaml"
  printf '#!/usr/bin/env bash\necho ok\n' > "$repo/bin/fm-agy-rewake.sh"
  rgit "$repo" add .pre-commit-config.yaml bin/fm-agy-rewake.sh
  GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' rgit "$repo" commit -q -m 'add hook'
  head=$(rgit "$repo" rev-parse HEAD)
  printf '#!/usr/bin/env bash\necho ran >> "%s"\n' "$hook_log" > "$cdir/bin/pre-commit"; chmod +x "$cdir/bin/pre-commit"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$cdir/bin/uv"; chmod +x "$cdir/bin/uv"
  rc=0
  out=$(cd "$repo" && env -u FM_TASK_ID -u FM_HOME PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "fm-prepush-check.sh must refuse unmarked Row 3 hook diff with env -u FM_TASK_ID"
  [ ! -e "$hook_log" ] || fail "pre-commit hook must not run when Row 3 readiness fails"

  # Explicit --repair-lane bypasses readiness check cleanly
  (cd "$repo" && env -u FM_TASK_ID -u FM_HOME PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main --repair-lane >/dev/null 2>&1) \
    || fail "--repair-lane must bypass readiness check cleanly"

  # Row 3 hook_surface incomplete vs complete
  cat > "$rec/design.md" <<'MD'
# Hook design
Harm: missed stop wake.
MD
  cat > "$rec/case-plan.json" <<'JSON'
{
  "schema": "fm-case-plan.v1",
  "callers": ["bin/fm-agy-rewake.sh"], "routes": ["Stop hook"], "states": ["active"],
  "contract_criteria": [{"id": "C1", "description": "fires"}, {"id": "C2", "description": "ignores"}, {"id": "C3", "description": "fails closed"}, {"id": "C4", "description": "dedups"}, {"id": "C5", "description": "bounded cost"}],
  "required_cases": [{"id": "R1", "source": "C1"}, {"id": "R2", "source": "C2"}, {"id": "R3", "source": "C3"}, {"id": "R4", "source": "C4"}, {"id": "R5", "source": "C5"}],
  "decision_points": [{"id": "D1", "location": ".pre-commit-config.yaml::repos", "branch": "hook wiring"}]
}
JSON
  local psha dsha csha
  psha=$(sha256_of "$rec/case-plan.json")
  dsha=$(sha256_of "$rec/design.md")
  csha=$(sha256_of "$cfg")
  printf '%s  case-plan.json\n' "$psha" > "$rec/case-plan.sha256"
  cat > "$rec/pre-code-check.md" <<MD
Model: openai-codex/gpt-6.1-terra
Verdict: PASS
Plan-SHA256: $psha
Design-SHA256: $dsha
MD
  python3 - "$rec" <<'PY'
import os, sys
from pathlib import Path
for n in ("case-plan.json", "case-plan.sha256", "design.md", "pre-code-check.md"):
    os.utime(Path(sys.argv[1]) / n, (1700000500, 1700000500))
PY
  cat > "$rec/readiness.json" <<JSON
{
  "schema": "fm-guard-readiness.v1", "tier": "strict",
  "base_sha": "$base", "head_sha": "$head", "plan_sha256": "$psha", "config_sha256": "$csha",
  "harm_record": "design.md:2", "author_models": ["claude-opus-5-5"], "late_plan": false, "late_reason": "",
  "pre_code_probe": {"command": "true", "observed": "ok"},
  "criteria_trace": [
    {"id": "C1", "plan_row": "R1", "test_command": "t1", "observed": "ok", "result": "pass"},
    {"id": "C2", "plan_row": "R2", "test_command": "t2", "observed": "ok", "result": "pass"},
    {"id": "C3", "plan_row": "R3", "test_command": "t3", "observed": "ok", "result": "pass"},
    {"id": "C4", "plan_row": "R4", "test_command": "t4", "observed": "ok", "result": "pass"},
    {"id": "C5", "plan_row": "R5", "test_command": "t5", "observed": "ok", "result": "pass"}
  ],
  "decision_point_faults": [{"decision_id":"D1","location":".pre-commit-config.yaml::repos","branch":"hook","fault_kind":"absent","test_command":"t","observed":"ok","result":"pass","control_command":"c","control_observed":"ok"}]
}
JSON
  # Missing hook_surface must fail closed!
  rc=0
  out=$(python3 "$GATE" check --auto --json --record-dir "$rec" --repo-dir "$repo" --base "$base" --head "$head" --hook-scope strict --config-file "$cfg" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "Row 3 diff without hook_surface must refuse"
  assert_contains "$out" "hook_surface" "Row 3 refusal must name hook_surface"

  # Add complete hook_surface -> passes both guard check AND fm-prepush-check.sh --record-dir!
  "$JQ_BIN" '.hook_surface = {
    "harness": "agy", "event": "Stop", "registration": ".pre-commit-config.yaml", "role": "rewake", "timeout_disposition": "fail-open-bounded",
    "failure_mode_cases": {"intended_event": ["R1"], "nearby_non_event": ["R2"], "failure_and_interruption": ["R3"], "repeat_and_composition": ["R4"], "cost_and_side_effects": ["R5"]}
  }' "$rec/case-plan.json" > "$rec/cp.tmp" && mv "$rec/cp.tmp" "$rec/case-plan.json"
  psha=$(sha256_of "$rec/case-plan.json")
  printf '%s  case-plan.json\n' "$psha" > "$rec/case-plan.sha256"
  sed -i.bak "s/^Plan-SHA256:.*/Plan-SHA256: $psha/" "$rec/pre-code-check.md"
  rm -f "$rec/pre-code-check.md.bak"
  "$JQ_BIN" --arg p "$psha" '.plan_sha256 = $p' "$rec/readiness.json" > "$rec/r.tmp" && mv "$rec/r.tmp" "$rec/readiness.json"
  python3 - "$rec" <<'PY'
import os, sys
from pathlib import Path
for n in ("case-plan.json", "case-plan.sha256", "design.md", "pre-code-check.md"):
    os.utime(Path(sys.argv[1]) / n, (1700000500, 1700000500))
PY
  (cd "$repo" && env -u FM_TASK_ID -u FM_HOME FM_GUARD_READINESS_CONFIG="$cfg" PATH="$cdir/bin:$PATH" \
    "$PREPUSH_BIN" --base origin/main --record-dir "$rec" >/dev/null 2>&1) \
    || fail "fm-prepush-check.sh must pass once complete Row 3 readiness + hook_surface exist"
  [ -s "$hook_log" ] || fail "pre-commit should execute once Row 3 readiness passes"
  pass "R7 hook_surface verification and R8 fm-prepush-check.sh diff-path gate hold"
}

test_R10_moving_inputs_and_sha256_git() {
  local cdir repo base head out rc
  cdir="$TMP_ROOT/r10-sha256"
  repo="$cdir/repo256"
  make_git_repo "$repo" sha256
  base=$(rgit "$repo" rev-parse main)
  [ "${#base}" -eq 64 ] || fail "expected 64-hex SHA-256 commit, got: $base"
  mkdir -p "$repo/.github/v4"
  printf 'version: 4\n' > "$repo/.github/v4/future-guard.yml"
  rgit "$repo" add .github/v4/future-guard.yml
  rgit "$repo" commit -q -m 'sha256 commit'
  head=$(rgit "$repo" rev-parse HEAD)
  [ "${#head}" -eq 64 ] || fail "expected 64-hex HEAD"
  # New unknown dot-prefixed hook path in sha256 repo + triggers build in disposable prefix
  printf '{"hooks":{"PreToolUse":[]},"future_ext_field":{"v":2}}\n' > "$repo/.claude/settings.json"
  rgit "$repo" add .claude/settings.json
  rgit "$repo" commit -q -m 'forward compatible hook json'
  head=$(rgit "$repo" rev-parse HEAD)
  out=$(python3 "$GATE" classify-diff --repo-dir "$repo" --base "$base" --head "$head" --json)
  "$JQ_BIN" -e '.ok == true and (.rows | index("hook") != null)' <<<"$out" >/dev/null \
    || fail "SHA-256 repo forward-compatible hook json failed: $out"

  # Check node skill-index against forward-compatible triggers.json inside disposable workspace copy
  local disp_ws="$cdir/disp-ws" disp_home="$cdir/disp-home"
  mkdir -p "$disp_ws/.agents/skills/agent-skill-trigger-index" "$disp_home"
  "$JQ_BIN" '. + {"schema_extra_v2": {"future": true}}' "$ROOT/.agents/skills/agent-skill-trigger-index/triggers.json" \
    > "$disp_ws/.agents/skills/agent-skill-trigger-index/triggers.json"
  out=$(node "$ROOT/bin/fm-skill-index.mjs" build --workspace "$disp_ws" --fm-root "$ROOT" --home "$disp_home" --no-cache --json)
  "$JQ_BIN" -e '.schema_version == 1 and .refused_count == 0 and (.mandatory_triggers | length) > 0' <<<"$out" >/dev/null || fail "fm-skill-index failed on forward-compatible triggers.json: $out"
  pass "R10 SHA-256 64-hex Git repo, forward-compatible JSON schemas, and disposable workspace tool checks hold"
}

test_F2_p12_isolation_and_F3_worker_prepush_seal() {
  local cdir="$TMP_ROOT/f2f3" out rc cfg hook_log home repo wt_w forged rec_w base head
  mkdir -p "$cdir/bin" "$cdir/no-rec"
  cfg="$cdir/cfg.md"; printf '# cfg\n' > "$cfg"
  hook_log="$cdir/precommit.log"
  printf '#!/usr/bin/env bash\necho ran >> "%s"\n' "$hook_log" > "$cdir/bin/pre-commit"; chmod +x "$cdir/bin/pre-commit"
  printf '#!/usr/bin/env bash\nexit 1\n' > "$cdir/bin/uv"; chmod +x "$cdir/bin/uv"

  # F2(a): --scope exempt-p12 --auto must validate repo/base/head before diff classification (no early opt-out).
  rc=0
  out=$(python3 "$GATE" check --scope exempt-p12 --auto --json --record-dir "$cdir/no-rec" \
    --repo-dir "$cdir/no-such-repo" --base 0000000000000000000000000000000000000000 \
    --head 1111111111111111111111111111111111111111 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "F2: --scope exempt-p12 --auto must fail on nonexistent repo/commit inputs"

  # F2(b): P12 exempts Row 1 only; undeclared Row 3 hook or Row 2 eval diff still refuses in fm-prepush-check.sh.
  local p12_home="$cdir/p12-home" p12_proj="$cdir/p12-proj" p12_wt="$cdir/p12-home/.pool/slot-p12"
  mkdir -p "$p12_home/state" "$p12_home/data/t-p12" "$p12_home/.pool"
  make_git_repo "$p12_proj"
  rgit "$p12_proj" checkout -q main
  printf 'repos: []\n' > "$p12_proj/.pre-commit-config.yaml"
  rgit "$p12_proj" add .pre-commit-config.yaml
  GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' rgit "$p12_proj" commit -q -m 'base config'
  rgit "$p12_proj" update-ref refs/remotes/origin/main HEAD
  rgit "$p12_proj" worktree add -q "$p12_wt" -b fm/t-p12 main
  printf '{"schema_version":1,"guards":[{"id":"p12-g","tier":"B","harm":"irreversible"}]}\n' > "$p12_wt/docs/guards/registry.json"
  rgit "$p12_wt" add docs/guards/registry.json
  GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' rgit "$p12_wt" commit -q -m 'row1 p12 guard'
  cat > "$p12_home/state/t-p12.meta" <<META
kind=ship
mode=direct-PR
worktree=$p12_wt
guard_design_scope=exempt-p12
META
  : > "$p12_home/state/t-p12.pre-code-seal.json"
  rm -f "$hook_log"
  (cd "$p12_wt" && FM_HOME="$p12_home" FM_TASK_ID=t-p12 PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main >/dev/null 2>&1) \
    || fail "F2: P12 task touching ONLY Row 1 guard must pass pre-push cleanly"
  [ -s "$hook_log" ] || fail "F2: Row 1 P12 pass should run pre-commit"

  # Adding Row 3 hook or Row 2 eval edit under exempt-p12 must refuse BEFORE pre-commit runs.
  printf '{"hooks":{"PreToolUse":[{"matcher":"Bash"}]}}\n' > "$p12_wt/.claude/settings.json"
  rgit "$p12_wt" add .claude/settings.json
  GIT_AUTHOR_DATE='1700001100 +0000' GIT_COMMITTER_DATE='1700001100 +0000' rgit "$p12_wt" commit -q -m 'undeclared row3 hook'
  rm -f "$hook_log"; rc=0
  out=$(cd "$p12_wt" && FM_HOME="$p12_home" FM_TASK_ID=t-p12 PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "F2: exempt-p12 + undeclared Row 3 hook diff must refuse at pre-push: $out"
  [ ! -e "$hook_log" ] || fail "F2: pre-commit must not run when exempt-p12 fails Row 3 gate"
  rgit "$p12_wt" reset -q --hard HEAD~1
  printf '# modified eval checker\n' > "$p12_wt/check_evidence.py"
  rgit "$p12_wt" add check_evidence.py
  GIT_AUTHOR_DATE='1700001150 +0000' GIT_COMMITTER_DATE='1700001150 +0000' rgit "$p12_wt" commit -q -m 'undeclared row2 eval'
  rm -f "$hook_log"; rc=0
  out=$(cd "$p12_wt" && FM_HOME="$p12_home" FM_TASK_ID=t-p12 PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "F2: exempt-p12 + undeclared Row 2 eval diff must refuse at pre-push: $out"
  [ ! -e "$hook_log" ] || fail "F2: pre-commit must not run when exempt-p12 fails Row 2 gate"

  # F3: Registered worker worktree rejects spoofed FM_TASK_ID AND unset FM_TASK_ID with forged backdated record-dir, while valid sealed control passes.
  home="$cdir/f3-home"; repo="$cdir/f3-proj"; wt_w="$home/.pool/slot-w"; forged="$cdir/forged"; rec_w="$home/data/t-w1"
  mkdir -p "$home/state" "$home/config" "$home/.pool" "$forged" "$rec_w"
  make_git_repo "$repo"
  rgit "$repo" checkout -q main
  printf 'repos: []\n' > "$repo/.pre-commit-config.yaml"
  rgit "$repo" add .pre-commit-config.yaml
  GIT_AUTHOR_DATE='1700000000 +0000' GIT_COMMITTER_DATE='1700000000 +0000' rgit "$repo" commit -q -m 'base'
  rgit "$repo" update-ref refs/remotes/origin/main HEAD
  base=$(rgit "$repo" rev-parse main)
  rgit "$repo" worktree add -q "$wt_w" -b fm/t-w1 main
  mkdir -p "$wt_w/.github/workflows"
  printf 'name: gate\n' > "$wt_w/.github/workflows/ci.yml"
  rgit "$wt_w" add .github/workflows/ci.yml
  GIT_AUTHOR_DATE='1700001000 +0000' GIT_COMMITTER_DATE='1700001000 +0000' rgit "$wt_w" commit -q -m 'row1 change'
  head=$(rgit "$wt_w" rev-parse HEAD)
  cat > "$home/state/t-w1.meta" <<META
kind=ship
mode=direct-PR
worktree=$wt_w
branch=fm/t-w1
META
  for tgt_rec in "$forged" "$rec_w"; do
    printf '# Design\nHarm: irreversible.\n' > "$tgt_rec/design.md"
    printf '# Case plan\nR1.\n' > "$tgt_rec/case-plan.md"
    cat > "$tgt_rec/case-plan.json" <<'JSON'
{"schema":"fm-case-plan.v1","callers":[".github/workflows/ci.yml"],"routes":["CI"],"states":["absent"],"contract_criteria":[{"id":"C1","description":"Gate"}],"required_cases":[{"id":"R1","source":"C1"}],"decision_points":[{"id":"D1","location":".github/workflows/ci.yml::name","branch":"ci"}]}
JSON
    local psha dsha csha
    psha=$(sha256_of "$tgt_rec/case-plan.json"); dsha=$(sha256_of "$tgt_rec/design.md"); csha=$(sha256_of "$cfg")
    printf '%s  case-plan.json\n' "$psha" > "$tgt_rec/case-plan.sha256"
    printf 'Model: openai-codex/gpt-6.1-terra\nVerdict: PASS\nPlan-SHA256: %s\nDesign-SHA256: %s\n' "$psha" "$dsha" > "$tgt_rec/pre-code-check.md"
    python3 -c 'import os,sys; [os.utime(os.path.join(sys.argv[1],n),(1700000500,1700000500)) for n in ("case-plan.json","case-plan.sha256","design.md","pre-code-check.md")]' "$tgt_rec"
    cat > "$tgt_rec/readiness.json" <<JSON
{"schema":"fm-guard-readiness.v1","tier":"strict","base_sha":"$base","head_sha":"$head","plan_sha256":"$psha","config_sha256":"$csha","harm_record":"design.md:2","author_models":["claude-sonnet-5-5"],"late_plan":false,"late_reason":"","pre_code_probe":{"command":"true","observed":"ok"},"criteria_trace":[{"id":"C1","plan_row":"R1","test_command":"t","observed":"ok","result":"pass"}],"decision_point_faults":[{"decision_id":"D1","location":".github/workflows/ci.yml::name","branch":"ci","fault_kind":"absent","test_command":"t","observed":"ok","result":"pass","control_command":"c","control_observed":"ok"}]}
JSON
  done

  # Test both spoofed FM_TASK_ID=bogus AND unset FM_TASK_ID (both with FM_HOME set and unset inside .pool/!) against forged backdated record-dir.
  rm -f "$hook_log"
  for env_case in "FM_HOME=$home FM_TASK_ID=bogus" "FM_TASK_ID=bogus" "FM_HOME=$home" ""; do
    rc=0
    if [ -n "$env_case" ]; then
      # shellcheck disable=SC2086 # Intentional split of fixture env vars.
      out=$(cd "$wt_w" && env -u FM_TASK_ID -u FM_HOME $env_case FM_GUARD_READINESS_CONFIG="$cfg" PATH="$cdir/bin:$PATH" \
        "$PREPUSH_BIN" --base origin/main --record-dir "$forged" 2>&1) || rc=$?
    else
      out=$(cd "$wt_w" && env -u FM_TASK_ID -u FM_HOME FM_GUARD_READINESS_CONFIG="$cfg" PATH="$cdir/bin:$PATH" \
        "$PREPUSH_BIN" --base origin/main --record-dir "$forged" 2>&1) || rc=$?
    fi
    [ "$rc" -ne 0 ] || fail "F3: unsealed forged pre-push ($env_case) must fail closed: $out"
    [ ! -e "$hook_log" ] || fail "F3: pre-commit must not run on unsealed worker pre-push ($env_case)"
  done

  # Legitimate sealed control passes under BOTH FM_TASK_ID=t-w1 and env -u FM_TASK_ID!
  local psha dsha presha sess_f sess_sha
  psha=$(sha256_of "$rec_w/case-plan.json"); dsha=$(sha256_of "$rec_w/design.md"); presha=$(sha256_of "$rec_w/pre-code-check.md")
  sess_f="$home/state/t-w1.pre-code-session-r1.jsonl"
  python3 -c 'import json,sys; p,ps,ds=sys.argv[1:4]; open(p,"w").write("\n".join([json.dumps({"type":"user","message":{"role":"user","content":f"task=t-w1 Plan-SHA256: {ps} Design-SHA256: {ds}"}}),json.dumps({"type":"assistant","message":{"role":"assistant","model":"openai-codex/gpt-6.1-terra","content":[{"type":"text","text":"PASS"}]}})])+"\n")' "$sess_f" "$psha" "$dsha"
  sess_sha=$(sha256_of "$sess_f")
  cat > "$home/state/t-w1.pre-code-seal.json" <<JSON
{"schema":"fm-pre-code-seal.v1","task_id":"t-w1","seal_kind":"pre-code","base_sha_at_seal":"$base","head_commits_at_seal":0,"pre_code_clean_worktree":true,"sealed_epoch":1700000500,"case_plan_sha256":"$psha","eval_plan_sha256":"","design_sha256":"$dsha","pre_code_check_sha256":"$presha","round":1,"pre_code_verdict":"PASS","authenticated_served_models":["openai-codex/gpt-6.1-terra"],"session_receipt_path":"$sess_f","session_receipt_sha256":"$sess_sha"}
JSON
  rm -f "$hook_log"
  (cd "$wt_w" && FM_HOME="$home" FM_TASK_ID=t-w1 FM_GUARD_READINESS_CONFIG="$cfg" PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main >/dev/null 2>&1) || fail "F3: sealed FM_TASK_ID=t-w1 must pass"
  rm -f "$hook_log"
  (cd "$wt_w" && env -u FM_TASK_ID -u FM_HOME FM_GUARD_READINESS_CONFIG="$cfg" PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main >/dev/null 2>&1) || fail "F3: sealed unset FM_TASK_ID inside .pool/ must pass"
  [ -s "$hook_log" ] || fail "F3: sealed control must run pre-commit"

  # F3(N1): Caller --record-dir sibling state or FM_STATE_OVERRIDE claiming kind=scout/worktree must fail closed inside .pool ship AND non-.pool multi-state conflict; real .pool scout passes.
  local fake_sc="$cdir/fake-scout" stand_r="$cdir/stand-real" sc_h="$cdir/scout-home" sc_p="$cdir/scout-proj" sc_wt="$cdir/scout-home/.pool/slot-s"
  mkdir -p "$fake_sc/state" "$fake_sc/data/t-fake" "$stand_r/state" "$sc_h/state" "$sc_h/.pool"
  printf 'kind=scout\nworktree=%s\n' "$wt_w" > "$fake_sc/state/t-fake.meta"
  rm -f "$hook_log"; rc=0; out=$(cd "$wt_w" && env -u FM_HOME -u FM_TASK_ID FM_GUARD_READINESS_CONFIG="$cfg" PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main --record-dir "$fake_sc/data/t-fake" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && [ ! -e "$hook_log" ] || fail "F3(N1): --record-dir sibling fake scout must fail closed inside .pool: $out"
  rm -f "$hook_log"; rc=0; out=$(cd "$wt_w" && env -u FM_HOME -u FM_TASK_ID FM_STATE_OVERRIDE="$fake_sc/state" FM_GUARD_READINESS_CONFIG="$cfg" PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && [ ! -e "$hook_log" ] || fail "F3(N1): FM_STATE_OVERRIDE fake scout must fail closed inside .pool: $out"
  rc=0; out=$(FM_STATE_OVERRIDE="$fake_sc/state" python3 "$GATE" check --auto --json --record-dir "$rec_w" --repo-dir "$wt_w" --base "$base" --head "$head" --config-file "$cfg" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "F3(N1): fm-guard-readiness.py must refuse mismatched FM_STATE_OVERRIDE inside .pool: $out"
  rc=0; out=$(env -u FM_HOME -u FM_TASK_ID python3 "$GATE" check --auto --json --record-dir "$fake_sc/data/t-fake" --repo-dir "$wt_w" --base "$base" --head "$head" --config-file "$cfg" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "F3(N1): fm-guard-readiness.py must refuse forged --record-dir inside .pool: $out"
  rc=0; out=$(python3 "$GATE" check --auto --json --record-dir "$rec_w" --state-dir "$fake_sc/state" --repo-dir "$wt_w" --base "$base" --head "$head" --config-file "$cfg" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "F3(N1): fm-guard-readiness.py must refuse mismatched --state-dir inside .pool: $out"
  rgit "$repo" checkout -q -b fm/stand main; mkdir -p "$repo/.github/workflows"; printf 'name: st\n' > "$repo/.github/workflows/ci.yml"; rgit "$repo" add .github/workflows/ci.yml; rgit "$repo" commit -q -m 'stand wf'
  printf 'kind=ship\nworktree=%s\n' "$repo" > "$stand_r/state/t-real.meta"; printf 'kind=scout\nworktree=%s\n' "$repo" > "$fake_sc/state/t-fake.meta"
  rm -f "$hook_log"; rc=0; out=$(cd "$repo" && FM_HOME="$stand_r" PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main --record-dir "$fake_sc/data/t-fake" 2>&1) || rc=$?
  [ "$rc" -ne 0 ] && [ ! -e "$hook_log" ] || fail "F3(N1): non-.pool multi-state conflict must fail closed: $out"
  make_git_repo "$sc_p"; rgit "$sc_p" checkout -q main; printf 'repos: []\n' > "$sc_p/.pre-commit-config.yaml"; rgit "$sc_p" add .pre-commit-config.yaml
  rgit "$sc_p" commit -q -m 'base'; rgit "$sc_p" update-ref refs/remotes/origin/main HEAD; rgit "$sc_p" worktree add -q "$sc_wt" -b fm/t-s main
  mkdir -p "$sc_wt/.github/workflows"; printf 'name: s\n' > "$sc_wt/.github/workflows/ci.yml"; rgit "$sc_wt" add .github/workflows/ci.yml; rgit "$sc_wt" commit -q -m 'scout wf'
  printf 'kind=scout\nworktree=%s\n' "$sc_wt" > "$sc_h/state/t-s.meta"
  out=$(cd "$sc_wt" && env -u FM_TASK_ID -u FM_HOME PATH="$cdir/bin:$PATH" "$PREPUSH_BIN" --base origin/main 2>&1) || fail "F3(N1): real .pool scout must pass: $out"
  assert_contains "$out" "exempted for kind=scout" "F3(N1): real .pool scout did not report exemption"
  pass "F2 P12 Row 2/3 pre-push isolation and F3 authoritative worker worktree seal enforcement hold"
}

test_R2_intake_reconcile_and_lazy_inventory() {
  local cdir="$TMP_ROOT/r2-lazy" repo="$TMP_ROOT/r2-lazy/repo" fgit="$TMP_ROOT/r2-lazy/fakegit" git_log="$TMP_ROOT/r2-lazy/git.log" out rc
  mkdir -p "$fgit"
  make_git_repo "$repo"
  printf '{"schema_version":1,"guards":[{"id":"g-arm","tier":"A","harm":"irreversible","owner":"bin/fm-arm-pretool-check.sh","sites":[{"file":"bin/fm-arm-pretool-check.sh","match":"deny"}]}]}\n' > "$repo/docs/guards/registry.json"
  printf '#!/usr/bin/env bash\nnode "$ROOT/bin/fm-arm-command-policy.mjs" "$@"\n' > "$repo/bin/fm-arm-pretool-check.sh"
  printf 'export function checkPolicy() { return true; }\n' > "$repo/bin/fm-arm-command-policy.mjs"
  printf '{"hooks":{"PreToolUse":[{"matcher":"Bash","hooks":[{"type":"command","command":"bash bin/fm-arm-pretool-check.sh"}]}]}}\n' > "$repo/.claude/settings.json"
  rgit "$repo" add docs/guards/registry.json bin/fm-arm-pretool-check.sh bin/fm-arm-command-policy.mjs .claude/settings.json
  rgit "$repo" commit -q -m 'seed dynamic intake inventory'
  printf '#!/usr/bin/env bash\nprintf "%%s\\n" "$*" >> "%s"\nexit 99\n' "$git_log" > "$fgit/git" && chmod +x "$fgit/git"

  # 1. Ordinary brief and statically-decided brief skip git inventory completely under --reconcile.
  printf "# Task\n## Firstmate spec\nUpdate pool base freshen check and modify documentation wording only.\n" > "$cdir/ord.brief.md"
  : > "$git_log"
  out=$(PATH="$fgit:$PATH" python3 "$GATE" classify-intake --brief "$cdir/ord.brief.md" --repo-dir "$repo" \
    --reconcile --task-id=t-ord --guard-scope= --eval-scope= --hook-scope= 2>&1) || fail "ordinary --reconcile failed: $out"
  [ "$out" = "||" ] || fail "ordinary --reconcile expected '||', got: $out"
  [ ! -s "$git_log" ] || fail "ordinary brief unexpectedly invoked git: $(cat "$git_log")"

  printf "# Task\nDesign gates: guard=strict\n## Firstmate spec\nUpdate .github/workflows/ci.yml workflow check and tests/fm-design-gates.test.sh only.\n" > "$cdir/static-guard.brief.md"
  out=$(PATH="$fgit:$PATH" python3 "$GATE" classify-intake --brief "$cdir/static-guard.brief.md" --repo-dir "$repo" \
    --reconcile --task-id=t-stat --guard-scope= --eval-scope= --hook-scope= 2>&1) || fail "static Row 1 --reconcile failed: $out"
  [ "$out" = "strict||" ] || fail "static Row 1 expected 'strict||', got: $out"
  [ ! -s "$git_log" ] || fail "statically-decided brief unexpectedly invoked git: $(cat "$git_log")"
  rc=0
  out=$(PATH="$fgit:$PATH" python3 "$GATE" classify-intake --brief "$cdir/static-guard.brief.md" --repo-dir "$repo" \
    --reconcile --task-id=t-stat --guard-scope=standard --eval-scope= --hook-scope= 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "scope mismatch under --reconcile must fail"
  assert_contains "$out" "scope mismatch" "scope mismatch refusal missing expected wording"

  # 2. Undecided slash path in brief or non-excluded --owned-path triggers dynamic git inventory cleanly.
  printf "# Task\n## Firstmate spec\nEdit bin/fm-arm-command-policy.mjs policy helper only.\n" > "$cdir/dyn-helper.brief.md"
  rc=0
  out=$(python3 "$GATE" classify-intake --brief "$cdir/dyn-helper.brief.md" --repo-dir "$repo" \
    --reconcile --task-id=t-dyn --guard-scope= --eval-scope= --hook-scope= 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "undeclared dynamic 1-hop guard/hook helper must refuse via --reconcile"
  assert_contains "$out" "Row 1 guard-design" "dynamic helper refusal missing Row 1"
  assert_contains "$out" "Row 3 hook-design" "dynamic helper refusal missing Row 3"
  rc=0
  out=$(python3 "$GATE" classify-intake --brief "$cdir/ord.brief.md" --repo-dir "$repo" --owned-path bin/fm-arm-command-policy.mjs \
    --reconcile --task-id=t-own --guard-scope= --eval-scope= --hook-scope= 2>&1) || rc=$?
  [ "$rc" -ne 0 ] || fail "undeclared dynamic --owned-path must refuse via --reconcile"
  assert_contains "$out" "Row 1 guard-design" "dynamic --owned-path refusal missing Row 1"
  pass "R2 classify-intake --reconcile fusion, scope mismatch refusal, and lazy dynamic git inventory hold"
}

fm_test_run_cases \
  test_R2_brief_and_spawn_ship_vs_scout \
  test_R2_intake_reconcile_and_lazy_inventory \
  test_R3_diff_classification_dot_paths_and_inventory \
  test_R4_failed_and_unreadable_inputs \
  test_R5_precode_seal_and_append_only_rounds \
  test_R7_hook_surface_and_R8_prepush \
  test_R10_moving_inputs_and_sha256_git \
  test_F2_p12_isolation_and_F3_worker_prepush_seal \
  -- "$@"
