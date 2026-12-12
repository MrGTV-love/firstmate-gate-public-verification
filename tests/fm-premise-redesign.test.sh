#!/usr/bin/env bash
# Behavior tests for bin/fm-premise-redesign-check.py.
#
# Invariant: after 2 consecutive distinct failed review heads (counted across
# both state/review-records.jsonl and the auto-review sidecar so unrecorded
# FAILs never hide a streak), a 3rd+ head cannot enter another review round
# without a valid fm-premise-redesign.v1 record bound to that exact head SHA
# with a distinct replacement premise and real structural deletions (or an
# explicit owner convergence ruling).
# Authority: D23, D26, D31, D40, D45, D51 in
# data/problem-statements/green-pr-merge-latency/decision-log.md.
# Boundary: bin/fm-premise-redesign-check.py exercised on disposable homes and
# git worktrees reproducing PR 50's sidecar-only FAIL streak and PR 618's
# recorded FAIL streak.
set -euo pipefail

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP=$(fm_test_tmproot fm-premise-redesign)
CHECK="$ROOT/bin/fm-premise-redesign-check.py"
PR_URL="https://github.com/MrGTV-love/no-mistakes-private/pull/50"

make_repo() {
  local dir=$1
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  printf 'line1\nline2\nold_observer_code\n' >"$dir/observer.go"
  git -C "$dir" add observer.go
  git -C "$dir" -c user.name=f -c user.email=f@example.invalid commit -q -m r1
  H1=$(git -C "$dir" rev-parse HEAD)
  printf 'patch_on_same_observer\n' >>"$dir/observer.go"
  git -C "$dir" -c user.name=f -c user.email=f@example.invalid commit -q -am r2
  H2=$(git -C "$dir" rev-parse HEAD)
  printf 'another_additive_patch\n' >>"$dir/observer.go"
  git -C "$dir" -c user.name=f -c user.email=f@example.invalid commit -q -am r3-patch
  H3_PATCH=$(git -C "$dir" rev-parse HEAD)
  git -C "$dir" checkout -q "$H2"
  printf 'clean_direct_rerun_hook\n' >"$dir/observer.go"
  git -C "$dir" -c user.name=f -c user.email=f@example.invalid commit -q -am r3-redesign
  H3_REDESIGN=$(git -C "$dir" rev-parse HEAD)
}

make_home() {
  local dir=$1
  mkdir -p "$dir/state/.pr-auto-review" "$dir/data/task-p50"
}

write_ledger_row() {
  local home=$1 head=$2 verdict=$3 at=$4
  cat >>"$home/state/review-records.jsonl" <<JSON
{"schema":"fm-review-record.v1","kind":"review","pr":"$PR_URL","at":$at,"head":"$head","verdict":"$verdict","reader_model":"openai-codex/gpt-6.1-terra","reader_family":"openai","author_groups":{"ship":[{"model":"claude-opus-5-5","family":"anthropic"}]},"report":"/tmp/r.md","loosens_deny_allow_list":"no","widens_guard":"no","customer_data_billing_spend":"no","covered_groups":["ship"]}
JSON
}

write_sidecar() {
  local home=$1
  shift
  python3 - "$home/state/.pr-auto-review/task-p50.json" "$PR_URL" "$@" <<'PY'
import json, sys
out, url, *pairs = sys.argv[1:]
heads = {}
for item in pairs:
    sha, ts = item.split(":")
    heads[sha] = {"seen": int(ts), "outcome": {"kind": "fail", "detail": "/tmp/report.md"}, "attempts": {"terra": {"at": int(ts)}}}
json.dump({"v": 1, "pr": url, "heads": heads}, open(out, "w", encoding="utf-8"))
PY
}

REPO="$TMP/repo"
make_repo "$REPO"

test_below_threshold_passes() {
  local home="$TMP/h-below"
  make_home "$home"
  write_ledger_row "$home" "$H1" FAIL 100
  python3 "$CHECK" --pr "$PR_URL" --head "$H2" --home "$home" --task task-p50 --worktree "$REPO" \
    || fail "1 prior FAIL must be allowed to enter round 2"
  pass "0 or 1 prior FAIL passes without a redesign record"
}

test_sidecar_unrecorded_fails_count_and_refuse() {
  local home="$TMP/h-sidecar"
  make_home "$home"
  # Reproduces PR 50 (D45/D51): only round 1 is in review-records.jsonl, while
  # rounds 2..5 failed fact-line parsing and live only in the sidecar.
  write_ledger_row "$home" "$H1" FAIL 100
  write_sidecar "$home" "$H2:200"
  local rc=0 out
  out=$(python3 "$CHECK" --pr "$PR_URL" --head "$H3_PATCH" --home "$home" --task task-p50 --worktree "$REPO" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "2 consecutive FAILs (1 ledger + 1 sidecar) must refuse without redesign.json (rc=$rc): $out"
  case "$out" in
    *"refused: 2 consecutive failed heads"*"redesign record missing"*) ;;
    *) fail "unexpected refusal diagnostic: $out" ;;
  esac
  pass "unrecorded sidecar FAILs are merged with review-records.jsonl and block round 3"
}

test_same_premise_and_additive_patch_and_stale_head_refuse() {
  local home="$TMP/h-bad"
  make_home "$home"
  write_ledger_row "$home" "$H1" FAIL 100
  write_ledger_row "$home" "$H2" FAIL 200
  local rpath="$home/data/task-p50/redesign.json"

  # 1. Stale head binding refuses.
  cat >"$rpath" <<JSON
{"schema":"fm-premise-redesign.v1","head":"$H2","abandoned_premise":"parallel rerun observer","new_premise":"single run-id eligibility in existing transient path","deleted_or_replaced":["observer.go"],"eliminated_failure_classes":["observer-drift"]}
JSON
  local rc=0 out
  out=$(python3 "$CHECK" --pr "$PR_URL" --head "$H3_REDESIGN" --home "$home" --task task-p50 --worktree "$REPO" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "stale redesign head must refuse (rc=$rc): $out"
  case "$out" in *"does not match live head"*) ;; *) fail "stale head reason missing: $out" ;; esac

  # 2. Same premise refuses.
  cat >"$rpath" <<JSON
{"schema":"fm-premise-redesign.v1","head":"$H3_REDESIGN","abandoned_premise":"parallel rerun observer reconciling rollup","new_premise":"parallel rerun observer reconciling rollup","deleted_or_replaced":["observer.go"],"eliminated_failure_classes":["observer-drift"]}
JSON
  rc=0
  out=$(python3 "$CHECK" --pr "$PR_URL" --head "$H3_REDESIGN" --home "$home" --task task-p50 --worktree "$REPO" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "same-premise redesign must refuse (rc=$rc): $out"
  case "$out" in *"repeats abandoned_premise"*) ;; *) fail "same-premise reason missing: $out" ;; esac

  # 3. Pure additive patch (0 deletions in diff) refuses even with fresh prose.
  cat >"$rpath" <<JSON
{"schema":"fm-premise-redesign.v1","head":"$H3_PATCH","abandoned_premise":"parallel rerun observer","new_premise":"single run-id eligibility in existing transient path","deleted_or_replaced":["observer.go"],"eliminated_failure_classes":["observer-drift"]}
JSON
  rc=0
  out=$(python3 "$CHECK" --pr "$PR_URL" --head "$H3_PATCH" --home "$home" --task task-p50 --worktree "$REPO" 2>&1) || rc=$?
  [ "$rc" -eq 1 ] || fail "pure additive patch with 0 deletions must refuse (rc=$rc): $out"
  case "$out" in *"0 deleted lines"*) ;; *) fail "0-deletions reason missing: $out" ;; esac

  pass "stale head, same-premise copy, and 0-deletion additive patch all refuse"
}

test_genuine_redesign_and_owner_ruling_and_pass_reset_succeed() {
  local home="$TMP/h-ok"
  make_home "$home"
  write_ledger_row "$home" "$H1" FAIL 100
  write_ledger_row "$home" "$H2" FAIL 200
  local rpath="$home/data/task-p50/redesign.json"

  cat >"$rpath" <<JSON
{"schema":"fm-premise-redesign.v1","head":"$H3_REDESIGN","abandoned_premise":"parallel rerun observer reconciling PR rollup","new_premise":"single run-id eligibility inside existing transient path","deleted_or_replaced":["observer.go"],"eliminated_failure_classes":["rollup-overlay-drift","unsettled-hold"]}
JSON
  python3 "$CHECK" --pr "$PR_URL" --head "$H3_REDESIGN" --home "$home" --task task-p50 --worktree "$REPO" \
    || fail "genuine redesign with deletions bound to live head must pass"

  cat >"$rpath" <<JSON
{"schema":"fm-premise-redesign.v1","head":"$H3_PATCH","owner_convergence_ruling":{"date":"2026-12-06","words":"merge on green with no further review"}}
JSON
  python3 "$CHECK" --pr "$PR_URL" --head "$H3_PATCH" --home "$home" --task task-p50 --worktree "$REPO" \
    || fail "explicit owner convergence ruling must pass"

  rm -f "$rpath"
  write_ledger_row "$home" "$H2" PASS 300
  python3 "$CHECK" --pr "$PR_URL" --head "$H3_PATCH" --home "$home" --task task-p50 --worktree "$REPO" \
    || fail "intervening PASS must reset the consecutive FAIL streak"

  pass "genuine redesign, owner convergence ruling, and PASS streak reset all pass"
}

fm_test_run_cases \
  test_below_threshold_passes \
  test_sidecar_unrecorded_fails_count_and_refuse \
  test_same_premise_and_additive_patch_and_stale_head_refuse \
  test_genuine_redesign_and_owner_ruling_and_pass_reset_succeed \
  -- "$@"
