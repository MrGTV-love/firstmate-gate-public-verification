#!/usr/bin/env bash
# bin/fm-pr-merge.sh: the record, the authority, and the GitHub merge outcome.
#
# Review and captain-word authority, pr= recording, the GitHub merge outcome
# read, queue rules, and the first argument and URL refusals.
# The three groups are contiguous slices of the former suite's registration
# order, not exact themes, so a few cases sit with their neighbors.
# The other forges, reporting, and the remaining argument/URL and multi-PR
# edges live in tests/fm-pr-merge-forges.test.sh; the check-run, rollup,
# waiver, and away-authority cases live in tests/fm-pr-merge-checks.test.sh.
# The taskless landing cases live in tests/fm-pr-merge-taskless.test.sh.
# The review-pack and served-model cases live in tests/fm-pr-auto-review-defaults.test.sh.
# The mixed-family review rule's merge record and reader order live in
# tests/fm-pr-merge-mixed-family.test.sh.
# Shared fixtures: tests/fm-pr-merge-helpers.sh.

# shellcheck source=tests/fm-pr-merge-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-pr-merge-helpers.sh"

test_derived_author_coverage() {
  local scenario case_dir head url rc groups expected command
  url=https://github.com/example/repo/pull/9
  groups='{"ship":["gpt-5.1-codex"]}'
  for scenario in ship-only exact-head-fail head-mismatch ship-history ship-prior ship-multi-read ship-default ship-reused ship-all-extra typed-unknown ship-unknown-reader missing-db-direct fail-typed-group ship-self-read mixed-unknown-ship; do
    case_dir=$(make_case "derived-$scenario")
    rm "$case_dir/fakebin/git"
    : > "$case_dir/explicit-review"
    head=$(git -C "$case_dir/wt" rev-parse HEAD)
    rm -f "$case_dir/user-home/.no-mistakes/state.sqlite"
    case "$scenario" in
      missing-db-direct) printf 'mode=direct-pr\n' >> "$case_dir/state/task-x1.meta" ;;
    esac
    case "$scenario" in
      ship-history|ship-multi-read|ship-default|ship-reused|mixed-unknown-ship)
        printf 'spawn_gen=gen-current\n' >> "$case_dir/state/task-x1.meta" ;;
    esac
    case "$scenario" in
      ship-history|ship-multi-read)
        printf 'gen-first\t\tclaude-opus-5-5\ngen-current\tgen-first\tclaude-opus-5-5\ngen-current\tgen-first\tgpt-5.1-codex\n' \
          > "$case_dir/state/task-x1.launch-models" ;;
      ship-prior)
        printf 'model=claude-opus-5-5\n' > "$case_dir/state/task-x1.control-relaunch.meta-prior" ;;
      ship-default) printf 'gen-current\t\tdefault\n' > "$case_dir/state/task-x1.launch-models" ;;
      mixed-unknown-ship)
        printf 'gen-current\t\tgpt-5.1-codex\ngen-current\t\tmystery-9\n' > "$case_dir/state/task-x1.launch-models" ;;
      ship-reused)
        # The same task id's earlier incarnation was Claude; its lines remain.
        printf 'gen-old\t\tclaude-opus-5-5\ngen-current\t\tgpt-5.1-codex\n' > "$case_dir/state/task-x1.launch-models" ;;
    esac
    add_gh_mocks "$case_dir" "$head"
    case "$scenario" in
      ship-only|ship-prior|ship-default|ship-reused|missing-db-direct)
        record_review "$case_dir" "$url" "$head" >/dev/null || fail "record $scenario" ;;
      ship-history)
        record_review "$case_dir" "$url" "$head" --author-groups '{"ship":["gpt-5.1-codex","claude-opus-5-5"]}' >/dev/null || fail 'record Claude read of both ship families'
        record_review "$case_dir" "$url" "$head" --author-groups '{"ship":["gpt-5.1-codex","claude-opus-5-5"]}' --reader-model gpt-5.1-codex >/dev/null || fail 'record OpenAI read of both ship families' ;;
      ship-all-extra)
        record_review "$case_dir" "$url" "$head" --author-groups '{"all":["gpt-5.1-codex","gemini-x"]}' --reader-model gemini-3-pro >/dev/null || fail 'record Gemini read with a typed Google extra'
        record_review "$case_dir" "$url" "$head" --author-groups '{"declared:all":["gemini-x"]}' >/dev/null || fail 'record Claude read of the typed Google extra' ;;
      ship-multi-read)
        record_review "$case_dir" "$url" "$head" --author-groups '{"ship":["gpt-5.1-codex","claude-opus-5-5"]}' --reader-model gemini-3-pro >/dev/null || fail 'record independent read of both ship families' ;;
      typed-unknown)
        record_review "$case_dir" "$url" "$head" --author-groups '{"all":["gpt-5.1-codex","mystery-9"]}' --reader-model gemini-3-pro >/dev/null || fail 'record unknown typed constraint' ;;
      fail-typed-group)
        record_review "$case_dir" "$url" "$head" >/dev/null || fail 'record covering Claude read'
        record_review "$case_dir" "$url" "$head" --verdict FAIL --author-groups '{"commit-group":["gpt-5.1-codex"]}' --reader-model gemini-3-pro >/dev/null || fail 'record FAIL of a typed group' ;;
      ship-self-read)
        record_review "$case_dir" "$url" "$head" --author-groups '{"ship":["gpt-5.1-codex"]}' --reader-model gpt-5.1-codex >/dev/null || fail 'record OpenAI read of the OpenAI ship group' ;;
      mixed-unknown-ship)
        record_review "$case_dir" "$url" "$head" --author-groups '{"ship":["gpt-5.1-codex","mystery-9"]}' >/dev/null || fail 'record Claude read of ship' ;;
      ship-unknown-reader)
        record_review "$case_dir" "$url" "$head" >/dev/null || fail 'record covering Claude read'
        record_review "$case_dir" "$url" "$head" --reader-model mistral-large >/dev/null || fail 'record newest unknown-family read' ;;
      *)
        record_review "$case_dir" "$url" "$head" --author-groups "$groups" >/dev/null || fail "record Claude read for $scenario" ;;
    esac
    if [ "$scenario" = exact-head-fail ]; then
      record_review "$case_dir" "$url" "$head" --verdict FAIL --author-groups "$groups" --reader-model gemini-3-pro >/dev/null || fail 'record blocking reader'
      record_review "$case_dir" "$url" "$head" --author-groups "$groups" --reader-model gemini-3-pro >/dev/null || fail 'record later PASS'
    fi
    if [ "$scenario" = head-mismatch ]; then
      head=9999999999999999999999999999999999999999
      add_gh_mocks "$case_dir" "$head"
    fi
    rc=0
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$scenario" = mixed-unknown-ship ]; then
      expect_code 1 "$rc" "one known reader must not cover an unknown ship family: $(cat "$case_dir/stderr")"
      assert_grep 'uncovered commit group ship, family unknown; model family unknown needs exact-head PASS reads of this group from two different known reader families' "$case_dir/stderr" 'the unknown ship family keeps the two-reader rule'
      record_review "$case_dir" "$url" "$head" --author-groups '{"ship":["gpt-5.1-codex","mystery-9"]}' --reader-model gemini-3-pro >/dev/null || fail 'record the second known family read of ship'
      rc=0
      run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    fi
    if [ "$scenario" = fail-typed-group ]; then
      expect_code 1 "$rc" "a FAIL of a typed group must refuse: $(cat "$case_dir/stderr")"
      assert_grep 'no later exact-head PASS covers group commit-group, family openai, that this FAIL read' "$case_dir/stderr" 'the FAIL-typed group is named'
      command=$(sed -n 's/.*from readers outside each of its families with: //p' "$case_dir/stderr")
      command=${command%%; or obtain a fresh explicit captain merge instruction*}
      [ -n "$command" ] || fail "FAIL refusal printed no recording command: $(cat "$case_dir/stderr")"
      printf 'VERDICT: PASS head=%s\nClaude read of the FAIL-typed group.\n' "$head" > "$case_dir/typed-report.md"
      command=${command//OUTSIDE_FAMILY_MODEL/claude-opus-5-5}
      command=${command//LOCAL_READER_REPORT/$case_dir/typed-report.md}
      command=${command//SKILL_RECEIPT_SHA256/1111111111111111111111111111111111111111111111111111111111111111}
      eval "$command" > "$case_dir/typed-record.out" 2>&1 || fail "the printed FAIL recording command failed: $(cat "$case_dir/typed-record.out")"
      rc=0
      run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    fi
    if [ "$scenario" = ship-unknown-reader ]; then
      expect_code 1 "$rc" "an unknown newest reader must refuse: $(cat "$case_dir/stderr")"
      assert_grep 'model family unknown for newest reader mistral-large; every group is covered' "$case_dir/stderr" 'the unknown reader is the named problem'
      assert_no_grep 'uncovered commit group' "$case_dir/stderr" 'a covered group is not reported as uncovered'
      command=$(sed -n 's/.*record it with: //p' "$case_dir/stderr")
      command=${command%; inspect review-records.jsonl in the PR task home before retrying}
      [ -n "$command" ] || fail "unknown-reader refusal printed no reread command: $(cat "$case_dir/stderr")"
      printf 'VERDICT: PASS head=%s\nKnown-family reread.\n' "$head" > "$case_dir/reread.md"
      command=${command//KNOWN_FAMILY_MODEL/claude-opus-5-5}
      command=${command//LOCAL_READER_REPORT/$case_dir/reread.md}
      command=${command//SKILL_RECEIPT_SHA256/1111111111111111111111111111111111111111111111111111111111111111}
      eval "$command" > "$case_dir/reread.out" 2>&1 || fail "the printed reread command failed: $(cat "$case_dir/reread.out")"
      rc=0
      run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    fi
    case "$scenario" in
      mixed-unknown-ship|ship-only|ship-multi-read|ship-history|ship-reused|ship-all-extra|ship-unknown-reader|exact-head-fail|missing-db-direct|fail-typed-group)
        expect_code 0 "$rc" "$scenario must merge: $(cat "$case_dir/stderr")"
        assert_logged_gh_merge "$case_dir" 9 example/repo --squash ;;
      *)
        expect_code 1 "$rc" "$scenario must refuse: $(cat "$case_dir/stderr")"
        assert_no_grep '^pr merge ' "$case_dir/gh.log" "$scenario must not reach forge mutation"
        case "$scenario" in
          head-mismatch) expected='head mismatch' ;;
          ship-prior) expected='uncovered commit group ship, family anthropic,openai' ;;
          ship-self-read) expected='uncovered commit group ship, family openai' ;;
          ship-default) expected='uncovered commit group ship, family openai,unknown' ;;
          typed-unknown) expected='family unknown' ;;
        esac
        assert_grep "$expected" "$case_dir/stderr" "$scenario identifies missing independent read"
        assert_grep 'fm-review-record.py' "$case_dir/stderr" "$scenario names recording command"
        ;;
    esac
    pass "derived author coverage: $scenario"
  done
}

test_author_evidence_accepts_path_safe_legacy_task_ids() {
  local case_dir id head url rc
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  for id in _noncanonical aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa Task_A.1; do
    case_dir=$(make_case "review-task-id-$id")
    mv "$case_dir/state/task-x1.meta" "$case_dir/state/$id.meta"
    record_review "$case_dir" "$url" "$head" >/dev/null || fail 'path-safe task review must record'
    rc=0
    review_record_command "$case_dir" verify --pr "$url" --head "$head" --task "$id" --base "$(cat "$case_dir/github-base")" > "$case_dir/out" 2>&1 || rc=$?
    expect_code 0 "$rc" "supported task id $id must verify author coverage: $(cat "$case_dir/out")"
    assert_grep 'review: PASS' "$case_dir/out" 'known independent coverage must verify for the supported id'
    pass "author evidence accepts path-safe task id: $id"
  done
}

test_author_verification_names_fetch_for_missing_objects() {
  local case_dir head base url rc
  case_dir=$(make_case missing-author-objects)
  rm "$case_dir/fakebin/git"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  base=abababababababababababababababababababab
  url=https://github.com/example/repo/pull/9
  record_review "$case_dir" "$url" "$head" >/dev/null || fail 'record review before stale-base verification'
  rc=0
  PATH="$case_dir/fakebin:$PATH" HOME="$case_dir/user-home" \
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-review-record.py" verify --pr "$url" --head "$head" --task task-x1 --base "$base" > "$case_dir/out" 2>&1 || rc=$?
  expect_code 1 "$rc" "an unfetched forge base must refuse: $(cat "$case_dir/out")"
  assert_grep "fetch the exact forge base and head with: git -C $case_dir/wt fetch origin $base $head" "$case_dir/out" \
    'missing-object refusal names the exact recovery fetch'
  pass 'author verification names the exact fetch for an unfetched base'
}

test_author_verification_accepts_sha256_base() {
  local case_dir wt base head url rc
  case_dir=$(make_case sha256-author-base)
  rm "$case_dir/fakebin/git"
  wt="$case_dir/wt"
  rm -rf "$wt"
  mkdir -p "$wt"
  git -C "$wt" init -q --object-format=sha256 -b main
  git -C "$wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q --allow-empty -m initial
  base=$(git -C "$wt" rev-parse HEAD)
  git -C "$wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q --allow-empty -m 'ship implementation'
  head=$(git -C "$wt" rev-parse HEAD)
  [ "${#base}" -eq 64 ] || fail "fixture base is not a SHA-256 object id: $base"
  url=https://github.com/example/repo/pull/9
  record_review "$case_dir" "$url" "$head" >/dev/null || fail 'record review at a SHA-256 head'
  rc=0
  PATH="$case_dir/fakebin:$PATH" HOME="$case_dir/user-home" \
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
    "$ROOT/bin/fm-review-record.py" verify --pr "$url" --head "$head" --task task-x1 --base "$base" > "$case_dir/out" 2>&1 || rc=$?
  expect_code 0 "$rc" "a 64-hex forge base must verify author coverage: $(cat "$case_dir/out")"
  assert_grep 'review: PASS' "$case_dir/out" 'SHA-256 base derives the ship authors'
  pass 'author verification accepts a 64-hex SHA-256 base'
}

test_github_unreadable_base_names_the_refusal() {
  local case_dir head url rc
  case_dir=$(make_case github-unreadable-base)
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  add_gh_mocks "$case_dir" "$head"
  "$JQ_BIN" -c 'del(.baseRefOid)' "$case_dir/github-view.json" > "$case_dir/view.json"
  mv "$case_dir/view.json" "$case_dir/github-view.json"
  rc=0
  run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "an unreadable GitHub base must refuse: $(cat "$case_dir/stderr")"
  assert_grep 'could not read the GitHub PR base commit for author evidence' "$case_dir/stderr" 'base read refusal names its reason'
  assert_no_grep '^pr merge ' "$case_dir/gh.log" 'unreadable base must not reach forge mutation'
  pass 'an unreadable GitHub base commit refuses with its reason'
}

test_author_verification_requires_exact_identity() {
  local case_dir scenario rc
  case_dir=$(make_case exact-evidence-identity)
  for scenario in missing-task missing-base branch-base; do
    local -a args=(--pr https://github.com/example/repo/pull/9 --head 1111111111111111111111111111111111111111)
    case "$scenario" in
      missing-task) args+=(--base "$(cat "$case_dir/github-base")") ;;
      missing-base) args+=(--task task-x1) ;;
      branch-base) args+=(--task task-x1 --base main) ;;
    esac
    rc=0
    FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" \
      "$ROOT/bin/fm-review-record.py" verify "${args[@]}" > "$case_dir/out" 2>&1 || rc=$?
    expect_code 2 "$rc" "$scenario must refuse without deriving from mutable refs or guessing a task"
    case "$scenario" in
      missing-task) assert_grep 'arguments are required: --task' "$case_dir/out" 'missing task diagnosis' ;;
      missing-base) assert_grep 'arguments are required: --base' "$case_dir/out" 'missing base diagnosis' ;;
      branch-base) assert_grep 'exact full base commit SHA' "$case_dir/out" 'branch name is not base evidence' ;;
    esac
  done
  pass 'author verification requires explicit task and exact base commit'
}

test_identical_captain_words_follow_append_order() {
  local case_dir head url
  case_dir=$(make_case repeated-captain-word)
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'Merge this exact PR.' >/dev/null || fail 'record first word'
  record_review "$case_dir" "$url" "$head" --verdict FAIL >/dev/null || fail 'record intervening FAIL'
  review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'Merge this exact PR.' >/dev/null || fail 'record renewed word'
  # Same-second records are legal; append position must distinguish identical words.
  "$JQ_BIN" -c '.at = 1' "$case_dir/state/review-records.jsonl" > "$case_dir/same-second.jsonl"
  mv "$case_dir/same-second.jsonl" "$case_dir/state/review-records.jsonl"
  review_record_command "$case_dir" verify --pr "$url" --head "$head" > "$case_dir/out" || fail 'newest identical words did not override preceding FAIL'
  assert_grep 'review: captain-word' "$case_dir/out" 'append order must select the renewed approval'
  pass 'identical captain words at one timestamp retain append-order authority'
}

test_triggered_review_verifies_only_when_independent() {
  local case_dir head url scenario rc expected
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  for scenario in independent same-family unknown-reader unknown-author wrong-head fail; do
    case_dir=$(make_case "triggered-verify-$scenario")
    if [ "$scenario" = independent ]; then
      record_review "$case_dir" "$url" "$head" --loosens-deny-allow-list yes \
        --widens-guard yes --customer-data-billing-spend yes >/dev/null || fail "record yes-trigger PASS"
    fi
    expected=
    local review_head=$head
    local -a args=(--verdict PASS)
    case "$scenario" in
      same-family) args=(--reader-model gpt-5.1-codex); expected=reader_family ;;
      unknown-reader) args=(--reader-model mistral-large); expected='model family unknown' ;;
      unknown-author) args=(--author-groups '{"all":["mistral-large"]}'); expected='model family unknown' ;;
      wrong-head) review_head=2222222222222222222222222222222222222222; expected='head mismatch' ;;
      fail) args=(--verdict FAIL); expected='verdict is FAIL' ;;
    esac
    if [ "$scenario" != independent ]; then
      record_review "$case_dir" "$url" "$review_head" --loosens-deny-allow-list yes \
        --widens-guard yes --customer-data-billing-spend yes "${args[@]}" >/dev/null \
        || fail "record newest $scenario review"
    fi
    rc=0
    review_record_command "$case_dir" verify --pr "$url" --head "$head" > "$case_dir/out" 2>&1 || rc=$?
    if [ "$scenario" = independent ]; then
      expect_code 0 "$rc" "yes-trigger independent PASS must verify: $(cat "$case_dir/out")"
      assert_grep 'review: PASS' "$case_dir/out" "independent evidence is accepted without captain words"
      review_record_command "$case_dir" latest --pr "$url" > "$case_dir/latest" || fail "read yes-trigger evidence"
      "$JQ_BIN" -e '.review.loosens_deny_allow_list == "yes" and .review.widens_guard == "yes"
        and .review.customer_data_billing_spend == "yes" and .["captain-word"] == null' \
        "$case_dir/latest" >/dev/null || fail "latest must print all yes triggers without captain words"
    else
      expect_code 1 "$rc" "newest $scenario review must still refuse"
      assert_grep "$expected" "$case_dir/out" "$scenario refusal must name its cause"
    fi
    pass "yes-trigger review verification: $scenario"
  done
}

test_captain_fail_triggered_independent_pass_merges() {
  local case_dir head url trigger rc
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  for trigger in loosens-deny-allow-list widens-guard customer-data-billing-spend; do
    case_dir=$(make_case "captain-fail-pass-$trigger")
    : > "$case_dir/explicit-review"
    add_gh_mocks "$case_dir" "$head"
    review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'Merge this PR.' >/dev/null \
      || fail "could not record the original captain-word"
    record_review "$case_dir" "$url" "$head" --verdict FAIL >/dev/null || fail "could not record FAIL"
    record_review "$case_dir" "$url" "$head" "--$trigger" yes >/dev/null || fail "could not record triggered PASS"
    rc=0
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 0 "$rc" "captain-word, FAIL, independent PASS covering the FAIL's groups with $trigger=yes must merge: $(cat "$case_dir/stderr")"
    assert_logged_gh_merge "$case_dir" 9 example/repo --squash
    pass "an independent $trigger PASS covering every FAIL group clears it without renewed captain words"
  done
}

test_review_record_requires_matching_local_report() {
  local case_dir head url bad rc digest
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  for bad in missing symlink verdict head directory unreadable trailing-space; do
    case_dir=$(make_case "review-report-$bad")
    record_review "$case_dir" "$url" "$head" >/dev/null || fail "could not seed report validation history"
    cp "$case_dir/state/review-records.jsonl" "$case_dir/before"
    printf 'VERDICT: PASS head=%s\nReader evidence.\n' "$head" > "$case_dir/report.md"
    case "$bad" in
      missing) rm "$case_dir/report.md" ;;
      symlink) mv "$case_dir/report.md" "$case_dir/target.md"; ln -s "$case_dir/target.md" "$case_dir/report.md" ;;
      verdict) printf 'VERDICT: FAIL head=%s\n' "$head" > "$case_dir/report.md" ;;
      head) printf 'VERDICT: PASS head=%s\n' 2222222222222222222222222222222222222222 > "$case_dir/report.md" ;;
      directory) rm "$case_dir/report.md"; mkdir "$case_dir/report.md" ;;
      unreadable) chmod 000 "$case_dir/report.md" ;;
      trailing-space) printf 'VERDICT: PASS head=%s \n' "$head" > "$case_dir/report.md" ;;
    esac
    rc=0
    record_review "$case_dir" "$url" "$head" --report "$case_dir/report.md" > "$case_dir/out" 2>&1 || rc=$?
    [ "$bad" != unreadable ] || chmod 600 "$case_dir/report.md"
    expect_code 2 "$rc" "$bad report must refuse"
    assert_grep report "$case_dir/out" "$bad report refusal must identify report"
    cmp -s "$case_dir/before" "$case_dir/state/review-records.jsonl" || fail "$bad report changed history"
    pass "review recording refuses $bad report with exit 2 and appends nothing"
  done
  case_dir=$(make_case review-report-digest)
  printf 'VERDICT: PASS head=%s\nIndependent reader evidence.\n' "$head" > "$case_dir/report.md"
  digest=$(shasum -a 256 "$case_dir/report.md")
  digest=${digest%% *}
  record_review "$case_dir" "$url" "$head" --report "$case_dir/report.md" >/dev/null || fail "matching report must record"
  review_record_command "$case_dir" latest --pr "$url" > "$case_dir/latest" || fail "could not read report provenance"
  "$JQ_BIN" -e --arg digest "$digest" --arg report "$case_dir/report.md" \
    ".review | .report == \$report and .report_sha256 == \$digest" "$case_dir/latest" >/dev/null \
    || fail "record must retain report path and exact whole-file sha256"
  printf 'VERDICT: FAIL head=%s\nNew reader finding.\n' "$head" > "$case_dir/report.md"
  record_review "$case_dir" "$url" "$head" --verdict FAIL --report "$case_dir/report.md" >/dev/null \
    || fail "matching FAIL report must record"
  rc=0
  review_record_command "$case_dir" verify --pr "$url" --head "$head" > "$case_dir/out" 2>&1 || rc=$?
  expect_code 1 "$rc" "recorded FAIL must refuse verification"
  assert_grep 'verdict is FAIL' "$case_dir/out" "FAIL report must affect merge evidence"
  pass "matching local reports record whole-file sha256 and a matching FAIL blocks verification"
}

test_late_fail_before_away_hold_refuses() {
  local case_dir forge head url rc
  for forge in github gitlab forgejo; do
    case "$forge" in
      github)
        case_dir=$(make_case late-fail-github)
        head=1111111111111111111111111111111111111111
        url=https://github.com/example/repo/pull/9
        add_gh_mocks "$case_dir" "$head" ;;
      gitlab) case_dir=$(make_gitlab_case late-fail-gitlab); head=$MR_HEAD; url=$MR_URL ;;
      forgejo) case_dir=$(make_forgejo_case late-fail-forgejo); head=$FJ_HEAD; url=$FJ_URL ;;
    esac
    : > "$case_dir/explicit-review"
    record_review "$case_dir" "$url" "$head" >/dev/null || fail "$forge could not record initial PASS"
    review_record_command "$case_dir" verify --pr "$url" --head "$head" > "$case_dir/earlier-verify" \
      || fail "$forge initial PASS must verify"
    assert_grep 'review: PASS' "$case_dir/earlier-verify" "$forge must have earlier accepted evidence"
    printf 'VERDICT: FAIL head=%s\nLate independent finding.\n' "$head" > "$case_dir/late-fail.md"
    : > "$case_dir/late-fail-pending"
    # Publish a real FAIL exactly when the merge enters the away-record hold,
    # after any review verification outside that hold, without a timing sleep.
    cat > "$case_dir/fakebin/ln" <<'SH'
#!/usr/bin/env bash
for target in "$@"; do
  if [ "$target" = "$FM_STATE_OVERRIDE/.afk-contract.lock" ] && [ -e "$FM_TEST_REVIEW_RACE_DIR/late-fail-pending" ]; then
    rm "$FM_TEST_REVIEW_RACE_DIR/late-fail-pending" || exit 10
    "$FM_TEST_ROOT/bin/fm-review-record.py" review --pr "$FM_TEST_REVIEW_RACE_URL" --head "$FM_TEST_REVIEW_RACE_HEAD" \
      --verdict FAIL --reader-model claude-opus-5-5 --author-groups '{"all":["gpt-5.1-codex"]}' \
      --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no \
      --report "$FM_TEST_REVIEW_RACE_DIR/late-fail.md" > "$FM_TEST_REVIEW_RACE_DIR/late-fail-out" || exit 11
  fi
done
exec "$FM_TEST_REAL_LN" "$@"
SH
    chmod +x "$case_dir/fakebin/ln"
    rc=0
    FM_TEST_REVIEW_RACE_DIR="$case_dir" FM_TEST_REVIEW_RACE_URL="$url" FM_TEST_REVIEW_RACE_HEAD="$head" \
      FM_TEST_REAL_LN="$(command -v ln)" run_pr_merge "$case_dir" task-x1 "$url" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    [ ! -e "$case_dir/late-fail-pending" ] || fail "$forge did not reach the injection boundary"
    assert_grep 'recorded: review' "$case_dir/late-fail-out" "$forge must append the late FAIL"
    expect_code 1 "$rc" "$forge must refuse FAIL appended after earlier verification"
    assert_grep 'verdict is FAIL' "$case_dir/stderr" "$forge must recheck late review evidence"
    assert_no_grep '^pr merge ' "$case_dir/gh.log" "$forge must not call GitHub merge"
    case "$forge" in
      gitlab) [ -z "$(glab_merge_line "$case_dir/glab.log")" ] || fail "late FAIL reached GitLab merge" ;;
      forgejo) [ -z "$(tea_merge_line "$case_dir/tea.log")" ] || fail "late FAIL reached Forgejo merge" ;;
    esac
    pass "$forge refuses a FAIL appended after earlier verify and before the merge hold"
  done
}

test_attended_override_without_review_refuses() {
  local case_dir forge url rc
  for forge in github gitlab forgejo; do
    case "$forge" in
      github)
        case_dir=$(make_case override-no-review-github)
        url=https://github.com/example/repo/pull/9
        add_gh_mocks "$case_dir" 1111111111111111111111111111111111111111 ;;
      gitlab) case_dir=$(make_gitlab_case override-no-review-gitlab); url=$MR_URL ;;
      forgejo) case_dir=$(make_forgejo_case override-no-review-forgejo); url=$FJ_URL ;;
    esac
    : > "$case_dir/explicit-review"
    rc=0
    run_pr_merge "$case_dir" task-x1 "$url" --attended-override \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "$forge attended override must not bypass missing review evidence"
    assert_grep 'review record is missing' "$case_dir/stderr" "$forge attended override must reach the review gate"
    [ ! -e "$case_dir/state/review-records.jsonl" ] || fail "$forge override unexpectedly recorded evidence"
    assert_no_grep '^pr merge ' "$case_dir/gh.log" "$forge override must not call GitHub merge"
    case "$forge" in
      gitlab) [ -z "$(glab_merge_line "$case_dir/glab.log")" ] || fail "attended override reached GitLab merge" ;;
      forgejo) [ -z "$(tea_merge_line "$case_dir/tea.log")" ] || fail "attended override reached Forgejo merge" ;;
    esac
    pass "$forge attended override cannot merge without recorded review evidence"
  done
}

test_missing_review_record_refuses() {
  local case_dir rc
  case_dir=$(make_case missing-review-record)
  : > "$case_dir/explicit-review"
  add_gh_mocks "$case_dir" 1111111111111111111111111111111111111111
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "missing review record must refuse"
  assert_grep 'review record' "$case_dir/stderr" "missing review refusal names the field"
  assert_no_grep '^pr merge ' "$case_dir/gh.log" "missing review must not reach forge merge"
  pass "missing review record refuses before forge merge"
}

test_gitlab_and_forgejo_missing_review_record_refuse() {
  local case_dir rc
  case_dir=$(make_gitlab_case gitlab-missing-review-record)
  : > "$case_dir/explicit-review"
  rc=0
  run_pr_merge "$case_dir" task-x1 "$MR_URL" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "gitlab missing review record must refuse"
  assert_grep 'review record is missing' "$case_dir/stderr" "gitlab missing review refusal names the field"
  assert_grep 'fm-review-record.py' "$case_dir/stderr" "gitlab missing review refusal names completing step"
  [ -z "$(glab_merge_line "$case_dir/glab.log")" ] || fail "gitlab missing review must not reach glab mr merge"
  case_dir=$(make_forgejo_case forgejo-missing-review-record)
  : > "$case_dir/explicit-review"
  rc=0
  run_pr_merge "$case_dir" task-x1 "$FJ_URL" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "forgejo missing review record must refuse"
  assert_grep 'review record is missing' "$case_dir/stderr" "forgejo missing review refusal names the field"
  assert_grep 'fm-review-record.py' "$case_dir/stderr" "forgejo missing review refusal names completing step"
  [ -z "$(tea_merge_line "$case_dir/tea.log")" ] || fail "forgejo missing review must not POST the merge"
  pass "gitlab and forgejo refuse a missing review record before their forge merge"
}

test_captain_word_refused_while_away() {
  local case_dir head url rc posture return_bin return_q hint_cmd side side_dir caller
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  return_bin="$(cd "$ROOT/bin" && pwd -P)/fm-afk-return.sh"
  for posture in away quiet none; do
    case_dir=$(make_case "captain-word-$posture")
    case "$posture" in
      away) write_away_record "$case_dir" --words 'merge PR 9 when green' ;;
      quiet) FM_AFK_MODE=quiet write_away_record "$case_dir" ;;
    esac
    rc=0
    review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'merge PR 9 when green' \
      > "$case_dir/out" 2>&1 || rc=$?
    if [ "$posture" = away ]; then
      expect_code 2 "$rc" "captain-word must refuse under an away record"
      assert_grep "away-posture record $case_dir/state/.afk-contract exists" "$case_dir/out" "away refusal names the record"
      assert_grep 'the captain must give the merge word after return' "$case_dir/out" "away refusal names the return"
      return_q=$(python3 -c 'import shlex, sys; print(shlex.quote(sys.argv[1]))' "$return_bin")
      mkdir -p "$case_dir/home/state" "$case_dir/data" "$case_dir/sub/work" "$case_dir/target-data" "$case_dir/sub/target-data" "$case_dir/polluted-state"
      ln -s sub/work "$case_dir/link"
      printf '1784074271\t1\tcheck\tother\tcheck: foreign queue row\n' > "$case_dir/polluted-state/foreign.queue"
      printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$case_dir/data/backlog.md"
      for side in logical physical; do
        side_dir=$case_dir; [ "$side" = logical ] || side_dir=$case_dir/sub
        fm_test_tasks_toml "$side_dir/.tasks.toml"
        printf '%s\n' '## In flight' '' '## Queued' '' '## Done' > "$side_dir/target-data/backlog.md"
        (cd "$side_dir" && tasks-axi add "$side-held" 'Target row' --file target-data/backlog.md >/dev/null \
          && tasks-axi hold "$side-held" --reason "$side-reason" --kind external --file target-data/backlog.md >/dev/null) \
          || fail "could not seed $side target backlog"
      done
      cat > "$case_dir/probe env.sh" <<'SH'
#!/usr/bin/env bash
printf 'pwd=%s %s\n' "$PWD" "$(shopt -po physical)"
env | grep '^FM_' | LC_ALL=C sort
SH
      chmod +x "$case_dir/probe env.sh"
      away_hint_case() {  # <tag> <cwd> <dropped-line-ere> <VAR=value...>: refuse there, then the hint's probe from / must see the direct environment
        local tag=$1 dir=$2 drop=$3 rc=0 probe_q probe_cmd
        shift 3
        [ -f "$case_dir/home/state/.afk-contract" ] || FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" "$ROOT/bin/fm-afk-contract.sh" enter --words 'merge PR 9 when green' >/dev/null
        touch "$case_dir/home/state/.last-watcher-beat"
        set -- -u FM_GUARD_GRACE -u FM_DATA_OVERRIDE -u FM_WAKE_QUEUE -u FM_SUPERVISION_ACTOR -u FM_WAKE_ACK_AWAY_DAEMON FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" "$@"
        (cd -L "$dir" && env "$@" "$ROOT/bin/fm-review-record.py" captain-word --pr "$url" --head "$head" --words 'merge PR 9 when green') > "$case_dir/out-$tag" 2>&1 || rc=$?
        expect_code 2 "$rc" "away refusal ($tag) must refuse"
        hint_cmd=$(sed -n 's/.*if already back on deck, run \(.*\) first$/\1/p' "$case_dir/out-$tag")
        [ -n "$hint_cmd" ] || fail "missing recovery hint ($tag): $(cat "$case_dir/out-$tag")"
        (cd -L "$dir" && env "$@" "$case_dir/probe env.sh") | grep -Ev "$drop" > "$case_dir/direct-$tag"
        probe_q=$(printf '%q' "$case_dir/probe env.sh")
        probe_cmd=${hint_cmd/"$return_q"/"$probe_q"}
        (unset FM_SUPERVISION_ACTOR FM_WAKE_ACK_AWAY_DAEMON; set -P; export SHELLOPTS; cd / && FM_GUARD_GRACE=1 FM_DATA_OVERRIDE=/polluted FM_WAKE_QUEUE="$case_dir/polluted-state/foreign.queue" eval "$probe_cmd") \
          > "$case_dir/hint-$tag" 2>&1 || fail "hint probe failed ($tag): $(cat "$case_dir/hint-$tag")"
        assert_equals "$(cat "$case_dir/direct-$tag")" "$(cat "$case_dir/hint-$tag")" "hint ($tag) restores the refusal-time FM_* set, logical cwd, and physical mode while scrubbing the later shell"
      }
      away_hint_case kept "$case_dir" '^-$' FM_GUARD_GRACE=600 FM_SUPERVISION_ACTOR=main FM_WAKE_ACK_AWAY_DAEMON= FM_DATA_OVERRIDE=
      assert_grep 'FM_GUARD_GRACE=600' "$case_dir/hint-kept" "hint preserves refusal-time FM_GUARD_GRACE=600 over the later shell's value"
      away_hint_case branch "$case_dir/link" '^FM_(SUPERVISION_ACTOR|WAKE_ACK_AWAY_DAEMON)=' FM_SUPERVISION_ACTOR=branch FM_WAKE_ACK_AWAY_DAEMON=1 FM_DATA_OVERRIDE=../target-data
      for caller in 'readonly FM_SUPERVISION_ACTOR=branch; export FM_SUPERVISION_ACTOR' 'FM_WAKE_ACK_AWAY_DAEMON=1; export FM_WAKE_ACK_AWAY_DAEMON'; do
        rc=0
        (eval "$caller"; cd / && eval "$hint_cmd") > "$case_dir/caller-refused" 2>&1 || rc=$?
        expect_code 1 "$rc" "branch or away-daemon caller ($caller) must fail closed before env/return"
        [ -f "$case_dir/home/state/.afk-contract" ] || fail "branch or away-daemon caller must not retire the away record"
      done
      (unset FM_SUPERVISION_ACTOR FM_WAKE_ACK_AWAY_DAEMON; set -P; export SHELLOPTS; cd / && FM_WAKE_QUEUE="$case_dir/polluted-state/foreign.queue" eval "$hint_cmd") \
        > "$case_dir/return-logical" 2>&1 || fail "real fm-afk-return.sh from a physical-mode shell failed: $(cat "$case_dir/return-logical")"
      assert_grep 'logical-held' "$case_dir/return-logical" "real fm-afk-return.sh reads the logical ../target-data backlog"
      assert_no_grep 'physical-held' "$case_dir/return-logical" "real fm-afk-return.sh ignores the later shell's physical mode"
      away_hint_case phys "$case_dir" '^-$' SHELLOPTS=physical FM_DATA_OVERRIDE=link/../target-data
      (unset SHELLOPTS FM_SUPERVISION_ACTOR FM_WAKE_ACK_AWAY_DAEMON; cd / && eval "$hint_cmd") \
        > "$case_dir/return-phys" 2>&1 || fail "real fm-afk-return.sh for refusal-time physical mode failed: $(cat "$case_dir/return-phys")"
      assert_grep 'physical-held' "$case_dir/return-phys" "real fm-afk-return.sh keeps refusal-time physical link/../target-data"
      assert_no_grep 'logical-held' "$case_dir/return-phys" "real fm-afk-return.sh excludes the logical target under refusal-time physical mode"
      away_hint_case invalid "$case_dir" '^-$' FM_DATA_OVERRIDE=missing/../data
      rc=0
      (unset FM_SUPERVISION_ACTOR FM_WAKE_ACK_AWAY_DAEMON; cd / && FM_WAKE_QUEUE="$case_dir/polluted-state/foreign.queue" eval "$hint_cmd") > "$case_dir/return-invalid" 2>&1 || rc=$?
      expect_code 3 "$rc" "invalid missing/../data override must keep return catch-up gated: $(cat "$case_dir/return-invalid")"
      assert_grep 'held listing unavailable: missing/../data/backlog.md' "$case_dir/return-invalid" "return brief discloses unreadable missing/../data instead of switching to ./data"
      assert_grep 'foreign queue row' "$case_dir/polluted-state/foreign.queue" "ambient FM_WAKE_QUEUE in caller shell must stay untouched"
      [ ! -e "$case_dir/state/review-records.jsonl" ] || fail "an away refusal must not append a captain-word"
    else
      expect_code 0 "$rc" "captain-word must record under posture $posture: $(cat "$case_dir/out")"
      review_record_command "$case_dir" verify --pr "$url" --head "$head" > "$case_dir/verify" \
        || fail "captain-word recorded under posture $posture must verify: $(cat "$case_dir/verify")"
      assert_grep 'review: captain-word' "$case_dir/verify" "posture $posture captain-word verifies"
    fi
  done
  case_dir=$(make_case captain-word-before-away)
  : > "$case_dir/explicit-review"
  add_gh_mocks "$case_dir" "$head"
  printf '\nyolo=on\n' >> "$case_dir/state/task-x1.meta"
  review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'Merge PR 9.' >/dev/null \
    || fail "captain-word before /afk must record"
  write_away_record "$case_dir" --words 'merge PR 9 when green'
  rc=0
  run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "a captain-word recorded before /afk must still verify while away: $(cat "$case_dir/stderr")"
  assert_grep 'review: captain-word' "$case_dir/stderr" "pre-away captain-word is the verified evidence"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  pass "captain-word refuses under an away record, records under quiet or no record, and pre-away words stay valid"
}

test_review_record_validation_and_latest() {
  local case_dir head url rc bad
  case_dir=$(make_case review-record-fields)
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  for bad in missing-report invalid-verdict invalid-url empty-words empty-groups blank-reader blank-author captain-head; do
    rc=0
    case "$bad" in
      missing-report) record_review "$case_dir" "$url" "$head" --report '' > "$case_dir/out" 2>&1 || rc=$? ;;
      invalid-verdict) record_review "$case_dir" "$url" "$head" --verdict MAYBE > "$case_dir/out" 2>&1 || rc=$? ;;
      invalid-url) record_review "$case_dir" nonsense "$head" > "$case_dir/out" 2>&1 || rc=$? ;;
      empty-words) review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words '' > "$case_dir/out" 2>&1 || rc=$? ;;
      empty-groups) record_review "$case_dir" "$url" "$head" --author-groups '{}' > "$case_dir/out" 2>&1 || rc=$? ;;
      blank-reader) record_review "$case_dir" "$url" "$head" --reader-model '' > "$case_dir/out" 2>&1 || rc=$? ;;
      blank-author) record_review "$case_dir" "$url" "$head" --author-groups '{"all":["gpt 5"]}' > "$case_dir/out" 2>&1 || rc=$? ;;
      captain-head) review_record_command "$case_dir" captain-word --pr "$url" --head main --words 'Merge it.' > "$case_dir/out" 2>&1 || rc=$? ;;
    esac
    expect_code 2 "$rc" "$bad must refuse invalid field"
    case "$bad" in
      missing-report) assert_grep report "$case_dir/out" "invalid report named" ;;
      invalid-verdict) assert_grep verdict "$case_dir/out" "invalid verdict named" ;;
      invalid-url) assert_grep pr "$case_dir/out" "invalid PR named" ;;
      empty-words) assert_grep words "$case_dir/out" "empty words named" ;;
      empty-groups) assert_grep author_groups "$case_dir/out" "empty authors named" ;;
      blank-reader) assert_grep 'reader_model must be an exact model id' "$case_dir/out" "blank reader model named" ;;
      blank-author) assert_grep 'author_groups model must be an exact model id' "$case_dir/out" "invalid author model named" ;;
      captain-head) assert_grep head "$case_dir/out" "captain-word head named" ;;
    esac
  done
  [ ! -e "$case_dir/state/review-records.jsonl" ] || fail "refused input must not append a record"
  rc=0
  FM_HOME="$case_dir/no-such-home" "$ROOT/bin/fm-review-record.py" captain-word --pr "$url" --head "$head" \
    --words 'Merge it.' > "$case_dir/out" 2>&1 || rc=$?
  expect_code 2 "$rc" "a missing home must refuse the write"
  assert_grep 'does not exist' "$case_dir/out" "missing home named"
  [ ! -e "$case_dir/no-such-home" ] || fail "a missing home must not be created"
  record_review "$case_dir" "$url" "$head" --verdict FAIL > /dev/null || fail "record FAIL"
  cp "$case_dir/state/review-records.jsonl" "$case_dir/first-record"
  record_review "$case_dir" "$url" "$head" --reader-model Claude-Sonnet-5-5 \
    --author-groups '{"initial":["openai-codex/gpt-5.1-codex"],"fixes":["Gemini-3-Pro","o3"]}' > /dev/null || fail "record grouped PASS"
  review_record_command "$case_dir" latest --pr "$url" > "$case_dir/latest" || fail "read newest record"
  # shellcheck disable=SC2016  # jq program; single quotes are intended.
  "$JQ_BIN" -e --arg pr "$url" --arg head "$head" --arg report "$case_dir/review.md" '
    .review | .pr == $pr and .head == $head and .verdict == "PASS"
    and .reader_model == "Claude-Sonnet-5-5" and .reader_family == "anthropic"
    and .author_groups == {initial:[{model:"openai-codex/gpt-5.1-codex",family:"openai"}],
      fixes:[{model:"Gemini-3-Pro",family:"google"},{model:"o3",family:"openai"}]}
    and .loosens_deny_allow_list == "no" and .widens_guard == "no"
    and .customer_data_billing_spend == "no" and .report == $report' "$case_dir/latest" >/dev/null \
    || fail "latest must preserve all review fields and groups"
  "$JQ_BIN" -sce 'length == 2 and .[0].verdict == "FAIL" and .[1].verdict == "PASS"' \
    "$case_dir/state/review-records.jsonl" >/dev/null || fail "review history must remain append-only"
  IFS= read -r bad < "$case_dir/state/review-records.jsonl"
  printf '%s\n' "$bad" > "$case_dir/retained-first"
  cmp -s "$case_dir/first-record" "$case_dir/retained-first" || fail "append changed existing bytes"
  pass "review helper validates fields, retains history, and returns newest canonical grouped evidence"
}

test_review_record_derives_model_families() {
  local case_dir head url
  case_dir=$(make_case review-model-families)
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  record_review "$case_dir" "$url" "$head" --reader-model openrouter/x-ai/grok-4 --author-groups '{
    "a":["claude-opus-5-5[1m]","anthropic/claude-haiku-5-5"],"o":["gpt-5.1-codex","chatgpt-4o","o4-mini","codex-mini"],
    "g":["gemini-3-pro","gemma-3"],"d":["deepseek-v4"],"m":["kimi-k2","moonshot-v1"],"l":["llama-4-maverick"],
    "u":["mistral-large","mystery-9"]}' > /dev/null || fail "record every family"
  review_record_command "$case_dir" latest --pr "$url" > "$case_dir/latest" || fail "read derived families"
  "$JQ_BIN" -e '.review | .reader_family == "xai" and (.author_groups | map_values(map(.family))) ==
    {a:["anthropic","anthropic"],o:["openai","openai","openai","openai"],g:["google","google"],
     d:["deepseek"],m:["moonshot","moonshot"],l:["meta"],u:["unknown","unknown"]}' "$case_dir/latest" >/dev/null \
    || fail "model ids must derive their closed-set family, with unknown otherwise: $(cat "$case_dir/latest")"
  pass "review helper derives each family from the exact model id and records unknown otherwise"
}

test_review_record_survives_a_later_family_change() {
  local case_dir head url rc
  case_dir=$(make_case review-family-added-later)
  : > "$case_dir/explicit-review"
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  add_gh_mocks "$case_dir" "$head"
  printf '\nmodel=kimi-k2\n' >> "$case_dir/state/task-x1.meta"
  record_review "$case_dir" "$url" "$head" --author-groups '{"all":["kimi-k2"]}' >/dev/null || fail "record kimi-authored PASS"
  record_review "$case_dir" https://github.com/example/repo/pull/10 "$head" >/dev/null || fail "record another PR's PASS"
  # Rows written before moonshot joined the closed set stored kimi as unknown.
  "$JQ_BIN" -c 'if .pr | endswith("/pull/9") then .author_groups.all[0].family = "unknown" else . end' \
    "$case_dir/state/review-records.jsonl" > "$case_dir/older-ledger" || fail "could not write the older ledger"
  mv "$case_dir/older-ledger" "$case_dir/state/review-records.jsonl"
  review_record_command "$case_dir" latest --pr https://github.com/example/repo/pull/10 > "$case_dir/latest" \
    || fail "a row stored under an older family set must stay valid: $(cat "$case_dir/latest")"
  rc=0
  run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "a family added after the row was stored must let the merge proceed: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  "$JQ_BIN" -se '.[0].author_groups.all[0].family == "unknown"' "$case_dir/state/review-records.jsonl" >/dev/null \
    || fail "verify must not rewrite stored history"
  pass "a family added after a row was stored leaves the row valid and verify derives the current family"
}

test_recorded_review_merge_conditions() {
  local case_dir head url scenario rc expected
  head=1111111111111111111111111111111111111111
  url=https://github.com/example/repo/pull/9
  for scenario in stale same-family same-family-model cross-family-model unknown-reader unknown-author-captain fail trigger-list trigger-guard trigger-data other-pr stale-captain-word captain-word captain-only stale-captain-only valid newest-fail captain-then-fail captain-fail-stale-pass captain-fail-stale-fail captain-fail-unknown-pass captain-fail-same-family-pass fail-then-captain captain-fail-pass; do
    case_dir=$(make_case "review-$scenario")
    : > "$case_dir/explicit-review"
    add_gh_mocks "$case_dir" "$head"
    case "$scenario" in
      stale) record_review "$case_dir" "$url" 2222222222222222222222222222222222222222 >/dev/null; expected='head mismatch' ;;
      same-family) record_review "$case_dir" "$url" "$head" --author-groups '{"initial":["gpt-5.1-codex"],"fixes":["claude-opus-5-5"]}' >/dev/null; expected=reader_family ;;
      same-family-model) record_review "$case_dir" "$url" "$head" --reader-model claude-sonnet-5-5 --author-groups '{"all":["claude-bridge/claude-opus-5-5"]}' >/dev/null; expected='uncovered commit group' ;;
      cross-family-model)
        printf '\nmodel=kimi-k2\n' >> "$case_dir/state/task-x1.meta"
        record_review "$case_dir" "$url" "$head" --author-groups '{"all":["kimi-k2"]}' >/dev/null ;;
      unknown-reader) record_review "$case_dir" "$url" "$head" --reader-model mistral-large >/dev/null; expected='model family unknown for newest reader mistral-large' ;;
      unknown-author-captain)
        record_review "$case_dir" "$url" "$head" --author-groups '{"all":["mistral-large"]}' >/dev/null
        review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'Merge PR 9 despite the unknown author family.' >/dev/null ;;
      fail) record_review "$case_dir" "$url" "$head" --verdict FAIL >/dev/null; expected=verdict ;;
      newest-fail)
        record_review "$case_dir" "$url" "$head" >/dev/null
        record_review "$case_dir" "$url" "$head" --verdict FAIL >/dev/null; expected=verdict ;;
      trigger-list) record_review "$case_dir" "$url" "$head" --loosens-deny-allow-list yes >/dev/null ;;
      trigger-guard) record_review "$case_dir" "$url" "$head" --widens-guard yes >/dev/null ;;
      trigger-data) record_review "$case_dir" "$url" "$head" --customer-data-billing-spend yes >/dev/null ;;
      other-pr|stale-captain-word|captain-word)
        record_review "$case_dir" "$url" "$head" --customer-data-billing-spend yes \
          --reader-model gpt-5.1-codex >/dev/null
        expected=reader_family
        if [ "$scenario" = other-pr ]; then
          review_record_command "$case_dir" captain-word --pr https://github.com/example/repo/pull/10 --head "$head" --words 'Merge this PR.' >/dev/null
        elif [ "$scenario" = stale-captain-word ]; then
          review_record_command "$case_dir" captain-word --pr "$url" --head 2222222222222222222222222222222222222222 --words 'Merge this PR.' >/dev/null
        elif [ "$scenario" = captain-word ]; then
          review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'Merge this PR despite the spend trigger.' >/dev/null
          review_record_command "$case_dir" latest --pr "$url" > "$case_dir/latest"
          "$JQ_BIN" -e '.["captain-word"].words == "Merge this PR despite the spend trigger."' "$case_dir/latest" >/dev/null \
            || fail "captain exact words not preserved"
        fi ;;
      captain-only) review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'Merge the approved pull request.' >/dev/null ;;
      stale-captain-only)
        review_record_command "$case_dir" captain-word --pr "$url" --head 2222222222222222222222222222222222222222 --words 'Merge the approved pull request.' >/dev/null
        expected='review record is missing' ;;
      valid) record_review "$case_dir" "$url" "$head" >/dev/null ;;
      captain-then-fail|captain-fail-stale-pass|captain-fail-stale-fail|captain-fail-unknown-pass|captain-fail-same-family-pass)
        review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'Merge PR 9.' >/dev/null
        record_review "$case_dir" "$url" "$head" --verdict FAIL >/dev/null
        expected='verdict is FAIL at live head' ;;
      fail-then-captain)
        record_review "$case_dir" "$url" "$head" --verdict FAIL >/dev/null
        review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'Merge PR 9 despite the FAIL.' >/dev/null ;;
      captain-fail-pass)
        review_record_command "$case_dir" captain-word --pr "$url" --head "$head" --words 'Merge PR 9.' >/dev/null
        record_review "$case_dir" "$url" "$head" --verdict FAIL >/dev/null
        record_review "$case_dir" "$url" "$head" >/dev/null ;;
    esac
    case "$scenario" in
      captain-fail-stale-pass) record_review "$case_dir" "$url" 2222222222222222222222222222222222222222 >/dev/null ;;
      captain-fail-stale-fail) record_review "$case_dir" "$url" 2222222222222222222222222222222222222222 --verdict FAIL >/dev/null ;;
      captain-fail-unknown-pass) record_review "$case_dir" "$url" "$head" --reader-model mistral-large >/dev/null ;;
      captain-fail-same-family-pass) record_review "$case_dir" "$url" "$head" --reader-model claude-sonnet-5-5 --author-groups '{"all":["claude-opus-5-5"]}' >/dev/null ;;
    esac
    rc=0
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    case "$scenario" in
      valid|trigger-list|trigger-guard|trigger-data|captain-word|captain-only|cross-family-model|unknown-author-captain|fail-then-captain|captain-fail-pass)
        expect_code 0 "$rc" "$scenario must merge"
        assert_logged_gh_merge "$case_dir" 9 example/repo --squash ;;
      *)
        expect_code 1 "$rc" "$scenario must refuse"
        assert_grep "$expected" "$case_dir/stderr" "$scenario refusal names field"
        assert_grep 'fm-review-record.py' "$case_dir/stderr" "$scenario refusal names completing step"
        assert_no_grep '^pr merge ' "$case_dir/gh.log" "$scenario must never call merge" ;;
    esac
    pass "recorded review merge condition: $scenario"
  done
}

test_github_zero_exit_queue_required_refuses_with_exact_retry() {
  local case_dir rc
  case_dir=$(make_case github-zero-exit-queue-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2121212121212121212121212121212121212121
  write_github_outcome "$case_dir" OPEN false false 'release/2026'
  printf 'merge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/56 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-zero-exit-queue-required: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the concrete observed state"
  assert_grep 'base branch release/2026 requires the merge queue' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the queue requirement"
  assert_grep '--attended-override -- --auto --rebase' "$case_dir/stderr" \
    "github-zero-exit-queue-required: refusal did not name the exact compatible flags"
  assert_grep 'api --paginate repos/example/repo/rules/branches/release%2F2026' "$case_dir/gh.log" \
    "github-zero-exit-queue-required: queue rules were not read with pagination and encoded branch path"
  assert_logged_gh_merge "$case_dir" 56 example/repo --squash
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "github-zero-exit-queue-required: the wrapper attempted more than one merge"
  assert_no_grep --auto "$case_dir/gh.log" \
    "github-zero-exit-queue-required: queue flags were auto-applied to the attempted merge"
  assert_grep 'pr=https://github.com/example/repo/pull/56' "$case_dir/state/task-x1.meta" \
    "github-zero-exit-queue-required: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-zero-exit-queue-required: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge reports exact queue retry flags after a zero-exit false success"
}

test_github_closed_unqueued_outcome_omits_retry_flags() {
  local case_dir rc
  case_dir=$(make_case github-closed-unqueued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2323232323232323232323232323232323232323
  write_github_outcome "$case_dir" CLOSED false false master
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/57 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-closed-unqueued: an unproved merge must fail"
  assert_grep 'state=CLOSED, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-closed-unqueued: refusal did not name the concrete observed state"
  assert_no_grep 'requires the merge queue' "$case_dir/stderr" \
    "github-closed-unqueued: closed PR received unusable queue guidance"
  assert_no_grep '--attended-override -- --auto --merge' "$case_dir/stderr" \
    "github-closed-unqueued: closed PR received retry flags"
  assert_grep 'pr=https://github.com/example/repo/pull/57' "$case_dir/state/task-x1.meta" \
    "github-closed-unqueued: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-closed-unqueued: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge omits merge-queue retry guidance for a closed GitHub PR"
}

test_github_agreeing_queue_rules_keep_retry_guidance() {
  local case_dir rc
  case_dir=$(make_case github-agreeing-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2424242424242424242424242424242424242424
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=REBASE\nmerge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/58 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-agreeing-queue-rules: an unproved merge must fail"
  assert_grep 'base branch main requires the merge queue' "$case_dir/stderr" \
    "github-agreeing-queue-rules: refusal did not name the queue requirement"
  assert_grep '--attended-override -- --auto --rebase' "$case_dir/stderr" \
    "github-agreeing-queue-rules: agreeing rules omitted exact retry flags"
  assert_no_grep 'exact retry flags are ambiguous' "$case_dir/stderr" \
    "github-agreeing-queue-rules: agreeing rules were reported as ambiguous"
  pass "fm-pr-merge aggregates agreeing merge-queue rules"
}

test_github_conflicting_queue_rules_report_ambiguity() {
  local case_dir rc
  case_dir=$(make_case github-conflicting-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2525252525252525252525252525252525252525
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\nmerge_method=SQUASH\nmerge_method=SQUASH\n' \
    > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/59 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-conflicting-queue-rules: an unproved merge must fail"
  assert_grep 'base branch main has conflicting merge queue methods (MERGE, SQUASH)' \
    "$case_dir/stderr" \
    "github-conflicting-queue-rules: conflicting methods were not named"
  assert_no_grep '--attended-override -- --auto --merge' "$case_dir/stderr" \
    "github-conflicting-queue-rules: an exact retry method was guessed"
  assert_no_grep '--attended-override -- --auto --squash' "$case_dir/stderr" \
    "github-conflicting-queue-rules: an exact retry method was guessed"
  assert_no_grep 'SQUASH, SQUASH' "$case_dir/stderr" \
    "github-conflicting-queue-rules: a repeated queue method was named twice"
  pass "fm-pr-merge reports ambiguity for conflicting merge-queue rules"
}

test_verified_merge_records_pr_and_head() {
  local case_dir rc
  case_dir=$(make_case records-before-merge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" deadbeefcafefeed0000000000000000deadbeef
  : > "$case_dir/gh-axi.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "records-before-merge: fm-pr-merge should succeed"
  assert_grep 'pr=https://github.com/example/repo/pull/9' "$case_dir/state/task-x1.meta" \
    "records-before-merge: pr= was not recorded"
  assert_grep 'pr_head=deadbeefcafefeed0000000000000000deadbeef' "$case_dir/state/task-x1.meta" \
    "records-before-merge: pr_head= was not recorded"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  assert_no_grep 'pipeline author family not recorded' "$case_dir/state/task-x1.merge-authority" \
    'known pipeline merge must not invent missing provenance'
  bash -c 'FM_HOME="$2/home"; FM_STATE_OVERRIDE="$2/state";
    . "$1/bin/fm-wake-lib.sh"; . "$1/bin/fm-merge-authority-lib.sh";
    fm_merge_authority_read "$2/state" task-x1 github github.com example/repo 9 &&
    [ "$FM_MERGE_AUTHORITY" = attended ] && [ -z "$FM_MERGE_AUTHORITY_REVIEW_FACT" ]' \
    test "$ROOT" "$case_dir" || fail 'legacy six-line authority record remains readable without a fact'
  pass "fm-pr-merge records pr= and pr_head= for a verified GitHub merge"
}

# The forge call is the point of no return: once gh-axi has merged, nothing this
# script does afterwards can un-merge it. Proving pr= is already in the task's
# meta at that moment is what makes a later failure unable to lose the merge.
test_pr_metadata_is_recorded_before_the_forge_call() {
  local case_dir rc
  case_dir=$(make_case records-ahead-of-forge-call)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/meta-at-merge"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/62 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "records-ahead-of-forge-call: fm-pr-merge should succeed"
  assert_logged_gh_merge "$case_dir" 62 example/repo --squash
  assert_grep 'pr=https://github.com/example/repo/pull/62' "$case_dir/meta-at-merge" \
    "records-ahead-of-forge-call: the merge ran before pr= was recorded"
  pass "fm-pr-merge records pr= before the forge call can land the merge"
}

test_merge_failure_propagates_after_recording() {
  local case_dir rc
  case_dir=$(make_case merge-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  : > "$case_dir/gh-axi.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/13 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "merge-fails: fm-pr-merge should propagate the gh-axi merge failure"
  assert_grep 'pr=https://github.com/example/repo/pull/13' "$case_dir/state/task-x1.meta" \
    "merge-fails: pr= should already be recorded even though the merge itself failed"
  pass "fm-pr-merge propagates a real merge failure without silently succeeding"
}

test_github_open_unqueued_outcome_refuses() {
  local case_dir rc
  case_dir=$(make_case github-open-unqueued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2020202020202020202020202020202020202020
  write_github_outcome "$case_dir" OPEN false false master
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/52 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-open-unqueued: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-open-unqueued: refusal did not name the concrete observed state"
  assert_grep 'pr=https://github.com/example/repo/pull/52' "$case_dir/state/task-x1.meta" \
    "github-open-unqueued: the attempted merge lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-open-unqueued: the attempted merge did not leave its poll armed"
  pass "fm-pr-merge refuses a GitHub merge call that leaves the PR open and unqueued"
}

# GitHub reports mergeable=UNKNOWN for a short while after a push or a base
# branch change while it recomputes mergeability. When that is the only
# failing condition, the gate re-reads and re-checks every live condition on
# a bounded retry instead of refusing a pull request that is simply pending.
test_github_mergeable_unknown_retries_then_succeeds() {
  local case_dir rc head
  head=4242424242424242424242424242424242424242
  case_dir=$(make_case github-mergeable-unknown-then-mergeable)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' UNKNOWN MERGEABLE > "$case_dir/mergeable-sequence"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/83 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "github-mergeable-unknown-then-mergeable: a merge should succeed once mergeable resolves"
  [ "$(grep -c '^pr view .*mergeStateStatus' "$case_dir/gh.log")" -eq 2 ] \
    || fail "github-mergeable-unknown-then-mergeable: expected exactly 2 mergeable reads, got $(grep -c '^pr view .*mergeStateStatus' "$case_dir/gh.log")"
  assert_logged_gh_merge "$case_dir" 83 example/repo --squash
  [ "$(grep -c '^pr merge ' "$case_dir/gh.log")" -eq 1 ] \
    || fail "github-mergeable-unknown-then-mergeable: the wrapper attempted more than one merge"
  assert_grep 'pr=https://github.com/example/repo/pull/83' "$case_dir/state/task-x1.meta" \
    "github-mergeable-unknown-then-mergeable: pr= was not recorded"
  pass "fm-pr-merge retries a bounded number of times when mergeable is UNKNOWN and merges once it resolves"
}

# Every attempt still reads mergeable=UNKNOWN: the bound is spent and the gate
# reports mergeability as still pending rather than calling the pull request
# unmergeable, never attempting a merge on an unresolved read.
test_github_mergeable_unknown_exhausts_bound_and_reports_pending() {
  local case_dir rc head
  head=4343434343434343434343434343434343434343
  case_dir=$(make_case github-mergeable-unknown-exhausted)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' UNKNOWN > "$case_dir/mergeable-sequence"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/84 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-mergeable-unknown-exhausted: a mergeable read that never resolves must still fail"
  [ "$(grep -c '^pr view .*mergeStateStatus' "$case_dir/gh.log")" -eq 5 ] \
    || fail "github-mergeable-unknown-exhausted: expected exactly 5 bounded mergeable reads, got $(grep -c '^pr view .*mergeStateStatus' "$case_dir/gh.log")"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-mergeable-unknown-exhausted: a merge was attempted while mergeable never resolved"
  assert_grep "mergeability for https://github.com/example/repo/pull/84 is still being computed by GitHub; retry shortly" \
    "$case_dir/stderr" \
    "github-mergeable-unknown-exhausted: the exhausted retry did not report mergeability as still pending"
  pass "fm-pr-merge reports mergeability still pending after its bounded UNKNOWN retry is spent"
}

# A check that turns red between two UNKNOWN reads must refuse on the re-check:
# the retry re-reads every live condition, not only mergeable.
test_github_mergeable_unknown_retry_rechecks_checks() {
  local case_dir rc head
  head=4545454545454545454545454545454545454545
  case_dir=$(make_case github-mergeable-unknown-check-turns-red)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  printf '%s\n' UNKNOWN 'UNKNOWN FAILURE' > "$case_dir/mergeable-sequence"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  FM_TEST_GH_MERGEABLE_SEQUENCE="$case_dir/mergeable-sequence" \
  FM_PR_GITHUB_MERGEABLE_RETRY_DELAY=0 \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/86 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-mergeable-unknown-check-turns-red: a check that turned red must refuse"
  [ "$(grep -c '^pr view .*mergeStateStatus' "$case_dir/gh.log")" -eq 2 ] \
    || fail "github-mergeable-unknown-check-turns-red: expected exactly 2 reads, got $(grep -c '^pr view .*mergeStateStatus' "$case_dir/gh.log")"
  assert_grep "check 'ci' is not green" "$case_dir/stderr" \
    "github-mergeable-unknown-check-turns-red: the re-check did not refuse the red check"
  assert_no_grep 'still being computed' "$case_dir/stderr" \
    "github-mergeable-unknown-check-turns-red: a red check was reported as mergeability pending"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-mergeable-unknown-check-turns-red: gh pr merge ran after a check turned red"
  pass "fm-pr-merge refuses on the UNKNOWN re-check when a check turned red between reads"
}

# A real conflict (mergeable=CONFLICTING) is a different condition from GitHub
# still computing mergeability, and must refuse immediately like every other
# refusal, never retried.
test_github_mergeable_conflicting_is_not_retried() {
  local case_dir rc head
  head=4444444444444444444444444444444444444444
  case_dir=$(make_case github-mergeable-conflicting)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" "$head"
  jq -c '.mergeable = "CONFLICTING"' "$case_dir/github-view.json" > "$case_dir/github-view.tmp"
  mv "$case_dir/github-view.tmp" "$case_dir/github-view.json"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/85 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-mergeable-conflicting: a genuine conflict must refuse"
  [ "$(grep -c '^pr view .*mergeStateStatus' "$case_dir/gh.log")" -eq 1 ] \
    || fail "github-mergeable-conflicting: a genuine conflict was retried instead of refused immediately"
  assert_grep 'mergeable is "CONFLICTING", not MERGEABLE' "$case_dir/stderr" \
    "github-mergeable-conflicting: the conflict was not named"
  assert_no_grep 'still being computed' "$case_dir/stderr" \
    "github-mergeable-conflicting: a genuine conflict was reported as still being computed"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "github-mergeable-conflicting: gh pr merge ran on a conflicting PR"
  pass "fm-pr-merge refuses a genuine mergeable conflict immediately, without retrying"
}

test_github_unreadable_outcome_keeps_pr_bookkeeping() {
  local case_dir rc
  case_dir=$(make_case github-outcome-read-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3131313131313131313131313131313131313131
  add_gh_mock_outcome_read_fails "$case_dir" 3131313131313131313131313131313131313131
  add_gh_axi_mock_view_fails "$case_dir"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/57 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-outcome-read-fails: an unreadable outcome must fail"
  assert_grep 'could not read the GitHub pull request outcome after the merge attempt' \
    "$case_dir/stderr" "github-outcome-read-fails: the unreadable outcome was not reported"
  assert_grep 'the gh read failed and the gh-axi view could not prove the outcome either' \
    "$case_dir/stderr" "github-outcome-read-fails: the refusal did not name both failed reads"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-outcome-read-fails: an unproved merge was reported as verified"
  # The merge call itself returned success, so the pull request may well have
  # landed. Losing the reference here would leave teardown with nothing to
  # verify against and no merge poll to catch up.
  assert_grep 'pr=https://github.com/example/repo/pull/57' "$case_dir/state/task-x1.meta" \
    "github-outcome-read-fails: a successful merge call lost its PR reference"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-outcome-read-fails: no merge poll was armed for a merge that may have landed"
  pass "fm-pr-merge keeps PR bookkeeping when it cannot read a successful merge call's outcome"
}

test_github_refusal_quotes_the_forge_output() {
  local case_dir rc
  case_dir=$(make_case github-refusal-quotes-forge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 6161616161616161616161616161616161616161
  printf '%s\n' 'will be added to the merge queue when all requirements are met' \
    > "$case_dir/github-merge-output"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/65 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-refusal-quotes-forge: an unproved merge must fail"
  assert_grep 'error: > will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    "github-refusal-quotes-forge: the forge's own explanation was discarded on the refusal"
  assert_grep "not this script's verdict" "$case_dir/stderr" \
    "github-refusal-quotes-forge: the forge's text was not marked as the forge's own"
  assert_grep 'error: GitHub merge outcome was not successful: state=OPEN, merged=false, isInMergeQueue=false' \
    "$case_dir/stderr" "github-refusal-quotes-forge: the wrapper's own verdict was lost"
  # A forge sentence about the merge queue must never stand on its own line, or
  # it reads as this script's verdict rather than as quoted forge output.
  ! grep -qxF 'will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    || fail "github-refusal-quotes-forge: forge text was emitted as the wrapper's own line"
  assert_no_grep 'will be added to the merge queue' "$case_dir/stdout" \
    "github-refusal-quotes-forge: the forge's unverified report leaked to stdout"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-refusal-quotes-forge: an unproved merge was reported as verified"
  pass "fm-pr-merge refuses with the forge's own output quoted apart from its verdict"
}

test_github_unreadable_outcome_refusal_quotes_the_forge_output() {
  local case_dir rc
  case_dir=$(make_case github-unreadable-outcome-quotes-forge)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8787878787878787878787878787878787878787
  printf '%s\n' 'will be added to the merge queue when all requirements are met' \
    > "$case_dir/github-merge-output"
  add_gh_axi_mock_view_fails "$case_dir"
  add_gh_mock_outcome_read_fails "$case_dir" 8787878787878787878787878787878787878787
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-unreadable-outcome-quotes-forge: an unreadable outcome must fail"
  assert_grep 'could not read the GitHub pull request outcome after the merge attempt' \
    "$case_dir/stderr" \
    "github-unreadable-outcome-quotes-forge: the unreadable outcome was not reported"
  assert_grep 'error: > will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    "github-unreadable-outcome-quotes-forge: the forge's only evidence was discarded"
  ! grep -qxF 'will be added to the merge queue when all requirements are met' \
    "$case_dir/stderr" \
    || fail "github-unreadable-outcome-quotes-forge: forge text was emitted as the wrapper's own line"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-unreadable-outcome-quotes-forge: an unproved merge was reported as verified"
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-unreadable-outcome-quotes-forge: the attempted merge lost its merge poll"
  pass "fm-pr-merge quotes the forge output when it cannot read the outcome either"
}

test_github_accepted_queue_flags_do_not_echo_back_the_same_command() {
  local case_dir rc
  case_dir=$(make_case github-accepted-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8181818181818181818181818181818181818181
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/68 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-accepted-queue-flags: an unproved merge must still fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-accepted-queue-flags: refusal did not name the concrete observed state"
  assert_grep 'this run refuses even though the request for https://github.com/example/repo/pull/68 was accepted with the exact flags base branch main requires (--auto --merge)' \
    "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal did not explain that the right flags were already used"
  assert_grep "re-check the pull request's merge queue state" "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal named no concrete next step"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-accepted-queue-flags: the refusal echoed back the command that just refused"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-accepted-queue-flags: an unproved merge was reported as verified"
  pass "fm-pr-merge does not echo back queue flags the caller already used"
}

test_github_mismatched_queue_flags_still_name_the_retry() {
  local case_dir rc
  case_dir=$(make_case github-mismatched-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8282828282828282828282828282828282828282
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=REBASE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/69 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-mismatched-queue-flags: an unproved merge must still fail"
  assert_grep 'base branch main requires the merge queue; retry with:' "$case_dir/stderr" \
    "github-mismatched-queue-flags: a caller method the queue does not use lost its retry guidance"
  assert_grep '--attended-override -- --auto --rebase' "$case_dir/stderr" \
    "github-mismatched-queue-flags: the exact compatible flags were not named"
  pass "fm-pr-merge still names retry flags when the caller used a different method"
}

test_github_unrecognised_queue_method_still_names_the_queue() {
  local case_dir rc
  case_dir=$(make_case github-unrecognised-queue-method)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8383838383838383838383838383838383838383
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=FASTFORWARD\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/70 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-unrecognised-queue-method: an unproved merge must fail"
  assert_grep 'base branch main requires the merge queue, but its configured merge method (FASTFORWARD) is not one this script recognises' \
    "$case_dir/stderr" \
    "github-unrecognised-queue-method: a readable queue rule produced no queue mention: $(cat "$case_dir/stderr")"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-unrecognised-queue-method: retry flags were named for a method nothing recognises"
  assert_no_grep '--auto --' "$case_dir/stderr" \
    "github-unrecognised-queue-method: a merge method was guessed for the caller"
  pass "fm-pr-merge names the queue requirement even when its method is unrecognised"
}

test_github_unreadable_queue_rules_are_not_reported_as_no_queue() {
  local case_dir rc
  case_dir=$(make_case github-unreadable-queue-rules)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8484848484848484848484848484848484848484
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules-fail"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/71 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-unreadable-queue-rules: an unproved merge must fail"
  assert_grep 'the branch rules for base branch main could not be read' "$case_dir/stderr" \
    "github-unreadable-queue-rules: an unreadable rules response read like a queue-less base"
  assert_no_grep 'retry with:' "$case_dir/stderr" \
    "github-unreadable-queue-rules: retry flags were named from rules nothing could read"
  pass "fm-pr-merge distinguishes unreadable branch rules from a base with no merge queue"
}

# A repository whose plan does not expose branch rules answers the rules
# endpoint with a 403 whose body is GitHub's own plan-upgrade message, not a
# generic auth or rate-limit failure. That repository cannot have a
# merge_queue rule either, so it must read as no queue rather than unreadable
# - an attended read still fails the merge here only because the queue-aware
# outcome read (api graphql) was never set up for this case, exactly like the
# no-queue-rule case below; the queue read itself is proven by the absence of
# 'merge-queue' wording in the refusal.
test_github_plan_gated_403_reads_as_no_queue() {
  local case_dir rc
  case_dir=$(make_case github-plan-gated-403)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8989898989898989898989898989898989898989
  write_github_outcome "$case_dir" OPEN false false main
  printf 'gh: Upgrade to GitHub Pro or make this repository public to enable this feature (HTTP 403)\n' \
    > "$case_dir/github-rules-fail-body"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/75 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-plan-gated-403: an unproved merge must fail"
  assert_no_grep 'merge queue' "$case_dir/stderr" \
    "github-plan-gated-403: a plan-gated 403 was read as an unreadable or present queue rule"
  assert_no_grep 'could not be read' "$case_dir/stderr" \
    "github-plan-gated-403: a plan-gated 403 was reported as an unreadable rules response"
  pass "fm-pr-merge reads a plan-gated 403 on branch rules as no merge queue, not unreadable"
}

test_github_no_queue_rule_says_nothing_about_a_queue() {
  local case_dir rc
  case_dir=$(make_case github-no-queue-rule)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8585858585858585858585858585858585858585
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/72 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-no-queue-rule: an unproved merge must fail"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-no-queue-rule: refusal did not name the concrete observed state"
  assert_no_grep 'merge queue' "$case_dir/stderr" \
    "github-no-queue-rule: a base with no queue rule was told it requires the merge queue"
  pass "fm-pr-merge says nothing about a merge queue when the base branch has no queue rule"
}

test_github_unmerged_fallback_cannot_replace_queue_aware_read() {
  local case_dir rc
  case_dir=$(make_case github-unmerged-fallback)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8686868686868686868686868686868686868686
  add_gh_mock_outcome_read_fails "$case_dir"
  cat > "$case_dir/fakebin/gh-axi" <<'SH'
#!/usr/bin/env bash
printf '%s\n' "$*" >> "$FM_TEST_GH_AXI_LOG"
case "${1:-} ${2:-}" in
  "pr view") printf 'pull_request:\n  number: %s\n  state: open\n' "$3" ;;
esac
exit 0
SH
  chmod +x "$case_dir/fakebin/gh-axi"
  : > "$case_dir/gh-axi.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/73 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-unmerged-fallback: an unproved merge must fail"
  assert_grep 'pr view 73 --repo example/repo' "$case_dir/gh-axi.log" \
    "github-unmerged-fallback: the fallback view was not consulted"
  assert_grep 'the gh read failed and the gh-axi view could not prove the outcome either' \
    "$case_dir/stderr" \
    "github-unmerged-fallback: an unmerged fallback was treated as a readable outcome"
  assert_no_grep 'GitHub merge outcome was not successful' "$case_dir/stderr" \
    "github-unmerged-fallback: an unmerged fallback reached detailed outcome handling"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-unmerged-fallback: an unproved merge was reported as verified"
  pass "fm-pr-merge accepts only a proved merge from the gh-axi fallback"
}

test_github_auto_merge_without_queue_refuses_legibly() {
  local case_dir rc spelling
  for spelling in --auto --auto=true; do
    case_dir=$(make_case "github-auto-no-queue${spelling#--auto}")
    mkdir -p "$case_dir/wt"
    add_gh_mocks "$case_dir" 7171717171717171717171717171717171717171
    write_github_outcome "$case_dir" OPEN false false main
    : > "$case_dir/github-rules"
    : > "$case_dir/gh-axi.log"
    : > "$case_dir/gh.log"

    rc=0
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/66 \
      --attended-override -- "$spelling" --merge \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

    expect_code 1 "$rc" "github-auto-no-queue: an armed but unlanded auto-merge must still fail"
    assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
      "github-auto-no-queue: refusal did not name the concrete observed state"
    assert_grep 'auto-merge was requested and armed for https://github.com/example/repo/pull/66' \
      "$case_dir/stderr" "github-auto-no-queue: the refusal never explained the armed auto-merge"
    assert_grep 'nothing is merged or in the merge queue yet' "$case_dir/stderr" \
      "github-auto-no-queue: the refusal left the operator to infer the pending state"
    assert_logged_gh_merge "$case_dir" 66 example/repo "$spelling" --merge
    [ "$(grep '^pr merge ' "$case_dir/gh.log" | grep -vc -- '--disable-auto')" -eq 1 ] \
      || fail "github-auto-no-queue: the wrapper attempted more than one merge"
    assert_grep 'pr=https://github.com/example/repo/pull/66' "$case_dir/state/task-x1.meta" \
      "github-auto-no-queue: the attempted merge lost its PR reference"
    assert_present "$case_dir/state/task-x1.check.sh" \
      "github-auto-no-queue: the attempted merge did not leave its poll armed"
  done
  pass "fm-pr-merge explains an armed auto-merge that landed nothing on a queue-less base"
}

test_github_failed_merge_never_claims_armed_auto_merge() {
  local case_dir rc
  case_dir=$(make_case github-auto-merge-command-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" OPEN false false main
  : > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/67 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-auto-merge-command-fails: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-auto-merge-command-fails: the original forge error was masked"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-auto-merge-command-fails: refusal did not name the concrete observed state"
  assert_no_grep 'armed' "$case_dir/stderr" \
    "github-auto-merge-command-fails: a failed merge command was reported as an armed auto-merge"
  assert_grep 'auto-merge was requested for https://github.com/example/repo/pull/67' \
    "$case_dir/stderr" \
    "github-auto-merge-command-fails: the refusal never said auto-merge had only been requested"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-auto-merge-command-fails: a failed merge command was reported as verified"
  pass "fm-pr-merge never reports auto-merge as armed when the merge command failed"
}

test_github_failed_merge_with_queue_flags_never_claims_acceptance() {
  local case_dir rc
  case_dir=$(make_case github-failed-merge-queue-flags)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" OPEN false false main
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/74 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-failed-merge-queue-flags: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the original forge error was masked"
  assert_grep 'state=OPEN, merged=false, isInMergeQueue=false' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: refusal did not name the concrete observed state"
  assert_no_grep 'was accepted with the exact flags' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: a failed merge command was reported as an accepted request"
  assert_no_grep 'armed' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: a failed merge command was reported as an armed auto-merge"
  assert_grep 'base branch main requires the merge queue; retry with:' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the failed merge command lost its concrete retry guidance"
  assert_grep 'task-x1 https://github.com/example/repo/pull/74 --attended-override -- --auto --merge' "$case_dir/stderr" \
    "github-failed-merge-queue-flags: the retry guidance named no queue flags"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-failed-merge-queue-flags: a failed merge command was reported as verified"
  pass "fm-pr-merge claims no acceptance for a failed merge command carrying queue flags"
}

test_github_failed_gh_read_falls_back_to_gh_axi() {
  local case_dir rc
  case_dir=$(make_case github-gh-read-falls-back)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 5151515151515151515151515151515151515151
  add_gh_mock_outcome_read_fails "$case_dir" 5151515151515151515151515151515151515151
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/63 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "github-gh-read-falls-back: a merge the gh-axi view proves must succeed"
  assert_grep 'pr view 63 --repo example/repo' "$case_dir/gh-axi.log" \
    "github-gh-read-falls-back: the gh-axi view was never consulted after gh's read failed"
  assert_grep 'verified: https://github.com/example/repo/pull/63 is merged' \
    "$case_dir/stdout" "github-gh-read-falls-back: the proven merge was not reported"
  assert_grep 'pr=https://github.com/example/repo/pull/63' "$case_dir/state/task-x1.meta" \
    "github-gh-read-falls-back: the merged PR was not recorded for teardown"
  pass "fm-pr-merge falls back to the gh-axi view when gh's read fails"
}

test_github_failed_merge_names_an_observed_landed_state() {
  local case_dir rc
  case_dir=$(make_case github-failed-merge-actually-landed)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" MERGED true false main
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/64 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-failed-merge-actually-landed: the forge failure must still fail the wrapper"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-failed-merge-actually-landed: the original forge error was masked"
  assert_grep 'state=MERGED, merged=true, isInMergeQueue=false' "$case_dir/stderr" \
    "github-failed-merge-actually-landed: the observed landed state was never named"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-failed-merge-actually-landed: a failed merge command was reported as verified"
  assert_grep 'pr=https://github.com/example/repo/pull/64' "$case_dir/state/task-x1.meta" \
    "github-failed-merge-actually-landed: the landed PR lost its reference"
  pass "fm-pr-merge names a landed state hiding behind a failed GitHub merge command"
}

test_github_without_gh_still_uses_gh_axi_merge() {
  local case_dir ghless_path rc
  case_dir=$(make_case github-without-gh)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4141414141414141414141414141414141414141
  rm "$case_dir/fakebin/gh"
  ghless_path="$case_dir/path-without-gh"
  mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
  : > "$case_dir/gh-axi.log"

  rc=0
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 \
    https://github.com/example/repo/pull/60 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-without-gh: missing gh must refuse before recording"
  assert_grep 'merging a GitHub pull request requires gh on PATH' "$case_dir/stderr" \
    "github-without-gh: missing gh was not named"
  assert_no_grep 'pr=' "$case_dir/state/task-x1.meta" \
    "github-without-gh: pr= was recorded without gh"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "github-without-gh: a merge poll was armed without gh"
  pass "fm-pr-merge refuses a GitHub merge when gh is missing, before recording"
}

test_github_without_gh_failed_read_keeps_bookkeeping() {
  local case_dir ghless_path rc
  case_dir=$(make_case github-without-gh-read-fails)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4141414141414141414141414141414141414141
  rm "$case_dir/fakebin/gh"
  ghless_path="$case_dir/path-without-gh"
  mirror_path_without "$ghless_path" gh "$case_dir/fakebin"
  : > "$case_dir/gh-axi.log"

  rc=0
  PATH="$ghless_path" run_pr_merge "$case_dir" task-x1 \
    https://github.com/example/repo/pull/61 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-without-gh-read-fails: missing gh must refuse before recording"
  assert_grep 'merging a GitHub pull request requires gh on PATH' "$case_dir/stderr" \
    "github-without-gh-read-fails: missing gh was not named"
  assert_no_grep 'pr=' "$case_dir/state/task-x1.meta" \
    "github-without-gh-read-fails: pr= was recorded without gh"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "github-without-gh-read-fails: a merge poll was armed without gh"
  pass "fm-pr-merge refuses a GitHub merge when gh is missing rather than merging blind"
}

test_github_merged_outcome_is_verified() {
  local case_dir rc
  case_dir=$(make_case github-verified-merged)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 1010101010101010101010101010101010101010
  : > "$case_dir/gh-axi.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "github-verified-merged: a merged PR should succeed"
  assert_grep 'verified: https://github.com/example/repo/pull/51 is merged' \
    "$case_dir/stdout" "github-verified-merged: success was not reported as verified"
  assert_grep 'api graphql' "$case_dir/gh.log" \
    "github-verified-merged: the PR outcome was not read back after merging"
  pass "fm-pr-merge verifies a genuinely merged GitHub pull request"
}

# A verified merge arms the pool-copy prune and starts one detached attempt
# (bin/fm-merge-prune.sh owns the contract; tests/fm-merge-prune.test.sh covers
# its behavior). Teardown is a recording stand-in here.
test_verified_merge_arms_the_pool_copy_prune() {
  local case_dir rc stub
  case_dir=$(make_case github-merge-prunes-the-copy)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 1212121212121212121212121212121212121212
  : > "$case_dir/gh-axi.log"
  stub="$case_dir/teardown-stub"
  # shellcheck disable=SC2016 # The stub's own text is single-quoted on purpose: it expands when the stub runs.
  printf '#!/usr/bin/env bash\nprintf "%%s|admission=%%s\\n" "$*" "${FM_IDLE_REAP_ADMISSION:-}" >> "%s"\nexit 0\n' "$case_dir/teardown-calls" > "$stub"
  chmod +x "$stub"

  rc=0
  FM_MERGE_PRUNE=1 FM_MERGE_PRUNE_TEARDOWN_BIN="$stub" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "github-merge-prune: the merge itself must still succeed"
  fm_test_wait_until --progress-file "$case_dir/home/data/task-x1/merge-prune.log" --progress-file "$case_dir/teardown-calls" -- test -s "$case_dir/teardown-calls" \
    || fail "github-merge-prune: the verified merge never started a teardown attempt: $(cat "$case_dir/stderr")"
  [ "$(cat "$case_dir/teardown-calls")" = "task-x1|admission=1" ] \
    || fail "github-merge-prune: teardown was not asked plainly for the task: $(cat "$case_dir/teardown-calls")"
  fm_test_wait_until --progress-file "$case_dir/home/data/task-x1/merge-prune.log" --progress-file "$case_dir/teardown-calls" -- grep -q reaped "$case_dir/home/data/task-x1/merge-prune.log" \
    || fail "github-merge-prune: the prune log does not say reaped"
  pass "fm-pr-merge arms the pool-copy prune after a verified merge and the detached attempt reaps it, unforced"
}

test_unverified_merge_never_arms_the_pool_copy_prune() {
  local case_dir rc
  case_dir=$(make_case github-unverified-merge-no-prune)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 1313131313131313131313131313131313131313
  printf '%s\n' 'state=OPEN' 'merged=false' 'queued=false' 'base=main' > "$case_dir/github-outcome"
  : > "$case_dir/gh-axi.log"

  rc=0
  FM_MERGE_PRUNE=1 run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/52 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  [ "$rc" -ne 0 ] || fail "github-unverified-no-prune: an open PR should not read as merged"
  assert_absent "$case_dir/state/task-x1.merge-prune" "github-unverified-no-prune: a merge that was not verified armed a prune"
  pass "fm-pr-merge never arms the prune for a merge it could not verify"
}

test_github_verified_merge_requires_poll_recording() {
  local case_dir rc
  case_dir=$(make_case github-poll-recording-fails)
  add_gh_mocks "$case_dir" 1111111111111111111111111111111111111111
  add_failing_poll_publish_mv "$case_dir"
  : > "$case_dir/gh-axi.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/55 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-poll-recording-fails: poll setup failure should fail the merge wrapper"
  assert_grep 'error: could not publish PR poll' "$case_dir/stderr" \
    "github-poll-recording-fails: poll setup failure was not reported"
  assert_no_grep 'verified: ' "$case_dir/stdout" \
    "github-poll-recording-fails: failed poll setup was reported as a verified merge"
  assert_grep 'pr=https://github.com/example/repo/pull/55' "$case_dir/state/task-x1.meta" \
    "github-poll-recording-fails: metadata was not retained for the attempted merge"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "github-poll-recording-fails: the failed poll setup left a runnable poll"
  pass "fm-pr-merge refuses to claim a merge when poll recording fails"
}

test_github_queued_outcome_is_verified() {
  local case_dir rc
  case_dir=$(make_case github-verified-queued)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 3030303030303030303030303030303030303030
  write_github_outcome "$case_dir" OPEN false true master
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/53 --attended-override -- --auto --merge \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 0 "$rc" "github-verified-queued: a queued PR should succeed"
  assert_grep 'verified: https://github.com/example/repo/pull/53 is queued' \
    "$case_dir/stdout" "github-verified-queued: success was not reported as queued"
  assert_no_grep 'merged:' "$case_dir/stdout" \
    "github-verified-queued: the forge CLI's unverified merged report leaked through"
  assert_grep 'pr=https://github.com/example/repo/pull/53' "$case_dir/state/task-x1.meta" \
    "github-verified-queued: the queued PR was not recorded for teardown"
  pass "fm-pr-merge accepts and accurately reports a GitHub merge-queue entry"
}

test_github_queue_required_refusal_names_retry_flags() {
  local case_dir rc
  case_dir=$(make_case github-queue-required)
  mkdir -p "$case_dir/wt"
  add_gh_mocks_merge_fails "$case_dir"
  write_github_outcome "$case_dir" OPEN false false master
  printf 'merge_method=MERGE\n' > "$case_dir/github-rules"
  : > "$case_dir/gh-axi.log"
  : > "$case_dir/gh.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/54 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "github-queue-required: an incompatible direct merge must fail"
  assert_grep 'error: pr merge failed' "$case_dir/stderr" \
    "github-queue-required: the original forge failure was not preserved"
  assert_grep 'base branch master requires the merge queue' "$case_dir/stderr" \
    "github-queue-required: refusal did not name the queue requirement"
  grep -F -- '--attended-override -- --auto --merge' "$case_dir/stderr" >/dev/null \
    || fail "github-queue-required: refusal did not name the exact compatible flags"
  assert_logged_gh_merge "$case_dir" 54 example/repo --squash
  assert_present "$case_dir/state/task-x1.check.sh" \
    "github-queue-required: the failed forge call did not leave the merge poll armed"
  pass "fm-pr-merge explains how to retry with the required GitHub merge queue method"
}

test_extra_merge_args_forwarded() {
  local case_dir rc
  case_dir=$(make_case extra-args)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2222222222222222222222222222222222222222
  : > "$case_dir/gh-axi.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/15 -- --squash --delete-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "extra-args: branch deletion must be refused without --attended-override"
  assert_grep 'pass --attended-override only for an explicit captain instruction' "$case_dir/stderr" \
    "extra-args: refusal did not name --attended-override"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "extra-args: gh pr merge ran despite the denylist"

  case_dir=$(make_case extra-args-attended)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 2222222222222222222222222222222222222222
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/15 \
    --attended-override -- --squash --delete-branch \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || fail "extra-args-attended: attended override should merge"
  assert_logged_gh_merge "$case_dir" 15 example/repo --squash --delete-branch
  pass "fm-pr-merge refuses branch deletion unless --attended-override is passed"
}

test_missing_meta_refuses_before_merge() {
  local case_dir fakebin rc
  case_dir="$TMP_ROOT/missing-meta"
  fakebin="$case_dir/fakebin"
  mkdir -p "$case_dir/state" "$fakebin"
  printf '%s\n' 2222222222222222222222222222222222222222 > "$case_dir/github-base"
  add_gh_mocks "$case_dir" 3333333333333333333333333333333333333333
  : > "$case_dir/gh-axi.log"

  rc=0
  run_pr_merge "$case_dir" missing-x1 https://github.com/example/repo/pull/21 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "missing-meta: fm-pr-merge should refuse"
  assert_grep 'error: task metadata is unavailable' "$case_dir/stderr" \
    "missing-meta: refusal did not explain missing meta"
  [ ! -s "$case_dir/gh.log" ] || fail "missing-meta: gh pr merge was invoked"
  assert_absent "$case_dir/state/missing-x1.check.sh" \
    "missing-meta: fm-pr-check should not arm a poll for an unknown task"
  pass "fm-pr-merge refuses before merging when task meta is missing"
}

test_malformed_url_refuses_before_merge() {
  local case_dir rc
  case_dir=$(make_case malformed-url)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 4444444444444444444444444444444444444444
  : > "$case_dir/gh-axi.log"

  rc=0
  # A near-miss GitLab URL: one namespace segment where a project needs at
  # least two. A well-formed merge request URL is merged now, so the refusal
  # has to be proven on a URL that genuinely does not parse.
  run_pr_merge "$case_dir" task-x1 'https://gitlab.com/example/-/merge_requests/1' \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 2 "$rc" "malformed-url: fm-pr-merge should refuse a malformed merge request URL"
  assert_grep 'error: invalid PR merge request' "$case_dir/stderr" \
    "malformed-url: refusal was not fixed and non-probing"
  assert_no_grep 'pr=https://gitlab.com/example/-/merge_requests/1' "$case_dir/state/task-x1.meta" \
    "malformed-url: malformed PR URL was recorded in meta"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "malformed-url: malformed PR URL armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "malformed-url: gh-axi pr merge was invoked for a malformed URL"
  pass "fm-pr-merge refuses malformed PR URLs before calling gh-axi"
}

test_rejects_unsafe_url_segments_before_recording() {
  local case_dir rc
  case_dir=$(make_case unsafe-url-segment)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 8888888888888888888888888888888888888888
  : > "$case_dir/gh-axi.log"

  rc=0
  # shellcheck disable=SC2016  # Literal command substitution probes URL parsing safety.
  run_pr_merge "$case_dir" task-x1 'https://github.com/evil$(echo pwned)/repo/pull/7' \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "unsafe-url-segment: fm-pr-merge should refuse unsafe owner/repo characters"
  assert_grep 'PR URL must match https://github.com/<owner>/<repo>/pull/<number>' "$case_dir/stderr" \
    "unsafe-url-segment: refusal did not explain the expected URL shape"
  # shellcheck disable=SC2016  # Literal command substitution must not reach meta.
  assert_no_grep 'pr=https://github.com/evil$(echo pwned)/repo/pull/7' "$case_dir/state/task-x1.meta" \
    "unsafe-url-segment: unsafe PR URL was recorded in meta"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "unsafe-url-segment: unsafe PR URL armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "unsafe-url-segment: gh-axi pr merge was invoked for an unsafe URL"
  pass "fm-pr-merge refuses unsafe PR URL segments before recording state"
}

test_repo_override_args_refuse_before_recording() {
  local case_dir rc
  case_dir=$(make_case repo-override)
  mkdir -p "$case_dir/wt"
  add_gh_mocks "$case_dir" 9999999999999999999999999999999999999999
  : > "$case_dir/gh-axi.log"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/right/repo/pull/5 -- --repo wrong/repo \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?

  expect_code 1 "$rc" "repo-override: fm-pr-merge should refuse repo override flags"
  assert_grep 'extra merge arguments must not override the repository' "$case_dir/stderr" \
    "repo-override: refusal did not explain the repo override"
  assert_no_grep 'pr=https://github.com/right/repo/pull/5' "$case_dir/state/task-x1.meta" \
    "repo-override: PR URL was recorded before rejecting repo override"
  assert_absent "$case_dir/state/task-x1.check.sh" \
    "repo-override: repo override armed a merge poll"
  assert_no_grep 'pr merge' "$case_dir/gh.log" \
    "repo-override: gh-axi pr merge was invoked despite repo override"
  pass "fm-pr-merge refuses repo override args before recording state"
}

test_firstmate_landings_belong_to_main_home() {
  local case_dir head rc url main
  case_dir=$(make_case firstmate-landing-home)
  main="$case_dir/wt"
  url=https://github.com/example/repo/pull/9
  git -C "$main" remote add origin https://github.com/Example/Repo.git
  head=$(git -C "$main" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  landing_home_config "$main" github.com/example/repo

  # Two independent home/state records share the installation's repository.
  # The second home's formerly normal merge must not advance Main's train tip.
  rc=0
  FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" FM_TEST_CODE_ROOT="$main" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "another home must hand its firstmate landing to Main"
  assert_guard_rule "$case_dir/guard-events.jsonl" merge-single-owner deny single-owner task-x1
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'the second home never hands the PR to the forge'
  assert_absent "$case_dir/state/task-x1.check.sh" 'routing happens before PR bookkeeping'
  assert_grep "outside its Main home, $main;" "$case_dir/stderr" 'routing names the Main home its role record proves'
  assert_grep 'spawn a landing-record task' "$case_dir/stderr" 'routing names the supported Main route'
  assert_grep "fm-pr-merge.sh <landing-task> $url" "$case_dir/stderr" 'routing names the merge in Main'

  main_landing_task "$main" task-x1
  rc=0
  FM_TEST_CODE_ROOT="$main" FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "Main's single ready PR lands normally: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  assert_grep "pr=$url" "$main/state/task-x1.meta" 'Main owns its landed PR record'
  assert_no_grep '^pr=' "$case_dir/state/task-x1.meta" 'the source task record was not changed by its refused merge'
  pass 'firstmate landings route to Main, and one Main PR lands normally'
}

test_repair_clone_routes_to_main() {
  local case_dir head rc url main repair
  case_dir=$(make_case repair-clone-landing)
  main="$case_dir/wt"
  repair="$case_dir/fm-repair"
  url=https://github.com/MrGTV-love/firstmate/pull/303
  git -C "$main" remote add origin https://github.com/MrGTV-love/firstmate
  git clone -q "$main" "$repair"
  git -C "$repair" remote set-url origin https://github.com/MrGTV-love/firstmate
  git -C "$repair" remote add upstream https://github.com/kunchenguid/firstmate
  head=$(git -C "$main" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  landing_home_config "$repair"
  fm_write_meta "$repair/state/task-x1.meta" "worktree=$repair" "project=$repair" "kind=ship" \
    "model=gpt-5.1-codex" "branch=fm/fixture" "mode=no-mistakes"

  # The repair clone is its own primary worktree and publishes to upstream by
  # default, yet its PR targets Main's repository.
  rc=0
  FM_TEST_CODE_ROOT="$repair" FM_TEST_HOME="$repair" FM_TEST_STATE="$repair/state" \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "a standalone repair clone must not land Main's repository: $(cat "$case_dir/stderr")"
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'the repair clone never hands the PR to the forge'
  assert_absent "$repair/state/task-x1.check.sh" 'the repair clone arms no merge poll'
  assert_grep 'config/firstmate-role grants maintainer github.com/mrgtv-love/firstmate' "$case_dir/stderr" \
    'the refusal names Main by its recorded publication target, not repair remotes'
  assert_no_grep "$case_dir/" "$case_dir/stderr" 'the refusal names no path it cannot prove'

  landing_home_config "$main" github.com/mrgtv-love/firstmate
  main_landing_task "$main" task-x1
  local base scenario
  base=$(cat "$case_dir/github-base")
  git clone -q --bare "$main" "$case_dir/fixture.git"
  git -C "$case_dir/fixture.git" update-ref refs/heads/main "$base"
  git -C "$case_dir/fixture.git" update-ref refs/heads/repair/parent "$base"
  python3 "$ROOT/ci/tests/test_pr_gate_evidence.py" "$case_dir"
  mv "$case_dir/fakebin/gh" "$case_dir/fakebin/gh-legacy"
  cat > "$case_dir/fakebin/gh" <<'SH'
#!/usr/bin/env bash
set -eu
dir=${FM_TEST_GH_LOG%/*}
case "$1 $2" in
  'api --hostname')
    [ "$3" = github.com ] || exit 9
    if [[ $4 == */artifacts/12/zip ]]; then exec cat "$dir/verdict.zip"; fi
    key=$4
    if [[ ${GH_CONFIG_DIR:-} == */fm-pr-policy-gh ]]; then
      key="inspect:$key"
    fi
    if ! jq -ce --arg key "$key" '.[$key] // empty' "$dir/response.json"; then
      echo 'HTTP 404' >&2
      exit 1
    fi
    exit 0 ;;
  'pr merge')
    [[ ${GH_CONFIG_DIR:-} != */fm-pr-policy-gh ]] || exit 9
    git -C "$dir/fixture.git" update-ref refs/heads/main "$(cat "$dir/github-head")" "$(cat "$dir/github-base")" ;;
esac
exec "$dir/fakebin/gh-legacy" "$@"
SH
  chmod +x "$case_dir/fakebin/gh"
  for scenario in missing skipped unapproved bypass wrong-inspector valid; do
    jq --arg mode "$scenario" 'with_entries(
      if $mode == "missing" and (.key | contains("workflows/pr-gate.yml/runs")) then
        .value = [{"total_count":0,"workflow_runs":[]}]
      elif $mode == "skipped" and (.key | endswith("check-runs/27")) then .value.conclusion = "skipped"
      elif $mode == "unapproved" and (.key | contains("/reviews?")) then .value = [[]]
      elif $mode == "wrong-inspector" and .key == "inspect:user" then .value.id += 1
      elif $mode == "bypass" and (.key | startswith("inspect:") and contains("/rulesets?")) then
        .value[0][0].bypass_actors = [{"actor_type":"RepositoryRole","bypass_mode":"always"}]
      else . end)' "$case_dir/api.json" > "$case_dir/response.json"
    rc=0
    FM_TEST_CODE_ROOT="$main" FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" \
      run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    if [ "$scenario" != valid ]; then
      expect_code 1 "$rc" "$scenario: must not land: $(cat "$case_dir/stderr")"
      assert_grep 'PR Gate' "$case_dir/stderr" "$scenario: refusal should name the failed requirement: $(cat "$case_dir/stderr")"
      assert_no_grep 'pr merge ' "$case_dir/gh.log" "$scenario: must not submit"
      [ "$(git -C "$case_dir/fixture.git" rev-parse main)" = "$base" ] || fail "$scenario moved main"
    else
      expect_code 0 "$rc" "Main lands the verified repair PR: $(cat "$case_dir/stderr")"
      assert_logged_gh_merge "$case_dir" 303 MrGTV-love/firstmate --squash
      [ "$(git -C "$case_dir/fixture.git" rev-parse main)" = "$head" ] || fail 'main did not advance'
    fi
    [ "$(git -C "$case_dir/fixture.git" rev-parse repair/parent)" = "$base" ] || fail 'working ref moved'
  done
  pass 'only Main with project CI, no bypass and current owner approval lands a repair'
}

test_main_scope_routes_standalone_clones() {
  local case_dir main repair head rc shape url
  case_dir=$(make_case recorded-main-target)
  main="$case_dir/wt"
  repair="$case_dir/repair"
  url=https://github.com/example/repo/pull/9
  landing_home_config "$main" github.com/example/repo
  git clone -q "$main" "$repair"
  landing_home_config "$repair"
  fm_write_meta "$repair/state/task-x1.meta" "worktree=$repair" "project=$repair" \
    'kind=ship' 'model=gpt-5.1-codex' 'branch=fm/fixture' 'mode=no-mistakes'
  head=$(git -C "$main" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  for shape in origin-only with-upstream no-matching-remote; do
    case "$shape" in
      origin-only) git -C "$repair" remote set-url origin https://github.com/example/repo ;;
      with-upstream) git -C "$repair" remote add upstream https://github.com/other/firstmate ;;
      no-matching-remote)
        git -C "$repair" remote remove origin
        git -C "$repair" remote remove upstream ;;
    esac
    rc=0
    FM_TEST_CODE_ROOT="$repair" FM_TEST_HOME="$repair" FM_TEST_STATE="$repair/state" \
      run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "$shape clone must hand its landing to the recorded Main"
    assert_no_grep 'pr merge ' "$case_dir/gh.log" "$shape clone never reaches forge merge"
    assert_absent "$repair/state/task-x1.check.sh" "$shape clone never registers a poll"
    assert_grep 'grants maintainer github.com/example/repo' "$case_dir/stderr" "$shape clone names the required grant"
    assert_no_grep "$case_dir/" "$case_dir/stderr" "$shape clone names no path it cannot prove"
  done
  # Neither Main's remotes nor the source home's remotes match the PR. The
  # explicit Main grant, not gh's default-remote order, owns this target.
  git -C "$main" remote add origin https://github.com/other/fork
  git -C "$main" remote add upstream https://github.com/other/firstmate
  main_landing_task "$main" task-x1
  rc=0
  FM_TEST_CODE_ROOT="$main" FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "Main's recorded target lands despite unrelated remotes: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  pass 'origin-only and remote-less clones route to the recorded Main target'
}

test_linked_home_refusal_names_only_a_proved_home() {
  local case_dir repair linked head rc url
  case_dir=$(make_case linked-home-refusal)
  repair="$case_dir/repair"
  linked="$case_dir/linked"
  url=https://github.com/example/repo/pull/9
  git clone -q "$case_dir/wt" "$repair"
  git -C "$repair" remote set-url origin https://github.com/example/repo
  git -C "$repair" worktree add -q --detach "$linked"
  landing_home_config "$linked"
  fm_write_meta "$linked/state/task-x1.meta" "worktree=$linked" "project=$linked" \
    'kind=ship' 'model=gpt-5.1-codex' 'branch=fm/fixture' 'mode=no-mistakes'
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"

  rc=0
  FM_TEST_CODE_ROOT="$linked" FM_TEST_HOME="$linked" FM_TEST_STATE="$linked/state" \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'a linked worktree of an ungranted clone must not land'
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'the linked home never calls forge merge'
  assert_grep 'grants maintainer github.com/example/repo' "$case_dir/stderr" 'an unproved owner is named by its grant'
  assert_no_grep "$case_dir/" "$case_dir/stderr" 'the refusal names no path that fails on the next step'

  landing_home_config "$repair" github.com/example/repo
  rc=0
  FM_TEST_CODE_ROOT="$linked" FM_TEST_HOME="$linked" FM_TEST_STATE="$linked/state" \
    run_pr_merge "$case_dir" task-x1 "$url" > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'a linked worktree of the granted home must not land'
  assert_grep "outside its Main home, $repair;" "$case_dir/stderr" 'a proved owner is named by its path'
  assert_no_grep 'grants maintainer' "$case_dir/stderr" 'a proved owner needs no search'
  pass 'a linked home refusal names a home only when its role record proves the grant'
}

test_task_consent_does_not_authorize_a_landing() {
  local case_dir head rc
  case_dir=$(make_case consent-landing)
  git -C "$case_dir/wt" remote add origin https://github.com/example/repo
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  landing_home_config "$case_dir/wt"
  printf 'upstream_consent=github.com/example/repo\n' >> "$case_dir/state/task-x1.meta"
  # The primary home merges its own consent task with no maintainer grant, so
  # a matching consent is the only authority on offer.
  rc=0
  FM_TEST_CODE_ROOT="$case_dir/wt" FM_TEST_HOME="$case_dir/wt" run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'one-task consent must not land the PR'
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'one-task consent never reaches forge merge'
  assert_absent "$case_dir/state/task-x1.check.sh" 'one-task consent arms no merge poll'
  assert_grep 'outside its Main home, the home whose config/firstmate-role grants maintainer github.com/example/repo;' \
    "$case_dir/stderr" 'the primary home with consent but no grant is refused for the missing maintainer grant'
  assert_no_grep "$case_dir/" "$case_dir/stderr" 'the consent refusal names no path it cannot prove'
  pass 'one-task consent authorizes a contribution, not a landing'
}

test_shallow_task_lineage_routing() {
  local case_dir root task head base url rc
  case_dir=$(make_case shallow-task-landing)
  root="$case_dir/wt"
  task="$case_dir/shallow-task"
  url=https://github.com/example/repo/pull/9
  rm "$case_dir/fakebin/git"
  base=$(git -C "$root" rev-parse HEAD)
  printf '%s\n' "$base" > "$case_dir/github-base"
  git -C "$root" commit -q --allow-empty -m 'ship shallow fixture implementation'
  git clone -q --depth 2 "file://$root" "$task" || fail 'create shallow task copy'
  head=$(git -C "$task" rev-parse HEAD)
  git -C "$task" update-ref refs/remotes/origin/fm/fixture "$head"
  fm_write_meta "$case_dir/state/task-x1.meta" "worktree=$task" "project=$task" \
    'kind=ship' 'model=gpt-5.1-codex' 'branch=fm/fixture' 'mode=no-mistakes'
  add_gh_mocks "$case_dir" "$head"

  rc=0
  FM_GUARD_EVENT_LOG="$case_dir/guard-events.jsonl" FM_TEST_CODE_ROOT="$root" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'unknown task lineage must not take the unrelated-project merge path'
  assert_guard_rule "$case_dir/guard-events.jsonl" merge-single-owner deny single-owner task-x1
  assert_grep 'lineage cannot be determined' "$case_dir/stderr" 'unknown lineage is the named refusal reason'
  assert_grep "git -C $task fetch --unshallow" "$case_dir/stderr" 'the remedy names the shallow task copy'
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'unknown lineage never reaches forge merge'
  assert_absent "$case_dir/state/task-x1.check.sh" 'unknown lineage never registers a merge poll'
  assert_no_grep '^pr=' "$case_dir/state/task-x1.meta" 'unknown lineage changes no landed PR record'

  # The same shallow copy is a candidate when the code-root remote identifies
  # the PR repository; it must hand off to Main, not require a history fetch.
  # This code root records no grant, so the refusal names the grant and no path.
  git -C "$root" remote add origin https://github.com/example/repo
  rc=0
  FM_TEST_CODE_ROOT="$root" run_pr_merge "$case_dir" task-x1 "$url" \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" 'the matching remote must route the shallow task to Main'
  assert_grep 'grants maintainer github.com/example/repo' "$case_dir/stderr" \
    'the matching remote preserves the Main handoff'
  assert_no_grep 'lineage cannot be determined' "$case_dir/stderr" 'a matching remote settles candidate detection'
  assert_no_grep 'pr merge ' "$case_dir/gh.log" 'the source home cannot merge through either route'
  assert_absent "$case_dir/state/task-x1.check.sh" 'the source home arms no merge poll'
  pass 'unknown shallow lineage refuses unless a matching remote establishes the Main route'
}

test_unrelated_project_keeps_home_local_merge() {
  local case_dir head rc root
  case_dir=$(make_case vernant-landing)
  root="$case_dir/firstmate"
  fm_git_init_commit "$root"
  head=$(git -C "$case_dir/wt" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  cat > "$case_dir/record-lock" <<SH
#!/usr/bin/env bash
if [ -e "$case_dir/state/.firstmate-landing.lock" ]; then echo held; else echo free; fi > "$case_dir/lock-at-merge"
SH
  chmod +x "$case_dir/record-lock"
  # The Firstmate root has no readable publication target; a Vernant PR has
  # no relation to a Firstmate train and keeps its existing merge path.
  rc=0
  FM_TEST_AWAY_MUTATE_AT_MERGE="$case_dir/record-lock" FM_TEST_CODE_ROOT="$root" run_pr_merge "$case_dir" task-x1 https://github.com/acme/vernant/pull/11 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "an unrelated project lands from its own home: $(cat "$case_dir/stderr")"
  assert_logged_gh_merge "$case_dir" 11 acme/vernant --squash
  [ "$(cat "$case_dir/lock-at-merge" 2>/dev/null)" = free ] \
    || fail "an unrelated project holds no landing lock during its forge call: $(cat "$case_dir/lock-at-merge" 2>/dev/null)"
  pass 'an unrelated project keeps its home-local merge path'
}

test_unreadable_landing_routing_refuses() {
  local scenario case_dir head rc wt url
  url=https://github.com/example/repo/pull/9
  for scenario in absent malformed mismatched; do
    case_dir=$(make_case "unreadable-landing-$scenario")
    wt="$case_dir/wt"
    head=$(git -C "$wt" rev-parse HEAD)
    add_gh_mocks "$case_dir" "$head"
    landing_home_config "$wt"
    # Matching remotes never substitute for a valid recorded Main target.
    git -C "$wt" remote add origin https://github.com/example/repo
    case "$scenario" in
      malformed) printf 'maintainer\n' > "$wt/config/firstmate-role" ;;
      mismatched) printf 'maintainer github.com/other/repo\n' > "$wt/config/firstmate-role" ;;
    esac
    rc=0
    FM_TEST_CODE_ROOT="$wt" FM_TEST_HOME="$wt" run_pr_merge "$case_dir" task-x1 "$url" \
      > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "a $scenario recorded target must not silently create a landing owner"
    assert_no_grep 'pr merge ' "$case_dir/gh.log" 'unproved Main authority never calls the forge'
    assert_absent "$case_dir/state/task-x1.check.sh" 'unproved Main authority never arms a merge poll'
    assert_grep 'grants maintainer github.com/example/repo' "$case_dir/stderr" \
      'an unproved home hands the PR to the recorded Main rather than changing remotes'
    assert_no_grep "$case_dir/" "$case_dir/stderr" 'an unproved home names no path'
  done
  pass 'absent, malformed and mismatched Main grants fail closed despite matching remotes'
}

test_seeded_homes_cannot_create_a_second_landing_owner() {
  local scenario case_dir head rc
  for scenario in local local-ungranted remote corrupt; do
    case_dir=$(make_case "seeded-landing-$scenario")
    git -C "$case_dir/wt" remote add origin https://github.com/example/repo.git
    head=$(git -C "$case_dir/wt" rev-parse HEAD)
    add_gh_mocks "$case_dir" "$head"
    fm_git_init_commit "$case_dir/main-home"
    printf 'mate-x\n' > "$case_dir/wt/.fm-secondmate-home"
    case "$scenario" in
      local | local-ungranted)
        printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$case_dir/main-home" \
          > "$case_dir/wt/.fm-secondmate-parent" ;;
      remote)
        printf 'schema=fm-secondmate-parent.v1\nroute=remote\nparent_host=fixture\n' \
          > "$case_dir/wt/.fm-secondmate-parent" ;;
      corrupt)
        printf 'unreadable-parent\n' > "$case_dir/wt/.fm-secondmate-parent" ;;
    esac
    [ "$scenario" != local ] || landing_home_config "$case_dir/main-home" github.com/example/repo
    rc=0
    (cd "$case_dir/wt" && FM_TEST_CODE_ROOT="$case_dir/wt" FM_TEST_HOME="$case_dir/wt" \
      run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9) \
        > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
    expect_code 1 "$rc" "a $scenario secondmate binding must not create another landing owner"
    assert_no_grep 'pr merge ' "$case_dir/gh.log" "the $scenario home never calls forge merge"
    case "$scenario" in
      local)
        assert_grep "outside its Main home, $case_dir/main-home;" "$case_dir/stderr" 'a separate clone still routes to its granted Main home' ;;
      local-ungranted)
        assert_grep 'grants maintainer github.com/example/repo' "$case_dir/stderr" 'an ungranted parent is named by the grant'
        assert_no_grep "$case_dir/" "$case_dir/stderr" 'an ungranted parent is not named by path' ;;
      *)
        assert_grep 'existing secondmate parent channel' "$case_dir/stderr" "an unreachable Main uses the existing parent handoff: $(cat "$case_dir/stderr")" ;;
    esac
  done
  pass 'local clones, remote homes, and corrupt bindings cannot become another landing owner'
}

test_main_serializes_firstmate_landings() (
  local case_dir main head first='' second='' rc
  case_dir=$(make_case serialized-firstmate-landings)
  main="$case_dir/wt"
  git -C "$main" remote add origin https://github.com/example/repo.git
  head=$(git -C "$main" rev-parse HEAD)
  add_gh_mocks "$case_dir" "$head"
  landing_home_config "$main" github.com/example/repo
  main_landing_task "$main" task-x1
  main_landing_task "$main" task-x2
  cat > "$case_dir/hold-merge" <<SH
#!/usr/bin/env bash
: > "$case_dir/merge-entered"
while [ ! -e "$case_dir/release-merge" ]; do sleep 0.1; done
SH
  chmod +x "$case_dir/hold-merge"
  # Always release the private fixture's forge callback, including on failure.
  trap ': > "$case_dir/release-merge"; [ -z "$first" ] || wait "$first" 2>/dev/null; [ -z "$second" ] || wait "$second" 2>/dev/null' EXIT
  FM_TEST_CODE_ROOT="$main" FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" FM_TEST_AWAY_MUTATE_AT_MERGE="$case_dir/hold-merge" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/9 \
      > "$case_dir/first.out" 2> "$case_dir/first.err" &
  first=$!
  fm_test_wait_until --while-alive "$first" --progress-file "$case_dir/gh.log" \
    -- test -e "$case_dir/merge-entered" || fail 'first merge never entered its forge callback'
  FM_GUARD_EVENT_LOG="$main/state/guard-events.jsonl" FM_TEST_CODE_ROOT="$main" FM_TEST_HOME="$main" FM_TEST_STATE="$main/state" \
    run_pr_merge "$case_dir" task-x2 https://github.com/example/repo/pull/10 \
      > "$case_dir/second.out" 2> "$case_dir/second.err" &
  second=$!
  fm_test_wait_until --while-alive "$second" --progress-file "$main/state/guard-events.jsonl" \
    -- landing_waiter_visible "$main/state" || fail 'second landing never waited for the first'
  assert_no_grep '^pr merge 10 ' "$case_dir/gh.log" 'another task cannot merge while the first outcome is pending'
  : > "$case_dir/release-merge"
  rc=0; wait "$first" || rc=$?; first=
  expect_code 0 "$rc" "first landing failed: $(cat "$case_dir/first.err")"
  rc=0; wait "$second" || rc=$?; second=
  expect_code 0 "$rc" "second landing failed: $(cat "$case_dir/second.err")"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  assert_logged_gh_merge "$case_dir" 10 example/repo --squash
  assert_absent "$main/state/.firstmate-landing.lock" 'landing lock is released after the confirmed outcome'
  pass 'Main serializes different firstmate tasks through their forge outcomes'
)

test_auto_review_green_uncovered_pr_is_read_recorded_and_merged() {
  local case_dir rc
  case_dir=$(auto_case green-uncovered)
  auto_step "$case_dir"
  auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "green-uncovered: exactly one read is requested"
  grep -qF "|$AUTO_URL|$(auto_sha "$case_dir" h1)|pr.diff|$case_dir/project|$AUTO_SONNET " "$case_dir/runner.calls" \
    || fail "green-uncovered: runner argv wrong (the OpenAI-authored head must go to the Claude entry): $(cat "$case_dir/runner.calls")"
  grep -Eq 'contract=[1-9][0-9]* ci=[1-9][0-9]* diff=[1-9][0-9]*' "$case_dir/runner.calls" \
    || fail "green-uncovered: the request omitted the contract, the CI evidence or the diff: $(cat "$case_dir/runner.calls")"
  grep -qF 'Fixture intent' "$case_dir"/state/.pr-auto-review/task-x1.d/*/contract.md \
    || fail "green-uncovered: the brief is not in the contract text"
  grep -qF 'G1 fixture item' "$case_dir"/state/.pr-auto-review/task-x1.d/*/contract.md \
    || fail "green-uncovered: the Definition Of Done is not in the contract text"
  grep -qF 'Main ruling fixture' "$case_dir"/state/.pr-auto-review/task-x1.d/*/contract.md \
    || fail "green-uncovered: the steering message is not in the contract text"
  grep -qF 'ci: status=COMPLETED conclusion=SUCCESS' "$case_dir"/state/.pr-auto-review/task-x1.d/*/ci-evidence.md \
    || fail "green-uncovered: the check runs at the head are not in the CI evidence"
  # A repeated pass while the read is out, and again after it returned, requests nothing more.
  auto_step "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "green-uncovered: a repeat pass made a duplicate request"
  expect_code 1 "$(auto_reviews "$case_dir")" "green-uncovered: the verdict must be recorded exactly once"
  expect_code 1 "$(auto_merges "$case_dir")" "green-uncovered: a covering PASS must merge exactly once"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "green-uncovered: a pass after the merge made a second merge"
  expect_code 1 "$(auto_calls "$case_dir")" "green-uncovered: a pass after the merge made a duplicate request"
  rc=$(auto_state "$case_dir")
  case $rc in "merged $AUTO_URL") ;; *) fail "green-uncovered: current state should read merged with the full URL, got: $rc" ;; esac
  rc=$(auto_sha "$case_dir" h1)
  assert_grep "reading ${rc:0:12} by $AUTO_SONNET" "$(auto_event_file "$case_dir")" "green-uncovered: the request is not an event"
  assert_grep "verdict recorded: PASS for ${rc:0:12} by $AUTO_SONNET" "$(auto_event_file "$case_dir")" "green-uncovered: the verdict is not an event naming the served model"
  assert_grep "merged: $AUTO_URL" "$(auto_event_file "$case_dir")" "green-uncovered: the merge is not an event with the full URL"
  auto_dump "$case_dir" "G1/G3 green uncovered PR"
  pass "a green uncovered PR gets one read with its pack, a recorded PASS and one merge through fm-pr-merge.sh"
}

assert_stacked_review_while_ci_pending() {
    local AUTO_URL=https://github.com/MrGTV-love/firstmate/pull/9
    local case_dir target
    case_dir=$(auto_case parallel-stack)
    jq --arg base "$(cat "$case_dir/github-base")" '.baseRefName = "repair/parent" |
      .baseRefOid = $base | .mergeStateStatus = "BLOCKED" | .statusCheckRollup[0].status = "IN_PROGRESS"' \
      "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
    auto_step "$case_dir"
    auto_wait "$case_dir"
    auto_step "$case_dir"
    expect_code 1 "$(auto_reviews "$case_dir")" "pending CI must not delay independent review: $(auto_state "$case_dir")"
    for target in repair/parent main; do
      jq --arg target "$target" '.baseRefName = $target | .mergeStateStatus = "CLEAN" |
        .statusCheckRollup[0] += {"name":"Socket","status":"COMPLETED","conclusion":"SUCCESS"}' \
        "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
      auto_step "$case_dir"
      expect_code 1 "$(auto_calls "$case_dir")" "$target: do not repeat a qualifying read"
      expect_code 0 "$(auto_merges "$case_dir")" "$target: Socket is not PR evidence"
    done
}

test_auto_review_makes_no_request_when_the_pr_is_not_ready() {
  local scenario case_dir sha
  assert_stacked_review_while_ci_pending
  for scenario in draft red pending unreported conflicting unregistered local-only closed covered-by-captain-word stale-diff; do
    case_dir=$(auto_case "none-$scenario")
    case $scenario in
      draft) jq '.isDraft = true' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json" ;;
      red) jq '.mergeStateStatus = "UNSTABLE" | .statusCheckRollup[0].conclusion = "FAILURE"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json" ;;
      pending) jq '.statusCheckRollup[0].status = "IN_PROGRESS"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json" ;;
      unreported) jq '.mergeStateStatus = "BLOCKED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json" ;;
      conflicting) jq '.mergeable = "CONFLICTING" | .mergeStateStatus = "DIRTY"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json" ;;
      unregistered) grep -v '^pr=' "$case_dir/state/task-x1.meta" > "$case_dir/m" && mv "$case_dir/m" "$case_dir/state/task-x1.meta" ;;
      local-only) sed -i.bak 's/^mode=.*/mode=local-only/' "$case_dir/state/task-x1.meta" ;;
      closed) jq '.state = "CLOSED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json" ;;
      covered-by-captain-word) review_record_command "$case_dir" captain-word --pr "$AUTO_URL" --head "$(auto_sha "$case_dir" h1)" --words 'Merge it.' >/dev/null ;;
      # The forge names a head that the PR ref fm-review-diff.sh fetches does not hold.
      stale-diff) write_github_live_json "$case_dir" 3333333333333333333333333333333333333333 ;;
    esac
    auto_step "$case_dir"
    auto_step "$case_dir"
    if [ "$scenario" = stale-diff ]; then
      assert_grep 'review pack not built for 333333333333: diff unavailable: the PR head fm-review-diff.sh fetched is' "$(auto_event_file "$case_dir")" \
        "stale-diff: a diff of another head must not be sent to a reader"
      grep -q 'pr-review:task-x1:333333333333:pack:' "$case_dir/state/.wake-queue" || fail "stale-diff: the unbuilt pack did not wake Main"
    fi
    if [ "$scenario" = covered-by-captain-word ]; then
      sha=$(auto_sha "$case_dir" h1)
      assert_grep "held: a captain merge word is recorded at ${sha:0:12}" "$(auto_event_file "$case_dir")" \
        "covered-by-captain-word: the captain-word head is not held"
      expect_code 1 "$(auto_count "pr-review:task-x1:${sha:0:12}:captain-word" "$case_dir/state/.wake-queue")" \
        "covered-by-captain-word: two passes must wake Main exactly once for the head and reason"
    fi
    expect_code 0 "$(auto_calls "$case_dir")" "none-$scenario: a read was requested for a PR that is not ready or not the machinery's"
    expect_code 0 "$(auto_merges "$case_dir")" "none-$scenario: a merge command ran"
    expect_code 0 "$(auto_reviews "$case_dir")" "none-$scenario: a review record was written"
    auto_dump "$case_dir" "G1/G4 no request: $scenario"
  done
  pass "a draft, red, pending, unreported, conflicting, unregistered, local-only, closed or captain-worded PR, or one whose fetched diff is another head's, gets no read and no merge"
}

# The unset opt-out, the opted-in tracked runner and `off` are tests/fm-review-runner.test.sh's.
test_auto_review_unusable_runner_records_one_reason_per_head() {
  local case_dir
  case_dir=$(auto_case runner-missing)
  printf '%s\n' "$case_dir/not-there.sh" > "$case_dir/home/config/review-runner"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_notes "$case_dir" "is not an executable file")" "runner-missing: one line for the unusable path"
  auto_dump "$case_dir" "G1 runner path not executable"
  expect_code 0 "$(auto_calls "$case_dir")" "runner-missing: a read ran with no runner"
  case_dir=$(auto_case runner-relative)
  printf '%s\n' 'relative/run-review.sh' > "$case_dir/home/config/review-runner"
  auto_step "$case_dir"
  expect_code 1 "$(auto_notes "$case_dir" 'is not an absolute path')" "runner-relative: a relative runner path must be refused"
  case_dir=$(auto_case runner-env)
  : > "$case_dir/home/config/review-runner"
  FM_REVIEW_RUNNER="$case_dir/fake-runner.sh" auto_step "$case_dir"
  auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "runner-env: the environment setting must name the runner"
  auto_dump "$case_dir" "G1 runner from FM_REVIEW_RUNNER"
  pass "a relative or non-executable runner makes no request and records one reason per head; FM_REVIEW_RUNNER wins over the tracked default"
}

auto_use_models() {  # <case_dir> <use-model>... [-- <fallback-model>...]: rewrite the review rule's candidates
  local case_dir=$1 use='' fallback='' target=use model
  shift
  for model in "$@"; do
    if [ "$model" = -- ]; then target=fallback; continue; fi
    if [ "$target" = use ]; then use="${use:+$use,}{\"model\":\"$model\"}"; else fallback="${fallback:+$fallback,}{\"model\":\"$model\"}"; fi
  done
  printf '{"rules":[{"when":"Isolated independent quality review of a specific pull request","use":[%s],"fallback":[%s]}]}\n' \
    "$use" "$fallback" > "$case_dir/home/config/crew-dispatch.json"
}

test_auto_review_chooses_readers_by_author_family() {
  local case_dir
  # Anthropic-authored: the first rule entry (OpenAI) covers it with one read.
  case_dir=$(auto_case fam-anthropic claude-opus-5-5)
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_TERRA" "$(auto_runner_models "$case_dir")" "fam-anthropic: an Anthropic-authored head must go to the OpenAI entry"
  expect_code 1 "$(auto_merges "$case_dir")" "fam-anthropic: the covering PASS must merge"
  auto_dump "$case_dir" "G2 anthropic-authored"
  # A reader of the family to cover is never taken: only OpenAI entries for an OpenAI head.
  case_dir=$(auto_case fam-same)
  auto_use_models "$case_dir" "$AUTO_TERRA"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "fam-same: a reader of the author's own family was requested"
  expect_code 1 "$(auto_notes "$case_dir" 'held: no eligible reader')" "fam-same: no eligible reader is recorded once"
  auto_dump "$case_dir" "G2 lone same-family gap"
  # An unreadable review rule is not an exhaustion: once the config is repaired the head is read.
  case_dir=$(auto_case fam-config)
  cp "$case_dir/home/config/crew-dispatch.json" "$case_dir/dispatch.json"
  printf '{not json\n' > "$case_dir/home/config/crew-dispatch.json"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "fam-config: no read with an unreadable review rule"
  expect_code 1 "$(auto_notes "$case_dir" 'held: no eligible reader: config/crew-dispatch.json is unreadable')" "fam-config: reported once"
  cp "$case_dir/dispatch.json" "$case_dir/home/config/crew-dispatch.json"
  auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "fam-config: a repaired config must be read on the same head"
  # Unknown ship author family: the verifier counts two different known reader families, so two reads, one at a time.
  case_dir=$(auto_case fam-unknown mystery-9)
  auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code "$AUTO_TERRA" "$(auto_runner_models "$case_dir")" "fam-unknown: the first known reader is read"
  expect_code 0 "$(auto_merges "$case_dir")" "fam-unknown: one known reader family must not merge an unknown author family"
  auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code "$AUTO_TERRA,$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "fam-unknown: the second read comes from a different known family"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 2 "$(auto_calls "$case_dir")" "fam-unknown: no third read"
  expect_code 1 "$(auto_merges "$case_dir")" "fam-unknown: two known reader families must merge once"
  expect_code 0 "$(auto_notes "$case_dir" 'held: author family unknown')" "fam-unknown: a coverable unknown family must not be held"
  auto_dump "$case_dir" "G2 unknown ship author family (two known reader families)"
  # With no state database, mode no-mistakes derives only group ship: one read outside every ship family.
  case_dir=$(auto_case fam-pipeline-absent)
  rm -f "$case_dir/user-home/.no-mistakes/state.sqlite"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "fam-pipeline-absent: one read from outside the OpenAI ship family"
  expect_code 1 "$(auto_merges "$case_dir")" "fam-pipeline-absent: the PASS must merge once"
  expect_code 0 "$(auto_notes "$case_dir" 'held: author family unknown')" "fam-pipeline-absent: must not be held for the captain's merge word"
  auto_dump "$case_dir" "G2 ship-only without state.sqlite"
  pass "a single-family head gets a reader of another family, unknown families get the reads the verifier counts, and same-family gaps request nothing; tests/fm-pr-merge-mixed-family.test.sh owns the mixed-family reader order"
}

test_auto_review_switches_after_a_failed_read_and_never_retries_the_failed_model() {
  local case_dir
  case_dir=$(auto_case switch)
  auto_mode "$case_dir" "$AUTO_SONNET" quota
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_wait "$case_dir"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_SONNET,$AUTO_DEEPSEEK" "$(auto_runner_models "$case_dir")" "switch: the quota-failed model must not be retried; the next eligible model is used"
  expect_code 1 "$(auto_merges "$case_dir")" "switch: the second reader's PASS must merge"
  assert_grep '(usage limit reached)' "$(auto_event_file "$case_dir")" "switch: the quota failure is not an event"
  auto_dump "$case_dir" "G2 first model quota-failed, next eligible used"
  case_dir=$(auto_case switch-none)
  auto_mode "$case_dir" "$AUTO_SONNET" quota
  auto_mode "$case_dir" "$AUTO_DEEPSEEK" crash
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_wait "$case_dir"
  auto_step "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_SONNET,$AUTO_DEEPSEEK" "$(auto_runner_models "$case_dir")" "switch-none: no model is asked twice and no loop follows"
  expect_code 1 "$(auto_notes "$case_dir" 'held: no eligible reader')" "switch-none: no eligible reader is recorded once"
  expect_code 0 "$(auto_merges "$case_dir")" "switch-none: nothing may merge"
  auto_dump "$case_dir" "G2 every model failed"
  case_dir=$(auto_case switch-actual)
  auto_mode "$case_dir" "$AUTO_SONNET" switched
  auto_mode "$case_dir" "$AUTO_DEEPSEEK" switched
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  # The record owner, not the lane, judges the served model: its PASS is recorded, leaves the OpenAI family owed, and is burned.
  expect_code 1 "$(auto_reviews "$case_dir")" "switch-actual: the PASS served by a same-family model must be recorded once"
  grep -q '"reader_model":"openai-codex/gpt-6.1-sol"' "$case_dir/state/review-records.jsonl" \
    || fail "switch-actual: the record must name the model that served the read"
  expect_code 0 "$(auto_merges "$case_dir")" "switch-actual: nothing may merge"
  assert_grep 'covers nothing' "$(auto_event_file "$case_dir")" "switch-actual: the read that covered nothing is not an event"
  auto_dump "$case_dir" "G2/G3 runner served a same-family model"
  # A FAIL served by a same-family model still counts: recorded, the head ends at fail, no later PASS is sought.
  case_dir=$(auto_case switch-fail)
  auto_mode "$case_dir" "$AUTO_SONNET" switched-fail
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_count '"verdict":"FAIL"' "$case_dir/state/review-records.jsonl")" "switch-fail: a same-family FAIL must be recorded as FAIL"
  expect_code "$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "switch-fail: no further reader may be asked after a FAIL"
  grep -q '^fail ' <<<"$(auto_state "$case_dir")" || fail "switch-fail: current state should read fail: $(auto_state "$case_dir")"
  expect_code 0 "$(auto_merges "$case_dir")" "switch-fail: nothing may merge over a FAIL"
  auto_dump "$case_dir" "G3 same-family FAIL stands"
  pass "a failed or exhausted reader is not retried, the next eligible model is used, none left records no eligible reader, and the model that actually ran is the one judged"
}

test_auto_review_records_each_verdict_and_merges_only_a_covering_pass() {
  local mode case_dir
  for mode in fail fail-truncated incomplete wrong-head no-facts crlf; do
    case_dir=$(auto_case "verdict-$mode")
    auto_mode "$case_dir" "$AUTO_SONNET" "$mode"
    auto_mode "$case_dir" "$AUTO_DEEPSEEK" "$mode"
    auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
    expect_code 0 "$(auto_merges "$case_dir")" "verdict-$mode: nothing may merge"
    auto_dump "$case_dir" "G3 report verdict: $mode"
    case $mode in
      fail)
        expect_code 1 "$(auto_count '"verdict":"FAIL"' "$case_dir/state/review-records.jsonl")" "verdict-$mode: the FAIL is recorded as FAIL"
        grep -q '^fail ' <<<"$(auto_state "$case_dir")" || fail "verdict-$mode: current state should read fail: $(auto_state "$case_dir")"
        grep -q "pr-review:task-x1:.*fail" "$case_dir/state/.wake-queue" || fail "verdict-$mode: the owner is not told through a wake"
        ;;
      fail-truncated)
        expect_code 0 "$(auto_reviews "$case_dir")" "verdict-$mode: a FAIL without its last line is not recorded"
        grep -q '^fail ' <<<"$(auto_state "$case_dir")" || fail "verdict-$mode: an unrecordable FAIL must still end the head at fail: $(auto_state "$case_dir")"
        auto_step "$case_dir"
        expect_code "$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "verdict-$mode: no further reader may be asked after a FAIL"
        grep -q "pr-review:task-x1:.*fail" "$case_dir/state/.wake-queue" || fail "verdict-$mode: the owner is not told through a wake"
        ;;
      incomplete)
        expect_code 0 "$(auto_reviews "$case_dir")" "verdict-$mode: INCOMPLETE is never recorded"
        grep -q '^held: review INCOMPLETE' <<<"$(auto_state "$case_dir")" || fail "verdict-$mode: current state should read held: review INCOMPLETE"
        grep -q "pr-review:task-x1:.*incomplete" "$case_dir/state/.wake-queue" || fail "verdict-$mode: the report path is not routed through a wake"
        ;;
      *)
        expect_code 0 "$(auto_reviews "$case_dir")" "verdict-$mode: an unusable report is never recorded"
        auto_wait "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
        expect_code "$AUTO_SONNET,$AUTO_DEEPSEEK" "$(auto_runner_models "$case_dir")" "verdict-$mode: the unusable reader is not asked again"
        ;;
    esac
  done
  # A yes to a declaration is a recorded fact, not a reason to hold.
  case_dir=$(auto_case verdict-loosens)
  auto_mode "$case_dir" "$AUTO_SONNET" loosens-yes
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  grep -q '"loosens_deny_allow_list":"yes"' "$case_dir/state/review-records.jsonl" || fail "verdict-loosens: the declaration is not recorded as yes"
  expect_code 1 "$(auto_merges "$case_dir")" "verdict-loosens: a yes declaration alone must not hold a covering PASS"
  auto_dump "$case_dir" "G3 PASS with a yes declaration"
  pass "FAIL and INCOMPLETE merge nothing and reach the owner, an unusable, CRLF or wrong-head PASS is never recorded, and a yes declaration is a fact not a hold"
}

test_auto_review_new_head_voids_the_pass_and_held_prs_are_never_merged() {
  local case_dir state
  # A push after the PASS: the old PASS no longer counts and the new head is read once.
  case_dir=$(auto_case head-moves)
  auto_step "$case_dir"; auto_wait "$case_dir"
  # A pending check holds the merge, so the pass that collects the old head's read records its PASS and stops.
  jq '.statusCheckRollup[0].status = "IN_PROGRESS"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
  auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "head-moves: the PASS for the old head is recorded for the old head"
  auto_push "$case_dir"
  auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "head-moves: the push records nothing more"
  expect_code 0 "$(auto_merges "$case_dir")" "head-moves: the old head's PASS must not merge the new head"
  auto_wait "$case_dir"
  expect_code 2 "$(auto_calls "$case_dir")" "head-moves: the new head is read under the same counting rule"
  auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "head-moves: the new head's own PASS merges"
  expect_code 0 "$(auto_count "match-head-commit $(auto_sha "$case_dir" h1)" "$case_dir/gh.log")" "head-moves: nothing may merge the old head"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  auto_dump "$case_dir" "G4 head moved after the PASS"
  # A refused merge (a moved base, a catch-up run) records its reason and is called again on the very next pass:
  # no back-off, and Main is woken once per distinct reason, not once per attempt.
  case_dir=$(auto_case merge-refused)
  printf '1\n' > "$case_dir/github-merge-rc"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "merge-refused: one merge attempt"
  state=$(auto_state "$case_dir")
  case $state in "held: merge not landed"*) ;; *) fail "merge-refused: current state should read held: merge not landed, got: $state" ;; esac
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 3 "$(auto_merges "$case_dir")" "merge-refused: each next pass must call the merge gate again, with no back-off"
  expect_code 1 "$(auto_count ':merge:' "$case_dir/state/.wake-queue")" "merge-refused: Main must be woken once for the refusal, not again while it is unchanged"
  rm -f "$case_dir/github-merge-rc"
  auto_step "$case_dir"
  expect_code 4 "$(auto_merges "$case_dir")" "merge-refused: the pass after the cause clears merges"
  expect_code "merged $AUTO_URL" "$(auto_state "$case_dir")" "merge-refused: the retry lands the merge"
  expect_code 1 "$(auto_reviews "$case_dir")" "merge-refused: the retries must not record a second verdict"
  auto_dump "$case_dir" "G4 merge refused, retried on every pass"
  # A task or report marking a protected class is never merged and Main is told the class.
  case_dir=$(auto_case protected-task)
  printf 'protected=destructive\n' >> "$case_dir/state/task-x1.meta"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_merges "$case_dir")" "protected-task: a protected class must not merge"
  grep -q "pr-review:task-x1:.*protected" "$case_dir/state/.wake-queue" || fail "protected-task: silence about a held protected PR"
  assert_grep 'held: protected class destructive' "$(auto_event_file "$case_dir")" "protected-task: the class is not named"
  auto_dump "$case_dir" "G4 protected class from the task meta"
  # security-sensitive is a protected class: a task meta naming it holds the merge and wakes Main.
  case_dir=$(auto_case security-task)
  printf 'protected=security-sensitive\n' >> "$case_dir/state/task-x1.meta"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_merges "$case_dir")" "security-task: security-sensitive must hold the merge"
  grep -q "pr-review:task-x1:.*protected" "$case_dir/state/.wake-queue" || fail "security-task: silence about a held security-sensitive PR"
  assert_grep 'held: protected class security-sensitive' "$(auto_event_file "$case_dir")" "security-task: the class is not named"
  # The report's protected-class answer: yes holds and names its reason.
  case_dir=$(auto_case protected-yes)
  auto_mode "$case_dir" "$AUTO_SONNET" protected-yes
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "protected-yes: the PASS is still recorded"
  expect_code 0 "$(auto_merges "$case_dir")" "protected-yes: the merge must be held"
  grep -q "pr-review:task-x1:.*protected" "$case_dir/state/.wake-queue" || fail "protected-yes: Main is not woken"
  assert_grep 'held: protected class yes - security-sensitive fixture' "$(auto_event_file "$case_dir")" "protected-yes: the hold does not name its reason"
  auto_dump "$case_dir" "G4 report protected-class answer: protected-yes"
  # A missing or malformed line is not a hold: the same reader is asked again for it, with a note in the pack,
  # and a reader that then answers lets the PASS merge.
  for mode in protected-missing protected-malformed; do
    case_dir=$(auto_case "$mode")
    auto_mode "$case_dir" "$AUTO_SONNET" "$mode"
    auto_step "$case_dir"; auto_wait "$case_dir"
    auto_mode "$case_dir" "$AUTO_SONNET" pass
    auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
    expect_code "$AUTO_SONNET,$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "$mode: the same reader must be asked again"
    grep -qF '<!-- protected-class-reask -->' "$case_dir/state/.pr-auto-review/task-x1.d/$(auto_sha "$case_dir" h1 | cut -c1-12)-$(auto_slug "$AUTO_SONNET")-again/contract.md" \
      || fail "$mode: the repeat read's pack must ask for the protected-class line"
    expect_code 1 "$(auto_reviews "$case_dir")" "$mode: only the answered PASS is recorded"
    expect_code 1 "$(auto_merges "$case_dir")" "$mode: the answered PASS merges"
    expect_code 0 "$(auto_count ':protected' "$case_dir/state/.wake-queue")" "$mode: Main must not be woken for a missing line"
    auto_dump "$case_dir" "G4 report protected-class answer: $mode, asked again"
  done
  # A reader that leaves the line out twice is unusable, and the next eligible model is asked: still no hold.
  case_dir=$(auto_case protected-missing-twice)
  auto_mode "$case_dir" "$AUTO_SONNET" protected-missing
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_wait "$case_dir"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_SONNET,$AUTO_SONNET,$AUTO_DEEPSEEK" "$(auto_runner_models "$case_dir")" "missing-twice: the next model must be asked after the second miss"
  expect_code 1 "$(auto_merges "$case_dir")" "missing-twice: the next model's answered PASS merges"
  expect_code 0 "$(auto_count ':protected' "$case_dir/state/.wake-queue")" "missing-twice: Main must not be woken"
  pass "a new head voids the old PASS, a refused merge is retried on every pass, a protected class (including security-sensitive) is held and named, and a missing or malformed answer is asked again instead of held"
}

test_auto_review_survives_slow_hung_and_killed_readers() {
  local case_dir state
  case_dir=$(auto_case hung)
  auto_mode "$case_dir" "$AUTO_SONNET" hang
  # The fake reader blocks until runner.release, so a pass that waited on it would never return.
  auto_step "$case_dir"
  fm_test_wait_until --progress-file "$case_dir/runner.pid" -- test -s "$case_dir/runner.pid" || fail "the fake reader never started"
  state=$(auto_sha "$case_dir" h1)
  case $(auto_state "$case_dir") in "reading ${state:0:12} by $AUTO_SONNET") ;; *) fail "hung: current state should read reading, got: $(auto_state "$case_dir")" ;; esac
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "hung: a read still out must not be requested again"
  # Another task's pass runs while this reader hangs.
  cp "$case_dir/state/task-x1.meta" "$case_dir/state/task-x2.meta"
  sed -i.bak 's#^pr=.*#pr=https://github.com/example/repo/pull/10#' "$case_dir/state/task-x2.meta"
  AUTO_TASK=task-x2 auto_helper "$case_dir" step || fail "hung: another task's pass failed"
  # A push while the old head's read hangs: the new head is read on the normal cadence.
  auto_push "$case_dir"
  auto_step "$case_dir"
  fm_test_wait_until --progress-file "$case_dir/runner.calls" -- auto_calls_at_least "$case_dir" 2 || fail "hung: the new head was never read"
  expect_code 2 "$(auto_calls "$case_dir")" "hung: a new head must get its own read while the old head's read hangs"
  state=$(auto_sha "$case_dir" h2)
  case $(auto_state "$case_dir") in "reading ${state:0:12} by $AUTO_SONNET") ;; *) fail "hung: current state should read the new head, got: $(auto_state "$case_dir")" ;; esac
  : > "$case_dir/runner.release"
  auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "hung: only the live head's read is recorded; the superseded head's read is not"
  expect_code 1 "$(auto_merges "$case_dir")" "hung: only the new head merges, once"
  assert_logged_gh_merge "$case_dir" 9 example/repo --squash
  auto_dump "$case_dir" "G5 hung reader, new head read meanwhile, both released late"
  # The old head's read returns after the new head's PASS is recorded: it is never recorded and the new head still merges.
  case_dir=$(auto_case late-old)
  auto_sha "$case_dir" h1 > "$case_dir/hang-head"
  printf '1\n' > "$case_dir/github-merge-rc"
  auto_step "$case_dir"
  fm_test_wait_until --progress-file "$case_dir/runner.pid" -- test -s "$case_dir/runner.pid" || fail "the fake reader never started"
  auto_push "$case_dir"
  auto_step "$case_dir"
  state=$(auto_sha "$case_dir" h2)
  fm_test_wait_until --progress-file "$case_dir/state/.pr-auto-review/task-x1.d/${state:0:12}-$(auto_slug "$AUTO_SONNET").run" -- test -f "$case_dir/state/.pr-auto-review/task-x1.d/${state:0:12}-$(auto_slug "$AUTO_SONNET").run/result.json" || fail "late-old: the new head read never returned"
  auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "late-old: the new head's PASS is recorded"
  expect_code 1 "$(auto_merges "$case_dir")" "late-old: the first merge attempt is refused"
  : > "$case_dir/runner.release"
  auto_wait "$case_dir"
  rm -f "$case_dir/github-merge-rc"
  auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "late-old: the superseded head's late read must not be recorded"
  expect_code 2 "$(auto_merges "$case_dir")" "late-old: the new head must still merge after the old read returns"
  expect_code "merged $AUTO_URL" "$(auto_state "$case_dir")" "late-old: the live head merges"
  state=$(auto_sha "$case_dir" h1)
  expect_code 0 "$(auto_count "pr-review:task-x1:${state:0:12}" "$case_dir/state/.wake-queue")" "late-old: the superseded head must not wake Main"
  auto_dump "$case_dir" "G5 old head's read returns after the new head's PASS"
  # A reader killed after its request: the model is not retried, the next eligible model is.
  case_dir=$(auto_case killed)
  auto_mode "$case_dir" "$AUTO_SONNET" hang
  auto_step "$case_dir"
  fm_test_wait_until --progress-file "$case_dir/runner.pid" -- test -s "$case_dir/runner.pid" || fail "the fake reader never started"
  pkill -9 -f "fm-pr-auto-review.py _read $case_dir" || true
  kill -9 "$(cat "$case_dir/runner.pid")" 2>/dev/null || true
  for dir in "$case_dir"/state/.pr-auto-review/task-x1.d/*.run; do : > "$dir/killed"; done
  sleep 0.5
  auto_mode "$case_dir" "$AUTO_SONNET" pass
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_SONNET,$AUTO_DEEPSEEK" "$(auto_runner_models "$case_dir")" "killed: the killed model must not be asked again for the head"
  expect_code 1 "$(auto_merges "$case_dir")" "killed: the next eligible reader's PASS merges once"
  auto_dump "$case_dir" "G5 reader killed after its request"
  # A kill after the record but before the sidecar saved it, then after the merge: no second record, no second merge.
  case_dir=$(auto_case replay)
  printf '1\n' > "$case_dir/github-merge-rc"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "replay: one verdict recorded"
  jq '.heads |= map_values(.attempts |= map_values(.state = "requested"))' "$case_dir/state/.pr-auto-review/task-x1.json" > "$case_dir/s" \
    && mv "$case_dir/s" "$case_dir/state/.pr-auto-review/task-x1.json"
  rm -f "$case_dir/github-merge-rc"
  auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "replay: a replayed collection must not record a second verdict"
  expect_code 1 "$(auto_calls "$case_dir")" "replay: a replayed collection must not request a second read"
  expect_code 2 "$(auto_merges "$case_dir")" "replay: the refused merge is retried once"
  jq '.state = "MERGED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
  jq '.heads |= map_values(del(.outcome))' "$case_dir/state/.pr-auto-review/task-x1.json" > "$case_dir/s" && mv "$case_dir/s" "$case_dir/state/.pr-auto-review/task-x1.json"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 2 "$(auto_merges "$case_dir")" "replay: a merge already landed on the forge must not be merged again"
  state=$(auto_state "$case_dir")
  case $state in "merged $AUTO_URL") ;; *) fail "replay: a landed merge should read merged, got: $state" ;; esac
  auto_dump "$case_dir" "G5 replay after record, after merge"
  pass "a hung reader stalls nothing and is not duplicated, a killed reader is not retried, and a replay after a kill records and merges exactly once"
}

test_auto_review_leaves_the_away_record_to_the_merge_script() {
  local case_dir state
  case_dir=$(auto_case away)
  auto_step "$case_dir"; auto_wait "$case_dir"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-afk-contract.sh" enter --words 'merge task-x1 when green' >/dev/null \
    || fail "away: could not enter the away posture"
  auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "away: the verdict is recorded"
  expect_code 0 "$(auto_notes "$case_dir" 'away posture')" "away: the machinery must not hold on the away record itself"
  state=$(auto_state "$case_dir")
  case $state in "merged $AUTO_URL"|"held: merge not landed: "*) ;; *) fail "away: fm-pr-merge.sh must decide under the away record, got: $state" ;; esac
  auto_dump "$case_dir" "G4 away record left to fm-pr-merge.sh"
  # Quiet mode is a present captain: nothing is held.
  case_dir=$(auto_case quiet)
  FM_AFK_MODE=quiet FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-afk-contract.sh" enter >/dev/null || fail "quiet: could not enter quiet mode"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "quiet: a present captain must not hold the merge"
  pass "an away record is left to fm-pr-merge.sh's own away handling, and quiet mode holds nothing"
}

test_auto_review_waits_on_a_merge_queue_and_keeps_heads_it_needs() {
  local case_dir n
  # fm-pr-merge.sh reports the PR queued: not merged yet, and not called again while it stays queued.
  case_dir=$(auto_case queued)
  write_github_outcome "$case_dir" OPEN false true main
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "queued: one merge call"
  expect_code "queued $AUTO_URL" "$(auto_state "$case_dir")" "queued: a queued PR must not read as merged"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "queued: no second merge call while the PR stays queued"
  jq '.state = "MERGED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
  auto_step "$case_dir"
  expect_code "merged $AUTO_URL" "$(auto_state "$case_dir")" "queued: the forge's merged state resolves the queue"
  auto_dump "$case_dir" "G5 merge queue"
  # Six newer-looking heads in the sidecar never prune the head being read.
  case_dir=$(auto_case prune)
  auto_mode "$case_dir" "$AUTO_SONNET" hang
  auto_step "$case_dir"
  fm_test_wait_until --progress-file "$case_dir/runner.pid" -- test -s "$case_dir/runner.pid" || fail "the fake reader never started"
  jq --argjson now "$(($(date +%s) + 1000))" '.heads += ([range(6)] | map({key: ("f" * 39 + (. | tostring)), value: {attempts: {}, emitted: [], outcome: null, seen: $now}}) | from_entries)' \
    "$case_dir/state/.pr-auto-review/task-x1.json" > "$case_dir/s" && mv "$case_dir/s" "$case_dir/state/.pr-auto-review/task-x1.json"
  auto_step "$case_dir"; auto_step "$case_dir"
  : > "$case_dir/runner.release"
  auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "prune: pruning lost the head being read and requested it again"
  expect_code 1 "$(auto_merges "$case_dir")" "prune: the head being read merges once"
  pass "a queued PR reads queued and is not merged again until the forge resolves it, and pruning never drops the head being read"
}

test_auto_review_holds_a_head_that_leaves_the_merge_queue_still_open() {
  local case_dir
  # fm-pr-merge.sh queues the PR; someone removes it from the queue by hand, so the PR is open and out of the queue.
  case_dir=$(auto_case left-queue)
  write_github_outcome "$case_dir" OPEN false true main
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "left-queue: one merge call queues the PR"
  expect_code "queued $AUTO_URL" "$(auto_state "$case_dir")" "left-queue: the PR reads queued"
  expect_code 0 "$(auto_count ':left-queue' "$case_dir/state/.wake-queue")" "left-queue: no wake while the PR stays queued"
  write_github_outcome "$case_dir" OPEN false false main
  auto_step "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "left-queue: fm-pr-merge.sh must not be called again for a head that left the queue"
  expect_code 1 "$(auto_count ':left-queue' "$case_dir/state/.wake-queue")" "left-queue: Main is woken once"
  expect_code "held: left the merge queue and is still open" "$(auto_state "$case_dir")" "left-queue: the state reads held"
  expect_code 1 "$(auto_notes "$case_dir" 'left the merge queue')" "left-queue: one event"
  assert_grep "$AUTO_URL" "$case_dir/state/.wake-queue" "left-queue: the wake names the full PR URL"
  # A new head is judged fresh: its read is requested.
  auto_push "$case_dir"
  auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 2 "$(auto_calls "$case_dir")" "left-queue: a new head must be read on its own"
  expect_code 1 "$(auto_count ':left-queue' "$case_dir/state/.wake-queue")" "left-queue: the new head adds no left-queue wake"
  auto_dump "$case_dir" "queue exit held once"
  # A head that left the queue because it merged still ends merged, with no hold and no wake.
  case_dir=$(auto_case left-queue-merged)
  write_github_outcome "$case_dir" OPEN false true main
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  write_github_outcome "$case_dir" MERGED true false main
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code "queued $AUTO_URL" "$(auto_state "$case_dir")" "left-queue-merged: a PR the forge now reports merged is not held while the view still reads open"
  expect_code 0 "$(auto_count ':left-queue' "$case_dir/state/.wake-queue")" "left-queue-merged: no hold wake"
  jq '.state = "MERGED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
  auto_step "$case_dir"
  expect_code "merged $AUTO_URL" "$(auto_state "$case_dir")" "left-queue-merged: the merged head ends merged"
  expect_code 1 "$(auto_merges "$case_dir")" "left-queue-merged: still one merge call"
  expect_code 0 "$(auto_count ':left-queue' "$case_dir/state/.wake-queue")" "left-queue-merged: no hold wake after the merge"
  pass "a head that leaves the merge queue still open is held once with one wake and never merged again; a head that merged still ends merged"
}

test_auto_review_events_reach_the_fleet_ledger() {
  local case_dir
  case_dir=$(auto_case ledger)
  : > "$case_dir/home/config/fleet-ledger"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  grep -q 'merged' "$case_dir/state/fleet-ledger.jsonl" 2>/dev/null \
    || fail "ledger: the merge did not reach the fleet ledger through fm-pr-merge.sh: $(cat "$case_dir/state/fleet-ledger.jsonl" 2>&1 | head -3)"
  grep -q "$AUTO_URL" "$case_dir/state/fleet-ledger.jsonl" || fail "ledger: the merged record does not carry the full PR URL"
  # The worker's own status log is never written: a trailing note there would displace its done: line.
  [ ! -e "$case_dir/state/task-x1.status" ] || fail "status: the machinery wrote to the worker's status log: $(cat "$case_dir/state/task-x1.status")"
  auto_dump "$case_dir" "G5 merge reaches the fleet ledger, events stay in the sidecar"
  pass "the merge reaches the fleet ledger, the events stay in the sidecar, and the worker's status log is never written"
}

test_auto_review_three_prs_through_the_housekeeping_pass() {
  local p1 p2 p3 p4 n saved=$PR_MERGE
  # FAKE reader, fake forge, the real housekeeping pass, fm-pr-check.sh registration, fm-review-record.py and fm-pr-merge.sh. One home per PR.
  auto_reconcile() { PR_MERGE=$ROOT/bin/fm-pr-ready-reconcile.sh; FM_AUTO_CASE="$1" FM_PR_AUTO_REVIEW_INTERVAL=0 FM_PR_READY_RECONCILE_TIMEOUT=60 run_pr_merge "$1" > "$1/pass.out" 2>&1 || fail "$1: the housekeeping pass failed: $(cat "$1/pass.out")"; PR_MERGE=$saved; }
  # Each ship has reported its PR in a done line and has no pr= yet, so the real fm-pr-check.sh must register it.
  auto_unregistered() { sed -i.bak '/^pr=/d' "$1/state/task-x1.meta"; printf 'done [at=1792479210]: PR %s checks green at %s\n' "$AUTO_URL" "$(auto_sha "$1" h1)" > "$1/state/task-x1.status"; }
  p1=$(auto_case e2e-p1); p2=$(auto_case e2e-p2); p3=$(auto_case e2e-p3)
  auto_unregistered "$p1"; auto_unregistered "$p2"; auto_unregistered "$p3"
  auto_mode "$p2" "$AUTO_SONNET" fail
  auto_reconcile "$p1"; auto_reconcile "$p2"; auto_reconcile "$p3"
  for n in "$p1" "$p2" "$p3"; do
    grep -q "^pr=$AUTO_URL\$" "$n/state/task-x1.meta" || fail "e2e: fm-pr-check.sh did not register $AUTO_URL for $n: $(cat "$n/pass.out")"
    assert_grep 'registered' "$n/pass.out" "e2e: the housekeeping pass did not report a registration"
  done
  expect_code 0 "$(auto_calls "$p1")" "e2e: registration alone requests no read"
  # The fail case of the same path: a draft PR is not registered by fm-pr-check.sh, so it is never read.
  p4=$(auto_case e2e-p4)
  auto_unregistered "$p4"
  jq '.isDraft = true' "$p4/github-view.json" > "$p4/v" && mv "$p4/v" "$p4/github-view.json"
  auto_reconcile "$p4"
  if grep -q '^pr=' "$p4/state/task-x1.meta"; then fail "e2e P4: a draft PR was registered: $(cat "$p4/pass.out")"; fi
  grep -q 'registration refused' "$p4/pass.out" || fail "e2e P4: the refusal is not reported: $(cat "$p4/pass.out")"
  expect_code 0 "$(auto_calls "$p4")" "e2e P4: an unregistered draft is never read"
  expect_code 0 "$(auto_merges "$p4")" "e2e P4: an unregistered draft never merges"
  auto_reconcile "$p1"; auto_reconcile "$p2"; auto_reconcile "$p3"
  auto_wait "$p1"; auto_wait "$p2"; auto_wait "$p3"
  # P3's check is still running when its read returns, so the pass that collects the read records the PASS and merges nothing.
  jq '.statusCheckRollup[0].status = "IN_PROGRESS"' "$p3/github-view.json" > "$p3/v" && mv "$p3/v" "$p3/github-view.json"
  auto_reconcile "$p1"; auto_reconcile "$p2"; auto_reconcile "$p3"
  expect_code 1 "$(auto_reviews "$p3")" "e2e P3: the old head's PASS is recorded before the push"
  expect_code 0 "$(auto_merges "$p3")" "e2e P3: nothing merges while its check is pending"
  auto_push "$p3"
  auto_reconcile "$p3"
  auto_wait "$p3"
  auto_reconcile "$p3"
  printf 'g6 FAKE reader, fake forge, real housekeeping pass with fm-pr-check.sh registration, record and merge scripts\n'
  printf 'g6 P1 green+uncovered : state=%s merges=%s reviews=%s\n' "$(auto_state "$p1")" "$(auto_merges "$p1")" "$(auto_reviews "$p1")"
  printf 'g6 P2 green+FAIL      : state=%s merges=%s reviews=%s wake=%s\n' "$(auto_state "$p2")" "$(auto_merges "$p2")" "$(auto_reviews "$p2")" "$(grep -c 'pr-review:task-x1' "$p2/state/.wake-queue")"
  printf 'g6 P3 head moved      : state=%s merges=%s reviews=%s reads=%s merged-head=%s\n' "$(auto_state "$p3")" "$(auto_merges "$p3")" "$(auto_reviews "$p3")" "$(auto_calls "$p3")" "$(sed -n 's/.*--match-head-commit \([0-9a-f]*\).*/\1/p' "$p3/gh.log")"
  expect_code 1 "$(auto_merges "$p1")" "e2e P1: read, PASS, merge"
  expect_code 0 "$(auto_merges "$p2")" "e2e P2: a FAIL must not merge"
  expect_code 1 "$(auto_merges "$p3")" "e2e P3: only the new head's PASS merges"
  expect_code 2 "$(auto_reviews "$p3")" "e2e P3: the old head's PASS and the new head's PASS are both recorded"
  expect_code 2 "$(auto_calls "$p3")" "e2e P3: the old head and the new head are each read once"
  expect_code "$(auto_sha "$p3" h2)" "$(sed -n 's/.*--match-head-commit \([0-9a-f]*\).*/\1/p' "$p3/gh.log")" "e2e P3: the merge names the new head"
  pass "three registered PRs run through the housekeeping pass: P1 merged, P2 FAIL not merged and owner told, P3 old PASS voided and new head merged once"
}

test_auto_review_carries_a_pass_across_a_clean_base_update() {
  local scenario case_dir base2 merged h1 h2 AUTO_BIN=
  for scenario in clean queued left word word-direct unread; do
    case_dir=$(auto_case "carry-$scenario")
    AUTO_BIN=
    case "$scenario" in queued | left | word) write_github_outcome "$case_dir" OPEN false true main ;; esac
    # The read returns while the check runs again, so the PASS at h1 is recorded and nothing merges.
    auto_step "$case_dir"; auto_wait "$case_dir"
    jq '.statusCheckRollup[0].status = "IN_PROGRESS"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
    auto_step "$case_dir"
    expect_code 1 "$(auto_reviews "$case_dir")" "carry-$scenario: the h1 PASS is recorded"
    expect_code 0 "$(auto_merges "$case_dir")" "carry-$scenario: nothing merges while the check runs"
    # The base branch moves, and the PR takes it in with a merge commit.
    git -C "$case_dir/wt" checkout -q main
    printf 'base moved\n' > "$case_dir/wt/base-moved.txt"
    git -C "$case_dir/wt" add base-moved.txt
    git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m 'base moves'
    base2=$(git -C "$case_dir/wt" rev-parse HEAD)
    git -C "$case_dir/wt" push -q origin main
    printf '%s\n' "$base2" > "$case_dir/github-base"
    git -C "$case_dir/wt" checkout -q fm/fixture
    if [ "$scenario" != unread ]; then
      git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' merge -q --no-edit main
    else
      git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' merge -q --no-commit --no-ff main >/dev/null 2>&1
      printf 'unread\n' >> "$case_dir/wt/changed.txt"
      git -C "$case_dir/wt" add changed.txt
      git -C "$case_dir/wt" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -q -m "Merge branch 'main' into fm/fixture"
    fi
    auto_publish_head "$case_dir" h2
    if [ "$scenario" = word ] || [ "$scenario" = word-direct ]; then
      # A captain word at h2 is recorded after the lane's own verify and before
      # fm-pr-merge.sh's verify, so the merge call's basis is that word, not the carry.
      AUTO_BIN="$case_dir/word-bin"
      cp -R "$ROOT/bin" "$AUTO_BIN"
      mv "$AUTO_BIN/fm-pr-merge.sh" "$AUTO_BIN/fm-pr-merge.real.sh"
      cat > "$AUTO_BIN/fm-pr-merge.sh" <<'SH'
#!/usr/bin/env bash
here=$(cd "$(dirname "$0")" && pwd)
python3 "$here/fm-review-record.py" captain-word --pr "$2" --head "$(cat "$FM_AUTO_CASE/h2")" \
  --words 'Merge PR 9 at this head' >/dev/null || exit 70
exec "$here/fm-pr-merge.real.sh" "$@"
SH
      chmod +x "$AUTO_BIN/fm-pr-merge.sh"
    fi
    auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
    merged=$(sed -n 's/.*--match-head-commit \([0-9a-f]*\).*/\1/p' "$case_dir/gh.log")
    expect_code 1 "$(auto_merges "$case_dir")" "carry-$scenario: h2 merges exactly once"
    expect_code "$(auto_sha "$case_dir" h2)" "$merged" "carry-$scenario: the merge names the live head"
    h1=$(auto_sha "$case_dir" h1 | cut -c1-12); h2=$(auto_sha "$case_dir" h2 | cut -c1-12)
    if [ "$scenario" = clean ]; then
      expect_code 1 "$(auto_calls "$case_dir")" "carry-clean: a clean base update requests no new read"
      expect_code 1 "$(auto_reviews "$case_dir")" "carry-clean: no new verdict is needed"
      assert_grep "merged: $AUTO_URL at $h2 on the PASS carried from $h1" "$(auto_event_file "$case_dir")" "carry-clean: the merged event names the carried head"
    elif [ "$scenario" = queued ]; then
      expect_code 1 "$(auto_calls "$case_dir")" "carry-queued: a clean base update requests no new read"
      expect_code "queued $AUTO_URL" "$(auto_state "$case_dir")" "carry-queued: the carried PASS queues the live head"
      assert_grep "queued: $AUTO_URL at $h2 is in the merge queue on the PASS carried from $h1" "$(auto_event_file "$case_dir")" "carry-queued: the queued event names the carried head"
      jq '.state = "MERGED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
      auto_step "$case_dir"
      expect_code "merged $AUTO_URL" "$(auto_state "$case_dir")" "carry-queued: the forge's merged state resolves the queue"
      # The lane did not perform this merge, so it names only the basis it queued the head on.
      assert_grep "merged: $AUTO_URL at $h2; this lane queued it on the PASS carried from $h1" "$(auto_event_file "$case_dir")" "carry-queued: the merged event names the carry the lane queued on"
      assert_no_grep "merged: $AUTO_URL at $h2 on the PASS carried from" "$(auto_event_file "$case_dir")" "carry-queued: an observed merge must not claim the carry as its basis"
      expect_code 1 "$(auto_merges "$case_dir")" "carry-queued: still one merge call"
    elif [ "$scenario" = word ]; then
      expect_code "queued $AUTO_URL" "$(auto_state "$case_dir")" "carry-word: the head is queued"
      assert_grep "queued: $AUTO_URL at $h2 is in the merge queue" "$(auto_event_file "$case_dir")" "carry-word: the queue is recorded"
      assert_no_grep "carried from" "$(auto_event_file "$case_dir")" "carry-word: a merge call on a captain word must not name a carry"
      jq '.state = "MERGED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
      auto_step "$case_dir"
      assert_grep "merged: $AUTO_URL at $h2" "$(auto_event_file "$case_dir")" "carry-word: the merge is recorded"
      assert_no_grep "carried from" "$(auto_event_file "$case_dir")" "carry-word: the merged event must not name a carry either"
    elif [ "$scenario" = word-direct ]; then
      expect_code "merged $AUTO_URL" "$(auto_state "$case_dir")" "carry-word-direct: the head merges directly"
      assert_grep "merged: $AUTO_URL at $h2" "$(auto_event_file "$case_dir")" "carry-word-direct: the merge is recorded"
      assert_no_grep "carried from" "$(auto_event_file "$case_dir")" "carry-word-direct: a direct merge on a captain word must not name a carry"
    elif [ "$scenario" = left ]; then
      assert_grep "queued: $AUTO_URL at $h2 is in the merge queue on the PASS carried from $h1" "$(auto_event_file "$case_dir")" "carry-left: the queued event names the carried head"
      write_github_outcome "$case_dir" OPEN false false main
      auto_step "$case_dir"
      expect_code "held: left the merge queue and is still open" "$(auto_state "$case_dir")" "carry-left: the head that left the queue is held for Main"
      # Main merges the held head through its own fm-pr-merge.sh call, on its own basis.
      jq '.state = "MERGED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
      auto_step "$case_dir"
      expect_code "merged $AUTO_URL" "$(auto_state "$case_dir")" "carry-left: the forge's merged state ends the head merged"
      assert_grep "merged: $AUTO_URL at $h2" "$(auto_event_file "$case_dir")" "carry-left: the merge is recorded"
      assert_no_grep "merged: $AUTO_URL at $h2 on the PASS carried from" "$(auto_event_file "$case_dir")" "carry-left: Main's merge after the queue exit must not name a carry"
      expect_code 1 "$(auto_merges "$case_dir")" "carry-left: the lane never merges again"
    else
      expect_code 2 "$(auto_calls "$case_dir")" "carry-unread: an update hiding an unread line is read again"
      expect_code 2 "$(auto_reviews "$case_dir")" "carry-unread: the new head's own PASS is recorded"
    fi
    auto_dump "$case_dir" "carry-over $scenario"
  done
  pass "through the real pass and fm-pr-merge.sh, a clean base update merges on the carried PASS, directly or through a merge queue, a carry note names only the basis the merge call or the lane's queueing used and never follows a head that left the queue to Main, while an update hiding an unread line is read again"
}

# Round 4 (Main 3137): behavior tests, each with a fail case and a pass case.

auto_report() {  # <file> <head> <PASS|FAIL> [<protected line>]: a complete exact-head report that this lane did not write
  local file=$1 head=$2 word=$3 line=${4-}
  {
    printf 'VERDICT: %s head=%s\n' "$word" "$head"
    printf 'External reader report.\n'
    printf -- '- Loosens a deny or allow list: no - fixture\n'
    printf -- '- Widens what a guard permits: no - fixture\n'
    printf -- '- Touches customer data, billing or spend: no - fixture\n'
    [ -z "$line" ] || printf '%s\n' "$line"
    printf 'VERDICT: %s\n' "$word"
  } > "$file"
}

auto_record_external() {  # <case_dir> <report> <PASS|FAIL> <reader-model> <authors-json> <covered-json>
  local case_dir=$1 report=$2 word=$3 reader=$4 groups=$5 covered=$6
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/state" "$ROOT/bin/fm-review-record.py" review \
    --pr "$AUTO_URL" --head "$(cat "$case_dir/github-head")" --verdict "$word" --reader-model "$reader" \
    --author-groups "$groups" --covered-groups "$covered" --loosens-deny-allow-list no --widens-guard no \
    --customer-data-billing-spend no --dod-grades-verified --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 --report "$report" > "$case_dir/external.out" 2>&1 \
    || fail "recording an external review failed: $(cat "$case_dir/external.out")"
}

auto_wakes() { auto_count 'pr-review:task-x1' "$1/state/.wake-queue"; }

test_auto_review_protected_class_counts_every_recorded_review() {
  local case_dir head authors='{"ship":["gpt-5.1-codex"]}'
  # The external OpenAI read of an OpenAI-only PR leaves the OpenAI family owed, so the lane still reads.
  # (On a PR two families built, that one read would cover the PR alone under the mixed-family rule.)
  # F1, fail case: an earlier recorded PASS that said yes is never cleared by a later reader that said no.
  case_dir=$(auto_case prot-ext-yes)
  head=$(auto_sha "$case_dir" h1)
  auto_report "$case_dir/external.md" "$head" PASS 'Protected class: yes - security-sensitive fixture'
  auto_record_external "$case_dir" "$case_dir/external.md" PASS "$AUTO_TERRA" "$authors" '["ship"]'
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "prot-ext-yes: the lane reads only the family the external PASS left uncovered"
  expect_code 2 "$(auto_reviews "$case_dir")" "prot-ext-yes: the covering PASS is recorded beside the external one"
  expect_code 0 "$(auto_merges "$case_dir")" "prot-ext-yes: a later 'no' must not merge a head an earlier review marked protected"
  case $(auto_state "$case_dir") in "held: protected class yes - security-sensitive fixture"*) ;;
    *) fail "prot-ext-yes: current state should name the earlier answer, got: $(auto_state "$case_dir")" ;; esac
  expect_code 1 "$(auto_count ':protected' "$case_dir/state/.wake-queue")" "prot-ext-yes: Main is woken once for the hold"
  auto_dump "$case_dir" "F1 earlier recorded review said yes, later lane review said no"
  # F1, pass case: when every recorded review said no, the same sequence merges.
  case_dir=$(auto_case prot-ext-no)
  head=$(auto_sha "$case_dir" h1)
  auto_report "$case_dir/external.md" "$head" PASS 'Protected class: no - routine'
  auto_record_external "$case_dir" "$case_dir/external.md" PASS "$AUTO_TERRA" "$authors" '["ship"]'
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 2 "$(auto_reviews "$case_dir")" "prot-ext-no: both reviews are recorded"
  expect_code 1 "$(auto_merges "$case_dir")" "prot-ext-no: every recorded answer is no, so the covering PASS merges"
  auto_dump "$case_dir" "F1 every recorded review said no"
  # F1, fail case: an external FAIL or PASS with no protected-class line is insufficient evidence.
  case_dir=$(auto_case prot-ext-missing)
  head=$(auto_sha "$case_dir" h1)
  auto_report "$case_dir/external.md" "$head" PASS ''
  auto_record_external "$case_dir" "$case_dir/external.md" PASS "$AUTO_TERRA" "$authors" '["ship"]'
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_merges "$case_dir")" "prot-ext-missing: an external review with no protected-class answer holds the merge"
  assert_grep 'protected class line missing' "$(auto_event_file "$case_dir")" "prot-ext-missing: the hold does not say what is missing"
  pass "every exact-head recorded review counts: any yes or missing protected-class answer holds, and all-no evidence merges"
}

test_auto_review_reaches_the_merge_gate_on_a_recorded_routine_pass() {
  local case_dir scenario report
  # F5, pass case: an applicable recorded routine PASS that verify accepts proceeds to the merge gate with no sidecar attempt.
  case_dir=$(auto_case prot-recorded-routine)
  auto_step "$case_dir"; auto_wait "$case_dir"
  jq '.statusCheckRollup[0].status = "IN_PROGRESS"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
  auto_step "$case_dir"
  expect_code 1 "$(auto_reviews "$case_dir")" "prot-recorded-routine: the PASS is recorded while a check is pending"
  expect_code 0 "$(auto_merges "$case_dir")" "prot-recorded-routine: nothing merges while a check is pending"
  rm -f "$case_dir/state/.pr-auto-review/task-x1.json"
  jq '.statusCheckRollup[0].status = "COMPLETED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
  auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "prot-recorded-routine: a recorded routine PASS with an explicit 'no' reaches the merge gate"
  expect_code 1 "$(auto_calls "$case_dir")" "prot-recorded-routine: no second read is requested"
  auto_dump "$case_dir" "F5 recorded routine PASS, no sidecar attempt"
  # F5, fail cases: a recorded PASS whose report changed after it was recorded, or is gone, is insufficient evidence.
  for scenario in tampered gone; do
    case_dir=$(auto_case "prot-recorded-$scenario")
    auto_step "$case_dir"; auto_wait "$case_dir"
    jq '.statusCheckRollup[0].status = "IN_PROGRESS"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
    auto_step "$case_dir"
    rm -f "$case_dir/state/.pr-auto-review/task-x1.json"
    jq '.statusCheckRollup[0].status = "COMPLETED"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
    for report in "$case_dir"/state/.pr-auto-review/task-x1.d/*/review.md; do
      if [ "$scenario" = tampered ]; then sed -i.bak 's/read the pack/read another pack/' "$report"; else rm -f "$report"; fi
    done
    auto_step "$case_dir"; auto_step "$case_dir"
    expect_code 0 "$(auto_merges "$case_dir")" "prot-recorded-$scenario: unverifiable report evidence must hold the merge"
    case $(auto_state "$case_dir") in "held: "*) ;; *) fail "prot-recorded-$scenario: current state should be a hold, got: $(auto_state "$case_dir")" ;; esac
    expect_code 1 "$(auto_count ':protected' "$case_dir/state/.wake-queue")" "prot-recorded-$scenario: Main is woken once"
  done
  pass "a recorded routine PASS that verify accepts reaches the merge gate with no sidecar attempt, and unverifiable report evidence holds"
}

test_auto_review_incomplete_review_pack_is_held_and_never_dispatched() {
  local case_dir scenario n
  # F2: a contract source that is absent holds the head and surfaces it; no reader is dispatched.
  for scenario in no-brief empty-brief no-dod dod-md missing-pointer empty-pointer conflicting-pointer; do
    case_dir=$(auto_case "pack-$scenario")
    case $scenario in
      no-brief) rm "$case_dir/home/data/task-x1/brief.md" ;;
      empty-brief) : > "$case_dir/home/data/task-x1/brief.md" ;;
      no-dod) auto_write_brief "$case_dir" ;;
      dod-md) auto_write_brief "$case_dir"; printf '## Definition Of Done\nG1 fixture item.\n' > "$case_dir/home/data/task-x1/dod.md" ;;
      missing-pointer) auto_write_brief "$case_dir" "contract=$case_dir/home/data/missing-dod.md" ;;
      empty-pointer) auto_write_brief "$case_dir" "contract=$case_dir/home/data/empty-dod.md"; : > "$case_dir/home/data/empty-dod.md" ;;
      conflicting-pointer)
        # Two named contracts that both open: the reviewer must not pick one or grade with neither.
        printf 'First criteria fixture.\n' > "$case_dir/home/data/first-dod.md"
        printf 'Second criteria fixture.\n' > "$case_dir/home/data/second-dod.md"
        auto_write_brief "$case_dir" "$(printf 'contract=%s\ncontract=%s' "$case_dir/home/data/first-dod.md" "$case_dir/home/data/second-dod.md")" ;;
    esac
    auto_step "$case_dir"; auto_step "$case_dir"
    expect_code 0 "$(auto_calls "$case_dir")" "pack-$scenario: no reader may be dispatched on an incomplete contract"
    n=$(find "$case_dir/state/.pr-auto-review/task-x1.d" -maxdepth 1 -type d -name '*.run' 2>/dev/null | wc -l | tr -d ' ')
    expect_code 0 "$n" "pack-$scenario: no request may be written"
    expect_code 0 "$(auto_merges "$case_dir")" "pack-$scenario: nothing may merge"
    case $(auto_state "$case_dir") in "held: review pack not built: "*) ;;
      *) fail "pack-$scenario: current state should read held: review pack not built, got: $(auto_state "$case_dir")" ;; esac
    [ "$scenario" != conflicting-pointer ] || case $(auto_state "$case_dir") in *"conflicting contract= lines"*) ;;
      *) fail "pack-$scenario: the hold should name the conflicting contract lines, got: $(auto_state "$case_dir")" ;; esac
    expect_code 1 "$(auto_wakes "$case_dir")" "pack-$scenario: Main is woken once"
  done
  # F2, pass case: a complete contract is dispatched, and a repaired contract is read on the same head.
  case_dir=$(auto_case pack-repaired)
  mv "$case_dir/home/data/task-x1/brief.md" "$case_dir/brief.saved"
  auto_step "$case_dir"
  expect_code 0 "$(auto_calls "$case_dir")" "pack-repaired: nothing dispatched while the brief is absent"
  mv "$case_dir/brief.saved" "$case_dir/home/data/task-x1/brief.md"
  auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "pack-repaired: the complete contract is read on the same head"
  pass "an incomplete review pack is held with its missing source and never dispatched; a complete or repaired one is read"
}

test_auto_review_reads_the_definition_of_done_as_fm_dod_lib_does() {
  local case_dir scenario contract
  for scenario in inline fenced-pointer pointer pinned-pointer outside-pointer retired-dod-file dod-file-only; do
    case_dir=$(auto_case "dod-$scenario")
    mkdir -p "$case_dir/home/data/dod"
    case $scenario in
      inline) ;;
      fenced-pointer)
        # An example pointer in a code fence names nothing, even when its target does not exist.
        auto_write_brief "$case_dir" "$(printf '### Mandatory items\n%s\n%stext\ncontract=%s\n%s' "$(auto_dod_item G1 'G1 fixture item.')" "\`\`\`" "$case_dir/home/data/missing-dod.md" "\`\`\`")" ;;
      pointer)
        auto_dod_item P1 'Pointed criteria fixture.' > "$case_dir/home/data/adopted-contract.md"
        auto_write_brief "$case_dir" "contract=$case_dir/home/data/adopted-contract.md" ;;
      pinned-pointer)
        auto_dod_item P1 'Pinned criteria fixture.' > "$case_dir/home/data/pinned-contract.md"
        auto_dod_item P2 'Moved criteria fixture.' > "$case_dir/home/data/moved-contract.md"
        auto_write_brief "$case_dir" "contract=$case_dir/home/data/moved-contract.md"
        printf 'contract=%s@0123\n' "$case_dir/home/data/pinned-contract.md" >> "$case_dir/state/task-x1.meta" ;;
      outside-pointer)
        auto_dod_item X1 'Exact contract fixture.' > "$case_dir/home/data/dod/task-x1.md"
        printf 'Outside the data directory.\n' > "$case_dir/outside-dod.md"
        auto_write_brief "$case_dir" "contract=$case_dir/outside-dod.md" ;;
      retired-dod-file)
        auto_dod_item L1 'Legacy criteria.' > "$case_dir/home/data/legacy-dod.md"
        auto_write_brief "$case_dir" "DoD file: $case_dir/home/data/legacy-dod.md" ;;
      dod-file-only)
        auto_dod_item X1 'Exact contract fixture.' > "$case_dir/home/data/dod/task-x1.md"
        auto_write_brief "$case_dir" ;;
    esac
    auto_step "$case_dir"; auto_wait "$case_dir"
    if [ "$scenario" = outside-pointer ] || [ "$scenario" = retired-dod-file ]; then
      expect_code 0 "$(auto_calls "$case_dir")" "dod-$scenario: no read may be requested"
      case $(auto_state "$case_dir") in "held: review pack not built: "*) continue ;; esac
      fail "dod-$scenario: the head must be held, got: $(auto_state "$case_dir")"; continue
    fi
    expect_code 1 "$(auto_calls "$case_dir")" "dod-$scenario: exactly one read is requested"
    case $(auto_state "$case_dir") in "held: "*) fail "dod-$scenario: the head must not be held, got: $(auto_state "$case_dir")" ;; esac
    contract=$(cat "$case_dir"/state/.pr-auto-review/task-x1.d/*/contract.md)
    case $scenario in
      inline|fenced-pointer) printf '%s' "$contract" | grep -qF 'G1 fixture item' || fail "dod-$scenario: the inline Definition Of Done is not in the contract" ;;
      pointer) printf '%s' "$contract" | grep -qF 'Pointed criteria fixture' || fail "dod-$scenario: the named contract is not in the review pack" ;;
      pinned-pointer) { printf '%s' "$contract" | grep -qF 'Pinned criteria fixture' && ! printf '%s' "$contract" | grep -qF 'Moved criteria fixture'; } || fail "dod-$scenario: the review pack did not hold the pinned contract alone" ;;
      dod-file-only) printf '%s' "$contract" | grep -qF 'Exact contract fixture' || fail "dod-$scenario: data/dod/<task>.md is not in the contract" ;;
    esac
    auto_dump "$case_dir" "DoD presence: $scenario"
  done
  pass "a Definition Of Done is the brief's own section, the file its unfenced in-section pointer names under data/, or data/dod/<task>.md; a fenced pointer names nothing, and an outside pointer or a retired DoD file line holds the head"
}

test_auto_review_judges_each_check_before_spending_a_read() {
  local case_dir head scenario
  # F3: the readiness decision looks at each check and status context; the aggregate CLEAN state is not enough.
  for scenario in red-check cancelled-check red-context error-context required-unreported required-ruleset-unreported; do
    case_dir=$(auto_case "ready-$scenario")
    head=$(auto_sha "$case_dir" h1)
    case $scenario in
      red-check) write_github_rollup_json "$case_dir" "$head" "$(check_run ci COMPLETED FAILURE)" ;;
      cancelled-check) write_github_rollup_json "$case_dir" "$head" "$(check_run ci COMPLETED SUCCESS)" "$(check_run lint COMPLETED CANCELLED)" ;;
      red-context) write_github_rollup_json "$case_dir" "$head" "$(check_run ci COMPLETED SUCCESS)" "$(status_context deploy FAILURE)" ;;
      error-context) write_github_rollup_json "$case_dir" "$head" "$(check_run ci COMPLETED SUCCESS)" "$(status_context deploy ERROR)" ;;
      required-unreported) write_github_required "$case_dir" classic:lint ;;
      required-ruleset-unreported) write_github_required "$case_dir" ruleset:lint ;;
    esac
    auto_step "$case_dir"; auto_step "$case_dir"
    expect_code 0 "$(auto_calls "$case_dir")" "ready-$scenario: no read may be requested"
    expect_code 0 "$(auto_merges "$case_dir")" "ready-$scenario: nothing may merge"
    case $(auto_state "$case_dir") in "waiting: "*) ;; *) fail "ready-$scenario: current state should read waiting, got: $(auto_state "$case_dir")" ;; esac
  done
  # F3, pass cases: a green head is read, a re-run that superseded a red run is read, and a reported required check is read.
  case_dir=$(auto_case ready-superseded)
  head=$(auto_sha "$case_dir" h1)
  write_github_rollup_json "$case_dir" "$head" "$(check_run ci COMPLETED FAILURE 2026-01-01T00:00:00Z)" "$(check_run ci COMPLETED SUCCESS 2026-01-01T00:05:00Z)"
  auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "ready-superseded: a red run superseded by a later green run of the same check is ready"
  case_dir=$(auto_case ready-required-reported)
  write_github_required "$case_dir" classic:ci
  auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "ready-required-reported: a required check that reported green is ready"
  pass "a red or cancelled check, a failed status context and an unreported required check stop a read; a green, re-run or reported head is read"
}

test_auto_review_treats_a_failed_runner_exit_as_a_failed_read() {
  local case_dir
  # F4, fail case: a runner that exits nonzero after writing a PASS report is a failed read; the next model is asked.
  case_dir=$(auto_case rc-pass)
  auto_mode "$case_dir" "$AUTO_SONNET" rc17
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_merges "$case_dir")" "rc-pass: a PASS from a runner that failed must not merge"
  expect_code 0 "$(auto_reviews "$case_dir")" "rc-pass: that PASS must not be recorded"
  auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code "$AUTO_SONNET,$AUTO_DEEPSEEK" "$(auto_runner_models "$case_dir")" "rc-pass: the failed model is not asked again and the next one is"
  expect_code 1 "$(auto_merges "$case_dir")" "rc-pass: the next model's clean PASS merges"
  assert_grep 'exited 17' "$(auto_event_file "$case_dir")" "rc-pass: the failure is not named"
  auto_dump "$case_dir" "F4 nonzero runner exit after a PASS report"
  # F4, safe handling of a reported FAIL: the head ends at fail and no later PASS can merge over it.
  case_dir=$(auto_case rc-fail)
  auto_mode "$case_dir" "$AUTO_SONNET" rc17-fail
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_merges "$case_dir")" "rc-fail: nothing merges over a reported FAIL"
  expect_code "$AUTO_SONNET" "$(auto_runner_models "$case_dir")" "rc-fail: no later reader is asked after a FAIL"
  expect_code 1 "$(auto_count '"verdict":"FAIL"' "$case_dir/state/review-records.jsonl")" "rc-fail: the reported FAIL is recorded"
  assert_grep 'runner exited 17' "$(auto_event_file "$case_dir")" "rc-fail: the exit status is not named"
  grep -q '^fail ' <<<"$(auto_state "$case_dir")" || fail "rc-fail: current state should read fail: $(auto_state "$case_dir")"
  pass "a nonzero runner exit is a failed read even with a report: a PASS is not recorded and the next model is asked, a FAIL still ends the head"
}

test_auto_review_retries_a_wake_that_failed_to_append() {
  local case_dir
  # F6: a wake that could not be appended is not delivered, so it is not marked emitted; it is delivered once the queue works.
  case_dir=$(auto_case wake-retry)
  printf 'off\n' > "$case_dir/home/config/review-runner"
  mkdir "$case_dir/state/.wake-queue"
  auto_step "$case_dir"
  expect_code 0 "$(auto_wakes "$case_dir")" "wake-retry: nothing can be appended while the queue is unavailable"
  expect_code 0 "$(auto_notes "$case_dir" 'review runner unavailable')" "wake-retry: an undelivered hold is not recorded as emitted"
  rmdir "$case_dir/state/.wake-queue"
  auto_step "$case_dir"
  expect_code 1 "$(auto_wakes "$case_dir")" "wake-retry: the hold is delivered once the queue recovers"
  expect_code 1 "$(auto_notes "$case_dir" 'review runner unavailable')" "wake-retry: and recorded once"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_wakes "$case_dir")" "wake-retry: a repeat pass must not wake again"
  # F6: a terminal hold (the head has an outcome) still delivers its wake after the queue recovers.
  case_dir=$(auto_case wake-retry-fail)
  auto_mode "$case_dir" "$AUTO_SONNET" fail
  mkdir "$case_dir/state/.wake-queue"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 0 "$(auto_wakes "$case_dir")" "wake-retry-fail: the FAIL wake cannot be appended yet"
  rmdir "$case_dir/state/.wake-queue"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_wakes "$case_dir")" "wake-retry-fail: a terminal head still delivers its pending wake, once"
  expect_code 0 "$(auto_merges "$case_dir")" "wake-retry-fail: a FAIL never merges"
  pass "a failed wake append is never marked emitted: it is delivered after recovery, including for a terminal hold, and never repeated"
}

test_auto_review_scopes_closure_rereviews_and_keeps_reading_failed_heads() {
  local case_dir h1 h2 h3 h4 dir2 patch2 contract2 dir_after
  # After a recorded FAIL on h1, pushing fix commit h2 builds a closure-scoped review pack
  # carrying closure-diff.patch (only h1..h2) and the prior FAIL report in contract.md.
  case_dir=$(auto_case closure-pack)
  auto_mode "$case_dir" "$AUTO_SONNET" fail
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  h1=$(auto_sha "$case_dir" h1)
  expect_code 1 "$(auto_count '"verdict":"FAIL"' "$case_dir/state/review-records.jsonl")" "closure-pack: h1 FAIL must be recorded"
  expect_code 0 "$(auto_merges "$case_dir")" "closure-pack: FAIL must not merge"
  auto_mode "$case_dir" "$AUTO_SONNET" pass
  printf 'closure-fix-line\n' > "$case_dir/wt/fix.txt"
  git -C "$case_dir/wt" add fix.txt
  git -C "$case_dir/wt" commit -q -m 'fix blocking finding'
  auto_publish_head "$case_dir" h2
  h2=$(auto_sha "$case_dir" h2)
  auto_step "$case_dir"; auto_wait "$case_dir"
  dir2="$case_dir/state/.pr-auto-review/task-x1.d/${h2:0:12}-$(auto_slug "$AUTO_SONNET")"
  contract2="$dir2/contract.md"
  patch2="$dir2/closure-diff.patch"
  [ -f "$patch2" ] || fail "closure-pack: closure-diff.patch was not created for a re-review after FAIL"
  grep -qF 'closure-fix-line' "$patch2" || fail "closure-pack: closure-diff.patch missing incremental fix diff"
  ! grep -qF '+change' "$patch2" || fail "closure-pack: closure-diff.patch leaked unchanged h1 lines"
  grep -qF '<!-- closure-re-review -->' "$contract2" || fail "closure-pack: contract.md missing closure-re-review marker"
  grep -qF "VERDICT: FAIL head=$h1" "$contract2" || fail "closure-pack: contract.md missing prior FAIL report"
  assert_grep "closure of ${h1:0:12}" "$(auto_event_file "$case_dir")" "closure-pack: event did not note closure re-review"
  # Collect PASS while a check is pending so we can also prove a head after PASS gets a full review (not closure).
  jq '.statusCheckRollup[0].status = "IN_PROGRESS"' "$case_dir/github-view.json" > "$case_dir/v" && mv "$case_dir/v" "$case_dir/github-view.json"
  auto_step "$case_dir"
  expect_code 2 "$(auto_reviews "$case_dir")" "closure-pack: h2 PASS must be recorded"
  printf 'after-pass\n' >> "$case_dir/wt/fix.txt"
  git -C "$case_dir/wt" commit -q -am 'follow-on change after pass'
  auto_publish_head "$case_dir" h3
  h3=$(auto_sha "$case_dir" h3)
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  dir_after="$case_dir/state/.pr-auto-review/task-x1.d/${h3:0:12}-$(auto_slug "$AUTO_SONNET")"
  [ ! -e "$dir_after/closure-diff.patch" ] || fail "closure-pack: a head after PASS must not receive a closure-diff.patch"
  ! grep -qF '<!-- closure-re-review -->' "$dir_after/contract.md" || fail "closure-pack: a head after PASS must get a full review, not a closure check"
  expect_code 1 "$(auto_merges "$case_dir")" "closure-pack: h3 PASS merges once"
  auto_dump "$case_dir" "closure pack after FAIL, reset after PASS"

  # Three consecutive distinct failed heads reach the notice count: h4 still gets its closure-scoped read,
  # nothing is held, and Main gets one informational wake for h4.
  case_dir=$(auto_case loop-notice)
  auto_mode "$case_dir" "$AUTO_SONNET" fail
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  auto_push "$case_dir"
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  printf 'round3-redesigned\n' > "$case_dir/wt/changed.txt"
  git -C "$case_dir/wt" commit -q -am 'round 3 redesign'
  auto_publish_head "$case_dir" h3
  h3=$(auto_sha "$case_dir" h3)
  auto_step "$case_dir"
  expect_code 2 "$(auto_calls "$case_dir")" "loop-cap: third head after 2 FAILs without redesign.json must not dispatch"
  case $(auto_state "$case_dir") in "held: premise redesign required (2 consecutive failed heads: "*) ;;
    *) fail "loop-cap: expected premise redesign hold, got: $(auto_state "$case_dir")" ;; esac
  cat >"$case_dir/home/data/task-x1/redesign.json" <<JSON
{"schema":"fm-premise-redesign.v1","head":"$h3","abandoned_premise":"patch rollup reconciliation","new_premise":"read authoritative single view","deleted_or_replaced":["changed.txt"],"eliminated_failure_classes":["stale-patch-drift"]}
JSON
  auto_step "$case_dir"; auto_wait "$case_dir"; auto_step "$case_dir"
  expect_code 3 "$(auto_calls "$case_dir")" "loop-notice: three failed heads should each be read once"
  expect_code 0 "$(auto_count 'review-loop-notice' "$case_dir/state/.wake-queue")" "loop-notice: fewer failed heads than the count send no notice"
  auto_mode "$case_dir" "$AUTO_SONNET" pass
  printf 'round4-redesigned\n' > "$case_dir/wt/changed.txt"
  git -C "$case_dir/wt" commit -q -am 'round 4 redesign'
  auto_publish_head "$case_dir" h4
  h4=$(auto_sha "$case_dir" h4)
  cat >"$case_dir/home/data/task-x1/redesign.json" <<JSON
{"schema":"fm-premise-redesign.v1","head":"$h4","abandoned_premise":"authoritative single view with stale cache","new_premise":"direct non-cached state read","deleted_or_replaced":["changed.txt"],"eliminated_failure_classes":["stale-cache-drift"]}
JSON
  auto_step "$case_dir"; auto_wait "$case_dir"
  expect_code 4 "$(auto_calls "$case_dir")" "loop-notice: the fourth head after 3 consecutive FAILs must still be read"
  grep -qF '<!-- closure-re-review -->' "$case_dir/state/.pr-auto-review/task-x1.d/${h4:0:12}-$(auto_slug "$AUTO_SONNET")/contract.md" \
    || fail "loop-notice: the fourth head's read must stay closure-scoped"
  expect_code 1 "$(auto_count "pr-review:task-x1:${h4:0:12}:review-loop-notice" "$case_dir/state/.wake-queue")" \
    "loop-notice: Main gets one informational wake for the head"
  auto_step "$case_dir"; auto_step "$case_dir"
  expect_code 1 "$(auto_count "pr-review:task-x1:${h4:0:12}:review-loop-notice" "$case_dir/state/.wake-queue")" \
    "loop-notice: repeat passes must not wake Main again for the head"
  expect_code 1 "$(auto_merges "$case_dir")" "loop-notice: the fourth head's PASS merges with no Main step"
  case $(auto_state "$case_dir") in "held:"*) fail "loop-notice: nothing may be held, got: $(auto_state "$case_dir")" ;; esac
  auto_dump "$case_dir" "review loop notice after 3 consecutive FAILs"
  pass "re-reviews after FAIL carry a scoped closure pack and incremental fix diff, PASS resets the streak, and failed heads past the count keep being read with one informational wake"
}

test_auto_review_ignores_nm_sqlite_and_requires_review_records() {
  local case_dir h1 tree
  case_dir=$(auto_case cal-ignored "claude-sonnet-5-5")
  h1=$(auto_sha "$case_dir" h1)
  tree=$(git -C "$case_dir/wt" rev-parse "${h1}^{tree}")
  rm -f "$case_dir/user-home/.no-mistakes/state.sqlite"
  python3 - "$case_dir/user-home/.no-mistakes/state.sqlite" "$case_dir/wt" "$AUTO_URL" "$h1" "$tree" "$AUTO_TERRA" <<'PY'
import sqlite3, sys
db_path, wt, url, head_sha, tree_sha, served = sys.argv[1:]
with sqlite3.connect(db_path) as db:
    db.executescript('''
        CREATE TABLE repos (id TEXT PRIMARY KEY, working_path TEXT);
        CREATE TABLE runs (
            id TEXT PRIMARY KEY, repo_id TEXT, branch TEXT, pr_url TEXT,
            status TEXT, created_at INTEGER,
            reviewed_head TEXT, review_approved_head_sha TEXT, reviewed_tree TEXT,
            served_model TEXT, served_model_provider TEXT,
            loosens_deny_allow_list TEXT, widens_guard TEXT,
            customer_data_billing_spend TEXT, protected_class TEXT,
            review_certified_at INTEGER
        );
        CREATE TABLE agent_invocations (
            run_id TEXT, step_name TEXT, agent TEXT, model TEXT, model_provider TEXT, status TEXT, role TEXT
        );
        CREATE TABLE step_results (
            run_id TEXT, step_name TEXT, status TEXT, override_reason TEXT
        );
    ''')
    db.execute('INSERT INTO repos VALUES (?, ?)', ('repo', wt))
    db.execute(
        'INSERT INTO runs VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)',
        ('run-cal', 'repo', 'fm/fixture', url, 'running', 1700000100,
         head_sha, head_sha, tree_sha, served, 'openai',
         'no', 'no', 'no', 'no', 1700000100),
    )
    db.execute(
        'INSERT INTO agent_invocations VALUES (?, ?, ?, ?, ?, ?, ?)',
        ('run-cal', 'review', 'codex', served, 'openai', 'completed', 'reader'),
    )
    db.execute(
        'INSERT INTO step_results VALUES (?, ?, ?, ?)',
        ('run-cal', 'review', 'completed', None),
    )
PY
  # A certified SQLite row must never bypass review-records.jsonl; auto-review dispatches 1 external reader and then merges.
  auto_step "$case_dir"
  auto_wait "$case_dir"
  expect_code 1 "$(auto_calls "$case_dir")" "cal-ignored: state.sqlite must not bypass external cross-family review"
  expect_code "$AUTO_TERRA" "$(auto_runner_models "$case_dir")" "cal-ignored: external reader must be outside anthropic"
  auto_step "$case_dir"
  expect_code 1 "$(auto_merges "$case_dir")" "cal-ignored: recorded review-records.jsonl PASS must merge"
  pass "auto-review ignores no-mistakes state.sqlite and requires a recorded review-records.jsonl PASS"
}

test_v3_evidence_receipt_merge_gate() {
  local case_dir rc head_sha tree_sha tests_sha reg_sha
  case_dir=$(make_case github-v3-evidence-receipt)
  mkdir -p "$case_dir/wt/tests" "$case_dir/home/config" "$case_dir/home/data/task-x1"
  git -C "$case_dir/wt" init -q
  git -C "$case_dir/wt" config user.email "test@example.com"
  git -C "$case_dir/wt" config user.name "Test"
  printf 'def test_ok():\n    assert True\n' > "$case_dir/wt/tests/test_ok.py"
  git -C "$case_dir/wt" add tests/test_ok.py
  git -C "$case_dir/wt" commit -q -m "v3 head"
  head_sha=$(git -C "$case_dir/wt" rev-parse HEAD)
  tree_sha=$(git -C "$case_dir/wt" rev-parse "${head_sha}^{tree}")
  tests_sha=$(python3 "$ROOT/bin/fm-evidence-receipt.py" tree-sha256 --repo "$case_dir/wt" --subpath tests --ref "$head_sha")
  local _ossl_dir=""
  for _ossl_dir in /opt/homebrew/opt/openssl@3/bin /usr/local/opt/openssl@3/bin; do
    if [ -x "$_ossl_dir/openssl" ]; then
      PATH="$_ossl_dir:$PATH"
      export PATH
      break
    fi
  done
  reg_sha=$(printf 'reg-v1' | openssl dgst -sha256 | awk '{print $NF}')
  add_gh_mocks "$case_dir" "$head_sha"
  : > "$case_dir/gh-axi.log"

  printf '# Contract\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$tests_sha" > "$case_dir/home/data/task-x1/contract.md"
  openssl genpkey -algorithm ED25519 -out "$case_dir/signer.key" 2>/dev/null
  openssl pkey -in "$case_dir/signer.key" -pubout -out "$case_dir/home/config/v3-receipt-pubkey.pem" 2>/dev/null

  # Missing receipt blocks merge on both normal and --repair-lane paths (clean index).
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: missing receipt must block merge"

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 --repair-lane \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: --repair-lane with clean index and missing receipt must fail closed"

  python3 - "$case_dir/home/data/task-x1/evidence-receipt.json" "$tree_sha" "$tests_sha" "$reg_sha" <<'PY'
import json, sys
from pathlib import Path
out_p, tree_sha, tests_sha, reg_sha = sys.argv[1:5]
doc = {
    "schema_version": "v3-evidence-receipt.v1",
    "candidate_tree_sha": tree_sha,
    "test_suite_sha": tests_sha,
    "obligation_registry_sha": reg_sha,
    "pure_core": {
        "schema_version": "v3-partition-witness.v1",
        "witness_counts": {"P-1": 1},
    },
    "survivors": {
        "schema_version": "v3-mutant-survivors.v1",
        "rows": [],
    },
    "interleaving": {
        "schema_version": "v3-interleaving.v1",
        "barriers": [{"barrier_id": "b-1", "passed": True, "violations": 0}],
        "schedules_explored": 1,
        "violations": 0,
        "replay_seeds": [1],
    },
    "residual_risk_disclosures": {
        "large_instance_optimality_gap": "Bounded.",
        "shared_spec_builder_blind_spot": "Shared assumptions.",
        "sampling_and_schedule_bound": "Enumerated schedules.",
    },
}
Path(out_p).write_bytes(json.dumps(doc, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("ascii"))
PY
  openssl pkeyutl -sign -inkey "$case_dir/signer.key" -rawin \
    -in "$case_dir/home/data/task-x1/evidence-receipt.json" \
    -out "$case_dir/home/data/task-x1/evidence-receipt.sig"
  cp "$case_dir/home/data/task-x1/evidence-receipt.sig" "$case_dir/good.sig"
  python3 -c 'from pathlib import Path; p=Path("'"$case_dir/home/data/task-x1/evidence-receipt.sig"'"); b=bytearray(p.read_bytes()); b[0]^=0xFF; p.write_bytes(bytes(b))'

  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: bad signature must block merge"

  # Valid receipt with default merge-gate flags (no env overrides) permits merge.
  cp "$case_dir/good.sig" "$case_dir/home/data/task-x1/evidence-receipt.sig"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "v3-receipt: valid receipt must permit merge: $(cat "$case_dir/stderr")"
  assert_grep 'evidence-receipt: PASS' "$case_dir/stderr" \
    "v3-receipt: expected PASS line on stderr"
  assert_grep '"schema":"fm-evidence-receipt-audit.v1"' "$case_dir/state/evidence-receipts.jsonl" \
    "v3-receipt: audit ledger missing verified entry"

  # Principal-waived receipt blocks merge without trusted principal pubkey, and passes with config/v3-principal-pubkey.pem.
  openssl genpkey -algorithm ED25519 -out "$case_dir/principal.key" 2>/dev/null
  openssl pkey -in "$case_dir/principal.key" -pubout -out "$case_dir/principal.pub.pem" 2>/dev/null
  python3 - "$case_dir/home/data/task-x1/evidence-receipt.json" "$tree_sha" "$tests_sha" "$reg_sha" "$case_dir/principal.key" <<'PY'
import base64, hashlib, json, subprocess, sys, tempfile
from pathlib import Path
out_p, tree_sha, tests_sha, reg_sha, pkey = sys.argv[1:6]
def canonical(o):
    return json.dumps(o, sort_keys=True, separators=(",", ":"), ensure_ascii=True).encode("ascii")
row = {
    "mutant_id": "m-1",
    "obligation_id": "OBL-1",
    "bucket": "principal_waived",
    "mutant_sha256": "c" * 64,
    "principal_waiver_id": "PW-1",
}
binding = canonical({
    "schema_version": "v3-principal-waiver.v1",
    "obligation_id": row["obligation_id"],
    "mutant_sha256": row["mutant_sha256"],
    "principal_waiver_id": row["principal_waiver_id"],
    "principal_approved_by": "principal@vernant",
})
with tempfile.TemporaryDirectory() as td:
    mp = Path(td) / "b.bin"
    sp = Path(td) / "b.sig"
    mp.write_bytes(binding)
    subprocess.run(["openssl", "pkeyutl", "-sign", "-inkey", pkey, "-rawin", "-in", str(mp), "-out", str(sp)], check=True)
    sig_b64 = base64.b64encode(sp.read_bytes()).decode("ascii")
row["principal_attestation"] = {
    "principal_approved_by": "principal@vernant",
    "waiver_sha256": hashlib.sha256(binding).hexdigest(),
    "waiver_signature_b64": sig_b64,
}
doc = {
    "schema_version": "v3-evidence-receipt.v1",
    "candidate_tree_sha": tree_sha,
    "test_suite_sha": tests_sha,
    "obligation_registry_sha": reg_sha,
    "pure_core": {"schema_version": "v3-partition-witness.v1", "witness_counts": {"P-1": 1}},
    "survivors": {"schema_version": "v3-mutant-survivors.v1", "rows": [row]},
    "interleaving": {"schema_version": "v3-interleaving.v1", "barriers": [{"barrier_id": "b-1", "passed": True, "violations": 0}], "schedules_explored": 1, "violations": 0, "replay_seeds": [1]},
    "residual_risk_disclosures": {"large_instance_optimality_gap": "Bounded.", "shared_spec_builder_blind_spot": "Shared assumptions.", "sampling_and_schedule_bound": "Enumerated schedules."},
}
Path(out_p).write_bytes(canonical(doc))
PY
  openssl pkeyutl -sign -inkey "$case_dir/signer.key" -rawin \
    -in "$case_dir/home/data/task-x1/evidence-receipt.json" \
    -out "$case_dir/home/data/task-x1/evidence-receipt.sig"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: unauthenticated principal_waived must block merge"

  cp "$case_dir/principal.pub.pem" "$case_dir/home/config/v3-principal-pubkey.pem"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "v3-receipt: authenticated principal_waived must permit merge: $(cat "$case_dir/stderr")"

  # Signed candidate whose tests+index agree with each other but differ from authoritative v3-locked-tests-sha fails closed.
  printf '# Contract\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "ffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffffff" \
    > "$case_dir/home/data/task-x1/contract.md"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: signed candidate differing from locked baseline must block merge"
  assert_grep 'locked_tests_tree_sha mismatch' "$case_dir/stderr" \
    "v3-receipt: baseline mismatch must report locked_tests_tree_sha mismatch"

  # Restore matching baseline, then mutate tests/test_ok.py via git update-index -> blocks merge by default.
  printf '# Contract\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$tests_sha" \
    > "$case_dir/home/data/task-x1/contract.md"
  local tamper_blob
  tamper_blob=$(printf 'def test_ok():\n    assert False\n' | git -C "$case_dir/wt" hash-object -w --stdin)
  git -C "$case_dir/wt" update-index --cacheinfo "100644,${tamper_blob},tests/test_ok.py"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: git update-index mutation must block merge by default"
  assert_grep 'locked_tests_tree_sha mismatch' "$case_dir/stderr" \
    "v3-receipt: git update-index refusal must report locked_tests_tree_sha mismatch"

  # Alternate contract path pinned in task metadata (with no default data/<id>/contract.md) is honored and enforced.
  local alt_contract alt_sha
  alt_contract="$case_dir/alt-contract.md"
  printf '# Alt Contract\n- v3-evidence-receipt: required\n' > "$alt_contract"
  alt_sha=$(shasum -a 256 "$alt_contract" | awk '{print $1}')
  rm -f "$case_dir/home/data/task-x1/contract.md"
  printf 'contract=%s@%s\n' "$alt_contract" "$alt_sha" >> "$case_dir/state/task-x1.meta"
  # Required contract with no v3-locked-tests-sha fails closed (never substitutes moving forge base).
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: alternate pinned contract without v3-locked-tests-sha must fail closed"
  assert_grep 'no authoritative v3-locked-tests-sha' "$case_dir/stderr" \
    "v3-receipt: missing v3-locked-tests-sha must report authoritative lock refusal"

  # Restore clean index and pin valid v3-locked-tests-sha in alternate contract -> permits merge.
  git -C "$case_dir/wt" reset --hard -q "$head_sha"
  printf '# Alt Contract\n- v3-evidence-receipt: required\n- v3-locked-tests-sha: %s\n' "$tests_sha" > "$alt_contract"
  alt_sha=$(shasum -a 256 "$alt_contract" | awk '{print $1}')
  grep -v '^contract=' "$case_dir/state/task-x1.meta" > "$case_dir/state/task-x1.meta.tmp"
  mv "$case_dir/state/task-x1.meta.tmp" "$case_dir/state/task-x1.meta"
  printf 'contract=%s@%s\n' "$alt_contract" "$alt_sha" >> "$case_dir/state/task-x1.meta"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "v3-receipt: alternate pinned contract with valid lock must permit merge: $(cat "$case_dir/stderr")"

  # Brief-named contract pointer (scoped strictly to ## Definition Of Done (task), ignoring later out-of-section contract= lines) is enforced.
  local plain_contract attacker_sig clean_clone
  plain_contract="$case_dir/plain-contract.md"
  printf '# Non-v3 Contract\n~~~\nv3-evidence-receipt: required\n~~~\n' > "$plain_contract"
  grep -v '^contract=' "$case_dir/state/task-x1.meta" > "$case_dir/state/task-x1.meta.tmp"
  mv "$case_dir/state/task-x1.meta.tmp" "$case_dir/state/task-x1.meta"
  printf '## Definition Of Done (task)\ncontract=%s\n\n## Notes\ncontract=%s\n' "$alt_contract" "$plain_contract" > "$case_dir/home/data/task-x1/brief.md"
  mv "$case_dir/home/data/task-x1/evidence-receipt.json" "$case_dir/saved-receipt.json"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: DoD brief pointer must ignore later out-of-section contract= and block missing receipt"
  mv "$case_dir/saved-receipt.json" "$case_dir/home/data/task-x1/evidence-receipt.json"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "v3-receipt: brief-named required contract with valid receipt must permit merge: $(cat "$case_dir/stderr")"

  # Caller FM_EVIDENCE_PUBKEY substitution cannot authenticate an untrusted signer.
  openssl genpkey -algorithm ED25519 -out "$case_dir/attacker.key" 2>/dev/null
  openssl pkey -in "$case_dir/attacker.key" -pubout -out "$case_dir/attacker.pub.pem" 2>/dev/null
  attacker_sig="$case_dir/attacker.sig"
  openssl pkeyutl -sign -inkey "$case_dir/attacker.key" -rawin \
    -in "$case_dir/home/data/task-x1/evidence-receipt.json" -out "$attacker_sig"
  cp "$case_dir/home/data/task-x1/evidence-receipt.sig" "$case_dir/saved-valid.sig"
  cp "$attacker_sig" "$case_dir/home/data/task-x1/evidence-receipt.sig"
  rc=0
  FM_EVIDENCE_PUBKEY="$case_dir/attacker.pub.pem" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: FM_EVIDENCE_PUBKEY override must be ignored at merge gate"
  cp "$case_dir/saved-valid.sig" "$case_dir/home/data/task-x1/evidence-receipt.sig"

  # Caller FM_EVIDENCE_REPO / GIT_INDEX_FILE substitution cannot bypass a tampered task worktree index.
  clean_clone="$case_dir/clean-clone"
  git clone -q "$case_dir/wt" "$clean_clone"
  git -C "$case_dir/wt" update-index --cacheinfo "100644,${tamper_blob},tests/test_ok.py"
  rc=0
  FM_EVIDENCE_REPO="$clean_clone" GIT_INDEX_FILE="$clean_clone/.git/index" \
    run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: FM_EVIDENCE_REPO and GIT_INDEX_FILE must not hide tampered worktree index"

  # Non-v3 contract with fenced v3-evidence-receipt example merges cleanly without any receipt.
  printf '## Definition Of Done (task)\ncontract=%s\n' "$plain_contract" > "$case_dir/home/data/task-x1/brief.md"
  rm -f "$case_dir/home/data/task-x1/evidence-receipt.json" "$case_dir/home/data/task-x1/evidence-receipt.sig"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "v3-receipt: non-v3 contract with fenced example must merge without receipt: $(cat "$case_dir/stderr")"

  # Ordinary non-v3 task with symlinked contract still merges unchanged.
  printf '# Symlinked non-v3 contract\n- ordinary PR\n' > "$case_dir/home/data/task-x1/target-contract.md"
  ln -sf "$case_dir/home/data/task-x1/target-contract.md" "$case_dir/home/data/task-x1/symlink-contract.md"
  grep -v '^contract=' "$case_dir/state/task-x1.meta" > "$case_dir/state/task-x1.meta.tmp"
  mv "$case_dir/state/task-x1.meta.tmp" "$case_dir/state/task-x1.meta"
  printf 'contract=%s\n' "$case_dir/home/data/task-x1/symlink-contract.md" >> "$case_dir/state/task-x1.meta"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "v3-receipt: symlinked non-v3 contract must still merge without receipt: $(cat "$case_dir/stderr")"

  # Ordinary non-v3 task with missing or amended pinned contract still merges unchanged.
  plain_sha=$(shasum -a 256 "$plain_contract" | awk '{print $1}')
  printf 'contract=%s@%s\n' "$plain_contract" "$plain_sha" >> "$case_dir/state/task-x1.meta"
  printf '# Amended non-v3 contract\n- no receipt required\n' > "$plain_contract"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "v3-receipt: amended non-v3 pinned contract must still merge without receipt: $(cat "$case_dir/stderr")"

  rm -f "$plain_contract"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 0 "$rc" "v3-receipt: missing non-v3 pinned contract must still merge without receipt: $(cat "$case_dir/stderr")"

  # Adopted v3 task pinned via v3_evidence_receipt=required cannot bypass gate by stripping or deleting contract.
  printf 'v3_evidence_receipt=required\n' >> "$case_dir/state/task-x1.meta"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: pinned v3 task with deleted contract must fail closed"

  printf '# Stripped contract\n- declaration removed\n' > "$plain_contract"
  rc=0
  run_pr_merge "$case_dir" task-x1 https://github.com/example/repo/pull/51 \
    > "$case_dir/stdout" 2> "$case_dir/stderr" || rc=$?
  expect_code 1 "$rc" "v3-receipt: pinned v3 task with stripped declaration must fail closed"

  pass "fm-pr-merge enforces Ed25519 v3 evidence receipt (pinned v3 non-bypass, strict schema, non-v3 preservation)"
}

pr_merge_test_cases=(
test_auto_review_ignores_nm_sqlite_and_requires_review_records
test_auto_review_green_uncovered_pr_is_read_recorded_and_merged
test_auto_review_scopes_closure_rereviews_and_keeps_reading_failed_heads
test_auto_review_makes_no_request_when_the_pr_is_not_ready
test_auto_review_unusable_runner_records_one_reason_per_head
test_auto_review_chooses_readers_by_author_family
test_auto_review_switches_after_a_failed_read_and_never_retries_the_failed_model
test_auto_review_records_each_verdict_and_merges_only_a_covering_pass
test_auto_review_new_head_voids_the_pass_and_held_prs_are_never_merged
test_auto_review_survives_slow_hung_and_killed_readers
test_auto_review_leaves_the_away_record_to_the_merge_script
test_auto_review_waits_on_a_merge_queue_and_keeps_heads_it_needs
test_auto_review_holds_a_head_that_leaves_the_merge_queue_still_open
test_auto_review_events_reach_the_fleet_ledger
test_auto_review_protected_class_counts_every_recorded_review
test_auto_review_reaches_the_merge_gate_on_a_recorded_routine_pass
test_auto_review_incomplete_review_pack_is_held_and_never_dispatched
test_auto_review_reads_the_definition_of_done_as_fm_dod_lib_does
test_auto_review_judges_each_check_before_spending_a_read
test_auto_review_treats_a_failed_runner_exit_as_a_failed_read
test_auto_review_retries_a_wake_that_failed_to_append
test_auto_review_three_prs_through_the_housekeeping_pass
test_auto_review_carries_a_pass_across_a_clean_base_update
test_seeded_homes_cannot_create_a_second_landing_owner
test_unreadable_landing_routing_refuses
test_main_serializes_firstmate_landings
test_firstmate_landings_belong_to_main_home
test_repair_clone_routes_to_main
test_main_scope_routes_standalone_clones
test_linked_home_refusal_names_only_a_proved_home
test_task_consent_does_not_authorize_a_landing
test_shallow_task_lineage_routing
test_unrelated_project_keeps_home_local_merge
test_derived_author_coverage
test_author_evidence_accepts_path_safe_legacy_task_ids
test_author_verification_requires_exact_identity
test_author_verification_names_fetch_for_missing_objects
test_author_verification_accepts_sha256_base
test_github_unreadable_base_names_the_refusal
test_identical_captain_words_follow_append_order
test_triggered_review_verifies_only_when_independent
test_captain_fail_triggered_independent_pass_merges
test_review_record_requires_matching_local_report
test_late_fail_before_away_hold_refuses
test_attended_override_without_review_refuses
test_missing_review_record_refuses
test_gitlab_and_forgejo_missing_review_record_refuse
test_captain_word_refused_while_away
test_review_record_validation_and_latest
test_review_record_derives_model_families
test_review_record_survives_a_later_family_change
test_recorded_review_merge_conditions
test_github_zero_exit_queue_required_refuses_with_exact_retry
test_github_closed_unqueued_outcome_omits_retry_flags
test_github_agreeing_queue_rules_keep_retry_guidance
test_github_conflicting_queue_rules_report_ambiguity
test_verified_merge_records_pr_and_head
test_pr_metadata_is_recorded_before_the_forge_call
test_merge_failure_propagates_after_recording
test_github_open_unqueued_outcome_refuses
test_github_mergeable_unknown_retries_then_succeeds
test_github_mergeable_unknown_exhausts_bound_and_reports_pending
test_github_mergeable_unknown_retry_rechecks_checks
test_github_mergeable_conflicting_is_not_retried
test_github_unreadable_outcome_keeps_pr_bookkeeping
test_github_refusal_quotes_the_forge_output
test_github_unreadable_outcome_refusal_quotes_the_forge_output
test_github_accepted_queue_flags_do_not_echo_back_the_same_command
test_github_mismatched_queue_flags_still_name_the_retry
test_github_unrecognised_queue_method_still_names_the_queue
test_github_unreadable_queue_rules_are_not_reported_as_no_queue
test_github_plan_gated_403_reads_as_no_queue
test_github_no_queue_rule_says_nothing_about_a_queue
test_github_unmerged_fallback_cannot_replace_queue_aware_read
test_github_auto_merge_without_queue_refuses_legibly
test_github_failed_merge_never_claims_armed_auto_merge
test_github_failed_merge_with_queue_flags_never_claims_acceptance
test_github_failed_gh_read_falls_back_to_gh_axi
test_github_failed_merge_names_an_observed_landed_state
test_github_without_gh_still_uses_gh_axi_merge
test_github_without_gh_failed_read_keeps_bookkeeping
test_github_merged_outcome_is_verified
test_verified_merge_arms_the_pool_copy_prune
test_unverified_merge_never_arms_the_pool_copy_prune
test_github_verified_merge_requires_poll_recording
test_github_queued_outcome_is_verified
test_github_queue_required_refusal_names_retry_flags
test_extra_merge_args_forwarded
test_missing_meta_refuses_before_merge
test_malformed_url_refuses_before_merge
test_rejects_unsafe_url_segments_before_recording
test_repo_override_args_refuse_before_recording
test_v3_evidence_receipt_merge_gate
)
fm_test_run_cases "${pr_merge_test_cases[@]}" -- "$@"
