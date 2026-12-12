#!/usr/bin/env bash
# bin/fm-pr-auto-review.py's review pack and served-model rules: the pack carries
# target.md and records.md, and every served model is recorded and judged, with no
# hold for a read that names no model.
# The other automatic-review cases live in tests/fm-pr-merge.test.sh.
# Shared fixtures: tests/fm-pr-merge-helpers.sh.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

test_auto_review_pack_carries_the_target_and_the_records() {
  local case_dir pack
  case_dir=$(auto_case pack-target)
  # A body with the shapes a summary would lose: blank lines, markdown, quotes, a trailing space and non-ASCII text.
  # shellcheck disable=SC2016 # The backticks and dollar sign are literal body text.
  printf '%s\n' '## Why' '' 'Owner-approved "defaults" change; see `docs/x.md`.  ' '' '- item <one> & $two' 'Résumé — done.' > "$case_dir/body.txt"
  jq --arg body "$(cat "$case_dir/body.txt")" '.title = "fix(bin): pack fixture" | .body = $body' "$case_dir/github-view.json" > "$case_dir/v" \
    && mv "$case_dir/v" "$case_dir/github-view.json"
  printf '%s\n' '# Records' 'Main 101: run the suite again.' 'Receipt: tests 42/42 passed.' > "$case_dir/home/data/task-x1/records.md"
  auto_step "$case_dir"; auto_wait "$case_dir"
  pack="$case_dir/state/.pr-auto-review/task-x1.d/$(auto_sha "$case_dir" h1 | cut -c1-12)-$(auto_slug "$AUTO_SONNET")"
  [ -f "$pack/target.md" ] || fail "pack-target: the pack has no target.md"
  python3 - "$pack/target.md" "$case_dir/github-view.json" "$AUTO_URL" <<'PY_CHECK' || fail "pack-target: target.md does not carry the target verbatim: $(cat "$pack/target.md")"
import json, sys
target = open(sys.argv[1], encoding="utf-8").read()
view = json.load(open(sys.argv[2], encoding="utf-8"))
for needed in (sys.argv[3], view["headRefOid"], view["baseRefName"], view["baseRefOid"], view["title"]):
    assert needed in target, needed
assert target.endswith("(verbatim)\n\n" + view["body"] + "\n"), "body is not verbatim"
PY_CHECK
  cmp -s "$case_dir/home/data/task-x1/records.md" "$pack/records.md" || fail "pack-target: records.md is not a byte copy of data/task-x1/records.md"
  case_dir=$(auto_case pack-no-records)
  auto_step "$case_dir"; auto_wait "$case_dir"
  pack="$case_dir/state/.pr-auto-review/task-x1.d/$(auto_sha "$case_dir" h1 | cut -c1-12)-$(auto_slug "$AUTO_SONNET")"
  [ -f "$pack/target.md" ] || fail "pack-no-records: the pack has no target.md"
  [ ! -e "$pack/records.md" ] || fail "pack-no-records: a pack must not invent records.md"
  pass "every review pack carries target.md with the PR body verbatim at the reviewed head, and a copy of records.md when the task has one"
}

test_auto_review_trusts_only_a_structured_served_model() {
  local mode case_dir
  # No exact 'served-model:' line names no model: that read is unusable, never a hold, and the next model is asked.
  for mode in no-served bad-served prose-only; do
    case_dir=$(auto_case "served-$mode")
    auto_mode "$case_dir" "$AUTO_SONNET" "$mode"
    auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
    expect_code "$AUTO_SONNET,$AUTO_DEEPSEEK" "$(auto_runner_models "$case_dir")" "served-$mode: the next eligible model must be asked"
    expect_code 1 "$(auto_reviews "$case_dir")" "served-$mode: only the read that names its model is recorded"
    expect_code "$AUTO_DEEPSEEK" "$(jq -r 'select(.kind == "review") | .reader_model' "$case_dir/state/review-records.jsonl")" \
      "served-$mode: the recorded reader is the model that served"
    expect_code 1 "$(auto_merges "$case_dir")" "served-$mode: the named read's PASS merges"
    expect_code 0 "$(auto_count 'served-model-unknown' "$case_dir/state/.wake-queue")" "served-$mode: Main must not be woken"
    auto_dump "$case_dir" "G2/G3 served model: $mode"
  done
  # Two served models, both outside the author's family: each is recorded as its own row and the PASS merges.
  case_dir=$(auto_case served-two)
  auto_mode "$case_dir" "$AUTO_SONNET" two-served
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_SONNET,$AUTO_DEEPSEEK" "$(jq -r 'select(.kind == "review") | .reader_model' "$case_dir/state/review-records.jsonl" | paste -sd, -)" \
    "served-two: every served model must be recorded"
  expect_code 1 "$(auto_calls "$case_dir")" "served-two: one read covers the head"
  expect_code 1 "$(auto_merges "$case_dir")" "served-two: an independent mixed read merges"
  auto_step "$case_dir"
  expect_code 2 "$(auto_reviews "$case_dir")" "served-two: a repeat pass records no served model twice"
  # A second served model sharing the author's family makes the read count toward nothing: the next model is asked.
  case_dir=$(auto_case served-two-same)
  auto_mode "$case_dir" "$AUTO_SONNET" two-served-same
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_count "\"reader_model\":\"$AUTO_SONNET\"" "$case_dir/state/review-records.jsonl")" \
    "served-two-same: a read partly served by the author's family must not be recorded as coverage"
  expect_code "$AUTO_SONNET,$AUTO_DEEPSEEK" "$(auto_runner_models "$case_dir")" "served-two-same: the next eligible model must be asked"
  expect_code 1 "$(auto_merges "$case_dir")" "served-two-same: the next model's PASS merges"
  pass "every 'served-model:' line is recorded and judged; a read naming no model, or partly served by an author family, is replaced by the next model's read, never held"
}

pr_merge_test_cases=(
test_auto_review_pack_carries_the_target_and_the_records
test_auto_review_trusts_only_a_structured_served_model
)
pr_merge_run "$@"
