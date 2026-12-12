#!/usr/bin/env bash
# fm-load-report.test.sh - Load sampling format and the load verdict, driven
# through bin/fm-load-report.sh against a private samples file.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TOOL="$ROOT/bin/fm-load-report.sh"
TMP_ROOT=$(fm_test_tmproot fm-load-report)
export FM_CPU_POOL_DIR="$TMP_ROOT/pool"
unset FM_LOAD_SAMPLES FM_CPU_PASS_HELD

field() {  # <json> <python expression over r>
  printf '%s' "$1" | python3 -c 'import json,sys; r=json.load(sys.stdin); print(eval(sys.argv[1]))' "$2"
}

test_record_appends_one_sample() {
  local out line fields
  out="$TMP_ROOT/record.tsv"
  "$TOOL" record --out "$out" || fail "record failed"
  "$TOOL" record --out "$out" || fail "second record failed"
  assert_equals 2 "$(wc -l <"$out" | tr -d ' ')" "each record must append exactly one line"
  line=$(tail -1 "$out")
  fields=$(printf '%s\n' "$line" | awk -F'\t' '{print NF}')
  assert_equals 7 "$fields" "a sample must have seven tab-separated fields"
  printf '%s\n' "$line" | grep -Eq '^[0-9]+	[0-9.]+	[0-9.]+	[0-9.]+	[0-9]+	[0-9]+	0$' \
    || fail "sample must carry epoch, three loads, cpus, pool size and held passes: $line"
  pass "record appends one sample with load, cpus and pool use"
}

test_report_load_verdict() {
  local samples out
  samples="$TMP_ROOT/samples.tsv"
  printf '1000\t10.00\t9.00\t8.00\t4\t4\t1\n1100\t6.00\t6.00\t6.00\t4\t4\t3\n1200\t7.00\t7.00\t7.00\t4\t4\t2\n' >"$samples"
  out=$("$TOOL" report --samples "$samples" --since 1100 --json) || fail "report failed: $out"
  assert_equals 2 "$(field "$out" 'r["load"]["samples"]')" "--since must bound the load window"
  assert_equals 7.0 "$(field "$out" 'r["load"]["load1_max"]')" "load max must cover the window only"
  assert_equals True "$(field "$out" 'r["load"]["load_within_2x_cpus"]')" "p95 at or under 2x cpus must pass"
  assert_equals 3 "$(field "$out" 'r["load"]["pool_held_max"]')" "pool use must be reported"
  assert_equals False "$(field "$out" '"pipeline" in r')" "removed pipeline SQLite section must not appear"
  out=$("$TOOL" report --samples "$samples" --since 1100) || fail "text report failed: $out"
  assert_contains "$out" "load_within_2x_cpus=True" "text output must report the load verdict"

  printf '1300\t9.00\t9.00\t9.00\t4\t4\t0\n' >>"$samples"
  out=$("$TOOL" report --samples "$samples" --since 1100 --json) || fail "report failed: $out"
  assert_equals False "$(field "$out" 'r["load"]["load_within_2x_cpus"]')" "p95 above 2x cpus must fail"
  pass "report gives load verdicts over the window"
}

test_removed_pipeline_flags_rejected() {
  local out rc
  rc=0
  out=$("$TOOL" report --nm-db /tmp/state.sqlite 2>&1) || rc=$?
  assert_equals 2 "$rc" "removed --nm-db option must be rejected"
  assert_contains "$out" "unrecognized arguments: --nm-db /tmp/state.sqlite" "removed --nm-db option must fail usage"
  rc=0
  out=$("$TOOL" report --runs 1 2>&1) || rc=$?
  assert_equals 2 "$rc" "the --runs option must be rejected"
  assert_contains "$out" "unrecognized arguments: --runs 1" "arbitrary acceptance sizes must not be supported"
  pass "removed pipeline flags are rejected with exit 2"
}

test_report_missing_samples_is_an_error() {
  local rc out
  rc=0
  out=$("$TOOL" report --samples "$TMP_ROOT/absent.tsv" 2>&1) || rc=$?
  assert_equals 1 "$rc" "an unreadable samples file must exit 1"
  assert_contains "$out" "cannot read samples" "an unreadable samples file must print an error"
  pass "an unreadable samples file exits 1"
}

test_record_appends_one_sample
test_report_load_verdict
test_removed_pipeline_flags_rejected
test_report_missing_samples_is_an_error
