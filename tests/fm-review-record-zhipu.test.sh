#!/usr/bin/env bash
# Behavior tests for Zhipu/GLM model-family classification and FAIL/all
# coverage rules in bin/fm-review-record.py.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

unset FM_ROOT_OVERRIDE FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_CONFIG_OVERRIDE FM_PROJECTS_OVERRIDE

RECORD="$ROOT/bin/fm-review-record.py"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-review-record-zhipu)
URL=https://github.com/example/repo/pull/9

TEMPLATE_WT="$TMP_ROOT/template-wt"
fm_git_init_commit "$TEMPLATE_WT"
BASE=$(git -C "$TEMPLATE_WT" rev-parse HEAD)
git -C "$TEMPLATE_WT" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
  commit -q --allow-empty -m 'ship implementation'
HEAD1=$(git -C "$TEMPLATE_WT" rev-parse HEAD)

make_case() {  # <name> [ship author model]
  local name=$1 author=${2:-claude-opus-5-5} case_dir
  case_dir="$TMP_ROOT/$name"
  mkdir -p "$case_dir/home/state"
  cp -R "$TEMPLATE_WT" "$case_dir/wt"
  fm_write_meta "$case_dir/home/state/task-x1.meta" \
    "worktree=$case_dir/wt" "kind=ship" "model=$author" "branch=fm/fixture" "mode=direct-PR"
  printf '%s\n' "$case_dir"
}

record_review() {  # <case_dir> <head> <verdict> <reader> <authors-json>
  local case_dir=$1 head=$2 verdict=$3 reader=$4 authors=$5
  printf 'VERDICT: %s head=%s\nIndependent reader evidence.\n' "$verdict" "$head" > "$case_dir/report.md"
  FM_HOME="$case_dir/home" "$RECORD" review --pr "$URL" --head "$head" --verdict "$verdict" \
    --reader-model "$reader" --author-groups "$authors" \
    --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no \
    --dod-grades-verified --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 --report "$case_dir/report.md" "${@:6}"
}

run_verify() {  # <case_dir> <head> [flags...]
  local case_dir=$1 head=$2
  shift 2
  FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$head" \
    --task task-x1 --base "$BASE" "$@"
}

test_zhipu_glm_reader_covers_cross_family_and_blocks_self_review() {
  local case_dir out rc reader bad_reader

  for reader in "zai/glm-5.4" "ZAI/GLM-5.4" "z-ai/glm-5.4" "zhipu/glm-4.5" "zhipuai/glm-5.4" "glm-5.4"; do
    case_dir=$(make_case "cover-$(printf '%s' "$reader" | tr '/:.' '_')" claude-opus-5-5)
    record_review "$case_dir" "$HEAD1" PASS "$reader" '{"ship":["claude-opus-5-5"]}' >/dev/null \
      || fail "record PASS for $reader"
    rc=0; out=$(run_verify "$case_dir" "$HEAD1" --review-only --json) || rc=$?
    expect_code 0 "$rc" "$reader PASS must cover anthropic ship author: $out"
    "$JQ_BIN" -e '.ok == true and .reader_family == "zhipu" and .author_groups.ship[0].family == "anthropic"' \
      <<<"$out" >/dev/null || fail "$reader did not classify as zhipu: $out"
    out=$(FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" \
      --task task-x1 --base "$BASE") || fail "plan failed after $reader PASS"
    "$JQ_BIN" -e '.uncovered == []' <<<"$out" >/dev/null || fail "plan must report no uncovered groups for $reader: $out"
  done

  # Same-family zhipu self-review is rejected.
  case_dir=$(make_case zhipu-self-review glm-5.4)
  record_review "$case_dir" "$HEAD1" PASS zai/glm-5.4 '{"ship":["glm-5.4"]}' >/dev/null \
    || fail "record same-family zhipu PASS"
  rc=0; out=$(run_verify "$case_dir" "$HEAD1" --review-only --json) || rc=$?
  expect_code 1 "$rc" "same-family zhipu self-review must not qualify"
  "$JQ_BIN" -e '.ok == false and .error.kind == "not-qualified" and (.error.message | contains("uncovered commit group ship, family zhipu"))' \
    <<<"$out" >/dev/null || fail "expected uncovered zhipu self-review error: $out"

  # F2: Bare provider names, malformed/non-ASCII IDs, AND Zhipu-prefixed foreign-family tails
  # (zai/gpt-5, zai/gpt-5<long-s>, z-ai/claude-opus-4-5, zhipu/gpt-5, zhipuai/claude-sonnet-4, zai/o3)
  # must all be rejected by rejected_id and classify as unknown BEFORE foreign-family fallback.
  for bad_reader in \
    "zhipu" "zai" "z-ai" "zhipuai" "zai/" "z-ai/mystery-1" "zai/glm@@" \
    "zai/gpt-5" "$(printf 'zai/gpt-5\xc5\xbf')" "z-ai/claude-opus-4-5" \
    "zhipu/gpt-5" "zhipuai/claude-sonnet-4" "zai/o3" \
    "$(printf 'glm-5.4\xc5\xbf')" "$(printf 'z\xc3\xa4i/glm-5.4')" \
    "$(printf 'z\xc3\xa4i/gpt-5')"; do
    case_dir=$(make_case "bad-$(printf '%s' "$bad_reader" | od -An -tx1 | tr -d ' \n')" claude-opus-5-5)
    record_review "$case_dir" "$HEAD1" PASS "$bad_reader" '{"ship":["claude-opus-5-5"]}' >/dev/null \
      || fail "record review for $bad_reader"
    rc=0; out=$(run_verify "$case_dir" "$HEAD1" --review-only --json) || rc=$?
    expect_code 1 "$rc" "rejected Zhipu/foreign-tail reader '$bad_reader' must stay unknown and fail verify: $out"
    "$JQ_BIN" -e '.ok == false and (.error.message | contains("model family unknown"))' \
      <<<"$out" >/dev/null || fail "expected unknown reader family for '$bad_reader': $out"

    # Also verify as a ship author: must require two distinct known reader families (unknown author rule),
    # never treated as known openai or anthropic!
    case_dir=$(make_case "author-$(printf '%s' "$bad_reader" | od -An -tx1 | tr -d ' \n')" "$bad_reader")
    out=$(FM_HOME="$case_dir/home" "$RECORD" plan --pr "$URL" --head "$HEAD1" \
      --task task-x1 --base "$BASE") || fail "plan failed for author $bad_reader"
    "$JQ_BIN" -e '.groups.ship[0].family == "unknown"' <<<"$out" >/dev/null \
      || fail "author '$bad_reader' must classify as unknown, got: $out"
  done

  python3 - "$RECORD" <<'PY' || fail "direct rejected_id and model() boundary check failed"
import importlib.util, sys
spec = importlib.util.spec_from_file_location("fm_rr", sys.argv[1])
mod = importlib.util.module_from_spec(spec)
spec.loader.exec_module(mod)
for bad in ("zai/gpt-5", "zai/gpt-5\u017f", "z-ai/claude-opus-4-5", "zhipu/gpt-5", "zhipuai/o3", "glm-5.4\u017f", "z\u00e4i/gpt-5", "gpt-5\u017f"):
    assert mod.rejected_id(bad) is True, f"expected rejected_id({bad!r}) == True"
    assert mod.model(bad, "model") == "unknown", f"expected model({bad!r}) == 'unknown', got {mod.model(bad, 'model')!r}"
for good in ("zai/glm-5.4", "z-ai/glm-5.4", "zhipu/glm-4.5", "zhipuai/glm-5.4", "glm-5.4"):
    assert mod.rejected_id(good) is False, f"expected rejected_id({good!r}) == False"
    assert mod.model(good, "model") == "zhipu", f"expected model({good!r}) == 'zhipu'"
PY

  pass "fm-review-record: zai/glm-5.4 classifies as zhipu, blocks self-review, and rejects foreign-family or non-ASCII Zhipu IDs as unknown"
}

test_fail_keeps_every_recorded_author_owed() {
  local case_dir out rc spec name authors group
  for spec in 'all|{"all":["claude-opus-5-5","mystery-9"]}|declared:all' \
    'ship|{"ship":["claude-opus-5-5","mystery-9"]}|ship' \
    'shipall|{"ship":["claude-opus-5-5","mystery-9"]}|ship'; do
    IFS='|' read -r name authors group <<<"$spec"
    case_dir=$(make_case "recorded-$name" claude-opus-5-5)
    if [ "$name" = shipall ]; then
      record_review "$case_dir" "$HEAD1" FAIL gpt-5 "$authors" --covered-groups '["all"]' >/dev/null || fail "record $name FAIL"
    else
      record_review "$case_dir" "$HEAD1" FAIL gpt-5 "$authors" >/dev/null || fail "record $name FAIL"
    fi
    record_review "$case_dir" "$HEAD1" PASS gpt-5 '{"ship":["claude-opus-5-5"]}' >/dev/null || fail "record narrow PASS"
    rc=0; out=$(run_verify "$case_dir" "$HEAD1" --review-only --json) || rc=$?
    expect_code 1 "$rc" "a PASS omitting a recorded FAIL author must not clear it ($name): $out"
    # shellcheck disable=SC2016 # jq, not the shell, expands $group.
    "$JQ_BIN" -e --arg group "$group" '.error.message | contains("verdict is FAIL") and contains("group " + $group + ", family ") and contains("unknown")' \
      <<<"$out" >/dev/null || fail "recorded FAIL author must stay owed in $group: $out"
    for out in gpt-5 gemini-3; do
      # shellcheck disable=SC2016 # jq, not the shell, expands $group.
      record_review "$case_dir" "$HEAD1" PASS "$out" \
        "$(printf '%s' "$authors" | "$JQ_BIN" -c --arg group "$group" '{ship: ["claude-opus-5-5"]} + {($group): [.[][]]}')" >/dev/null \
        || fail "record full PASS"
    done
    rc=0; out=$(run_verify "$case_dir" "$HEAD1" --review-only --json) || rc=$?
    expect_code 0 "$rc" "two reader families reading every recorded author must clear the FAIL ($name): $out"
  done
  pass "fm-review-record: a FAIL keeps every author it recorded owed"
}

test_named_declaration_beside_all_covers_its_group() {
  local case_dir out rc
  case_dir=$(make_case mixed-all claude-opus-5-5)
  record_review "$case_dir" "$HEAD1" PASS gpt-5 \
    '{"all":["claude-opus-5-5","glm-5.4"],"ship":["claude-opus-5-5"]}' >/dev/null || fail "record mixed PASS"
  rc=0; out=$(FM_HOME="$case_dir/home" "$RECORD" verify --pr "$URL" --head "$HEAD1" \
    --task task-x1 --base "$BASE" --review-only --json) || rc=$?
  expect_code 0 "$rc" "a named declaration beside all must cover its group: $out"
  pass "fm-review-record: a named declaration beside all covers its own group"
}

fm_test_run_cases \
  test_fail_keeps_every_recorded_author_owed \
  test_named_declaration_beside_all_covers_its_group \
  test_zhipu_glm_reader_covers_cross_family_and_blocks_self_review \
  -- "$@"
