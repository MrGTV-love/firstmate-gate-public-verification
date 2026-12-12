#!/usr/bin/env bash
# Rerecord-slot control-surface, audit, and scope-check tests.
# shellcheck disable=SC2016,SC2119,SC2015,SC2031
set -u

# shellcheck source=tests/fm-control-rerecord-slot-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-rerecord-slot-helpers.sh"

test_S15_reconcile() {
  local out rc p a
  rr_make_f S15-R6b; p=$(rr_sha "$RR_META"); rr_crash_run "$RR_META" after 1; a=$(rr_audit_for "$p")
  rr_manifest_set created_at_iso '"2099-01-01T00:00:00+00:00"'
  rr_reconcile_noop
  out=$(rr_run --manifest-sha "$(rr_field "$a" manifest_sha256)" --note "$RR_NOTE"); rc=$?
  expect_code 0 "$rc" "S15/R6b: the shimmed run did not reach the no-op"$'\n'"$out"
  assert_contains "$out" 'already recorded' "S15/R6b: the shimmed run did not reach the no-op"
  [ "$(rr_sha "$RR_META")" != "$p" ] || fail "S15/R6b: the crashed write was rolled back"$'\n'"$out"
  rr_setup_R6d S15-R6d; p=$(rr_sha "$RR_META"); rr_crash_run "$RR_META" after 2; a=$(rr_audit_for "$p")
  RR_CONTROL=; rr_reconcile_noop
  out=$(rr_write); rc=$?
  [ "$rc" = 0 ] && [ "$(rr_count "$(rr_audits)")" = 2 ] && grep -q published < <(printf '%s\n' "$(rr_results)") \
    || fail "S15/R6d: the shimmed run did not publish its own write"$'\n'"$out"
  [ "$(rr_field "$a" result)" = rolling-back ] || fail "S15/R6d: the first audit record is '$(rr_field "$a" result)'"$'\n'"$out"
  rr_setup_R6d S15-R6e; p=$(rr_sha "$RR_META"); rr_crash_run "$RR_META" before 2; a=$(rr_audit_for "$p")
  RR_CONTROL=; rr_reconcile_noop
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "S15/R6e: the shimmed run did not reach the no-op"$'\n'"$out"
  assert_contains "$out" 'already recorded' "S15/R6e: the shimmed run did not reach the no-op"
  [ "$(rr_field "$a" result)" = rolling-back ] || fail "S15/R6e: the first audit record is '$(rr_field "$a" result)'"$'\n'"$out"
  rr_make_f S15-R7; p=$(rr_sha "$RR_META"); rr_crash_run "$RR_META" before 1; a=$(rr_audit_for "$p")
  rr_reconcile_noop
  out=$(rr_write); rc=$?
  [ "$rc" = 0 ] && [ "$(rr_count "$(rr_audits)")" = 2 ] || fail "S15/R7: the shimmed run did not publish its own write"$'\n'"$out"
  [ "$(rr_field "$a" result)" = pending ] && grep -q "^\.$RR_ID\.meta\.rerecord\." < <(rr_leftovers) \
    || fail "S15/R7: the audit record left pending with the staged file remaining was not observed"$'\n'"$out"
  rr_make_f S15-R9d; rr_term_runs_trap_with_child || true; p=$(rr_sha "$RR_META"); rr_signal_run; a=$(rr_audit_for "$p")
  rr_reconcile_noop
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "S15/R9d: the shimmed run did not reach the no-op"$'\n'"$out"
  assert_contains "$out" 'already recorded' "S15/R9d: the shimmed run did not reach the no-op"
  [ "$(rr_field "$a" result)" = pending ] || fail "S15/R9d: the first audit record is '$(rr_field "$a" result)'"$'\n'"$out"
  rr_ok S15 "with a no-op reconciliation: R6b stays published against the changed manifest, R6d and R6e stay rolling-back, R7 stays pending with its staged file, R9d stays pending"
}
test_S16_pending_state() {
  local out rc p a
  rr_make_f S16
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" after 1
  printf 'x_note=1\n' >> "$RR_META"
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_pending_state() { printf "untouched-staged\n"; }'
  out=$(rr_write); rc=$?
  ! grep -qx 'x_note=1' "$RR_META" || fail "S16: the other writer's line survived"$'\n'"$out"
  a=$(rr_audit_for "$p")
  [ "$(rr_field "$a" result)" = rolled-back ] || fail "S16: the crashed write was not rolled back (audit '$(rr_field "$a" result)')"
  rr_ok S16 "R6c with every record read as untouched-staged: the post-publish check fails, the rollback restores P and the other writer's line is gone"
}
test_S17_strand() {
  local id
  for id in H9 H9b; do
    "rr_setup_$id" "S17-$id"
    rr_shim_allow fm_slot_rerecord_prove_no_strand
    rr_control_run S17 "$id"
    grep -qx 'slot_owned_path=src' < <(rr_slot_lines) && fail "S17/$id: src was not released"
  done
  rr_ok S17 "H9 and H9b under the allow: the narrowing is published and src/other.txt's uncommitted edit lies outside the new scope"
}
test_S18_launch() {
  rr_setup_H20 S18-H20
  rr_shim_allow fm_slot_rerecord_prove_no_launch
  rr_control_run S18 H20
  [ "$(cat "$RR_DIR/home/state/.spawn-$RR_ID.lock/pid")" = "$RR_HOLDER_PID" ] && kill -0 "$RR_HOLDER_PID" || fail "S18: the helper lost the lock"
  rr_stop_spawn_lock_holder
  rr_ok S18 "H20 under the allow: published while the live helper holds the spawn lock"
}
test_S19_archive_readback() {
  local out rc
  rr_make_f S19-R10
  make_cp_corrupt_stub "$RR_DIR"
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_archive_verified() { return 0; }'
  out=$(FM_FAKE_CP_CORRUPT_GLOB='*/slot-rerecord/prior-meta.*' rr_write); rc=$?
  [ "$rc" = 0 ] && [ "$(rr_results)" = published ] || fail "S19: the record was not published"$'\n'"$out"
  [ "$(rr_sha "$(rr_archives)")" != "$(rr_field "$(rr_audits)" prior_sha256)" ] || fail "S19: the archive is intact"
  rr_ok S19 "R10 with the read-back comparison removed: published while the archive's sha256 is not P"
}
test_S20_publishing_rolls_back() {
  local p a
  rr_make_f S20-R9d
  if ! rr_term_runs_trap_with_child; then
    rr_record S20 unverified "this bash holds TERM until the foreground child exits, so the publishing window cannot be entered"
    rr_pass S20 "S20: unverified on this bash"; return 0
  fi
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_trap_action() { case "${1:-}" in staged) echo discard ;; published|publishing) echo rollback ;; committing|restoring) echo keep ;; *) echo none ;; esac; }'
  p=$(rr_sha "$RR_META")
  rr_signal_run
  a=$(rr_audit_for "$p")
  ! rr_agrees "$a" || fail "S20: audit_agrees held"
  [ "$(rr_field "$a" result)" = rolled-back ] && [ "$(rr_sha "$RR_META")" = "$(rr_field "$a" staged_sha256)" ] \
    || fail "S20: expected the staged bytes under a rolled-back audit record"
  rr_ok S20 "R9d with publishing mapped to rollback: the trap rolls back, the pending mv lands, staged bytes stand under a rolled-back audit record"
}
test_S21_backlog_close() {
  rr_setup_H22 S21-H22
  rr_shim_allow fm_slot_rerecord_prove_no_backlog_close
  rr_control_run S21 H22
  rr_ok S21 "H22 under the allow: published while the backlog close is pending"
}
test_S22_committing_rolls_back() {
  local p a
  rr_make_f S22-R9e
  if ! rr_term_runs_trap_with_child; then
    rr_record S22 unverified "this bash holds TERM until the foreground child exits, so the committing window cannot be entered"
    rr_pass S22 "S22: unverified on this bash"; return 0
  fi
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_trap_action() { case "${1:-}" in staged) echo discard ;; published|committing) echo rollback ;; publishing|restoring) echo keep ;; *) echo none ;; esac; }'
  p=$(rr_sha "$RR_META")
  rr_signal_run result=published
  a=$(rr_audit_for "$p")
  ! rr_agrees "$a" || fail "S22: audit_agrees held"
  [ "$(rr_field "$a" result)" = published ] && [ "$(rr_sha "$RR_META")" = "$p" ] \
    || fail "S22: expected the prior record under a published audit record"
  rr_ok S22 "R9e with committing mapped to rollback: the trap restores P, the late commit rename lands, P stands under a published audit record"
}
# SF4's control: remove only the post-publish comparison (the second fm_slot_rerecord_inputs_unchanged call).
test_SF4c_post_publish_comparison() {
  rr_setup_SF4head SF4c
  rr_shim fm-slot-provision-lib.sh "fm_slot_rerecord_inputs_unchanged() { local n; n=\$(cat '$RR_DIR/inputs-calls' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$RR_DIR/inputs-calls'; if [ \"\$n\" = 1 ]; then real_fm_slot_rerecord_inputs_unchanged \"\$@\" || return; bash '$RR_DIR/hook-sf4.sh' >/dev/null 2>&1; return 0; fi; return 0; }"
  rr_control_run SF4c SF4-head
  rr_ok SF4c "SF4-head with only the post-publish comparison removed: published with a stale HEAD; audit published"
}
test_SF4_owner_reread_alone_refuses() {
  rr_setup_SF4owner SF4-owner-reread
  rr_skip_post_publish_comparison
  rr_expect_postcheck_rollback SF4-owner-reread
  assert_contains "$RR_OUT" "the live manifest no longer names this task's lease: owner_mismatch" "SF4-owner-reread: the refusal must come from the owner re-read"
  rr_ok SF4-owner-reread "owner changed after the rebind, post-publish comparison removed: the owner re-read alone refuses adopt_postcheck_failed naming the lease (owner_mismatch); rolled back, audit rolled-back"
}
test_SF4o_control_owner_reread() {
  rr_setup_SF4owner SF4o
  rr_skip_post_publish_comparison
  rr_shim_allow fm_slot_rerecord_identity_verdict ok
  rr_control_run SF4o SF4-owner-reread
  [ "$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["owner_id"])' "$RR_MANIFEST")" = other-task ] \
    || fail "SF4o: the fixture's manifest does not name the other owner"
  rr_ok SF4o "SF4-owner-reread with the owner re-read also removed: published while the live manifest names another owner (adoption never compares owner); audit published"
}
# L13's control: drop the pending audit names after the reconciliation reports them, which restores the old no-op claim.
test_S23_check_pending_noop_claim() {
  local out rc
  rr_setup_L13 S23-L13
  rr_wrap fm-slot-provision-lib.sh fm_slot_rerecord_reconcile_pending
  rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_reconcile_pending() { real_fm_slot_rerecord_reconcile_pending "$@" || return; FM_RR_PENDING=; }'
  out=$(rr_run --check); rc=$?
  expect_code 0 "$rc" "S23/L13: the shimmed --check did not finish"$'\n'"$out"
  assert_contains "$out" "pending_audit=$RR_L13_AUDIT result=pending state=untouched-staged" "S23/L13"
  assert_contains "$out" 'write_would=already recorded' "S23/L13: the shimmed --check did not claim the no-op"
  assert_not_contains "$out" 'manifest_sha256=' "S23/L13"
  assert_not_contains "$out" 'command: ' "S23/L13"
  RR_CONTROL=
  rr_expect_write_rolls_back_the_crash S23-L13
  rr_ok S23 "L13 with the pending names dropped: --check claims write_would=already recorded with no digest or command, while the write rolls the crash back and publishes"
}
# L15's control: the fixture's copy of the verb appends the pre-reconcile refusal to the pending verdict, which turns
# L15's verdict line red while the write never refuses.
test_S24_check_pending_refusal_suffix() {
  rr_setup_crashed S24-L15
  rr_alive
  rr_shim fm-slot-provision-lib.sh ':'
  python3 - "$RR_DIR/shim-root/bin/fm-control.sh" <<'PY' || fail "S24: the fixture's copy of the verb has no bare pending verdict to replace"
import sys
path = sys.argv[1]
text = open(path, encoding="utf-8").read()
old = '[ "$launch_proof" != ok ] || would="reconcile-pending:$FM_RR_PENDING"'
new = '[ "$launch_proof" != ok ] || { case $would in refuse:*) would="reconcile-pending:$FM_RR_PENDING;$would" ;; *) would="reconcile-pending:$FM_RR_PENDING" ;; esac; }'
if text.count(old) != 1:
    sys.exit(1)
open(path, "w", encoding="utf-8").write(text.replace(old, new))
PY
  rr_check_pending S24-L15 untouched-staged
  grep -qxF "write_would=reconcile-pending:${RR_L13_AUDIT##*/};refuse:agent_not_proven_stopped" <<<"$RR_OUT" \
    || fail "S24/L15: the fixture's verb did not append the refusal"$'\n'"$RR_OUT"
  RR_CONTROL=
  rr_expect_write_keeps_the_crash S24-L15 published-recovered
  rr_ok S24 "L15 with the refusal suffix injected: --check claims write_would=reconcile-pending:<audit>;refuse:agent_not_proven_stopped while the write recovers the crash and exits 0 already recorded"
}
# The design expected R1b under S7 to reach the post-publish adoption check; the rebind's own digest binding
# (fm_slot_rerecord_binding_ok, which also reads the manifest bytes) refuses it first. Either way it is not an S7 result.
test_S7_R1b_defense_in_depth() {
  local out rc where
  rr_setup_R1b S7-R1b
  rr_shim_allow fm_slot_rerecord_inputs_unchanged
  cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] && [ "$(rr_sha "$RR_META")" = "$(rr_sha "$RR_DIR/prior.meta")" ] \
    || fail "S7/R1b: expected a refusal that leaves the prior record"$'\n'"$out"
  case "$out" in
    *'refused: manifest_sha_mismatch'*) where="the rebind's digest binding refused manifest_sha_mismatch before publish (audit $(rr_results))" ;;
    *'refused: adopt_postcheck_failed'*) where="the post-publish adoption check refused and rolled back (audit $(rr_results))" ;;
    *) fail "S7/R1b: an unexpected refusal"$'\n'"$out" ;;
  esac
  rr_record S7-R1b observation "R1b under S7: $where; defense in depth, not an S7 result"
  rr_pass S7-R1b "S7-R1b: defense-in-depth observation recorded"
}
# The r9 once-check controls: S20, S22 and S7/R1b each end through the once-check, so a planted duplicate fails them.
test_S25_once_check_fails_S20_S22_and_S7_R1b() {
  rr_once_control test_S7_R1b_defense_in_depth S25-S7-R1b
  if rr_term_runs_trap_with_child; then
    rr_once_control test_S20_publishing_rolls_back S25-S20
    rr_once_control test_S22_committing_rolls_back S25-S22
    rr_ok S25 "S7/R1b, S20 and S22 each fail with the once-check message when one outcome line is planted twice, and pass without it"
  else
    rr_record S25 unverified "this bash holds TERM until the foreground child exits, so S20 and S22 skip their runs and have no output to plant in"
    rr_ok S25 "S7/R1b fails with the once-check message when one outcome line is planted twice, and passes without it; S20 and S22 are unverified on this bash, which holds TERM until the foreground child exits"
  fi
}
test_H9f_core_filemode_and_ignore_submodules_do_not_bypass_scope_checks() {
  local before out
  rr_setup_L5 H9f-mode
  chmod +x "$RR_DIR/wt/src/other.txt"
  git -C "$RR_DIR/wt" config core.fileMode false
  before=$(rr_sha "$RR_META")
  if out=$(rr_write); then
    fail "H9f-mode: rerecord-slot unexpectedly succeeded with core.fileMode=false"$'\n'"$out"
  fi
  assert_contains "$out" "scope_release_strands_work: src/other.txt" "H9f-mode refusal"
  [ "$(rr_sha "$RR_META")" = "$before" ] || fail "H9f-mode mutated record on refusal"

  rr_make_f H9f-gitlink
  git -C "$RR_DIR/wt" update-index --add --cacheinfo "160000,$RR_M1,module"
  git -C "$RR_DIR/wt" -c user.name=Tests -c user.email=tests@example.invalid commit -qm "Add module gitlink"
  git -C "$RR_DIR/wt" config diff.ignoreSubmodules all
  before=$(rr_sha "$RR_META")
  if out=$(rr_write); then
    fail "H9f-gitlink: rerecord-slot unexpectedly succeeded with diff.ignoreSubmodules=all"$'\n'"$out"
  fi
  assert_contains "$out" "scope_uncovered_change: module" "H9f-gitlink refusal"
  [ "$(rr_sha "$RR_META")" = "$before" ] || fail "H9f-gitlink mutated record on refusal"

  # Accepted renewal with a task-authored file and gitlink under the same owned directory must not mislabel as side_branch_mixed.
  rr_make_f H9f-gitlink-own
  mkdir -p "$RR_DIR/wt/tools"
  printf 'readme\n' > "$RR_DIR/wt/tools/own.txt"
  git -C "$RR_DIR/wt" add tools/own.txt
  git -C "$RR_DIR/wt" update-index --add --cacheinfo "160000,$RR_M1,tools/gitlink-sub"
  git -C "$RR_DIR/wt" -c user.name=Tests -c user.email=tests@example.invalid commit -qm "Add file and gitlink under tools"
  git -C "$RR_DIR/wt" config diff.ignoreSubmodules all
  rr_manifest_set owned_paths '["src","lib","tools"]'
  out=$(rr_write) || fail "H9f-gitlink-own: accepted renewal unexpectedly refused"$'\n'"$out"
  assert_not_contains "$out" "side_branch_mixed=tools" "H9f-gitlink-own must not mislabel own-line gitlink as side_branch_mixed"
  rr_ok H9f "core.fileMode=false and diff.ignoreSubmodules=all cannot mask mode edits or gitlink commits from rerecord-slot scope checks or own-line provenance"
}

# A rename git sees only in the working copy is written " R <new>\0<old>": both ends are uncommitted, so a narrowing
# that releases the old end strands its deletion.
test_H9g_a_worktree_side_rename_strands_its_old_path() {
  local status
  rr_setup_L5 H9g
  mv "$RR_DIR/wt/src/other.txt" "$RR_DIR/wt/lib/other.txt"
  git -C "$RR_DIR/wt" add -N lib/other.txt
  status=$(git -C "$RR_DIR/wt" status --porcelain=v1 lib/other.txt src/other.txt)
  [ "$status" = ' R src/other.txt -> lib/other.txt' ] || fail "H9g: git does not report a worktree-side rename: $status"
  rr_expect_refusal H9g 'scope_release_strands_work: src/other.txt'
  [ -f "$RR_DIR/wt/lib/other.txt" ] && [ ! -e "$RR_DIR/wt/src/other.txt" ] || fail "H9g: the copy changed"
}

control_relaunch_test_cases=(
test_S15_reconcile
test_S16_pending_state
test_S17_strand
test_S18_launch
test_S19_archive_readback
test_S20_publishing_rolls_back
test_S21_backlog_close
test_S22_committing_rolls_back
test_SF4c_post_publish_comparison
test_SF4_owner_reread_alone_refuses
test_SF4o_control_owner_reread
test_S23_check_pending_noop_claim
test_S24_check_pending_refusal_suffix
test_S7_R1b_defense_in_depth
test_S25_once_check_fails_S20_S22_and_S7_R1b
test_H9f_core_filemode_and_ignore_submodules_do_not_bypass_scope_checks
test_H9g_a_worktree_side_rename_strands_its_old_path
)
control_relaunch_run "$@"
