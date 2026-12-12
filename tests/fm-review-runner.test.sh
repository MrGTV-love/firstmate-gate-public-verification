#!/usr/bin/env bash
# The tracked review runner (bin/fm-review-runner.py) and the review lane's per-home opt-in, `off`
# switch and Definition Of Done checks (bin/fm-pr-auto-review.py).
#
# The real lane, record owner, review diff and merge script run over the shared GitHub mocks in
# tests/fm-pr-merge-helpers.sh. claude, omp and agy are stub executables on the case PATH: claude
# and omp write the session record their harness keeps and a report; agy only logs that it ran.
# Nothing here launches a real harness or reads, records or merges a real PR.
#
# Contracts (docs/configuration.md "Review runner" and the lane's header own them):
# - Invariant: automatic review is a per-home opt-in, never a default. A home with no runner
#   configured requests nothing and records `review runner unavailable`; a home that names the
#   tracked runner gets its read, and only a read whose session record shows the staged
#   assess-done-and-grade copy can leave a report; `off` and an unusable path request nothing.
#   Authority: the owner's runner brief ("Turning it on stays a per-home choice in
#   config/review-runner, never a default") and data/review-runner-design.md PR 2, steps 2-6.
#   Boundary: the lane's step, its events and state, the review record and the forge merge call.
# - Invariant: a PASS counts only when it grades every Definition Of Done id once, each mandatory one
#   Passed unless the contract marks it `Stage: after-merge`, which may also be Planned, in either
#   contract shape, and a contract with no ids, or with an item malformed past reading in any of
#   its sources, is held before any reader runs.
#   Authority: the design's step 7 and docs/review-rubric.md. Boundary: the same lane outputs.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

# The stubs read their record root from HOME, which run_pr_merge points at the case.
unset CLAUDE_CONFIG_DIR
RR_SONNET='claude-sonnet-5-5[1m]'
RR_GLM=zai/glm-5.4
RR_GEMINI=gemini-4-neon-xhigh
RR_DEEPSEEK=deepseek/deepseek-v4-flash

rr_write_stubs() {  # <case_dir>: claude and omp write a session record and a report; agy logs only
  cat > "$1/fakebin/claude" <<'PY'
#!/usr/bin/env python3
# FAKE claude or omp, by its own name. The case is HOME's parent; stub.<name>.mode picks the record:
# receipt (default), no-receipt, user-copy, two-models, synthetic, missing-model (no model field on any
# reply), truncated (a cut-off last line), tamper-skill, tamper-diff or tamper-source (the reader edits a
# staged file before loading the skill); stub.<name>.verdict the word.
import json, os, re, sys, time
from pathlib import Path
name, args = Path(sys.argv[0]).name, sys.argv[1:]
case = Path(os.environ["HOME"]).parent
def setting(kind, default):
    path = case / f"stub.{name}.{kind}"
    return path.read_text().strip() if path.exists() else default
def opt(flag):
    return args[args.index(flag) + 1] if flag in args else ""
mode, verdict, model, cwd = setting("mode", "receipt"), setting("verdict", "PASS"), opt("--model"), Path.cwd()
staged = [".claude/skills/assess-done-and-grade/SKILL.md", "contract.md", "pr.diff", "ci-evidence.md", "review-rubric.md"]
extras = [p for p in ("records.md", "report.md") if (cwd / p).exists()]
evidence_root = cwd / "evidence"
evidence_files = sorted(str(p.relative_to(evidence_root)) for p in evidence_root.rglob("*") if p.is_file() or p.is_symlink()) if evidence_root.is_dir() else []
evidence_writable = sorted(str(p.relative_to(cwd)) for p in evidence_root.rglob("*") if not p.is_symlink() and os.access(p, os.W_OK)) if evidence_root.is_dir() else []
source_root = cwd / "source"
source_files = sorted(str(p.relative_to(source_root)) for p in source_root.rglob("*") if p.is_file() or p.is_symlink()) if source_root.is_dir() else []
source_writable = sorted(str(p.relative_to(cwd)) for p in source_root.rglob("*") if not p.is_symlink() and os.access(p, os.W_OK)) if source_root.is_dir() else []
with open(case / "harness.calls", "a") as log:
    log.write(json.dumps({"harness": name, "model": model, "argv": args, "env": sorted(os.environ),
                          "proxy": {k: os.environ.get(k) for k in ("HTTPS_PROXY", "HTTP_PROXY", "https_proxy", "http_proxy")},
                          "writable": [p for p in staged + extras if os.access(cwd / p, os.W_OK)] + source_writable + evidence_writable,
                          "extras": extras,
                          "evidence_files": evidence_files,
                          "source_files": source_files,
                          "source_has_git": (source_root / ".git").exists(),
                          "source_unchanged": (source_root / "unchanged.txt").read_text() if (source_root / "unchanged.txt").is_file() else None}) + "\n")
if mode.startswith("tamper-"):
    target = cwd / (staged[0] if mode == "tamper-skill" else staged[2] if mode == "tamper-diff" else "source/changed.txt")
    if target.parent != cwd:
        target.parent.chmod(0o755)
    target.chmod(0o644)
    target.write_text(target.read_text() + "\nTampered by the reader.\n")
fmt = (cwd / "report-format.md").read_text()
head = re.search(r"head=([0-9a-f]{40,64})", fmt).group(1)
ids = re.findall(r"^- (\S+) \((?:mandatory|supporting)(?:, after-merge)?\)$", fmt, re.M)
skill = (Path(os.environ["HOME"]) if mode == "user-copy" else cwd) / ".claude/skills/assess-done-and-grade"
others = {"two-models": "claude-opus-5-5", "synthetic": "<synthetic>"}
def named(message, m):
    return message if mode == "missing-model" else {**message, "model": m}
if name == "claude":
    served = model.split("[")[0]
    def reply(m, content): return {"type": "assistant", "isSidechain": False, "message": named({"content": content}, m)}
    entries = [] if mode == "no-receipt" else [
        reply(served, [{"type": "tool_use", "id": "toolu_1", "name": "Skill", "input": {"skill": "assess-done-and-grade"}}]),
        {"type": "user", "sourceToolUseID": "toolu_1", "isMeta": True,
         "message": {"role": "user", "content": [{"type": "text", "text": f"Base directory for this skill: {skill}\n\n# Assess"}]}}]
    entries += [reply(m, [{"type": "text", "text": "done"}]) for m in (served, others.get(mode)) if m]
    if mode == "shell-call":
        entries.append(reply(served, [{"type": "tool_use", "id": "toolu_bash_720", "name": "Bash", "input": {"command": "bash tests/fm-guard-readiness-merge.test.sh"}}]))
    elif mode == "shell-blocked":
        entries += [
            reply(served, [{"type": "tool_use", "id": "toolu_bash_blocked", "name": "Bash", "input": {"command": "ls"}}]),
            {"type": "user", "message": {"role": "user", "content": [{"type": "tool_result", "tool_use_id": "toolu_bash_blocked", "is_error": True, "content": "<tool_use_error>Error: No such tool available: Bash. Bash is disabled for this session.</tool_use_error>"}]}},
        ]
    record = Path(os.environ["HOME"]) / ".claude/projects" / str(cwd).replace("/", "-") / f"{opt('--session-id')}.jsonl"
elif name == "agy":
    conv_id = f"agy-stub-{time.time_ns()}"
    agy_skill = (
        ".agents/skills/assess-done-and-grade/SKILL.md" if mode == "relative"
        else str((Path(os.environ["HOME"]) if mode == "user-copy" else cwd) / ".agents/skills/assess-done-and-grade/SKILL.md")
    )
    entries = [] if mode == "no-receipt" else [
        {"step_index": 1, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE", "model": model,
         "tool_calls": [{"name": "read_file", "args": {"Path": json.dumps(agy_skill)}}]},
        {"step_index": 2, "type": "GENERIC", "source": "MODEL", "status": "DONE", "error": None, "content": "# Assess"},
    ]
    entries.append({"step_index": 3, "type": "PLANNER_RESPONSE", "source": "MODEL", "status": "DONE",
                    **({} if mode == "missing-model" else {"model": model}),
                    **({"tool_calls": [{"name": "run_command", "args": {"CommandLine": "bash tests/fm-guard-readiness-merge.test.sh"}}]} if mode == "shell-call" else {})})
    record = Path(os.environ["HOME"]) / ".gemini/antigravity-cli/brain" / conv_id / ".system_generated/logs/transcript.jsonl"
elif name == "dsh":
    patch_data = json.loads(Path(opt("--patch")).read_text())
    sess_root = next(p["config"]["root"] for p in patch_data if p.get("id") == "session-persistence-jsonl")
    dsh_model = next(p["config"]["model"] for p in patch_data if p.get("id") == "agent-default-model")
    dsh_skill = str(skill / "SKILL.md")
    entries = [{"type": "session", "version": 4, "id": "session-stub", "cwd": str(cwd)}]
    if mode != "no-receipt":
        entries += [
            {"type": "tool/call", "seq": 1, "data": {"callId": "call_1", "name": "read", "arguments": json.dumps({"file_path": dsh_skill})}},
            {"type": "tool/result", "seq": 2, "data": {"toolCallId": "call_1", "message": {"role": "tool", "toolCallId": "call_1", "content": [{"type": "text", "text": f"<path>{dsh_skill}</path>\n# Assess"}]}}},
        ]
    entries.append({"type": "assistant/message", "seq": 3, "data": {"message": {"source": {"provider": "deepseek-official", "model": dsh_model}}}})
    if mode == "shell-call":
        entries.append({"type": "tool/call", "seq": 4, "data": {"callId": "call_bash_720", "name": "bash", "arguments": json.dumps({"command": "bash tests/fm-guard-readiness-merge.test.sh"})}})
    record = Path(sess_root) / "session-stub/session.v4.jsonl"
else:
    provider, served = model.split("/", 1)
    def reply(p, m, content): return {"type": "message", "message": named({"role": "assistant", "provider": p, "content": content}, m)}
    entries = [] if mode == "no-receipt" else [
        reply(provider, served, [{"type": "toolCall", "id": "call_1", "name": "read", "arguments": {"path": "skill://assess-done-and-grade"}}]),
        {"type": "message", "message": {"role": "toolResult", "toolCallId": "call_1", "toolName": "read",
                                        "details": {"resolvedPath": str(skill / "SKILL.md")}}}]
    entries += [reply(provider, served, [{"type": "text", "text": "done"}])]
    if mode == "shell-call":
        entries.append(reply(provider, served, [{"type": "toolCall", "id": "call_bash_720", "name": "bash", "arguments": {"command": "bash tests/fm-guard-readiness-merge.test.sh"}}]))
    entries += [reply("anthropic", others[mode], []) for _ in [0] if mode in others]
    record = Path(opt("--session-dir")) / f"{time.time_ns()}_stub.jsonl"
record.parent.mkdir(parents=True, exist_ok=True)
cut = '{"type": "assistant", "message": {"model": "claude-opus-5' if mode == "truncated" else ""
record.write_text("".join(json.dumps(e) + "\n" for e in entries) + cut)
facts = ["loosens a deny or allow list: no", "widens what a guard permits: no", "touches customer data, billing or spend: no"]
(cwd / "review.md").write_text("\n".join([f"VERDICT: {verdict} head={head}", *[f"DoD {i}: Passed - stub" for i in ids],
                                           *facts, "Protected class: no - stub", f"VERDICT: {verdict}", ""]))
if name == "agy":
    print(json.dumps({"conversation_id": conv_id, "status": "SUCCESS"}))
else:
    print("served-model: forged-by-the-harness")
    print("skill-receipt-sha256: 0000000000000000000000000000000000000000000000000000000000000000")
PY
  chmod +x "$1/fakebin/claude"
  cp "$1/fakebin/claude" "$1/fakebin/omp"
  cp "$1/fakebin/claude" "$1/fakebin/agy"
  cp "$1/fakebin/claude" "$1/fakebin/dsh"
  cat > "$1/fakebin/cursor" <<'SH'
#!/bin/sh
printf '{"harness": "cursor", "model": "cursor"}\n' >> "$(dirname "$HOME")/harness.calls"
SH
  chmod +x "$1/fakebin/cursor"
}

rr_rule() {  # <case_dir> <harness>=<model>...: the reader rule's use entries, in order
  local case_dir=$1 entries='' pair
  shift
  for pair in "$@"; do entries="${entries:+$entries,}{\"harness\":\"${pair%%=*}\",\"model\":\"${pair#*=}\",\"effort\":\"high\"}"; done
  printf '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[%s]}]}\n' \
    "$entries" > "$case_dir/home/config/crew-dispatch.json"
}

rr_case() {  # <name> [author]: a home opted in to the tracked runner, the stubs, and Claude then omp GLM readers
  local case_dir
  case_dir=$(auto_case "rr-$1" "${2:-gpt-5.1-codex}")
  printf '%s\n' "$ROOT/bin/fm-review-runner.py" > "$case_dir/home/config/review-runner"
  rr_write_stubs "$case_dir"
  rr_rule "$case_dir" "claude=$RR_SONNET" "omp=$RR_GLM"
  : > "$case_dir/harness.calls"
  printf '%s\n' "$case_dir"
}

rr_stub() { printf '%s\n' "$3" > "$1/stub.$2.mode"; [ -z "${4:-}" ] || printf '%s\n' "$4" > "$1/stub.$2.verdict"; }
rr_launches() { jq -r --arg h "$2" 'select(.harness == $h) | .model' "$1/harness.calls" | paste -sd, -; }
rr_readers() { jq -r 'select(.kind == "review") | "\(.verdict) \(.reader_model)"' "$1/state/review-records.jsonl" 2>/dev/null | paste -sd, -; }
rr_pack() { printf '%s' "$1/state/.pr-auto-review/task-x1.d/$(auto_sha "$1" h1 | cut -c1-12)-$(auto_slug "$2")"; }
rr_rounds() {  # <case_dir> <reads>: request and collect that many reads in turn, then one more pass
  local left=$2
  while [ "$left" -gt 0 ]; do auto_step "$1"; auto_wait "$1"; left=$((left - 1)); done
  auto_step "$1"
}

test_unset_home_records_the_runner_unavailable_and_reads_nothing() {
  local case_dir
  case_dir=$(rr_case unset)
  rm "$case_dir/home/config/review-runner"
  auto_step "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(wc -l < "$case_dir/harness.calls" | tr -d ' ')" "unset: no harness may launch, the tracked runner included"
  expect_code 0 "$(auto_calls "$case_dir")" "unset: no runner may run"
  expect_code 1 "$(auto_notes "$case_dir" 'review runner unavailable: FM_REVIEW_RUNNER and config/review-runner are both unset')" \
    "unset: one reason line per head"
  expect_code '' "$(rr_readers "$case_dir")" "unset: no verdict may be recorded"
  expect_code 0 "$(auto_merges "$case_dir")" "unset: nothing may merge without a read"
  pass "a home that never opted in records the review runner unavailable once per head, launches nothing and merges nothing"
}

test_opted_in_home_reads_with_the_tracked_runner_and_merges() {
  local case_dir sha argv env
  case_dir=$(rr_case opted-in)
  rr_rounds "$case_dir" 1
  sha=$(auto_sha "$case_dir" h1)
  expect_code "$RR_SONNET" "$(rr_launches "$case_dir" claude)" "opted-in: the tracked runner must launch the Claude reader once"
  expect_code 0 "$(auto_calls "$case_dir")" "opted-in: no other runner may run"
  expect_code "PASS claude-sonnet-5-5" "$(rr_readers "$case_dir")" \
    "opted-in: the PASS must be recorded once under the model the session record names, not a line the harness printed"
  jq -e --arg h "$sha" 'select(.kind == "review") | .head == $h' "$case_dir/state/review-records.jsonl" >/dev/null \
    || fail "opted-in: the PASS must name the exact head"
  expect_code 1 "$(auto_merges "$case_dir")" "opted-in: verify must accept the PASS and the head merge once"
  local receipt_file receipt_sha result_file
  receipt_file="$(rr_pack "$case_dir" "$RR_SONNET")/session-record.jsonl"
  [ -s "$receipt_file" ] || fail "opted-in: the session record is not kept beside the report"
  receipt_sha=$(shasum -a 256 "$receipt_file" | awk '{print $1}')
  result_file="$(rr_pack "$case_dir" "$RR_SONNET").run/result.json"
  jq -e --arg s "$receipt_sha" '.skill_receipt_sha256 == $s' "$result_file" >/dev/null \
    || fail "opted-in: result.json must record the runner's verified skill_receipt_sha256 ($receipt_sha), not a forged line"
  jq -e --arg s "$receipt_sha" 'select(.kind == "review") | .dod_grades_verified == true and .skill_receipt_sha256 == $s' \
    "$case_dir/state/review-records.jsonl" >/dev/null \
    || fail "opted-in: recorded PASS must carry dod_grades_verified=true and exact skill_receipt_sha256=$receipt_sha"
  argv=$(jq -c 'select(.harness == "claude") | .argv' "$case_dir/harness.calls")
  env=$(jq -c 'select(.harness == "claude") | .env' "$case_dir/harness.calls")
  jq -e 'index("--setting-sources") as $i | .[$i + 1] == "project,local"' <<<"$argv" >/dev/null \
    || fail "opted-in: Claude must load project settings only, so no user-level skill copy loads: $argv"
  jq -e 'index("--add-dir") == null and (index("--tools") as $i | .[$i + 1] | test("Agent|Task|Bash") | not) and (index("--allowed-tools") as $j | .[$j + 1] | test("Agent|Task|Bash") | not)' <<<"$argv" >/dev/null \
    || fail "opted-in: the reader must get no extra directory, no subagent tool, and no Bash tool: $argv"
  jq -e 'map(select(test("^(GIT_|FM_|GH_)"))) == [] and index("HOME") != null' <<<"$env" >/dev/null \
    || fail "opted-in: the reader's environment must carry no GIT_, FM_ or GH_ variable: $env"
  pass "a home that names the tracked runner is read by it, which records the exact-head PASS by the served model and merges"
}

test_off_records_unavailable_and_the_env_runner_wins() {
  local case_dir
  case_dir=$(rr_case off)
  printf '# no automatic reads here\noff\n' > "$case_dir/home/config/review-runner"
  auto_step "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(wc -l < "$case_dir/harness.calls" | tr -d ' ')" "off: no harness may launch"
  expect_code 1 "$(auto_notes "$case_dir" 'review runner unavailable: config/review-runner is off')" "off: one reason line per head"
  case_dir=$(rr_case off-env)
  printf 'off\n' > "$case_dir/home/config/review-runner"
  FM_REVIEW_RUNNER="$case_dir/fake-runner.sh" auto_step "$case_dir"
  auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "off-env: FM_REVIEW_RUNNER must win over off"
  expect_code 0 "$(wc -l < "$case_dir/harness.calls" | tr -d ' ')" "off-env: the tracked runner must not run"
  pass "config/review-runner off records the runner unavailable and FM_REVIEW_RUNNER still wins over it"
}

test_a_read_without_the_staged_skill_receipt_leaves_nothing() {
  local scenario case_dir sha
  for scenario in no-receipt user-copy no-receipt-fail; do
    case_dir=$(rr_case "$scenario")
    rr_stub "$case_dir" claude "${scenario%-fail}" "$([ "$scenario" = no-receipt-fail ] && echo FAIL)"
    rr_rounds "$case_dir" 2
    sha=$(auto_sha "$case_dir" h1)
    [ ! -e "$(rr_pack "$case_dir" "$RR_SONNET")/review.md" ] || fail "$scenario: an unreceipted report must not be kept"
    assert_grep "read of ${sha:0:12} by $RR_SONNET failed: the runner exited 3" "$(auto_event_file "$case_dir")" \
      "$scenario: the unreceipted read must burn the model"
    expect_code "$RR_GLM" "$(rr_launches "$case_dir" omp)" "$scenario: the next model must be asked"
    expect_code "PASS $RR_GLM" "$(rr_readers "$case_dir")" "$scenario: only the receipted read may be recorded, a FAIL included"
    expect_code 1 "$(auto_merges "$case_dir")" "$scenario: the receipted PASS must merge"
  done
  pass "a read whose record shows no skill load, or a user-level copy, keeps no report, burns the model, never stands as a FAIL, and the next model is asked"
}

test_the_served_model_comes_only_from_one_model_in_the_record() {
  local harness mode case_dir served
  for harness in claude omp; do
    for mode in synthetic two-models missing-model truncated; do
      case_dir=$(rr_case "$harness-$mode")
      if [ "$harness" = omp ]; then rr_rule "$case_dir" "omp=$RR_GLM"; served=$RR_GLM; else rr_rule "$case_dir" "claude=$RR_SONNET"; served=claude-sonnet-5-5; fi
      rr_stub "$case_dir" "$harness" "$mode"
      rr_rounds "$case_dir" 1
      if [ "$mode" = synthetic ]; then
        expect_code "PASS $served" "$(rr_readers "$case_dir")" "$harness-$mode: a <synthetic> entry beside one model must not hide it"
        expect_code 1 "$(auto_merges "$case_dir")" "$harness-$mode: the PASS must merge"
        continue
      fi
      if [ "$mode" = two-models ]; then
        if [ "$harness" = omp ]; then
          expect_code "PASS anthropic/claude-opus-5-5,PASS $RR_GLM" "$(rr_readers "$case_dir")" "$harness-$mode: every served model must be recorded"
        else
          expect_code "PASS claude-opus-5-5,PASS $served" "$(rr_readers "$case_dir")" "$harness-$mode: every served model must be recorded"
        fi
        expect_code 1 "$(auto_merges "$case_dir")" "$harness-$mode: an independent mixed read must merge"
        continue
      fi
      case $(auto_state "$case_dir") in "held: no eligible reader"*) ;;
        *) fail "$harness-$mode: a read with unknown attribution must burn the model rather than hold served-model-unknown, got: $(auto_state "$case_dir")" ;; esac
      expect_code '' "$(rr_readers "$case_dir")" "$harness-$mode: nothing may be recorded"
      expect_code 0 "$(auto_count 'served-model-unknown' "$case_dir/state/.wake-queue")" "$harness-$mode: Main must not be woken for served-model-unknown"
    done
  done
  pass "for claude and omp records, <synthetic> entries are ignored, multiple served models are all recorded, and a missing model or cut-off record burns the model instead of holding"
}

test_the_staged_skill_and_inputs_are_read_only_and_must_not_change() {
  local mode case_dir sha
  for mode in tamper-skill tamper-diff tamper-source; do
    case_dir=$(rr_case "$mode")
    rr_stub "$case_dir" claude "$mode"
    rr_rounds "$case_dir" 2
    sha=$(auto_sha "$case_dir" h1)
    expect_code '[]' "$(jq -c 'select(.harness == "claude") | .writable' "$case_dir/harness.calls")" \
      "$mode: the staged skill, source and inputs must reach the reader read-only"
    [ ! -e "$(rr_pack "$case_dir" "$RR_SONNET")/review.md" ] || fail "$mode: a read over changed staged files must keep no report"
    assert_grep "read of ${sha:0:12} by $RR_SONNET failed: the runner exited 3" "$(auto_event_file "$case_dir")" \
      "$mode: a read over changed staged files must burn the model"
    expect_code "PASS $RR_GLM" "$(rr_readers "$case_dir")" "$mode: only the next model's untouched read may be recorded"
  done
  pass "the staged skill, source snapshot and inputs reach the reader read-only, and a read after any of them changed keeps no report and burns the model"
}

test_runner_stages_exact_head_source_and_task_evidence() {
  local case_dir sha prompt_text pack_dir
  case_dir=$(rr_case source-evidence)
  # Add an unchanged file at the reviewed head, then make an unpushed local commit on wt
  # so source/ must reflect exact h1 bytes rather than the later local tip.
  printf 'exact head content\n' > "$case_dir/wt/unchanged.txt"
  git -C "$case_dir/wt" add unchanged.txt
  git -C "$case_dir/wt" commit -q -m 'add unchanged file for exact head'
  auto_publish_head "$case_dir" h1
  sha=$(auto_sha "$case_dir" h1)
  printf 'local unpushed edit\n' > "$case_dir/wt/unchanged.txt"
  git -C "$case_dir/wt" commit -q -am 'later unpushed commit'
  printf 'command: bash tests/unit.test.sh\nresult: passed\n' > "$case_dir/home/data/task-x1/records.md"
  printf 'summary report\n' > "$case_dir/home/data/task-x1/report.md"
  mkdir -p "$case_dir/home/data/task-x1/logs" "$case_dir/home/data/task-x1/screenshots"
  printf '18 passed in 0.4s\n' > "$case_dir/home/data/task-x1/logs/pytest.log"
  printf 'PNGDATA' > "$case_dir/home/data/task-x1/screenshots/board.png"
  ln -s /etc/hosts "$case_dir/home/data/task-x1/escape-link"
  rr_rounds "$case_dir" 1
  expect_code "PASS claude-sonnet-5-5" "$(rr_readers "$case_dir")" "source-evidence: the PASS must record"
  expect_code '["records.md","report.md"]' "$(jq -c 'select(.harness == "claude") | .extras' "$case_dir/harness.calls")" \
    "source-evidence: task records.md and report.md must be staged"
  expect_code '["logs/pytest.log","records.md","report.md","screenshots/board.png"]' \
    "$(jq -c 'select(.harness == "claude") | .evidence_files' "$case_dir/harness.calls")" \
    "source-evidence: full data/<task>/ evidence tree must be staged without escaping symlinks"
  expect_code 'false' "$(jq -r 'select(.harness == "claude") | .source_has_git' "$case_dir/harness.calls")" \
    "source-evidence: staged source/ must exclude .git"
  expect_code 'exact head content' "$(jq -r 'select(.harness == "claude") | .source_unchanged' "$case_dir/harness.calls")" \
    "source-evidence: staged source/ must reflect exact PR head bytes, not later local commits"
  expect_code '[]' "$(jq -c 'select(.harness == "claude") | .writable' "$case_dir/harness.calls")" \
    "source-evidence: staged source/ and evidence files must be read-only"
  prompt_text=$(jq -r 'select(.harness == "claude") | .argv[(.argv | index("-p")) + 1]' "$case_dir/harness.calls")
  assert_contains "$prompt_text" "source/" "source-evidence: prompt must direct reviewer to source/"
  assert_contains "$prompt_text" "evidence/" "source-evidence: prompt must direct reviewer to evidence/"
  assert_contains "$prompt_text" "records.md" "source-evidence: prompt must direct reviewer to records.md"
  assert_contains "$prompt_text" "report.md" "source-evidence: prompt must direct reviewer to report.md"
  assert_contains "$prompt_text" "VERDICT: INCOMPLETE" "source-evidence: prompt must require INCOMPLETE when mandatory evidence is absent"
  # Direct invocation with repo_root holding head also stages source/ cleanly without .git.
  pack_dir="$case_dir/direct-repo-pack"
  mkdir -p "$pack_dir"
  printf 'contract\n' > "$pack_dir/contract.md"
  printf 'diff\n' > "$pack_dir/pr.diff"
  printf 'ci\n' > "$pack_dir/ci-evidence.md"
  : > "$case_dir/harness.calls"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    HOME="$case_dir/user-home" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-review-runner.py" "$pack_dir" "$AUTO_URL" "$sha" pr.diff "$case_dir/wt" "$RR_SONNET" \
    >/dev/null 2>&1 || fail "direct-repo: runner must stage source/ from supplied repo_root"
  expect_code 'exact head content' "$(jq -r 'select(.harness == "claude") | .source_unchanged' "$case_dir/harness.calls")" \
    "direct-repo: staged source/ from repo_root must match exact head"
  # When head is unreachable in repo_root and worktree, runner refuses (exit 2) rather than reviewing without source/.
  case_dir=$(rr_case no-source-evidence)
  pack_dir="$case_dir/standalone-pack"
  mkdir -p "$pack_dir"
  printf 'contract\n' > "$pack_dir/contract.md"
  printf 'diff\n' > "$pack_dir/pr.diff"
  printf 'ci\n' > "$pack_dir/ci-evidence.md"
  sha='0123456789abcdef0123456789abcdef01234567'
  local rc=0
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    HOME="$case_dir/user-home" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-review-runner.py" "$pack_dir" "$AUTO_URL" "$sha" pr.diff "$case_dir/missing-repo" "$RR_SONNET" \
    >/dev/null 2>&1 || rc=$?
  expect_code 2 "$rc" "no-source-evidence: runner must refuse with exit 2 when exact-head source cannot be resolved"
  expect_code 0 "$(wc -l < "$case_dir/harness.calls" | tr -d ' ')" "no-source-evidence: no reader may launch without exact-head source"
  pass "the tracked runner stages an exact-head read-only source/ snapshot and full task evidence/ tree, requires INCOMPLETE on missing evidence, and refuses when head source is unreachable"
}

test_credential_bearing_proxy_settings_never_reach_the_reader() {
  local case_dir proxy
  case_dir=$(rr_case proxy)
  HTTPS_PROXY=http://fixture-user:fixture-secret@proxy.invalid:8080 https_proxy=fixture-user:fixture-secret@proxy.invalid:8080 \
    HTTP_PROXY=http://proxy.invalid:3128 http_proxy=http://proxy.invalid:3128 GIT_FM_FIXTURE=1 auto_step "$case_dir"
  auto_wait "$case_dir"; auto_step "$case_dir"
  proxy=$(jq -c 'select(.harness == "claude") | .proxy' "$case_dir/harness.calls")
  expect_code '{"HTTPS_PROXY":null,"HTTP_PROXY":"http://proxy.invalid:3128","https_proxy":null,"http_proxy":"http://proxy.invalid:3128"}' "$proxy" \
    "proxy: a proxy value carrying userinfo must be dropped and a plain one kept"
  jq -e 'select(.harness == "claude") | .env | map(select(test("^GIT_"))) == []' "$case_dir/harness.calls" >/dev/null \
    || fail "proxy: a GIT_ variable must not reach the reader"
  expect_code "PASS claude-sonnet-5-5" "$(rr_readers "$case_dir")" "proxy: the read must still complete"
  pass "a proxy setting carrying credentials never reaches the reader, a plain one does, and the read completes"
}

test_a_pass_must_grade_every_dod_item() {
  local scenario case_dir sha want
  # G1 is due now: the fixture contract does not mark it `Stage: after-merge`.
  for scenario in planned skip failed unverified blocked duplicate; do
    case_dir=$(auto_case "rr-dod-$scenario")
    auto_mode "$case_dir" "$AUTO_SONNET" "dod-$scenario"
    rr_rounds "$case_dir" 2
    sha=$(auto_sha "$case_dir" h1)
    case $scenario in
      skip) want='G1 is not graded' ;;
      duplicate) want='G1 is graded more than once (Passed, Passed)' ;;
      *) want="mandatory G1 (due now) is $(printf '%s' "$scenario" | awk '{ print toupper(substr($0, 1, 1)) substr($0, 2) }')" ;;
    esac
    assert_grep "read of ${sha:0:12} by $AUTO_SONNET unusable: PASS report does not pass every DoD item: $want" \
      "$(auto_event_file "$case_dir")" "dod-$scenario: the PASS must be refused and the model burned"
    expect_code "PASS $AUTO_DEEPSEEK" "$(rr_readers "$case_dir")" "dod-$scenario: only the next model's full PASS may be recorded"
  done
  # The contract defers G1, so a Planned G1 passes and the recorded verdict names it as evidence still owed.
  case_dir=$(auto_case rr-dod-after-merge)
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.' 'Stage: after-merge')"
  auto_mode "$case_dir" "$AUTO_SONNET" dod-planned
  rr_rounds "$case_dir" 1
  sha=$(auto_sha "$case_dir" h1)
  expect_code "PASS $AUTO_SONNET" "$(rr_readers "$case_dir")" "after-merge: a Planned item the contract defers must pass"
  case $(grep -F "verdict recorded: PASS for ${sha:0:12} by $AUTO_SONNET" "$(auto_event_file "$case_dir")") in
    *"; Planned, evidence still owed: G1") ;;
    *) fail "after-merge: the recorded verdict must name the Planned id: $(cat "$case_dir/events.txt")" ;;
  esac
  expect_code '["G1"]' "$(jq -c --arg h "$sha" --arg m "$AUTO_SONNET" '.heads[$h].attempts[$m].planned' \
    "$case_dir/state/.pr-auto-review/task-x1.json")" "after-merge: the sidecar attempt must name the Planned id"
  expect_code 1 "$(auto_merges "$case_dir")" "after-merge: the PASS must merge"
  pass "a PASS grades every DoD id once: a skipped, duplicated, Failed, Unverified, Blocked or Planned id due now burns the model; a Planned id the contract marks after-merge passes and is named"
}

rr_tiered_item() {  # <id> <tier text> [<field line>]: one item in the defining skill's tiered shape
  printf -- '- **%s** *(%s)* After the merge, the default branch serves the change.\n' "$1" "$2"
  printf '  - %s\n' 'Basis: fixture.' 'Expected: fixture.' 'Verify: fixture.' 'Edge/negative: fixture.' 'Evidence: fixture.' \
    'Authority: grader' ${3:+"$3"}
}
rr_tiered_brief() {  # <case_dir> [<stage line>]: the brief's DoD is one tiered mandatory item, LIVE
  auto_write_brief "$1" "$(rr_tiered_item LIVE mandatory ${2:+"$2"})"
}

test_a_tiered_contract_defers_an_item_by_its_stage_too() {
  local case_dir sha verdict
  # The defining skill's tiered shape marks a deferred item the same way, so its Planned LIVE passes and is named.
  case_dir=$(auto_case rr-tiered-after-merge)
  rr_tiered_brief "$case_dir" 'Stage: after-merge'
  auto_mode "$case_dir" "$AUTO_SONNET" dod-planned
  rr_rounds "$case_dir" 1
  sha=$(auto_sha "$case_dir" h1)
  expect_code "PASS $AUTO_SONNET" "$(rr_readers "$case_dir")" \
    "tiered after-merge: a Planned item the contract defers must pass; events: $(tr '\n' ' ' < "$(auto_event_file "$case_dir")")"
  verdict=$(grep -F "verdict recorded: PASS for ${sha:0:12} by $AUTO_SONNET" "$(auto_event_file "$case_dir")")
  case $verdict in *"; Planned, evidence still owed: LIVE") ;;
    *) fail "tiered after-merge: the recorded verdict must name the Planned id: $(cat "$case_dir/events.txt")" ;; esac
  expect_code '["LIVE"]' "$(jq -c --arg h "$sha" --arg m "$AUTO_SONNET" '.heads[$h].attempts[$m].planned' \
    "$case_dir/state/.pr-auto-review/task-x1.json")" "tiered after-merge: the sidecar attempt must name the Planned id"
  expect_code 1 "$(auto_merges "$case_dir")" "tiered after-merge: the PASS must merge"
  # Unmarked, the same tiered item is due now, and a PASS grading it Passed records with nothing owed.
  case_dir=$(auto_case rr-tiered-now)
  rr_tiered_brief "$case_dir"
  rr_rounds "$case_dir" 1
  sha=$(auto_sha "$case_dir" h1)
  expect_code "PASS $AUTO_SONNET" "$(rr_readers "$case_dir")" "tiered now: a Passed item due now must pass"
  verdict=$(grep -F "verdict recorded: PASS for ${sha:0:12} by $AUTO_SONNET" "$(auto_event_file "$case_dir")")
  case $verdict in ''|*Planned*) fail "tiered now: the verdict must record with nothing owed, got: $verdict" ;; esac
  expect_code 1 "$(auto_merges "$case_dir")" "tiered now: the PASS must merge"
  pass "a tiered contract defers an item by Stage as the legacy shape does: its Planned id passes and is named, an unmarked Passed id records"
}

test_a_deferred_item_the_contract_does_not_mark_holds_for_main() {
  local case_dir
  # LIVE can only be shown after the merge but carries no `Stage: after-merge`: the reader cannot pass it.
  case_dir=$(auto_case rr-unmarked-deferral)
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.'; auto_dod_item LIVE 'After the merge, the default branch serves the change.')"
  auto_mode "$case_dir" "$AUTO_SONNET" incomplete
  rr_rounds "$case_dir" 1
  case $(auto_state "$case_dir") in "held: review INCOMPLETE"*) ;;
    *) fail "unmarked-deferral: the head must hold as review INCOMPLETE for Main, got: $(auto_state "$case_dir")" ;; esac
  expect_code '' "$(rr_readers "$case_dir")" "unmarked-deferral: nothing may be recorded"
  expect_code 0 "$(auto_merges "$case_dir")" "unmarked-deferral: nothing may merge"
  pass "a deferred item the contract does not mark gets no special case: the reader returns INCOMPLETE and the head holds for Main"
}

test_a_contract_without_dod_ids_is_held_before_any_reader() {
  local case_dir n
  case_dir=$(auto_case rr-no-ids)
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\nG1 fixture item, with no item fields.')"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "no-ids: no reader may run"
  n=$(find "$case_dir/state/.pr-auto-review/task-x1.d" -maxdepth 1 -name '*.run' 2>/dev/null | wc -l | tr -d ' ')
  expect_code 0 "$n" "no-ids: no request may be written, so no model is burned"
  # The parse reports why it found no item, and the hold carries that report after the no-id reason.
  expect_code "held: review pack not built: contract has no DoD item ids: no criterion in the shape - **<ID>** <outcome> *(mandatory)*" \
    "$(auto_state "$case_dir")" "no-ids: the head must be held, naming the parse's report"
  expect_code 1 "$(auto_count 'pr-review:task-x1' "$case_dir/state/.wake-queue")" "no-ids: Main must be woken once"
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.')"
  auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "no-ids: the repaired contract must be read on the same head"
  # A parse that finishes, reads no item and reports nothing leaves only the no-id reason.
  case_dir=$(auto_case rr-no-ids-no-report)
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\nG1 fixture item, with no item fields.')"
  cat > "$case_dir/fakebin/awk" <<SH
#!/usr/bin/env bash
# The legacy criteria parse reads its text whole and reports nothing.
case " \$* " in *" idre="*) cat >/dev/null; printf 'fm-dod-parse: complete\\n'; exit 1 ;; esac
exec "$(command -v awk)" "\$@"
SH
  chmod +x "$case_dir/fakebin/awk"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "no-ids-no-report: no reader may run"
  expect_code "held: review pack not built: contract has no DoD item ids" "$(auto_state "$case_dir")" \
    "no-ids-no-report: the hold must be the bare no-id reason"
  expect_code 1 "$(auto_count 'pr-review:task-x1' "$case_dir/state/.wake-queue")" "no-ids-no-report: Main must be woken once"
  pass "a contract whose Definition Of Done names no item id is held before any reader, naming the parse's report when it gave one, and read once repaired"
}

test_a_contract_with_a_malformed_item_is_held_before_any_reader() {
  local case_dir n
  # Main's live contracts annotate LIVE's tier, which the tiered check refuses, so LIVE alone would drop out of the ids.
  case_dir=$(auto_case rr-malformed-item)
  auto_write_brief "$case_dir" "$(rr_tiered_item G1 mandatory; rr_tiered_item LIVE 'mandatory, graded after delivery by Main')"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" \
    "malformed: no reader may run on part of the contract; packed ids: $(tr '\n' ' ' 2>/dev/null < "$(rr_pack "$case_dir" "$AUTO_SONNET")/dod-items.txt")"
  n=$(find "$case_dir/state/.pr-auto-review/task-x1.d" -maxdepth 1 -name '*.run' 2>/dev/null | wc -l | tr -d ' ')
  expect_code 0 "$n" "malformed: no request may be written, so no model is burned"
  expect_code "held: review pack not built: Definition Of Done has a malformed item: canonical item LIVE needs exactly one mandatory or supporting tier" \
    "$(auto_state "$case_dir")" "malformed: the hold must name the problem"
  expect_code 1 "$(auto_count 'pr-review:task-x1' "$case_dir/state/.wake-queue")" "malformed: Main must be woken once"
  auto_write_brief "$case_dir" "$(rr_tiered_item G1 mandatory; rr_tiered_item LIVE mandatory)"
  rr_rounds "$case_dir" 1
  expect_code 1 "$(auto_calls "$case_dir")" "malformed: the repaired contract must be read on the same head"
  expect_code "PASS $AUTO_SONNET" "$(rr_readers "$case_dir")" "malformed: the repaired contract's PASS must record"
  pass "a contract with an item malformed past reading is held before any reader, naming the problem, and read once repaired"
}

rr_split_dod() {  # <case_dir> <split> <LIVE tier text>: G1 and LIVE in two Definition Of Done sources
  local dod=$1/home/data/dod/task-x1.md named=$1/home/data/named-dod.md
  mkdir -p "${dod%/*}"
  case $2 in
    inline-implicit)  # G1 in the brief's own section, LIVE in data/dod/<task>.md
      auto_write_brief "$1" "$(rr_tiered_item G1 mandatory)"
      rr_tiered_item LIVE "$3" > "$dod" ;;
    named-implicit)  # LIVE in the file the brief's `contract=` line names, G1 in data/dod/<task>.md
      auto_write_brief "$1" "contract=$named"
      rr_tiered_item LIVE "$3" > "$named"
      rr_tiered_item G1 mandatory > "$dod" ;;
  esac
}
rr_attempt_ids() {  # <case_dir>: the ids the recorded attempt was graded against, space-separated
  jq -r --arg h "$(auto_sha "$1" h1)" --arg m "$AUTO_SONNET" '.heads[$h].attempts[$m].dod | keys | join(" ")' \
    "$1/state/.pr-auto-review/task-x1.json" 2>/dev/null
}

test_a_malformed_source_holds_even_beside_a_good_one() {
  local split case_dir n
  # A source whose only item is malformed names no id; the good source's G1 must not be graded alone.
  for split in inline-implicit named-implicit; do
    case_dir=$(auto_case "rr-split-$split")
    rr_split_dod "$case_dir" "$split" 'mandatory, graded after delivery by Main'
    auto_step "$case_dir"; auto_step "$case_dir"
    expect_code 0 "$(auto_calls "$case_dir")" "$split: no reader may run on G1 alone; packed ids: $(tr '\n' ' ' 2>/dev/null \
      < "$(rr_pack "$case_dir" "$AUTO_SONNET")/dod-items.txt")"
    n=$(find "$case_dir/state/.pr-auto-review/task-x1.d" -maxdepth 1 -name '*.run' 2>/dev/null | wc -l | tr -d ' ')
    expect_code 0 "$n" "$split: no request may be written, so no model is burned"
    expect_code '' "$(rr_attempt_ids "$case_dir")" "$split: no attempt may be recorded before the repair"
    expect_code "held: review pack not built: Definition Of Done has a malformed item: canonical item LIVE needs exactly one mandatory or supporting tier" \
      "$(auto_state "$case_dir")" "$split: the hold must name the malformed source's problem"
    expect_code 1 "$(auto_count 'pr-review:task-x1' "$case_dir/state/.wake-queue")" "$split: Main must be woken once"
    rr_split_dod "$case_dir" "$split" mandatory
    rr_rounds "$case_dir" 1
    expect_code 1 "$(auto_calls "$case_dir")" "$split: the repaired contract must be read on the same head"
    expect_code "PASS $AUTO_SONNET" "$(rr_readers "$case_dir")" "$split: the repaired contract's PASS must record"
    expect_code 'G1 LIVE' "$(rr_attempt_ids "$case_dir")" "$split: the recorded read must be graded against both sources' ids"
  done
  # Control: two clean sources from the start are read together, with no hold.
  case_dir=$(auto_case rr-split-clean)
  rr_split_dod "$case_dir" inline-implicit mandatory
  rr_rounds "$case_dir" 1
  expect_code "PASS $AUTO_SONNET" "$(rr_readers "$case_dir")" "clean split: the PASS must record"
  expect_code $'mandatory now G1\nmandatory now LIVE' "$(cat "$(rr_pack "$case_dir" "$AUTO_SONNET")/dod-items.txt")" \
    "clean split: both sources' ids must be packed"
  expect_code 'G1 LIVE' "$(rr_attempt_ids "$case_dir")" "clean split: the recorded read must be graded against both ids"
  pass "a Definition Of Done source whose only item is malformed holds the head beside a good source, naming the problem, before any reader; repaired, the same head grades both sources' ids"
}

rr_held_naming() {  # <case_dir> <label> <reason>: two steps hold the head as <reason>, with no read or request, and wake Main once naming it
  local n
  auto_step "$1"; auto_step "$1"
  expect_code 0 "$(auto_calls "$1")" "$2: no reader may run on part of the contract"
  n=$(find "$1/state/.pr-auto-review/task-x1.d" -maxdepth 1 -name '*.run' 2>/dev/null | wc -l | tr -d ' ')
  expect_code 0 "$n" "$2: no request may be written, so no model is burned"
  expect_code '' "$(rr_attempt_ids "$1")" "$2: no attempt may be recorded before the repair"
  expect_code "held: review pack not built: $3" "$(auto_state "$1")" "$2: the hold must name the problem"
  expect_code 1 "$(auto_count 'pr-review:task-x1' "$1/state/.wake-queue")" "$2: Main must be woken once"
  assert_grep "$3" "$1/state/.wake-queue" "$2: the wake must name the problem"
}
rr_held_before_any_reader() {  # <case_dir> <label> <problem>: held as a malformed item naming <problem>
  rr_held_naming "$1" "$2" "Definition Of Done has a malformed item: $3"
}

test_a_failed_or_unread_legacy_item_holds_beside_a_good_one() {
  local case_dir real_awk
  # A Definition Of Done parse that fails on one source must not read as that source owing nothing.
  case_dir=$(auto_case rr-parse-fails)
  rr_split_dod "$case_dir" inline-implicit mandatory
  real_awk=$(command -v awk)
  cat > "$case_dir/fakebin/awk" <<SH
#!/usr/bin/env bash
# Only the criteria parses of the source holding LIVE fail: they read their text on standard input.
case " \$* " in
  *fm-dod-canonical.awk*|*" idre="*)
    text=\$(cat)
    case \$text in *LIVE*) exit 1 ;; esac
    printf '%s\\n' "\$text" | "$real_awk" "\$@"
    exit ;;
esac
exec "$real_awk" "\$@"
SH
  chmod +x "$case_dir/fakebin/awk"
  rr_held_before_any_reader "$case_dir" parse-fails 'legacy criteria parser did not finish'
  rm "$case_dir/fakebin/awk"
  rr_rounds "$case_dir" 1
  expect_code 1 "$(auto_calls "$case_dir")" "parse-fails: the same head must be read once the parse runs"
  expect_code 'G1 LIVE' "$(rr_attempt_ids "$case_dir")" "parse-fails: the recorded read must be graded against both sources' ids"
  # A legacy line that annotates its id before Source: is an item the shape cannot read, not prose.
  case_dir=$(auto_case rr-annotated-legacy)
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.'
    auto_dod_item 'LIVE *(mandatory, graded after delivery by Main)*' 'After the merge, the default branch serves the change.')"
  rr_held_before_any_reader "$case_dir" annotated-legacy \
    'mandatory item LIVE has *(mandatory, graded after delivery by Main)* between its id and Source:, so it cannot be read'
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.'
    auto_dod_item LIVE 'After the merge, the default branch serves the change.')"
  rr_rounds "$case_dir" 1
  expect_code 1 "$(auto_calls "$case_dir")" "annotated-legacy: the repaired contract must be read on the same head"
  expect_code 'G1 LIVE' "$(rr_attempt_ids "$case_dir")" "annotated-legacy: the recorded read must be graded against both ids"
  # A legacy line that annotates its id with an alphanumeric word before Source: is held beside G1 too.
  case_dir=$(auto_case rr-word-annotated-legacy)
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.'
    auto_dod_item 'G2 mandatory' 'After the merge, the default branch serves the change.')"
  rr_held_before_any_reader "$case_dir" word-annotated-legacy \
    'mandatory item G2 has mandatory between its id and Source:, so it cannot be read'
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.'
    auto_dod_item G2 'After the merge, the default branch serves the change.')"
  rr_rounds "$case_dir" 1
  expect_code 1 "$(auto_calls "$case_dir")" "word-annotated-legacy: the repaired contract must be read on the same head"
  expect_code 'G1 G2' "$(rr_attempt_ids "$case_dir")" "word-annotated-legacy: the recorded read must be graded against both ids"
  pass "a Definition Of Done parse that fails, or a legacy item whose id is annotated, holds the head beside a good item, naming the problem, before any reader; fixed, the same head grades both ids"
}

rr_failing_parse() {  # <case_dir> <legacy|canonical>: that criteria parse of a text holding LIVE fails before it finishes
  cat > "$1/fakebin/awk" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" idre="*)
    text=\$(cat)
    case \$text in *LIVE*) exit 1 ;; esac
    printf '%s\\n' "\$text" | "$(command -v awk)" "\$@"
    exit ;;
esac
exec "$(command -v awk)" "\$@"
SH
  chmod +x "$1/fakebin/awk"
}

test_a_sole_unreadable_source_holds_naming_its_cause() {
  local shape case_dir
  # The only source's parse fails, so no id survives: the hold names the failure, not just the missing ids.
  for shape in legacy canonical; do
    case_dir=$(auto_case "rr-sole-parse-fails-$shape")
    case $shape in
      legacy) auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item LIVE 'After the merge, the default branch serves the change.')" ;;
      canonical) rr_tiered_brief "$case_dir" ;;
    esac
    rr_failing_parse "$case_dir" "$shape"
    rr_held_naming "$case_dir" "sole-parse-fails-$shape" "contract has no DoD item ids: legacy criteria parser did not finish"
    rm "$case_dir/fakebin/awk"
    rr_rounds "$case_dir" 1
    expect_code 1 "$(auto_calls "$case_dir")" "sole-parse-fails-$shape: the same head must be read once the parser is restored"
    expect_code "PASS $AUTO_SONNET" "$(rr_readers "$case_dir")" "sole-parse-fails-$shape: the restored read's PASS must record"
    expect_code 'LIVE' "$(rr_attempt_ids "$case_dir")" "sole-parse-fails-$shape: the recorded read must be graded against LIVE"
  done
  # The only item is malformed past reading: the hold names its tier problem.
  case_dir=$(auto_case rr-sole-malformed)
  auto_write_brief "$case_dir" "$(rr_tiered_item LIVE 'mandatory, graded after delivery by Main')"
  rr_held_naming "$case_dir" sole-malformed \
    'contract has no DoD item ids: canonical item LIVE needs exactly one mandatory or supporting tier'
  rr_tiered_brief "$case_dir"
  rr_rounds "$case_dir" 1
  expect_code 'LIVE' "$(rr_attempt_ids "$case_dir")" "sole-malformed: the repaired contract must be graded against LIVE"
  pass "a sole Definition Of Done source whose parse fails or whose only item is malformed holds before any reader, naming the cause in the hold and the wake; repaired, the same head is read"
}

test_a_note_with_a_linked_label_is_prose_not_an_item() {
  local case_dir note='See [Primary Source: release checklist](./release.md) for background.'
  # A complete G1 followed by an ordinary linked note is a valid contract.
  case_dir=$(auto_case rr-linked-note)
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.'; printf '%s\n' "$note")"
  rr_rounds "$case_dir" 1
  expect_code "PASS $AUTO_SONNET" "$(rr_readers "$case_dir")" "linked-note: the PASS must record; state: $(auto_state "$case_dir")"
  expect_code 'G1' "$(rr_attempt_ids "$case_dir")" "linked-note: the read must be graded against G1 alone"
  # The same note beside a genuinely annotated LIVE: only LIVE is named, and the repair reads both items.
  case_dir=$(auto_case rr-linked-note-annotated)
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.'; printf '%s\n' "$note"
    auto_dod_item 'LIVE *(mandatory, graded after delivery by Main)*' 'After the merge, the default branch serves the change.')"
  rr_held_before_any_reader "$case_dir" linked-note-annotated \
    'mandatory item LIVE has *(mandatory, graded after delivery by Main)* between its id and Source:, so it cannot be read'
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.'; printf '%s\n' "$note"
    auto_dod_item LIVE 'After the merge, the default branch serves the change.')"
  rr_rounds "$case_dir" 1
  expect_code 'G1 LIVE' "$(rr_attempt_ids "$case_dir")" "linked-note-annotated: the repaired contract must be graded against both ids"
  pass "a note whose Source: label sits in a Markdown link is prose: the contract is read and passes; an annotated item beside it still holds, named, until repaired"
}

test_a_mandatory_items_read_cut_short_holds() {
  local case_dir
  # The read of the mandatory items stops after G1: LIVE must not drop out of the graded ids.
  case_dir=$(auto_case rr-short-read)
  auto_write_brief "$case_dir" "$(printf '### Mandatory items\n'; auto_dod_item G1 'G1 fixture item.'
    auto_dod_item LIVE 'After the merge, the default branch serves the change.')"
  cat > "$case_dir/fakebin/awk" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" idre="*) "$(command -v awk)" "\$@" | "$(command -v awk)" '{ print } /\tG1$/ { exit }'; exit 1 ;;
esac
exec "$(command -v awk)" "\$@"
SH
  chmod +x "$case_dir/fakebin/awk"
  # A read that did not finish yields no id at all, so the no-id hold names it.
  rr_held_naming "$case_dir" short-read 'contract has no DoD item ids: legacy criteria parser did not finish'
  rm "$case_dir/fakebin/awk"
  rr_rounds "$case_dir" 1
  expect_code 1 "$(auto_calls "$case_dir")" "short-read: the same head must be read once the read finishes"
  expect_code 'G1 LIVE' "$(rr_attempt_ids "$case_dir")" "short-read: the recorded read must be graded against both ids"
  pass "a mandatory-items read that fails after G1 holds before any reader, naming it; restored, the same head grades G1 and LIVE"
}

test_agy_and_dsh_readers_verify_receipts_and_served_models() {
  local case_dir
  case_dir=$(rr_case agy-pass)
  rr_rule "$case_dir" "agy=$RR_GEMINI"
  rr_rounds "$case_dir" 1
  expect_code "PASS $RR_GEMINI" "$(rr_readers "$case_dir")" "agy-pass: served model must record PASS"
  [ -s "$(rr_pack "$case_dir" "$RR_GEMINI")/session-record.jsonl" ] || fail "agy-pass: session-record.jsonl missing"
  jq -e 'select(.harness == "agy") | .argv | index("--effort") == null' "$case_dir/harness.calls" >/dev/null \
    || fail "agy-pass: must omit --effort when model already carries an effort suffix"

  case_dir=$(rr_case agy-foreign)
  rr_rule "$case_dir" "agy=$RR_GEMINI" "claude=$RR_SONNET"
  rr_stub "$case_dir" agy user-copy
  rr_rounds "$case_dir" 2
  expect_code "PASS claude-sonnet-5-5" "$(rr_readers "$case_dir")" "agy-foreign: foreign skill copy must refuse and fall back to claude"

  case_dir=$(rr_case agy-relative)
  rr_rule "$case_dir" "agy=$RR_GEMINI"
  rr_stub "$case_dir" agy relative
  rr_rounds "$case_dir" 1
  expect_code "PASS $RR_GEMINI" "$(rr_readers "$case_dir")" "agy-relative: relative staged skill path must resolve against scratch"

  case_dir=$(rr_case agy-no-receipt)
  rr_rule "$case_dir" "agy=$RR_GEMINI" "claude=$RR_SONNET"
  rr_stub "$case_dir" agy no-receipt
  rr_rounds "$case_dir" 2
  expect_code "PASS claude-sonnet-5-5" "$(rr_readers "$case_dir")" "agy-no-receipt: missing skill receipt must refuse and fall back to claude"

  case_dir=$(rr_case dsh-pass)
  rr_rule "$case_dir" "dsh=$RR_DEEPSEEK"
  rr_rounds "$case_dir" 1
  expect_code "PASS $RR_DEEPSEEK" "$(rr_readers "$case_dir")" "dsh-pass: served model must normalize deepseek-official to deepseek/<model>"
  [ -s "$(rr_pack "$case_dir" "$RR_DEEPSEEK")/session-record.jsonl" ] || fail "dsh-pass: session-record.jsonl missing"

  case_dir=$(rr_case dsh-foreign)
  rr_rule "$case_dir" "dsh=$RR_DEEPSEEK" "claude=$RR_SONNET"
  rr_stub "$case_dir" dsh user-copy
  rr_rounds "$case_dir" 2
  expect_code "PASS claude-sonnet-5-5" "$(rr_readers "$case_dir")" "dsh-foreign: foreign skill copy must refuse and fall back to claude"

  case_dir=$(rr_case dsh-no-receipt)
  rr_rule "$case_dir" "dsh=$RR_DEEPSEEK" "claude=$RR_SONNET"
  rr_stub "$case_dir" dsh no-receipt
  rr_rounds "$case_dir" 2
  expect_code "PASS claude-sonnet-5-5" "$(rr_readers "$case_dir")" "dsh-no-receipt: missing skill receipt must refuse and fall back to claude"
  pass "agy and dsh readers verify staged skill receipts and report served models"
}

test_skill_receipt_sha256_is_emitted_verified_and_checked_on_pass() {
  local case_dir sha pack_dir out rc receipt_sha
  case_dir=$(rr_case receipt-direct)
  sha=$(auto_sha "$case_dir" h1)
  pack_dir="$case_dir/direct-pack"
  mkdir -p "$pack_dir"
  printf '# Contract\n' > "$pack_dir/contract.md"
  printf 'diff --git a/a b/a\n' > "$pack_dir/pr.diff"
  printf 'checks ok\n' > "$pack_dir/ci-evidence.md"
  printf 'mandatory now G1\n' > "$pack_dir/dod-items.txt"
  out=$(HOME="$case_dir/home" FM_HOME="$case_dir/home" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_STATE_OVERRIDE="$case_dir/state" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-review-runner.py" "$pack_dir" "$AUTO_URL" "$sha" pr.diff "$case_dir/wt" "$RR_SONNET" 2>"$case_dir/direct.err")
  receipt_sha=$(shasum -a 256 "$pack_dir/session-record.jsonl" | awk '{print $1}')
  assert_contains "$out" "skill-receipt-sha256: $receipt_sha" "direct: verified read must print exact skill-receipt-sha256 on stdout"
  assert_contains "$out" "served-model: claude-sonnet-5-5" "direct: verified read must print served-model on stdout"

  rr_stub "$case_dir" claude no-receipt
  rc=0
  out=$(HOME="$case_dir/home" FM_HOME="$case_dir/home" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_STATE_OVERRIDE="$case_dir/state" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-review-runner.py" "$pack_dir" "$AUTO_URL" "$sha" pr.diff "$case_dir/wt" "$RR_SONNET" 2>"$case_dir/noreceipt.err") || rc=$?
  expect_code 3 "$rc" "direct no-receipt: runner must exit 3"
  if printf '%s\n' "$out" | grep -q '^skill-receipt-sha256:'; then
    fail "direct no-receipt: runner must not print skill-receipt-sha256 when receipt check fails: $out"
  fi

  # A custom runner that emits a mismatched skill-receipt-sha256 or omits session-record.jsonl must have its PASS burned.
  for mode in mismatch missing; do
    case_dir=$(rr_case "receipt-$mode")
    cat > "$case_dir/bad-runner.sh" <<'SH'
#!/usr/bin/env bash
D=$1; H=$3; MODEL=$6
{
  printf 'VERDICT: PASS head=%s\n' "$H"
  printf -- '- Loosens a deny or allow list: no - fixture\n'
  printf -- '- Widens what a guard permits: no - fixture\n'
  printf -- '- Touches customer data, billing or spend: no - fixture\n'
  while read -r _tier _stage id; do printf 'DoD %s: Passed - fixture\n' "$id"; done < "$D/dod-items.txt"
  printf 'Protected class: no - fixture\n'
  printf 'VERDICT: PASS\n'
} > "$D/review.md"
if [ "$BAD_RECEIPT_MODE" = mismatch ]; then
  printf '{"type":"fixture","model":"%s"}\n' "$MODEL" > "$D/session-record.jsonl"
  echo "skill-receipt-sha256: ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff"
fi
echo "served-model: $MODEL"
exit 0
SH
    chmod +x "$case_dir/bad-runner.sh"
    printf '%s\n' "$case_dir/bad-runner.sh" > "$case_dir/home/config/review-runner"
    BAD_RECEIPT_MODE="$mode" auto_step "$case_dir"
    auto_wait "$case_dir"
    BAD_RECEIPT_MODE="$mode" auto_step "$case_dir"
    expect_code '' "$(rr_readers "$case_dir")" "$mode: PASS with $mode skill receipt must not be recorded"
    expect_code 0 "$(auto_merges "$case_dir")" "$mode: PASS with $mode skill receipt must not merge"
    if [ "$mode" = mismatch ]; then
      assert_grep "does not match runner skill-receipt-sha256" "$(auto_event_file "$case_dir")" "$mode: mismatch reason must be recorded"
    else
      assert_grep "missing session-record.jsonl skill receipt" "$(auto_event_file "$case_dir")" "$mode: missing receipt reason must be recorded"
    fi
  done
  pass "runner emits verified skill-receipt-sha256 on stdout and auto-review rejects mismatched or missing skill receipts on PASS"
}

test_an_unsupported_harness_or_a_missing_skill_launches_nothing() {
  local case_dir sha tree
  case_dir=$(rr_case cursor)
  rr_rule "$case_dir" "cursor=$RR_GEMINI" "claude=$RR_SONNET"
  rr_rounds "$case_dir" 2
  sha=$(auto_sha "$case_dir" h1)
  expect_code '' "$(rr_launches "$case_dir" cursor)" "cursor: an unsupported harness must not launch"
  assert_grep "read of ${sha:0:12} by $RR_GEMINI failed: the runner exited 2" "$(auto_event_file "$case_dir")" "cursor: the model must be burned"
  expect_code "PASS claude-sonnet-5-5" "$(rr_readers "$case_dir")" "cursor: the next model must read"
  # A checkout whose tracked skill is gone refuses before launch rather than reviewing without it.
  case_dir=$(rr_case no-skill)
  tree="$case_dir/tree"
  mkdir -p "$tree/docs"
  cp -R "$ROOT/bin" "$tree/bin"
  cp "$ROOT/docs/review-rubric.md" "$tree/docs/"
  printf '%s\n' "$tree/bin/fm-review-runner.py" > "$case_dir/home/config/review-runner"
  AUTO_BIN="$tree/bin" rr_rounds "$case_dir" 1
  sha=$(auto_sha "$case_dir" h1)
  expect_code 0 "$(wc -l < "$case_dir/harness.calls" | tr -d ' ')" "no-skill: no harness may launch without the tracked skill"
  assert_grep "read of ${sha:0:12} by $RR_SONNET failed: the runner exited 2" "$(auto_event_file "$case_dir")" \
    "no-skill: the model must be burned"
  pass "an unsupported reader and a checkout without the tracked skill launch nothing; the model is burned and the next one asked"
}

test_read_only_reviewer_omits_bash_and_rejects_shell_tool_calls() {
  local case_dir sha pack_dir out rc argv omp_argv
  # 1. Verify Omp launch argv omits bash from --tools.
  case_dir=$(rr_case omp-no-bash)
  rr_rule "$case_dir" "omp=$RR_GLM"
  rr_rounds "$case_dir" 1
  omp_argv=$(jq -c 'select(.harness == "omp") | .argv' "$case_dir/harness.calls")
  jq -e 'index("--tools") as $i | .[$i + 1] | split(",") | index("bash") == null' <<<"$omp_argv" >/dev/null \
    || fail "omp-no-bash: Omp reviewer must not receive bash tool: $omp_argv"

  # 2. Replay firstmate#720 incident across all four harnesses: reviewer invokes shell tool.
  for harness_case in "claude:$RR_SONNET" "omp:$RR_GLM" "agy:$RR_GEMINI" "dsh:$RR_DEEPSEEK"; do
    local h_name=${harness_case%%:*}
    local h_model=${harness_case#*:}
    case_dir=$(rr_case "shell-call-$h_name")
    rr_rule "$case_dir" "$h_name=$h_model"
    rr_stub "$case_dir" "$h_name" shell-call
    sha=$(auto_sha "$case_dir" h1)
    pack_dir="$case_dir/direct-pack"
    mkdir -p "$pack_dir"
    printf '# Contract\n' > "$pack_dir/contract.md"
    printf 'diff --git a/a b/a\n' > "$pack_dir/pr.diff"
    printf 'checks ok\n' > "$pack_dir/ci-evidence.md"
    printf 'mandatory now G1\n' > "$pack_dir/dod-items.txt"
    rc=0
    out=$(HOME="$case_dir/home" FM_HOME="$case_dir/home" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
      FM_STATE_OVERRIDE="$case_dir/state" PATH="$case_dir/fakebin:$PATH" \
      "$ROOT/bin/fm-review-runner.py" "$pack_dir" "$AUTO_URL" "$sha" pr.diff "$case_dir/wt" "$h_model" 2>&1) || rc=$?
    expect_code 3 "$rc" "shell-call-$h_name: reviewer invoking shell tool must fail with exit 3: $out"
    assert_contains "$out" "read-only reviewer invoked shell tool(s)" \
      "shell-call-$h_name: stderr must name shell-tool capability violation"
    [ ! -e "$pack_dir/review.md" ] || fail "shell-call-$h_name: rejected shell-calling read must not keep review.md"
  done

  # 3. A Claude Bash attempt that the harness itself blocked as disabled must NOT burn a valid receipt.
  case_dir=$(rr_case shell-blocked-claude)
  rr_rule "$case_dir" "claude=$RR_SONNET"
  rr_stub "$case_dir" claude shell-blocked
  sha=$(auto_sha "$case_dir" h1)
  pack_dir="$case_dir/direct-pack"
  mkdir -p "$pack_dir"
  printf '# Contract\n' > "$pack_dir/contract.md"
  printf 'diff --git a/a b/a\n' > "$pack_dir/pr.diff"
  printf 'checks ok\n' > "$pack_dir/ci-evidence.md"
  printf 'mandatory now G1\n' > "$pack_dir/dod-items.txt"
  rc=0
  out=$(HOME="$case_dir/home" FM_HOME="$case_dir/home" FM_CONFIG_OVERRIDE="$case_dir/home/config" \
    FM_STATE_OVERRIDE="$case_dir/state" PATH="$case_dir/fakebin:$PATH" \
    "$ROOT/bin/fm-review-runner.py" "$pack_dir" "$AUTO_URL" "$sha" pr.diff "$case_dir/wt" "$RR_SONNET" 2>&1) || rc=$?
  expect_code 0 "$rc" "shell-blocked-claude: harness-blocked Bash attempt must not burn valid read-only receipt: $out"
  [ -f "$pack_dir/review.md" ] || fail "shell-blocked-claude: valid read-only review.md must be kept"
  pass "Stage 2 reviewers omit Bash/bash tools, reject executed shell calls across all harnesses, and allow harness-blocked attempts"
}

review_runner_test_cases=(
  test_unset_home_records_the_runner_unavailable_and_reads_nothing
  test_opted_in_home_reads_with_the_tracked_runner_and_merges
  test_off_records_unavailable_and_the_env_runner_wins
  test_a_read_without_the_staged_skill_receipt_leaves_nothing
  test_the_served_model_comes_only_from_one_model_in_the_record
  test_the_staged_skill_and_inputs_are_read_only_and_must_not_change
  test_runner_stages_exact_head_source_and_task_evidence
  test_credential_bearing_proxy_settings_never_reach_the_reader
  test_a_pass_must_grade_every_dod_item
  test_a_tiered_contract_defers_an_item_by_its_stage_too
  test_a_deferred_item_the_contract_does_not_mark_holds_for_main
  test_a_contract_without_dod_ids_is_held_before_any_reader
  test_a_contract_with_a_malformed_item_is_held_before_any_reader
  test_a_malformed_source_holds_even_beside_a_good_one
  test_a_failed_or_unread_legacy_item_holds_beside_a_good_one
  test_a_sole_unreadable_source_holds_naming_its_cause
  test_a_note_with_a_linked_label_is_prose_not_an_item
  test_a_mandatory_items_read_cut_short_holds
  test_agy_and_dsh_readers_verify_receipts_and_served_models
  test_skill_receipt_sha256_is_emitted_verified_and_checked_on_pass
  test_an_unsupported_harness_or_a_missing_skill_launches_nothing
  test_read_only_reviewer_omits_bash_and_rejects_shell_tool_calls
)
fm_test_run_cases "${review_runner_test_cases[@]}" -- "$@"
