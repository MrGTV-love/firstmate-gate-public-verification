#!/usr/bin/env bash
# Behavior tests for the brief checks a fresh bin/fm-spawn.sh runs before any
# endpoint exists: the task acceptance contract the brief's contract= line
# names, its pin in the task record, and the Reviewed task
# record line of a review brief. The delivery mode, promotion, and forge cases
# live in tests/fm-task-delivery.test.sh; shared fixtures are in
# tests/fm-task-delivery-helpers.sh.
set -u

# shellcheck source=tests/fm-task-delivery-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-task-delivery-helpers.sh"
# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"


# A fresh ship or scout spawn reads three facts from the contract its brief's
# contract= line names - each criterion's ID, its tier, and an Exit line that is
# not pending - and refuses a contract missing any of them, naming the fact. The
# define-done-and-grading skill's own example contract is accepted.
test_spawn_refuses_a_contract_missing_a_fact() {
  local rec home proj fakebin out id brief contract events kind
  rec=$(make_home contractgate)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  events="$TMP_ROOT/contract-guard-events.jsonl"
  for kind in ship scout; do
    id=contract-$kind
    if [ "$kind" = ship ]; then
      FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
    else
      FM_HOME="$home" "$BRIEF" "$id" proj --scout >/dev/null 2>&1 || fail "scout brief should scaffold"
    fi
    brief="$home/data/$id/brief.md"
    contract="$home/data/$id/contract.md"
    fill_task_subsections "$brief" "Fix the thing." "Keep it small."
    assert_grep "contract=$contract" "$brief" "the $kind scaffold did not name its contract"
    spawn_contract() {
      rm -f "$home/data/$id/launch-brief.md"
      if [ "$kind" = ship ]; then
        out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
      else
        out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
      fi
    }

    # The scaffolded template is not an adopted contract yet.
    spawn_contract
    assert_contains "$out" "contract $contract: no criterion under ## Definition Of Done" "the $kind template's empty criteria were not refused"
    assert_contains "$out" "contract $contract: its Exit is pending" "the $kind template's pending Exit was not refused"
    assert_absent "$home/data/$id/launch-brief.md" "a $kind with an unadopted contract was launched"

    fm_test_contract "$contract"
    spawn_contract
    assert_not_contains "$out" "contract $contract" "the skill's example contract was refused for a $kind"
    assert_present "$home/data/$id/launch-brief.md" "a $kind with the skill's example contract did not get past the check"

    fm_test_contract "$contract"
    awk '/^- Exit and basis:/ { print "- Exit and basis: pending — review not run yet"; next } { print }' "$contract" > "$contract.new"
    mv "$contract.new" "$contract"
    spawn_contract
    assert_contains "$out" "contract $contract: its Exit is pending" "a pending Exit was not refused for a $kind"
    assert_absent "$home/data/$id/launch-brief.md" "a $kind whose contract Exit is pending was launched"

    fm_test_contract "$contract"
    awk '/^- Exit and basis:/ { print "- Exit and basis: pending"; next } { print }' "$contract" > "$contract.new"
    printf '\n# Appendix\n\n- Exit: pass\n' >> "$contract.new"
    mv "$contract.new" "$contract"
    spawn_contract
    assert_contains "$out" "contract $contract: its Exit is pending" "an Exit line in a later top-level section overrode a pending review for a $kind"

    fm_test_contract "$contract"
    awk '/^- Exit and basis:/ { print "- Exit and basis: pending"; next } { print }' "$contract" > "$contract.new"
    printf '\n  # Appendix\n\n- Exit: pass\n- Unrelated bullet\n' >> "$contract.new"
    mv "$contract.new" "$contract"
    spawn_contract
    assert_contains "$out" "contract $contract: its Exit is pending" "an Exit line after an indented top-level heading overrode a pending review for a $kind"
    assert_not_contains "$out" "Unrelated bullet" "a bullet after an indented top-level heading was read as a criterion for a $kind"

    fm_test_contract "$TMP_ROOT/shared-$id/contracts/shared.md"
    mkdir -p "$home/data/contracts"
    cp "$TMP_ROOT/shared-$id/contracts/shared.md" "$home/data/contracts/shared.md"
    cp "$brief" "$brief.saved"
    sed "s|^contract=.*|contract=$home/data/contracts/shared.md|" "$brief.saved" > "$brief"
    spawn_contract
    assert_contains "$out" "is outside the task directory" "a contract in another task's data directory was not refused for a $kind"
    mv "$brief.saved" "$brief"

    fm_test_contract "$contract"
    awk '!/^- Exit and basis:/' "$contract" > "$contract.new"
    mv "$contract.new" "$contract"
    spawn_contract
    assert_contains "$out" "contract $contract: no Exit line under ## Contract Review" "a missing Exit line was not refused for a $kind"

    fm_test_contract "$contract"
    awk '/^- \*\*C2\*\*/ { sub(/ \*\(mandatory\)\*$/, "") } { print }' "$contract" > "$contract.new"
    mv "$contract.new" "$contract"
    spawn_contract
    assert_contains "$out" "contract $contract: criterion C2 has no tier" "a criterion without a tier was not refused for a $kind"
    assert_absent "$home/data/$id/launch-brief.md" "a $kind whose contract has an untiered criterion was launched"

    fm_test_contract "$contract"
    awk '/^- \*\*C3\*\*/ { sub(/\*\*C3\*\*/, "**C2**") } { print }' "$contract" > "$contract.new"
    mv "$contract.new" "$contract"
    spawn_contract
    assert_contains "$out" "contract $contract: criterion ID C2 is duplicated" "a duplicate criterion ID was not refused for a $kind"
    assert_absent "$home/data/$id/launch-brief.md" "a $kind whose contract duplicates an ID was launched"

    fm_test_contract "$contract"
    awk '/^- \*\*C2\*\*/ { sub(/\*\*C2\*\* /, "") } { print }' "$contract" > "$contract.new"
    mv "$contract.new" "$contract"
    spawn_contract
    assert_contains "$out" "has no ID" "a tiered criterion without an ID was not refused for a $kind"
    assert_absent "$home/data/$id/launch-brief.md" "a $kind whose contract has a criterion without an ID was launched"

    fm_test_contract "$contract"
    awk '/^### Input rejection$/ { print; print ""; print "- Deliver the requested report"; next } { print }' "$contract" > "$contract.new"
    mv "$contract.new" "$contract"
    spawn_contract
    assert_contains "$out" "has no ID or tier" "a bullet with neither an ID nor a tier was not refused for a $kind"
    assert_absent "$home/data/$id/launch-brief.md" "a $kind whose contract has a bullet with no ID or tier was launched"

    fm_test_contract "$contract"
    awk '/^- \*\*U1\*\*/ { print "- Deliver the requested report"; next } { print }' "$contract" > "$contract.new"
    mv "$contract.new" "$contract"
    spawn_contract
    assert_contains "$out" "bullet \"- Deliver the requested report\" has no ID or tier" "an unlabelled first bullet under User Outcome Achieved was taken as framing for a $kind"
    assert_absent "$home/data/$id/launch-brief.md" "a $kind whose first criterion has no ID or tier was launched"

    fm_test_contract "$contract"
    awk '/^- Scope:/ { print "- **Scope:** fixture export only."; print "- **Stage**: build."; print "- Deliverables: `out/archive.json`"; next } { print }' "$contract" > "$contract.new"
    mv "$contract.new" "$contract"
    spawn_contract
    assert_not_contains "$out" "contract $contract" "labelled framing bullets were refused for a $kind"
    assert_present "$home/data/$id/launch-brief.md" "a $kind with labelled framing bullets did not get past the check"

    fm_test_contract "$TMP_ROOT/outside-$id.md"
    cp "$brief" "$brief.saved"
    sed "s|^contract=.*|contract=$TMP_ROOT/outside-$id.md|" "$brief.saved" > "$brief"
    spawn_contract
    assert_contains "$out" "is outside the task directory" "a contract outside data/ was not refused for a $kind"
    assert_absent "$home/data/$id/launch-brief.md" "a $kind whose contract is outside data/ was launched"
    mv "$brief.saved" "$brief"

    awk '!/^contract=/' "$brief" > "$brief.new"
    mv "$brief.new" "$brief"
    fm_test_contract "$contract"
    spawn_contract
    assert_contains "$out" "names no contract=<absolute path>" "a $kind brief naming no contract was not refused"
    assert_absent "$home/data/$id/launch-brief.md" "a $kind brief naming no contract was launched"
  done
  jq -e 'select(.guard == "spawn-brief-contract" and .decision == "deny")' "$events" >/dev/null \
    || fail "the contract refusal emitted no deny event"
  jq -e 'select(.guard == "spawn-brief-contract" and .decision == "allow")' "$events" >/dev/null \
    || fail "an accepted contract emitted no allow event"
  pass "fm-spawn: a contract missing a criterion ID, a tier or a non-pending Exit is refused, and the skill's example is accepted"
}

# An accepted spawn pins the contract it consumed in the task record as
# contract=<path>@<sha256>, and a no-mistakes ship's launch brief hands that
# file to the pipeline as its --intent.
test_spawn_pins_the_adopted_contract_in_task_metadata() {
  local kind home project wt fakebin id contract sha out launch
  local -a args
  for kind in ship scout; do
    home="$TMP_ROOT/pin-$kind/home"
    project="$TMP_ROOT/pin-$kind/project"
    wt="$TMP_ROOT/pin-$kind/wt"
    id="pin-$kind"
    fm_test_spawn_home "$home" claude
    fakebin=$(make_spawn_fakebin "$TMP_ROOT/pin-$kind/fake" claude)
    fm_git_worktree "$project" "$wt" "wt-$kind"
    contract="$home/data/$id/contract.md"
    mkdir -p "$home/data/$id"
    {
      printf "# Task\n## Captain's intent\nExport every fixture ticket.\n\n## Firstmate spec\nExercise the contract pin.\n"
      [ "$kind" = scout ] || printf '\n# Definition of done\nDelivery contract: mode=no-mistakes\n'
      fm_test_contract_section "$contract"
    } > "$home/data/$id/brief.md"
    fm_test_contract "$contract"
    if [ "$kind" = ship ]; then args=(--mode no-mistakes --yolo off); else args=(--scout); fi
    out=$(FM_BACKEND=tmux fm_test_run_spawn "$home" "$wt" "$fakebin" "$id" "$project" "${args[@]}") \
      || fail "a $kind with an adopted contract did not spawn: $out"
    sha=$(shasum -a 256 "$contract" | awk '{ print $1 }')
    assert_grep "contract=$contract@$sha" "$home/state/$id.meta" "the $kind task record did not pin its contract's sha256"
    if [ "$kind" = ship ]; then
      launch=$(cat "$home/data/$id/launch-brief.md")
      assert_not_contains "$launch" "--verification-plan" "the launch brief still builds a separate verification plan"
      assert_not_contains "$launch" "# Current no-mistakes intent contract" "the launch brief still carries the retired no-mistakes intent overlay"
    fi
  done
  pass "fm-spawn: the adopted contract is pinned by sha256 without the retired no-mistakes intent overlay"
}

# The contract= line counts only unfenced inside the task Definition Of Done
# section; the same line in the intent, in fenced text, or after the section is
# ignored. A relative path or two lines naming different contracts are refused
# rather than guessed.
test_contract_line_counts_only_inside_the_task_section() {
  local rec home proj fakebin out id brief contract
  rec=$(make_home contractscope)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  id='contract-scope'
  FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
  brief="$home/data/$id/brief.md"
  contract="$home/data/$id/adopted.md"
  fm_test_contract "$contract"
  fill_task_subsections "$brief" $'Fix the thing.\ncontract='"$contract" \
    $'Keep it small.\n```\n## Definition Of Done (task)\ncontract='"$contract"$'\n```'
  awk -v c="$home/data/$id/contract.md" '$0 == "contract=" c { next } { print }' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  printf '\n## Notes\ncontract=%s\n' "$contract" >> "$brief"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "names no contract=<absolute path>" "a contract line outside the task section acted as the brief's contract"
  assert_absent "$home/data/$id/launch-brief.md" "a brief whose only contract lines sit outside the task section was launched"

  awk -v c="$contract" '{ print } $0 == "## Definition Of Done (task)" { print "contract=" c }' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_not_contains "$out" "cannot be dispatched" "a contract line inside the task section was not the brief's contract"
  assert_present "$home/data/$id/launch-brief.md" "a brief naming its contract inside the task section did not get past the check"

  awk '{ print } $0 == "## Definition Of Done (task)" { print "contract=data/other.md" }' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "conflicting contract= lines in ## Definition Of Done (task); name one adopted contract" "two contract lines naming different files were not refused"

  awk -v c="$contract" '$0 == "contract=" c { next } { print }' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
  assert_contains "$out" "invalid contract=data/other.md; it requires an absolute path" "a relative contract line was not refused"
  pass "fm-spawn: only an unfenced contract= line inside the task section names the contract, and a relative or conflicting one is refused"
}

# A brief that carries a Reviewed task record line is a review assignment. A
# fresh spawn refuses it while the line names a file that cannot be opened, is
# not an absolute path, or disagrees with a second such line, and dispatches it
# once the record opens or the line says none.
test_spawn_refuses_a_review_whose_record_cannot_be_opened() {
  local rec home proj fakebin out id brief record events
  rec=$(make_home reviewgate)
  IFS='|' read -r home proj fakebin <<EOF
$rec
EOF
  record="$home/data/reviewed-work/brief.md"
  mkdir -p "${record%/*}"
  # tests/lib.sh sends every guard event to one shared log; this case reads its own.
  events="$TMP_ROOT/reviewgate-guard-events.jsonl"
  printf '# Task\n\n## Firstmate spec\nBuild it.\n' > "$record"

  scaffold_review() {  # <id> <review-of value>
    FM_HOME="$home" "$BRIEF" "$1" proj --scout --review-of "$2" >/dev/null 2>&1 || fail "review brief $1 should scaffold"
    fill_task_subsections "$home/data/$1/brief.md" "Have the work reviewed." "Report to firstmate."
    fill_whole_dod "$home/data/$1/brief.md"
  }

  id=review-gone
  scaffold_review "$id" reviewed-work
  rm -f "$record"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_contains "$out" "Reviewed task record $record is not a readable file" "a review of a deleted record was not refused"
  assert_contains "$out" "bin/fm-brief.sh <task> <repo> --review-of" "the refusal did not name the repair"
  assert_absent "$home/data/$id/launch-brief.md" "a review that could not open its record was launched"

  : > "$record"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_contains "$out" "Reviewed task record $record is empty" "an empty record was not refused"

  printf '# Task\n\n## Firstmate spec\nBuild it.\n' > "$record"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_not_contains "$out" "Reviewed task record" "a review naming an openable record was refused"
  assert_grep "Reviewed task record: $record" "$home/data/$id/launch-brief.md" "the launch brief lost the record line"

  id=review-relative
  scaffold_review "$id" reviewed-work
  brief="$home/data/$id/brief.md"
  awk -v line="Reviewed task record: data/reviewed-work/brief.md" '/^Reviewed task record:/ { print line; next } { print }' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_contains "$out" "invalid Reviewed task record: data/reviewed-work/brief.md; it requires an absolute path or none" \
    "a relative record path was not refused"

  id=review-twins
  scaffold_review "$id" reviewed-work
  brief="$home/data/$id/brief.md"
  awk '/^Reviewed task record:/ && !done { print; print "Reviewed task record: none"; done = 1; next } { print }' "$brief" > "$brief.new"
  mv "$brief.new" "$brief"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_contains "$out" "conflicting Reviewed task record lines; name one adopted record or none" \
    "two disagreeing record lines were not refused"

  id=review-none
  scaffold_review "$id" none
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_not_contains "$out" "Reviewed task record" "a review of work with no task record was refused"
  assert_grep "Reviewed task record: none" "$home/data/$id/launch-brief.md" "the launch brief lost the none line"

  id=review-plain
  FM_HOME="$home" "$BRIEF" "$id" proj --scout >/dev/null 2>&1 || fail "plain scout brief should scaffold"
  fill_task_subsections "$home/data/$id/brief.md" "Find the cause." "Report only."
  fill_whole_dod "$home/data/$id/brief.md"
  out=$(FM_GUARD_EVENT_LOG="$events" run_spawn "$home" "$fakebin" "$id" "$proj" claude --scout)
  assert_not_contains "$out" "Reviewed task record" "a brief with no record line was treated as a review"

  # The refusal is its own guard decision, and it is never attributed to the
  # placeholder guard: one event per decision, on its own id.
  [ -f "$events" ] || fail "the spawn brief guards wrote no events"
  jq -e 'select(.guard == "spawn-brief-review-record" and .decision == "deny")' "$events" >/dev/null \
    || fail "the review-record refusal emitted no deny event"
  jq -e 'select(.guard == "spawn-brief-review-record" and .decision == "allow")' "$events" >/dev/null \
    || fail "an accepted review emitted no allow event for the review-record guard"
  if jq -e 'select(.guard == "spawn-brief-placeholders" and .decision == "deny")' "$events" >/dev/null; then
    fail "a review-record refusal was attributed to the placeholder guard"
  fi
  pass "fm-spawn: a review brief is refused while its record cannot be opened and dispatched once it can"
}

test_spawn_refuses_a_contract_missing_a_fact
test_spawn_pins_the_adopted_contract_in_task_metadata
test_contract_line_counts_only_inside_the_task_section
test_spawn_refuses_a_review_whose_record_cannot_be_opened

echo "# all fm-task-delivery-dod tests passed"
