#!/usr/bin/env bash
# Tests for bin/fm-review-record.py verify --taskless: the subject a taskless
# landing derives from its home when no task record names the id.
# The other verify cases live in tests/fm-review-record.test.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

RECORD="$ROOT/bin/fm-review-record.py"
JQ_BIN=$(command -v jq) || fail "test needs jq"
TMP_ROOT=$(fm_test_tmproot fm-review-record-taskless)
URL=https://github.com/example/repo/pull/9
NM_FIXTURE="$TMP_ROOT/nm-home"
fm_test_empty_pipeline_db "$NM_FIXTURE"

TEMPLATE_WT="$TMP_ROOT/template-wt"
fm_git_init_commit "$TEMPLATE_WT"
BASE=$(git -C "$TEMPLATE_WT" rev-parse HEAD)
git -C "$TEMPLATE_WT" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
  commit -q --allow-empty -m 'ship implementation'
HEAD1=$(git -C "$TEMPLATE_WT" rev-parse HEAD)

record_review() {  # <case_dir> <head> <verdict> <reader> <authors-json> [extra flags...]
  local case_dir=$1 head=$2 verdict=$3 reader=$4 authors=$5
  shift 5
  printf 'VERDICT: %s head=%s\nIndependent reader evidence.\n' "$verdict" "$head" > "$case_dir/report.md"
  FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" "$RECORD" review --pr "$URL" --head "$head" --verdict "$verdict" \
    --reader-model "$reader" --author-groups "$authors" \
    --loosens-deny-allow-list no --widens-guard no --customer-data-billing-spend no \
    --dod-grades-verified --skill-receipt-sha256 1111111111111111111111111111111111111111111111111111111111111111 --report "$case_dir/report.md" "$@"
}

expect_not_qualified() {  # <json> <message needle> <label>
  local out=$1 needle=$2 label=$3
  # shellcheck disable=SC2016  # jq program; single quotes are intended.
  "$JQ_BIN" -e --arg needle "$needle" '
    .schema == "fm-review-verification.v1" and .ok == false
    and .error.kind == "not-qualified"
    and (.error.message | contains($needle))
    and (has("basis") | not) and (has("reader_model") | not)' <<<"$out" >/dev/null \
    || fail "$label: expected a typed not-qualified envelope mentioning '$needle': $out"
}

# A taskless landing: the home is the PR's own repository and holds no task
# record for the id, so verify --taskless derives the subject from the home.
make_taskless_case() {  # <name>
  local case_dir="$TMP_ROOT/$1"
  mkdir -p "$case_dir"
  cp -R "$TEMPLATE_WT" "$case_dir/home"
  mkdir -p "$case_dir/home/state"
  printf '%s\n' "$case_dir"
}

taskless_verify() {  # <case_dir> <head> [flags...]
  local case_dir=$1 head=$2
  shift 2
  NM_HOME="${TASKLESS_NM_HOME:-$NM_FIXTURE}" FM_HOME="$case_dir/home" FM_STATE_OVERRIDE="$case_dir/home/state" \
    "$RECORD" verify --pr "$URL" \
    --head "$head" --task repair-x1 --base "$BASE" "$@"
}

test_taskless_verify_treats_the_builder_as_unknown() {
  local case_dir out rc head
  case_dir=$(make_taskless_case taskless-two-families)
  record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["unknown"]}' >/dev/null || fail 'record the first family'
  rc=0
  out=$(taskless_verify "$case_dir" "$HEAD1" --taskless --json) || rc=$?
  expect_code 1 "$rc" "one known reader cannot prove independence from an unrecorded builder: $out"
  expect_not_qualified "$out" 'uncovered commit group ship, family unknown' 'taskless single reader'
  record_review "$case_dir" "$HEAD1" PASS gpt-5.1 '{"ship":["unknown"]}' >/dev/null || fail 'record the second family'
  rc=0
  out=$(taskless_verify "$case_dir" "$HEAD1" --taskless --json) || rc=$?
  expect_code 0 "$rc" "two known reader families prove a taskless head: $out"
  "$JQ_BIN" -e '.ok == true and .basis == "independent-review" and .author_groups.ship == [{"model":"unknown","family":"unknown"}]' \
    <<<"$out" >/dev/null || fail "the taskless subject names an unknown builder: $out"

  # Commit subjects are the builder's own words: all-prefixed commits keep the
  # unknown builder, so a pipeline-family reader alone still cannot cover it.
  case_dir=$(make_taskless_case taskless-all-prefixed)
  git -C "$case_dir/home" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' \
    commit -q --amend --allow-empty -m 'no-mistakes(review): self-described pipeline commit'
  head=$(git -C "$case_dir/home" rev-parse HEAD)
  mkdir -p "$case_dir/nm"
  python3 - "$case_dir/nm/state.sqlite" "$URL" <<'PY'
import sqlite3, sys
with sqlite3.connect(sys.argv[1]) as db:
    db.executescript('''CREATE TABLE repos (id TEXT, working_path TEXT);
CREATE TABLE runs (id TEXT, repo_id TEXT, branch TEXT, pr_url TEXT);
CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);''')
    db.execute('INSERT INTO runs VALUES (?, ?, ?, ?)', ('run', 'repo', 'fm/repair', sys.argv[2]))
    db.execute('INSERT INTO agent_invocations VALUES (?, ?, ?, ?)', ('run', 'claude', 'claude-sonnet-5-5', 'anthropic'))
PY
  record_review "$case_dir" "$head" PASS gpt-5.1 '{"all":["unknown","claude-sonnet-5-5"]}' >/dev/null \
    || fail 'record the pipeline-family read'
  rc=0
  out=$(TASKLESS_NM_HOME="$case_dir/nm" taskless_verify "$case_dir" "$head" --taskless --json) || rc=$?
  expect_code 1 "$rc" "a subject line must not erase the unrecorded builder: $out"
  expect_not_qualified "$out" 'uncovered commit group ship, family unknown' 'taskless all-prefixed'

  # Without --taskless, a missing task record stays unavailable.
  rc=0
  out=$(taskless_verify "$case_dir" "$head" --json) || rc=$?
  expect_code 1 "$rc" "verify without --taskless still needs the task record: $out"
  "$JQ_BIN" -e '.ok == false and .error.kind == "unavailable" and (.error.message | contains("cannot read task metadata"))' \
    <<<"$out" >/dev/null || fail "a missing task record is still unavailable: $out"

  # --taskless never verifies an id that names a task.
  fm_write_meta "$case_dir/home/state/repair-x1.meta" "worktree=$case_dir/home" 'kind=ship' 'model=gpt-5.1'
  rc=0
  out=$(taskless_verify "$case_dir" "$head" --taskless --json) || rc=$?
  expect_code 2 "$rc" "--taskless must refuse an id with a task record: $out"
  "$JQ_BIN" -e '.ok == false and .error.kind == "invalid-input" and (.error.message | contains("repair-x1.meta exists"))' \
    <<<"$out" >/dev/null || fail "--taskless names the existing task record: $out"
  pass 'verify --taskless reads the home as the subject, treats the builder as unknown, and never verifies a task'
}

# A failed task publication can leave launch artifacts with no .meta; they
# describe no part of a taskless subject.
test_taskless_verify_ignores_leftover_launch_artifacts() {
  local case_dir out rc history
  for history in readable unreadable; do
    case_dir=$(make_taskless_case "taskless-leftover-$history")
    case "$history" in
      readable) printf 'gen-1\t\tgemini-2.5-pro\n' > "$case_dir/home/state/repair-x1.launch-models" ;;
      unreadable) mkdir "$case_dir/home/state/repair-x1.launch-models" ;;
    esac
    printf 'model=gemini-2.5-pro\n' > "$case_dir/home/state/repair-x1.control-relaunch.meta-prior"
    record_review "$case_dir" "$HEAD1" PASS sonnet '{"ship":["unknown"]}' >/dev/null || fail "$history: record the first family"
    record_review "$case_dir" "$HEAD1" PASS gpt-5.1 '{"ship":["unknown"]}' >/dev/null || fail "$history: record the second family"
    rc=0
    out=$(taskless_verify "$case_dir" "$HEAD1" --taskless --json) || rc=$?
    expect_code 0 "$rc" "$history: leftover launch artifacts must not refuse a taskless head: $out"
    "$JQ_BIN" -e '.ok == true and .author_groups.ship == [{"model":"unknown","family":"unknown"}]' \
      <<<"$out" >/dev/null || fail "$history: leftover launch artifacts must add no author: $out"
  done
  pass 'verify --taskless reads no launch-model history or control-relaunch prior'
}

fm_test_run_cases \
  test_taskless_verify_treats_the_builder_as_unknown \
  test_taskless_verify_ignores_leftover_launch_artifacts -- "$@"
