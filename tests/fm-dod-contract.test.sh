#!/usr/bin/env bash
# Behavior tests for the review record handoff and the no-mistakes intent: the
# Reviewed task record line that bin/fm-brief.sh --review-of writes and a fresh
# dispatch checks, and the launch instructions that hand a no-mistakes run its
# task contract while the run wrappers forward the task's author models.
# The contract check and pin live in tests/fm-task-delivery-dod.test.sh, and the
# ship-done gate and dispatch verdict cases in tests/fm-dod-lib.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-dod-lib.sh
. "$ROOT/bin/fm-dod-lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-dod-contract)


# A brief that assigns an independent review records the reviewed work's record
# on one line under ## Firstmate spec: the absolute path of the named task's
# brief, or none. The task's brief must exist when the scaffold runs, a charter
# is not a review, and a brief scaffolded without the flag carries no line.
test_review_of_records_the_record_path() {
  local home out rc brief reviewed record count id
  home="$TMP_ROOT/review-of-home"
  mkdir -p "$home/data"
  reviewed="$home/data/reviewed-work"
  mkdir -p "$reviewed"
  printf 'Reviewed work.\n' > "$reviewed/brief.md"
  record="$reviewed/brief.md"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-scout some-proj --scout --review-of reviewed-work >/dev/null 2>&1 \
    || fail "scout --review-of should scaffold"
  brief="$home/data/review-scout/brief.md"
  assert_grep "Reviewed task record: $record" "$brief" \
    "the review brief did not record the reviewed task's brief by absolute path"
  count=$(fm_brief_heading_parse "$brief" "## Firstmate spec" unfenced-body "### Out of scope" | grep -c '^Reviewed task record:') || count=0
  [ "$count" -eq 1 ] || fail "the spec of the review brief holds $count Reviewed task record lines, not one"
  assert_grep "{FIRSTMATE_SPEC}" "$brief" "the record line replaced the Firstmate spec placeholder"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-none some-proj --scout --review-of=none >/dev/null 2>&1 \
    || fail "scout --review-of=none should scaffold"
  assert_grep "Reviewed task record: none" "$home/data/review-none/brief.md" \
    "a review of work with no task record did not say so"

  # A review delivers a report, not a PR, so it is not a ship task.
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-ship some-proj --mode direct-PR --review-of reviewed-work 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a ship brief should refuse --review-of"
  assert_contains "$out" "applies only to scout briefs" "the ship --review-of refusal did not say which kind of brief carries one"

  FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-plain some-proj --scout >/dev/null 2>&1
  assert_no_grep "Reviewed task record:" "$home/data/review-plain/brief.md" \
    "a brief scaffolded without --review-of carries a record line"

  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-missing some-proj --scout --review-of no-such-task 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "--review-of a task without a brief should be refused"
  assert_contains "$out" "brief for task no-such-task" "the missing-brief refusal did not name the task"
  mkdir -p "$home/data/empty-work"
  : > "$home/data/empty-work/brief.md"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-empty some-proj --scout --review-of empty-work 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "--review-of a task with an empty brief should be refused"
  assert_contains "$out" "brief for task empty-work is empty" "the empty-brief refusal did not name the task"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-slash some-proj --scout --review-of '../elsewhere' 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "--review-of a value that is not a task id should be refused"
  out=$(FM_HOME="$home" FM_SECONDMATE_CHARTER=charter "$ROOT/bin/fm-brief.sh" review-charter --secondmate --no-projects --review-of reviewed-work 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a secondmate charter should refuse --review-of"
  out=$(FM_HOME="$home" "$ROOT/bin/fm-brief.sh" review-blank some-proj --scout --review-of '' 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "an empty --review-of value should be refused"
  for id in review-missing review-empty review-slash review-charter review-blank review-ship; do
    [ ! -e "$home/data/$id/brief.md" ] || fail "a refused --review-of scaffold wrote $id"
  done
  pass "fm-brief.sh: --review-of records the reviewed record's absolute path or none, and is refused where it cannot"
}

test_review_of_records_the_record_path

# A finished review brief whose ## Firstmate spec starts with <spec-lines>, with
# an adopted task contract.
fm_test_review_brief() {  # <file> <spec-lines>
  printf '# Task\n\n## Captain'"'"'s intent\nHave the work reviewed.\n\n## Firstmate spec\n%sReport to firstmate.\n\n### Out of scope\nNone.\n' \
    "$2" | fm_test_brief "$1"
}

# A Reviewed task record line makes a brief a review assignment. The dispatch
# verdict refuses one that names a file which cannot be opened, is not an
# absolute path, or disagrees with a second such line; it accepts an openable
# record or none, and does not check a brief that carries no such line.
test_review_record_line_is_refused_unless_it_opens() {
  local brief record out rc
  brief="$TMP_ROOT/review-record-brief.md"
  record="$TMP_ROOT/review-record.md"
  rm -f "$record"
  fm_test_review_brief "$brief" "Reviewed task record: $record
"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail "a review naming a missing record was not refused"
  assert_contains "$out" "Reviewed task record $record is not a readable file" \
    "the refusal did not name the missing record"
  : > "$record"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail "a review naming an empty record was not refused"
  assert_contains "$out" "Reviewed task record $record is empty" \
    "the refusal did not name the empty record"
  printf 'Reviewed work.\n' > "$record"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a review naming an openable record was refused: $out"

  fm_test_review_brief "$brief" "Reviewed task record: none
"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a review of work with no task record was refused: $out"

  fm_test_review_brief "$brief" "Reviewed task record: data/x/brief.md
"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail "a relative record path was not refused"
  assert_contains "$out" "invalid Reviewed task record: data/x/brief.md; it requires an absolute path or none" \
    "the refusal did not name the relative path and what it needs"

  fm_test_review_brief "$brief" "Reviewed task record: $record
Reviewed task record: none
"
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 0 ] || fail "two disagreeing record lines were not refused"
  assert_contains "$out" "conflicting Reviewed task record lines; name one adopted record or none" \
    "the refusal did not name the conflict"

  fm_test_review_brief "$brief" '```
Reviewed task record: data/x/brief.md
```
'
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a fenced example of a record line was read as a directive: $out"

  fm_test_review_brief "$brief" ''
  out=$(fm_brief_dispatch_problems "$brief"); rc=$?
  [ "$rc" -eq 1 ] && [ -z "$out" ] || fail "a brief with no record line was treated as a review: $out"
  pass "a Reviewed task record line is refused unless it opens or says none"
}

test_intent_contract_and_author_model_forwarding() {
  local c6="$TMP_ROOT/c6-calibrated" home="$TMP_ROOT/c6-calibrated/home" wt="$TMP_ROOT/c6-calibrated/wt"
  local alt_state="$TMP_ROOT/c6-calibrated/alt-state" fixture="$TMP_ROOT/c6-calibrated/mem-fixture"
  local brief="$home/data/c6-task/brief.md" out got
  mkdir -p "$home/data/c6-task" "$home/state" "$home/config" "$alt_state" "$fixture"
  fm_git_init_commit "$wt"
  fm_test_brief "$brief" <<EOF
# Task
## Captain's intent
Keep the badge green without weakening guards.
## Firstmate spec
### Out of scope
- Do not redesign billing.
### Implementation
Update badge check.
# Definition of done
EOF

  out=$(FM_HOME="$home" fm_dod_block no-mistakes c6-task fm/c6-task none '' '' "$brief") \
    || fail 'C6: fm_dod_block no-mistakes must collapse to direct-PR'
  assert_contains "$out" 'Delivery contract: mode=direct-PR' \
    'C6: legacy mode=no-mistakes must collapse to Delivery contract: mode=direct-PR'
  out=$(FM_HOME="$home" fm_dod_block direct-PR c6-task fm/c6-task none '' '' "$brief") \
    || fail 'C6: fm_dod_block direct-PR failed'
  assert_contains "$out" 'Delivery contract: mode=direct-PR' \
    'C6: direct-PR block must declare mode=direct-PR'
  assert_not_contains "$out" '--verification-plan' \
    'C6: worker launch instructions still pass a separate verification plan'

  # C6 wrapper forwarding: meta + reachable launch-models + control-relaunch.meta-prior.
  printf 'kind=ship\nworktree=%s\nmodel=claude-opus-4-6\nspawn_gen=gen-cur\n' "$wt" \
    > "$home/state/c6-task.meta"
  printf 'gen-old\t\tmistral-old\ngen-prev\t\tgpt-5.2-codex\ngen-cur\tgen-prev\tclaude-opus-4-6\n' \
    > "$home/state/c6-task.launch-models"
  printf 'model=gemini-2.5-pro\n' > "$home/state/c6-task.control-relaunch.meta-prior"

  # 1. fm-duration.py run resolves owning home from FM_DURATION_HOME (without FM_HOME) + FM_TASK_ID.
  got=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u NM_AUTHOR_MODELS \
    FM_DURATION_HOME="$home" FM_TASK_ID=c6-task FM_DURATION_FILE=off \
    python3 "$ROOT/bin/fm-duration.py" run c6.env -- \
    python3 -c 'import os; print(os.environ.get("NM_AUTHOR_MODELS", ""))') \
    || fail 'C6: fm-duration.py run under FM_DURATION_HOME failed'
  python3 - "$got" <<'PY' || fail "C6: unexpected NM_AUTHOR_MODELS from fm-duration.py: $got"
import json, sys
models = json.loads(sys.argv[1])
assert models == ["claude-opus-4-6", "gpt-5.2-codex", "gemini-2.5-pro"], models
PY

  # 2. fm-duration.py merges with inherited NM_AUTHOR_MODELS and respects FM_STATE_OVERRIDE.
  printf 'kind=ship\nworktree=%s\nmodel=kimi-k2.5\nspawn_gen=gen-alt\n' "$wt" > "$alt_state/c6-alt.meta"
  printf 'gen-alt\t\tdeepseek-v3\n' > "$alt_state/c6-alt.launch-models"
  got=$(env -u FM_DURATION_HOME FM_TASK_ID=c6-alt \
    FM_HOME="$home" FM_STATE_OVERRIDE="$alt_state" FM_DURATION_FILE=off \
    NM_AUTHOR_MODELS='["grok-4","deepseek-v3"]' \
    python3 "$ROOT/bin/fm-duration.py" run c6.merge -- \
    python3 -c 'import os; print(os.environ.get("NM_AUTHOR_MODELS", ""))') \
    || fail 'C6: fm-duration.py FM_STATE_OVERRIDE merge failed'
  python3 - "$got" <<'PY' || fail "C6: unexpected merged NM_AUTHOR_MODELS: $got"
import json, sys
models = json.loads(sys.argv[1])
assert models == ["grok-4", "deepseek-v3", "kimi-k2.5"], models
PY
  printf 'kind=ship\nworktree=%s\nmodel=kimi-k2.5\n' "$wt" > "$alt_state/_c6-inbox.meta"
  got=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u NM_AUTHOR_MODELS FM_DURATION_HOME="$home" FM_TASK_ID=_c6-inbox \
    FM_TASK_INBOX="$alt_state/_c6-inbox.inbox" FM_DURATION_FILE=off python3 "$ROOT/bin/fm-duration.py" run c6.inbox -- \
    python3 -c 'import os; print(os.environ.get("NM_AUTHOR_MODELS", ""))') || fail 'C6: FM_TASK_INBOX resolution run failed'
  [ "$got" = '["kimi-k2.5"]' ] || fail "C6: worker state from FM_TASK_INBOX and a _-leading task id not resolved: $got"

  # 3. fm-mem-guard.sh run exports NM_AUTHOR_MODELS under FM_DURATION_HOME + FM_TASK_ID (without FM_HOME).
  local gib=$((1024 * 1024 * 1024))
  printf '%s\n1\ntotal = 3072.00M used = 1565.88M free = 1506.12M\n' "$((32 * gib))" > "$fixture/sysctl"
  printf 'Mach Virtual Memory Statistics: (page size of 16384 bytes)\nPages free: 1000.\nPages speculative: 100.\nAnonymous pages: 1048576.\nFile-backed pages: %s.\nPages purgeable: 100.\nPages occupied by compressor: 32768.\n' \
    "$((8 * gib / 16384 - 1100))" > "$fixture/vm_stat"
  printf '[{"pid":101,"ppid":1,"comm":"init","started":"start-101","rss_bytes":1000000,"fleet":false,"run":null}]\n' > "$fixture/processes.json"
  mkdir -p "$c6/guard-root/bin" "$c6/guard-root/state"
  ln -s "$ROOT"/bin/* "$c6/guard-root/bin/"
  got=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u NM_AUTHOR_MODELS \
    FM_DURATION_HOME="$home" FM_TASK_ID=c6-task FM_MEMORY_FIXTURE_DIR="$fixture" \
    bash "$c6/guard-root/bin/fm-mem-guard.sh" run -- \
    python3 -c 'import os; print(os.environ.get("NM_AUTHOR_MODELS", ""))') \
    || fail 'C6: fm-mem-guard.sh run under FM_DURATION_HOME failed'
  [ -s "$c6/guard-root/state/memory-readings.jsonl" ] || fail 'C6: memory reading must land in the fixture root, not the checkout'
  python3 - "$got" <<'PY' || fail "C6: unexpected NM_AUTHOR_MODELS from fm-mem-guard.sh: $got"
import json, sys
models = json.loads(sys.argv[1])
assert models == ["claude-opus-4-6", "gpt-5.2-codex", "gemini-2.5-pro"], models
PY
  pass "no-mistakes runs receive the task contract as intent and wrappers forward NM_AUTHOR_MODELS"
}

# A contract section ends at the next top-level heading, ATX (indented up to
# three spaces or not) or setext, so an Exit line or bullet in a later section
# neither overrides a pending review nor counts as a criterion.
test_contract_sections_end_at_a_top_level_heading() {
  local dir="$TMP_ROOT/section-end" out suffix
  mkdir -p "$dir"
  fm_test_contract "$dir/base.md"
  out=$(fm_contract_problems "$dir/base.md") && fail "the example contract was refused: $out"
  for suffix in '\n# Appendix\n\n- Exit: pass\n' '\n  # Appendix\n\n- Exit: pass\n' '\nAppendix\n========\n\n- Exit: pass\n'; do
    awk '/^- Exit and basis:/ { print "- Exit and basis: pending"; next } { print }' "$dir/base.md" > "$dir/pending.md"
    printf '%b' "$suffix" >> "$dir/pending.md"
    out=$(fm_contract_problems "$dir/pending.md") || fail "a later Exit overrode a pending review: $suffix"
    assert_contains "$out" "its Exit is pending" "a later top-level section hid the pending Exit"
  done
  for suffix in '# Appendix' '   # Appendix' 'Appendix\n==='; do
    awk -v h="$suffix" '/^## How/ { print h; print ""; print "- Unrelated bullet"; print "" } { print }' "$dir/base.md" > "$dir/after-dod.md"
    out=$(fm_contract_problems "$dir/after-dod.md") && fail "a bullet after a top-level heading was read as a criterion: $out"
  done
  pass "contract sections end at ATX and setext top-level headings"
}

# A top-level card indented up to three spaces is still a criterion and needs
# its ID and tier; a nested bullet under a card is not one.
test_indented_top_level_card_needs_id_and_tier() {
  local dir="$TMP_ROOT/indented-card" out
  mkdir -p "$dir"
  fm_test_contract "$dir/base.md"
  awk '/^- \*\*C2\*\*/ { in_card = 1; print " " $0; next } in_card && /^  / { print " " $0; next } { in_card = 0; print }' "$dir/base.md" > "$dir/indented.md"
  sed 's/ \*(mandatory)\*$//' "$dir/indented.md" > "$dir/untiered.md"
  out=$(fm_contract_problems "$dir/untiered.md") || fail "an indented card without a tier was accepted"
  assert_contains "$out" "has no tier" "the indented untiered card was not named"
  out=$(fm_contract_problems "$dir/indented.md") && fail "an indented, tiered card was refused: $out"
  awk '/^### Output selection$/ { print; print ""; print "- Problem: export tickets."; print ""; print "Paragraph ending the list."; print "   - Deliver the report"; next } { print }' "$dir/base.md" > "$dir/after-paragraph.md"
  out=$(fm_contract_problems "$dir/after-paragraph.md") || fail "an indented card after a list-ending paragraph was skipped"
  assert_contains "$out" "bullet \"- Deliver the report\" has no ID or tier" "the card after a list-ending paragraph was not refused"
  awk '/^### Output selection$/ { print; print ""; print "- Problem: export tickets."; print ""; print "```"; print "example"; print "```"; print "   - Deliver the report"; next } { print }' "$dir/base.md" > "$dir/after-fence.md"
  out=$(fm_contract_problems "$dir/after-fence.md") || fail "an indented card after a top-level fence was skipped"
  assert_contains "$out" "bullet \"- Deliver the report\" has no ID or tier" "the card after a top-level fence was not refused"
  awk '/^- \*\*C2\*\*/ { print; print "  - Verify: run the report"; print "and check the result."; print "  - Evidence: output log"; next } { print }' "$dir/base.md" > "$dir/lazy.md"
  out=$(fm_contract_problems "$dir/lazy.md") && fail "a lazy continuation ended the list and made a detail a criterion: $out"
  awk '/^- \*\*C2\*\*/ { print; print "  - nested detail without an ID"; next } { print }' "$dir/base.md" > "$dir/nested.md"
  out=$(fm_contract_problems "$dir/nested.md") && fail "a nested bullet was read as a criterion: $out"
  pass "indented top-level criterion cards are validated and nested bullets are not criteria"
}

test_export_gate_refuses_incomplete_or_missing_checker() {
  local dir="$TMP_ROOT/export-gate" out
  mkdir -p "$dir"
  fm_test_contract "$dir/valid.md"
  out=$(fm_contract_problems "$dir/valid.md") && fail "valid export contract was refused: $out"
  awk '!/^  - Edge\/negative:/' "$dir/valid.md" > "$dir/no-edge.md"
  out=$(fm_contract_problems "$dir/no-edge.md") || fail "contract missing Edge/negative passed export gate"
  assert_contains "$out" "check_contract.py --stage export failed" "export gate failure did not name check_contract.py"
  mkdir -p "$dir/no-checker/bin"
  ln -s "$ROOT"/bin/*.sh "$dir/no-checker/bin/"
  rm -f "$dir/no-checker/bin/fm-dod-lib.sh"
  cp "$ROOT/bin/fm-dod-lib.sh" "$dir/no-checker/bin/fm-dod-lib.sh"
  out=$(bash -c '. "$1"; fm_contract_problems "$2"' _ "$dir/no-checker/bin/fm-dod-lib.sh" "$dir/valid.md" 2>&1) || fail "missing check_contract.py did not fail closed"
  assert_contains "$out" "check_contract.py is missing" "missing checker failure did not name check_contract.py"
  assert_not_contains "$out" "command not found" "missing checker test hit missing helper functions: $out"
  # Project-relative input referents resolve against the supplied repo-root even when invoked outside it.
  mkdir -p "$dir/other-repo/fixtures" "$dir/outside"
  printf '{}\n' > "$dir/other-repo/fixtures/tickets.json"
  awk '/^## Blockers$/ { skip = 1; next } skip && /^## / { skip = 0 } !skip { print }' "$dir/valid.md" > "$dir/rel-input.md"
  out=$(cd "$dir/outside" && fm_contract_problems "$dir/rel-input.md" "$dir/other-repo") && fail "project-relative referent failed when repo-root was supplied: $out"
  # Checking a snapshot copy with logical-path preserves predecessor sibling checks (POST_PASS_REENTRY).
  mkdir -p "$dir/reentry"
  fm_test_contract "$dir/reentry/contract-r1.md"
  fm_test_contract "$dir/reentry/contract.md"
  awk '/^- Exit and basis:/ { print "- Amendment: A-1 approved by owner"; print; next } { print }' "$dir/reentry/contract.md" > "$dir/reentry/amended.md"
  mv "$dir/reentry/amended.md" "$dir/reentry/contract.md"
  cp "$dir/reentry/contract.md" "$dir/reentry/.contract-snapshot.1"
  out=$(fm_contract_problems "$dir/reentry/.contract-snapshot.1" "" "$dir/reentry/contract.md") && fail "amended contract snapshot with passed predecessor was refused: $out"
  fm_test_contract "$dir/reentry/.contract-snapshot.2"
  out=$(fm_contract_problems "$dir/reentry/.contract-snapshot.2" "" "$dir/reentry/contract.md") || fail "unamended snapshot with passed predecessor bypassed POST_PASS_REENTRY"
  assert_contains "$out" "POST_PASS_REENTRY" "unamended snapshot did not report POST_PASS_REENTRY: $out"
  pass "check_contract.py --stage export gate refuses missing fields, honors repo-root and snapshot logical-path, and fails closed when checker is absent"
}

test_review_record_line_is_refused_unless_it_opens
test_intent_contract_and_author_model_forwarding
test_contract_sections_end_at_a_top_level_heading
test_indented_top_level_card_needs_id_and_tier
test_export_gate_refuses_incomplete_or_missing_checker

echo "all fm-dod-contract tests passed"
