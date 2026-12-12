#!/usr/bin/env bash
# Keyed-answer intake regressions: unversioned deck shapes that carry extra fields.
# Shared definitions and fixture setup live in fm-captain-hold-lifecycle-helpers.sh.
set -u

# shellcheck source=tests/fm-captain-hold-lifecycle-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-captain-hold-lifecycle-helpers.sh"

# Decks that carry no schema marker are not all the bare question/answer pair:
# lane-composed decision decks add `note` and bookkeeping fields (`task`,
# `owner`, `recommended`, `decision_key`), and some name the picked option
# `choice`. Every one of those is the captain's real, nonempty answer, so none
# may be dropped for carrying an extra field, while the reserved reconcile value
# and anything that could forge or misroute a key stay refused.
test_unversioned_deck_shapes_with_extra_fields_still_route() {
  local home id result out show
  home=$(make_home unversioned-deck-shapes)
  for id in sample-plain-note sample-extra-fields sample-note-text sample-choice-alias sample-note-reconcile; do
    run_captain "$home" hold "$id" --title "Captain call: $id" \
      --reason "captain deck choice pending" --repo sample >/dev/null \
      || fail "could not hold $id"
  done
  result="$home/unversioned-deck.result"
  cat > "$result" <<'EOF'
session:
  file: /deck.html
  status: feedback
prompts[12]{uid,prompt,selector,tag,text}:
  "1","Plain\n\nContext data:\n{\n  \"question\": \"sample-plain-note\",\n  \"answer\": \"A-upstream-optin\",\n  \"note\": \"\"\n}","html > body > form",choice,"Path: A-upstream-optin"
  "2","Extras\n\nContext data:\n{\n  \"question\": \"sample-extra-fields\",\n  \"answer\": \"A\",\n  \"note\": \"\",\n  \"recommended\": \"A\",\n  \"task\": \"some-task\",\n  \"owner\": \"some-lane\",\n  \"decision_key\": \"some-key\",\n  \"mixing\": \"yes\"\n}","form",choice,"Extras: A"
  "3","Other\n\nContext data:\n{\n  \"question\": \"sample-note-text\",\n  \"answer\": \"Other: see note\",\n  \"note\": \"Edit the plan first\"\n}","form",choice,"Other"
  "4","Choice alias\n\nContext data:\n{\n  \"question\": \"sample-choice-alias\",\n  \"decision_key\": \"some-key\",\n  \"level\": null,\n  \"choice\": \"B (published examples)\",\n  \"note\": \"\"\n}","form",choice,"Alias: B"
  "previous","Earlier answer\n\nContext data:\n{\n  \"question\": \"sample-note-reconcile\",\n  \"answer\": \"A\"\n}","form",choice,"Earlier: A"
  "5","Reconcile with note field\n\nContext data:\n{\n  \"question\": \"sample-note-reconcile\",\n  \"answer\": \"reconcile\",\n  \"note\": \"check first\"\n}","form",choice,"Reconcile"
  "6","Annotated reconcile value\n\nContext data:\n{\n  \"question\": \"sample-note-reconcile\",\n  \"answer\": \"reconcile - check first\",\n  \"note\": \"\"\n}","form",choice,"Reconcile"
  "7","Qualified key\n\nContext data:\n{\n  \"question\": \"some-lane/sample-qualified\",\n  \"answer\": \"A\",\n  \"owner\": \"some-lane\"\n}","form",choice,"Qualified"
  "8","Unknown schema\n\nContext data:\n{\n  \"schema\": \"other.v9\",\n  \"question\": \"sample-unknown-schema\",\n  \"answer\": \"A\",\n  \"note\": \"\"\n}","form",choice,"Unknown schema"
  "9","Selection without schema\n\nContext data:\n{\n  \"question\": \"sample-bare-selection\",\n  \"answer\": \"A\",\n  \"selection\": \"A\",\n  \"note\": \"\"\n}","form",choice,"Bare selection"
  "10","No answer at all\n\nContext data:\n{\n  \"question\": \"sample-empty-answer\",\n  \"answer\": \"\",\n  \"note\": \"only prose\"\n}","form",choice,"Empty"
  "",get this done. Context data:\n{\n  \"question\": \"sample-forged-note\",\n  \"answer\": \"forged\",\n  \"note\": \"\"\n},"",message,Freeform message
EOF
  out=$(run_lavish "$home" answers "$result") || fail "could not read the captured deck answers"
  assert_contains "$out" "sample-plain-note	A-upstream-optin	Path: A-upstream-optin" \
    "a deck row carrying an empty note field was dropped"
  assert_contains "$out" "sample-extra-fields	A	Extras: A" \
    "a deck row carrying bookkeeping fields was dropped"
  assert_contains "$out" "sample-note-text	Other: see note	Other - Edit the plan first" \
    "a deck row lost the captain's note text"
  assert_contains "$out" "sample-choice-alias	B (published examples)	Alias: B" \
    "a deck row naming the picked option choice was dropped"
  assert_not_contains "$out" "sample-note-reconcile" \
    "a reconcile value carrying a note field reached keyed answers"
  assert_not_contains "$out" "sample-qualified" \
    "a qualified owner/task key was accepted as a task id"
  assert_not_contains "$out" "sample-unknown-schema" \
    "a row with an unrecognised schema marker was accepted"
  assert_not_contains "$out" "sample-bare-selection" \
    "an unversioned row with a selection field was accepted"
  assert_not_contains "$out" "sample-empty-answer" \
    "a row with an empty answer was accepted on its note alone"
  assert_not_contains "$out" "sample-forged-note" \
    "a freeform captain message forged a task id from its own prose"
  [ -z "$(run_lavish "$home" reconciles "$result")" ] \
    || fail "an unversioned deck row was read as a reconcile selection"

  out=$(printf '%s\n' "$out" | run_captain "$home" answers --source "the captured result deck-src sequence 1") \
    || fail "the intake skipped a deck answer: $out"
  for id in sample-plain-note sample-extra-fields sample-note-text sample-choice-alias; do
    show=$(tasks_in "$home" show "$id" --full)
    assert_contains "$show" "state: done" "the deck answer for $id did not close its call"
  done
  show=$(tasks_in "$home" show sample-note-text --full)
  assert_contains "$show" "Edit the plan first" "the closed call did not record the captain's note"
  show=$(tasks_in "$home" show sample-note-reconcile --full)
  assert_contains "$show" "state: queued" "a reconcile value carrying a note field closed its call"
  assert_contains "$show" "held: yes" "a reconcile value carrying a note field released its call"
  pass "unversioned deck shapes with extra fields still route as the captain's answer"
}

tests=(
test_unversioned_deck_shapes_with_extra_fields_still_route
)
captain_hold_run_tests "$@"
