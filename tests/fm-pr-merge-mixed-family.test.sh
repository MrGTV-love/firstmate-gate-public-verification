#!/usr/bin/env bash
# The merge gate's mixed-family rule end to end: which author-family reads
# verify accepts, including after an exact-head FAIL, the facts
# bin/fm-pr-merge.sh writes into its merge-authority record, and the order in
# which bin/fm-pr-auto-review.py asks readers for a PR two or more known model
# families built. The other coverage scenarios, including the single-family
# control, stay in tests/fm-pr-merge.test.sh's test_derived_author_coverage,
# and docs/configuration.md "Mixed-family PRs" owns the harm-model
# reassessment. Shared fixtures: tests/fm-pr-merge-helpers.sh.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

ship_launch_models() {  # <case_dir> <model>...: record multi-family ship authors via .launch-models
  local case_dir=$1 i=0 prev="" gen
  shift
  : > "$case_dir/state/task-x1.launch-models"
  for m in "$@"; do
    i=$((i + 1))
    gen="g$i"
    printf '%s\t%s\t%s\n' "$gen" "$prev" "$m" >> "$case_dir/state/task-x1.launch-models"
    prev="$gen"
  done
  sed -i.bak "s/^model=.*/model=$m/" "$case_dir/state/task-x1.meta"
  printf 'spawn_gen=%s\n' "$prev" >> "$case_dir/state/task-x1.meta"
}

test_review_record_counts_an_author_family_only_for_a_whole_pr_read() {
  local case_dir head url out rc=0
  local groups='{"ship":["gpt-5.1-codex","claude-sonnet-5-5","gemini-3-pro"],"extra":["deepseek-v4"]}'
  url=https://github.com/example/repo/pull/9
  # Three known families in ship via .launch-models: OpenAI, Anthropic, and Google.
  case_dir=$(make_case three-family-reads)
  rm "$case_dir/fakebin/git"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  ship_launch_models "$case_dir" claude-sonnet-5-5 gemini-3-pro gpt-5.1-codex
  # Harmful: OpenAI read only group ship (not the whole PR, since group extra is also declared).
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["ship"]' \
    --reader-model gpt-5.1-codex >/dev/null || fail 'record the partial OpenAI read'
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["extra"]' \
    --reader-model claude-sonnet-5-5 >/dev/null || fail 'record the Anthropic read of extra'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) || rc=$?
  expect_code 1 "$rc" "a same-family read of part of a three-family PR must not cover its own family: $out"
  "$JQ_BIN" -e '.error.message | contains("uncovered commit group ship, family openai")' <<<"$out" >/dev/null \
    || fail "the refusal must name the OpenAI family that only its own partial read covered: $out"
  # Legitimate: the same family then reads the whole PR, which covers its own commits and says so.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["all"]' \
    --reader-model gpt-5.1-codex >/dev/null || fail 'record the whole-PR OpenAI read'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) \
    || fail "a whole-PR read by an author family must cover a mixed PR: $out"
  "$JQ_BIN" -e '.ok == true and .facts == ["reviewed by an authoring family (openai)"]' <<<"$out" >/dev/null \
    || fail "the whole-PR author-family read must print the authoring-family fact: $out"
  pass "an author family covers its own commits on a mixed PR only through a whole-PR read, which prints the fact"
}

test_review_record_typed_family_never_makes_a_pr_mixed() {
  local case_dir head url out rc=0
  local groups='{"ship":["claude-opus-5-5","gpt-5.1-codex"]}'
  url=https://github.com/example/repo/pull/9
  # One derived family (an Anthropic ship worker, no pipeline run) and a typed extra OpenAI author.
  case_dir=$(make_case typed-extra-family)
  rm "$case_dir/fakebin/git"
  sed -i.bak 's/^model=.*/model=claude-opus-5-5/' "$case_dir/state/task-x1.meta"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  # Harmful: an Anthropic read of the whole PR declaring the typed OpenAI author; the typed family must not make the PR mixed.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["all"]' \
    --reader-model claude-opus-5-5 >/dev/null || fail 'record the whole-PR Anthropic read'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) || rc=$?
  expect_code 1 "$rc" "a typed extra family must not let the only derived family cover itself: $out"
  "$JQ_BIN" -e '.error.message | contains("uncovered commit group ship, family anthropic")' <<<"$out" >/dev/null \
    || fail "the refusal must name the Anthropic family its own read left owed: $out"
  # Legitimate: an OpenAI whole-PR read covers the Anthropic family, and the Anthropic read covers the typed OpenAI one.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["all"]' \
    --reader-model gpt-5.1-codex >/dev/null || fail 'record the whole-PR OpenAI read'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) \
    || fail "reads of each family by the other must cover the PR: $out"
  "$JQ_BIN" -e '.ok == true and ((.facts // []) | map(select(startswith("reviewed by an authoring family"))) == [])' <<<"$out" >/dev/null \
    || fail "outside reads of each family need no authoring-family fact: $out"
  pass "a typed extra author family never makes a PR mixed, so the only derived family cannot cover itself"
}

test_review_record_fail_clears_by_a_later_whole_pr_author_family_read() {
  local case_dir head url out rc=0
  local groups='{"ship":["gpt-5.1-codex","claude-sonnet-5-5"],"extra":["claude-sonnet-5-5"]}'
  url=https://github.com/example/repo/pull/9
  # Two known families in ship via .launch-models: OpenAI and Anthropic.
  case_dir=$(make_case fail-then-author-read)
  rm "$case_dir/fakebin/git"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  ship_launch_models "$case_dir" claude-sonnet-5-5 gpt-5.1-codex
  # Control: a whole-PR Claude PASS appended before an exact-head FAIL of the whole PR does not clear it.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["all"]' >/dev/null \
    || fail 'record the whole-PR Claude read before the FAIL'
  record_review "$case_dir" "$url" "$head" --verdict FAIL --author-groups "$groups" --covered-groups '["all"]' \
    --reader-model gemini-3-pro >/dev/null || fail 'record the whole-PR FAIL'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) || rc=$?
  expect_code 1 "$rc" "a PASS appended before the FAIL must not clear it: $out"
  "$JQ_BIN" -e '.error.message | contains("verdict is FAIL at live head") and contains("no later exact-head PASS covers group")' <<<"$out" >/dev/null \
    || fail "the refusal must name the standing FAIL: $out"
  # Control: after the FAIL, Gemini rereads ship and Claude rereads only group extra (part of the PR).
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["ship"]' \
    --reader-model gemini-3-pro >/dev/null || fail 'record the later Gemini read of ship'
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["extra"]' >/dev/null \
    || fail 'record the later Claude read of extra only'
  rc=0
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) || rc=$?
  expect_code 1 "$rc" "a later author-family read of part of the PR must not clear the FAIL: $out"
  "$JQ_BIN" -e '.error.message | contains("no later exact-head PASS covers group extra, family anthropic, that this FAIL read")' <<<"$out" >/dev/null \
    || fail "the refusal must name the Claude family its own partial read left owed: $out"
  "$JQ_BIN" -e '.error.message | contains("a reader of that family whose PASS read the whole PR")' <<<"$out" >/dev/null \
    || fail "the refusal must offer the whole-PR author-family read: $out"
  # Legitimate: a later whole-PR Claude PASS clears the FAIL and says an authoring family covered itself.
  record_review "$case_dir" "$url" "$head" --author-groups "$groups" --covered-groups '["all"]' >/dev/null \
    || fail 'record the later whole-PR Claude read'
  out=$(review_record_command "$case_dir" verify --pr "$url" --head "$head" --json) \
    || fail "a later whole-PR author-family PASS must clear the FAIL on a mixed PR: $out"
  "$JQ_BIN" -e '.ok == true and .facts == ["reviewed by an authoring family (anthropic)"]' <<<"$out" >/dev/null \
    || fail "the cleared FAIL must print the authoring-family fact: $out"
  pass "on a mixed PR a later whole-PR author-family PASS clears an exact-head FAIL; an earlier or partial one does not"
}

test_merge_records_authoring_family_fact() {
  local case_dir head url rc=0
  case_dir=$(make_case authoring-review-fact)
  rm "$case_dir/fakebin/git"
  : > "$case_dir/explicit-review"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  url=https://github.com/example/repo/pull/9
  ship_launch_models "$case_dir" claude-sonnet-5-5 gpt-5.1-codex
  add_gh_mocks "$case_dir" "$head"
  record_review "$case_dir" "$url" "$head" \
    --author-groups '{"ship":["gpt-5.1-codex","claude-sonnet-5-5"]}' >/dev/null \
    || fail 'record the whole-PR Claude read'
  run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "authoring-fact merge fixture must succeed: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  [ "$(tail -1 "$case_dir/state/task-x1.merge-authority")" = 'reviewed by an authoring family (anthropic)' ] \
    || fail "the merge record must end with the authoring-family fact: $(cat "$case_dir/state/task-x1.merge-authority")"
  bash -c 'FM_HOME="$2/home"; FM_STATE_OVERRIDE="$2/state";
    . "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-merge-authority-lib.sh";
    fm_merge_authority_read "$2/state" task-x1 github github.com example/repo 9 &&
    [ "$FM_MERGE_AUTHORITY" = attended ] &&
    [ "$FM_MERGE_AUTHORITY_REVIEW_FACT" = "reviewed by an authoring family (anthropic)" ] &&
    ! fm_merge_authority_facts_valid "reviewed by an authoring family (Anthropic)" &&
    ! fm_merge_authority_facts_valid "reviewed by an authoring family ()"' \
    test "$ROOT" "$case_dir" || fail 'the record must expose the authoring-family fact, and the reader must refuse a malformed fact'
  pass 'a merge record carries the authoring-family fact from one accepted read'
}

test_auto_review_orders_readers_for_a_mixed_family_pr() {
  local case_dir
  # Mixed OpenAI and Anthropic ship group: a reader outside every author family is asked first, even from the
  # fallback tier ahead of the use tier, and its one read covers both families.
  case_dir=$(auto_case fam-mixed)
  auto_mixed_authors "$case_dir"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_DEEPSEEK" "$(auto_runner_models "$case_dir")" "fam-mixed: a reader outside both author families must be asked first"
  expect_code 1 "$(auto_merges "$case_dir")" "fam-mixed: one outside read must merge"
  assert_no_grep 'authoring family' "$case_dir/state/task-x1.merge-authority" "fam-mixed: an outside read records no authoring-family fact"
  auto_dump "$case_dir" "G2 mixed OpenAI+Anthropic, one reader outside both"
  # With the outside family burned, an author-family reader covers the whole mixed PR and records the fact.
  case_dir=$(auto_case fam-author-fallback)
  auto_mixed_authors "$case_dir"
  auto_mode "$case_dir" "$AUTO_DEEPSEEK" crash
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "fam-author-fallback: one whole-PR read by an authoring family must merge a mixed PR"
  assert_grep 'reviewed by an authoring family (' "$case_dir/state/task-x1.merge-authority" \
    "fam-author-fallback: the merge record must say an authoring family read the PR"
  pass "a mixed head gets one read, from outside every author family first, then an author family that reads the whole PR"
}

pr_merge_test_cases=(
test_review_record_counts_an_author_family_only_for_a_whole_pr_read
test_review_record_typed_family_never_makes_a_pr_mixed
test_review_record_fail_clears_by_a_later_whole_pr_author_family_read
test_merge_records_authoring_family_fact
test_auto_review_orders_readers_for_a_mixed_family_pr
)
pr_merge_run "$@"
