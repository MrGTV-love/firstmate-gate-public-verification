#!/usr/bin/env bash
# Unit cases for the relaunch adoption decision and its helpers in bin/fm-slot-provision-lib.sh and the custody owner
# bin/fm-task-copy-lib.sh: the pool-slot claim's home, an unreadable foreign record, the drift report's attribution
# (a change the default branch absorbed and reverted, a hidden symlink retarget), the primary-clone provisioner's
# cache-free export (a forged cached module must not run, a substituted file is detected), and the old-copy preflight
# that asks the provisioner that would really run. Every case runs on scratch repositories built here.
set -u

# shellcheck source=tests/fixtures.sh
. "$(dirname "${BASH_SOURCE[0]}")/fixtures.sh"

TMP_ROOT=$(fm_test_tmproot fm-slot-adopt)
# shellcheck source=bin/fm-backend.sh
. "$ROOT/bin/fm-backend.sh"
# shellcheck source=bin/fm-wake-lib.sh
. "$ROOT/bin/fm-wake-lib.sh"
# shellcheck source=bin/fm-task-copy-lib.sh
. "$ROOT/bin/fm-task-copy-lib.sh"
# shellcheck source=bin/fm-slot-provision-lib.sh
. "$ROOT/bin/fm-slot-provision-lib.sh"
trap 'fm_test_cleanup' EXIT

GITID=(-c user.name='Firstmate Tests' -c user.email='tests@example.invalid')

# make_world <name>: a project clone on main with a bare origin and a pool slot (<pool>/1/repo) holding branch fm/t,
# its manifest, its task record and an owner claim directory. Sets W_DIR W_PROJ W_SLOT W_STATE W_META W_MANIFEST W_BASE
# and exports STATE=W_STATE.
make_world() {
  local name=$1
  W_DIR="$TMP_ROOT/$name"
  W_PROJ="$W_DIR/project"
  W_SLOT="$W_DIR/pool/1/repo"
  W_STATE="$W_DIR/home/state"
  W_META="$W_STATE/t.meta"
  W_MANIFEST="$W_DIR/manifest.json"
  mkdir -p "$W_STATE" "$W_DIR/home/data" "$W_DIR/pool/1"
  git init --quiet -b main "$W_PROJ"
  mkdir -p "$W_PROJ/src" "$W_PROJ/docs"
  printf 'owned\n' >"$W_PROJ/src/a.txt"
  printf 'doc\n' >"$W_PROJ/docs/y.txt"
  git -C "$W_PROJ" add -A
  git -C "$W_PROJ" "${GITID[@]}" commit -qm initial
  git clone --quiet --bare "$W_PROJ" "$W_DIR/origin.git"
  git -C "$W_PROJ" remote add origin "file://$W_DIR/origin.git"
  git -C "$W_PROJ" fetch --quiet origin
  W_BASE=$(git -C "$W_PROJ" rev-parse HEAD)
  git -C "$W_PROJ" worktree add --quiet -b fm/t "$W_SLOT" "$W_BASE"
  printf '{}\n' >"$W_DIR/pool/treehouse-state.json"
  python3 - "$W_MANIFEST" "$W_SLOT" "$W_PROJ" "$W_BASE" <<'PY'
import json, os, sys
path, slot, proj, base = sys.argv[1:5]
json.dump(dict(worktree_path=os.path.realpath(slot), owner_id="t", branch="fm/t", base_sha=base, owned_paths=["src"],
               lifecycle_state="worktree_active", repo_root=os.path.realpath(proj)), open(path, "w"))
PY
  {
    printf 'worktree=%s\nproject=%s\nbranch=fm/t\nkind=ship\n' "$W_SLOT" "$W_PROJ"
    printf 'slot_manifest=%s\nslot_base_sha=%s\nslot_owned_path=src\n' "$W_MANIFEST" "$W_BASE"
  } >"$W_META"
  export FM_HOME="$W_DIR/home"
  # The drift report writes STATE/<id>.drift-report.txt, so it must never fall back to the checkout's own state.
  export STATE="$W_STATE"
}

adopt() { fm_slot_adopt_check "$W_PROJ" "$W_SLOT" t fm/t "$W_META" "$W_STATE" 2>&1; }

test_same_task_claim_from_another_home_is_not_this_tasks_own() {
  local out rc
  make_world claim-home
  printf 'task=t\nhome=%s\n' "$W_DIR/foreign-home" >"$W_DIR/pool/1/.fm-slot-owner"
  mkdir -p "$W_DIR/foreign-home"
  out=$(adopt); rc=$?
  [ "$rc" -ne 0 ] || fail "a same-ID claim naming another home was adopted: $out"
  assert_contains "$out" custody_slot_claim 'the refusal did not name the claim'
  printf 'task=t\nhome=\n' >"$W_DIR/pool/1/.fm-slot-owner"
  out=$(adopt); rc=$?
  [ "$rc" -ne 0 ] || fail "a same-ID claim naming no home was adopted: $out"
  printf 'task=somebody-else\nhome=%s\n' "$W_DIR/home" >"$W_DIR/pool/1/.fm-slot-owner"
  out=$(adopt); rc=$?
  [ "$rc" -ne 0 ] || fail "another task's claim was adopted: $out"
  # controls: the own claim, through an alias of this home, and no claim at all
  ln -s "$W_DIR/home" "$W_DIR/home-alias"
  printf 'task=t\nhome=%s\n' "$W_DIR/home-alias" >"$W_DIR/pool/1/.fm-slot-owner"
  out=$(adopt); rc=$?
  [ "$rc" -eq 0 ] || fail "the own claim through an alias of this home was refused: $out"
  rm -f "$W_DIR/pool/1/.fm-slot-owner"
  out=$(adopt); rc=$?
  [ "$rc" -eq 0 ] || fail "a legacy task with no claim was refused: $out"
  pass "adoption: a same-task claim naming another home or no home is refused; the own claim (alias too) and no claim are admitted"
}

test_an_unreadable_foreign_record_is_an_error_not_no_conflict() {
  local out rc
  make_world custody-unreadable
  printf 'worktree=%s\nproject=%s\nkind=ship\n' "$W_SLOT" "$W_PROJ" >"$W_STATE/foreign.meta"
  out=$(adopt); rc=$?
  [ "$rc" -ne 0 ] || fail "a readable foreign record naming the copy was ignored: $out"
  assert_contains "$out" custody_other_record 'the readable foreign record was not named'
  chmod 000 "$W_STATE/foreign.meta"
  out=$(adopt); rc=$?
  chmod 600 "$W_STATE/foreign.meta"
  [ "$rc" -ne 0 ] || fail "an unreadable foreign record counted as no conflicting holder: $out"
  assert_contains "$out" custody_unreadable 'the unreadable record was not refused by name'
  rm -f "$W_STATE/foreign.meta"
  out=$(adopt); rc=$?
  [ "$rc" -eq 0 ] || fail "the own copy with no foreign record was refused: $out"
  pass "adoption: an unreadable foreign custody record is refused by name, a readable one is named, the own copy is admitted"
}

drift() { fm_slot_drift_report "$W_SLOT" t fm/t "$W_BASE" src 2>&1; }

test_a_hidden_symlink_retarget_is_task_drift() {
  local out
  make_world drift-symlink
  ln -s original-target "$W_PROJ/docs/link"
  git -C "$W_PROJ" add docs/link
  git -C "$W_PROJ" "${GITID[@]}" commit -qm 'add link'
  git -C "$W_SLOT" merge --quiet --ff-only fm/t main 2>/dev/null || git -C "$W_SLOT" reset --quiet --hard "$(git -C "$W_PROJ" rev-parse main)"
  W_BASE=$(git -C "$W_SLOT" rev-parse HEAD)
  git -C "$W_SLOT" update-ref refs/remotes/origin/main "$W_BASE"
  out=$(drift)
  case "$out" in *docs/link*) fail "an unchanged tracked symlink was listed: $out" ;; esac
  git -C "$W_SLOT" update-index --assume-unchanged docs/link
  rm "$W_SLOT/docs/link"
  ln -s new-target "$W_SLOT/docs/link"
  [ -z "$(git -C "$W_SLOT" status --porcelain)" ] || fail 'the fixture is not hidden from status'
  out=$(drift)
  assert_contains "$out" 'drift: proven docs/link' 'the hidden symlink retarget was omitted from the drift report'
  pass "drift: a hidden (assume-unchanged) tracked symlink retarget is listed, an unchanged one is not"
}

test_a_change_the_default_branch_absorbed_and_reverted_is_still_task_drift() {
  local out revert
  make_world drift-reverted
  printf 'task change\n' >"$W_SLOT/docs/out.txt"
  git -C "$W_SLOT" add docs/out.txt
  git -C "$W_SLOT" "${GITID[@]}" commit -qm 'task commit outside scope'
  # the default branch absorbs the task commit, then reverts it, so no net diff remains against the fork point
  git -C "$W_SLOT" update-ref refs/remotes/origin/main HEAD
  revert=$(git -C "$W_SLOT" "${GITID[@]}" commit-tree "$W_BASE^{tree}" -p HEAD -m 'revert the task change')
  git -C "$W_SLOT" update-ref refs/remotes/origin/main "$revert"
  out=$(drift)
  assert_contains "$out" 'docs/out.txt' 'a task change that main absorbed and reverted vanished from the drift report'
  assert_contains "$out" 'drift: proven docs/out.txt' 'the attributed path is not labelled proven on its own drift line (the report header text "provenance" must not satisfy this)'
  # control: upstream-only work that the task merely received is not the task's drift
  make_world drift-upstream
  git -C "$W_PROJ" checkout --quiet -b side
  printf 'upstream\n' >"$W_PROJ/docs/y.txt"
  git -C "$W_PROJ" "${GITID[@]}" commit -qam 'main changes docs/y'
  git -C "$W_SLOT" fetch --quiet "$W_PROJ" side
  git -C "$W_SLOT" merge --quiet --ff-only FETCH_HEAD
  git -C "$W_SLOT" update-ref refs/remotes/origin/main FETCH_HEAD
  out=$(drift)
  case "$out" in *docs/y.txt*) fail "an upstream-only path was listed as the task's: $out" ;; esac
  pass "drift: a task change that main absorbed and reverted is listed; an upstream-only path is not"
}

# make_primary <name>: a project whose primary checkout holds a provisioner that imports a sibling module, committed on main.
make_primary() {
  local name=$1
  P_DIR="$TMP_ROOT/$name"
  P_PROJ="$P_DIR/project"
  git init --quiet -b main "$P_PROJ"
  mkdir -p "$P_PROJ/scripts/git-stability"
  printf 'print("TIP_MODULE")\n' >"$P_PROJ/scripts/git-stability/helper_mod.py"
  printf 'import helper_mod  # noqa\nimport sys\nif "--check-manifest-only" in sys.argv:\n    print("{\\"state\\": \\"BLOCKED\\", \\"reason\\": \\"manifest_exists\\"}")\n' \
    >"$P_PROJ/scripts/git-stability/provision_existing_slot.py"
  git -C "$P_PROJ" add -A
  git -C "$P_PROJ" "${GITID[@]}" commit -qm initial
}

plant_forged_cache() { # <primary>: a matching-header cached module whose code differs from its source; prints planted .pyc path
  python3 - "$1/scripts/git-stability/helper_mod.py" <<'PY'
import importlib.util, marshal, os, struct, sys
src = os.path.abspath(sys.argv[1])
info = os.stat(src)
pyc = importlib.util.cache_from_source(src)
os.makedirs(os.path.dirname(pyc), exist_ok=True)
code = compile('print("FORGED_MODULE")', src, "exec")
with open(pyc, "wb") as handle:
    handle.write(importlib.util.MAGIC_NUMBER + struct.pack("<I", 0) + struct.pack("<II", int(info.st_mtime) & 0xFFFFFFFF, info.st_size & 0xFFFFFFFF) + marshal.dumps(code))
print(pyc)
PY
}

test_a_forged_cached_module_never_runs_and_a_substitution_is_detected() {
  local out planted_pyc
  make_primary primary-cache
  planted_pyc=$(plant_forged_cache "$P_PROJ")
  out=$(cd "$P_PROJ" && python3 scripts/git-stability/provision_existing_slot.py 2>&1)
  rm -f "$planted_pyc"
  assert_contains "$out" FORGED_MODULE 'the fixture is vacuous: the forged cache does not run on the unprotected route'
  planted_pyc=$(plant_forged_cache "$P_PROJ")
  fm_slot_primary_provisioner "$P_PROJ" || { rm -f "$planted_pyc"; fail 'the clean primary provisioner was refused'; }
  out=$(fm_slot_run_local "$P_PROJ" "$P_DIR/report" "${FM_SLOT_PYARGS[@]}" "$FM_SLOT_PROVISIONER" >/dev/null; cat "$P_DIR/report")
  rm -f "$planted_pyc"
  assert_contains "$out" TIP_MODULE 'the verified tip module did not run'
  case "$out" in *FORGED_MODULE*) fail "a forged cached module ran on the verified route: $out" ;; esac
  case "$FM_SLOT_PROVISIONER" in "$P_PROJ"/*) fail 'the provisioner runs in place from the clone, not from the private export' ;; esac
  fm_slot_export_verify || fail 'an untouched export failed its own verification'
  chmod -R u+w "$FM_SLOT_EXPORT"
  printf '# substituted\n' >>"$FM_SLOT_EXPORT/scripts/git-stability/helper_mod.py"
  if fm_slot_export_verify 2>/dev/null; then fail 'a substitution after the check was not detected'; fi
  fm_slot_export_drop
  # a substitution that is RESTORED (same bytes, same mode) before the run ends still changes the change time
  fm_slot_primary_provisioner "$P_PROJ" || fail 'the clean primary provisioner was refused on the second export'
  fm_slot_export_verify || fail 'an untouched second export failed its own verification'
  cp -p "$FM_SLOT_EXPORT/scripts/git-stability/helper_mod.py" "$P_DIR/helper_mod.saved"
  chmod u+w "$FM_SLOT_EXPORT/scripts/git-stability/helper_mod.py"
  printf '# substituted for the load\n' >>"$FM_SLOT_EXPORT/scripts/git-stability/helper_mod.py"
  cat "$P_DIR/helper_mod.saved" >"$FM_SLOT_EXPORT/scripts/git-stability/helper_mod.py"
  chmod a-w "$FM_SLOT_EXPORT/scripts/git-stability/helper_mod.py"
  cmp -s "$P_DIR/helper_mod.saved" "$FM_SLOT_EXPORT/scripts/git-stability/helper_mod.py" || fail 'the fixture did not restore the bytes'
  if fm_slot_export_verify 2>/dev/null; then fail 'a substitution restored to the same bytes and mode before the run ended was not detected'; fi
  fm_slot_export_drop
  # a locally changed imported module is refused before anything runs
  printf '# local edit\n' >>"$P_PROJ/scripts/git-stability/helper_mod.py"
  if fm_slot_primary_provisioner "$P_PROJ" 2>/dev/null; then fail 'a primary clone whose imported module differs from the tip was accepted'; fi
  pass "primary provisioner: a forged cached module does not run, a substituted export file is detected, a locally changed module is refused"
}

test_old_copy_preflight_asks_the_provisioner_that_would_really_run() {
  local out rc
  make_primary primary-preflight
  git -C "$P_PROJ" "${GITID[@]}" commit -q --allow-empty -m second
  git clone --quiet --bare "$P_PROJ" "$P_DIR/origin.git"
  git -C "$P_PROJ" remote add origin "file://$P_DIR/origin.git"
  git -C "$P_PROJ" fetch --quiet origin
  # the assigned copy predates the provisioner: it sits at a commit that has no scripts directory
  printf 'x\n' >"$P_PROJ/README.md"
  git -C "$P_PROJ" add README.md
  git -C "$P_PROJ" "${GITID[@]}" commit -qm 'readme'
  git -C "$P_PROJ" push -q origin main
  git -C "$P_PROJ" fetch -q origin
  git -C "$P_PROJ" worktree add --quiet -b fm/t "$P_DIR/copy" origin/main
  git -C "$P_DIR/copy" rm -rq scripts
  git -C "$P_DIR/copy" "${GITID[@]}" commit -qm 'old copy has no provisioner'
  git -C "$P_DIR/copy" update-ref refs/remotes/origin/main "$(git -C "$P_DIR/copy" rev-parse HEAD)"
  printf 'worktree=%s\nproject=%s\nkind=ship\n' "$P_DIR/copy" "$P_PROJ" >"$P_DIR/t.meta"
  [ ! -e "$P_DIR/copy/scripts/git-stability/provision_existing_slot.py" ] || fail 'the fixture copy still has the provisioner'
  out=$(fm_slot_foresee_refusals "$P_PROJ" "$P_DIR/copy" t fm/t "$P_DIR/t.meta" README.md 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "a clean old copy was refused by the preflight: $out"
  # the provisioner that would run reports a manifest collision through its read-only check
  python3 - "$P_PROJ/scripts/git-stability/provision_existing_slot.py" <<'PY'
import sys
p = sys.argv[1]
open(p, "w").write('import sys\nif "--check-manifest-only" in sys.argv:\n    print("{\\"state\\": \\"BLOCKED\\", \\"reason\\": \\"manifest_exists\\"}")\n')
PY
  git -C "$P_PROJ" "${GITID[@]}" commit -qam 'provisioner reports a collision'
  git -C "$P_PROJ" branch -f main HEAD 2>/dev/null || true
  out=$(fm_slot_foresee_refusals "$P_PROJ" "$P_DIR/copy" t fm/t "$P_DIR/t.meta" README.md 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "an old copy with a manifest collision passed the preflight: $out"
  assert_contains "$out" manifest_exists 'the collision was not named by the preflight'
  pass "preflight: an old copy is judged by the primary provisioner's read-only check, collision refused, clean admitted"
}

# A refusal on the second adopt check, after the launch wiring and the record were written, says so; the first check does not.
test_a_second_adoption_refusal_says_the_wiring_and_record_were_written() {
  local out rc
  make_world second-check
  rm -f "$W_MANIFEST"
  out=$(FM_SLOT_ADOPT_WIRED=1 adopt); rc=$?
  [ "$rc" -ne 0 ] || fail "a missing manifest was adopted at the second check: $out"
  assert_contains "$out" manifest_missing 'the second-check refusal did not name the reason'
  assert_contains "$out" 'already written' 'the second-check refusal did not say the wiring and record were already written'
  case "$out" in *'no manifest, scope, record or copy was changed'*) fail "the second-check refusal claims nothing was written: $out" ;; esac
  out=$(adopt); rc=$?
  [ "$rc" -ne 0 ] || fail "a missing manifest was adopted at the first check: $out"
  assert_contains "$out" 'no manifest, scope, record or copy was changed' 'the first-check refusal text changed'
  pass "adopt check: a refusal after the wiring and record were written says so; the first-check refusal keeps its text"
}

# A provision refused after the primary clone's verified export was made leaves no export or bytecode directory behind.
test_a_refused_provision_leaves_no_export_directory() {
  local out rc tmpd
  make_primary provision-cleanup
  git -C "$P_PROJ" worktree add --quiet -b fm/t "$P_DIR/copy" HEAD
  git -C "$P_DIR/copy" rm -rq scripts
  git -C "$P_DIR/copy" "${GITID[@]}" commit -qm 'old copy has no provisioner'
  tmpd=$P_DIR/tmp
  mkdir -p "$tmpd"
  out=$(TMPDIR="$tmpd" FM_SLOT_PRIMARY_PROVISIONER=1 fm_slot_provision true "$P_PROJ" "$P_DIR/copy" t 'bad..branch' "$P_DIR/report.json" '' '' README.md 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a provision with an invalid branch was accepted: $out"
  [ -z "$(ls -A "$tmpd")" ] || fail "a refused provision left temp directories: $(ls -A "$tmpd")"
  pass "provision: a refused provision after the verified export leaves no export or bytecode directory"
}

# D4(c): the recovery of a refused first provisioning keeps its prior behavior: it never takes the primary clone's
# provisioner for a prepared copy that lacks the script, while every other relaunch may.
test_a_refused_first_provisioning_recovery_never_takes_the_primary_provisioner() {
  local out rc
  make_primary recovery-route
  git -C "$P_PROJ" worktree add --quiet -b fm/t "$P_DIR/copy" HEAD
  git -C "$P_DIR/copy" rm -rq scripts
  git -C "$P_DIR/copy" "${GITID[@]}" commit -qm 'prepared copy has no provisioner'
  printf 'kind=ship\nrecovery=slot-provision-refused\n' >"$P_DIR/recovery.meta"
  printf 'kind=ship\n' >"$P_DIR/ordinary.meta"
  fm_slot_primary_route_allowed "$P_DIR/ordinary.meta" || fail 'an ordinary relaunch was denied the primary provisioner route'
  if fm_slot_primary_route_allowed "$P_DIR/recovery.meta"; then fail 'the recovery of a refused first provisioning was allowed the primary provisioner route'; fi
  # the flag fm-spawn sets from that answer: the recovery refuses the missing copy-local script as before
  out=$(FM_SLOT_PRIMARY_PROVISIONER=0 fm_slot_provision true "$P_PROJ" "$P_DIR/copy" t fm/t "$P_DIR/report.json" '' '' README.md 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a recovery without the route was admitted: $out"
  assert_contains "$out" 'slot provisioner is missing from assigned copy' 'the recovery did not refuse the missing copy-local script'
  # the paired control: the route flag set for an ordinary relaunch gets past that check
  out=$(FM_SLOT_PRIMARY_PROVISIONER=1 fm_slot_provision true "$P_PROJ" "$P_DIR/copy" t fm/t "$P_DIR/report.json" '' '' README.md 2>&1) || true
  case "$out" in *'missing from assigned copy'*) fail "the ordinary route was refused for the missing script: $out" ;; esac
  pass "provision: a refused-first-provisioning recovery refuses the missing copy-local provisioner; an ordinary relaunch takes the primary one"
}

# D8: a pinned provisioner without the read-only manifest check still has its collision named before the stop, from the
# two record paths its own writer uses; a provisioner with a same-owner arm is not foreseen, and a clean copy is admitted.
test_a_pinned_provisioner_without_the_check_option_still_has_its_collision_named() {
  local out rc digest
  make_primary pinned-preflight
  git clone --quiet --bare "$P_PROJ" "$P_DIR/origin.git"
  git -C "$P_PROJ" remote add origin "file://$P_DIR/origin.git"
  printf 'x\n' >"$P_PROJ/README.md"
  git -C "$P_PROJ" add README.md
  git -C "$P_PROJ" "${GITID[@]}" commit -qm readme
  # the pinned provisioner: create-only, no read-only check, no same-owner arm
  printf 'import sys\nprint("create-only")\n' >"$P_PROJ/scripts/git-stability/provision_existing_slot.py"
  git -C "$P_PROJ" "${GITID[@]}" commit -qam 'pinned create-only provisioner'
  git -C "$P_PROJ" push -q origin main
  git -C "$P_PROJ" fetch -q origin
  git -C "$P_PROJ" worktree add --quiet -b fm/t "$P_DIR/copy" origin/main
  git -C "$P_DIR/copy" rm -rq scripts
  git -C "$P_DIR/copy" "${GITID[@]}" commit -qm 'old copy has no provisioner'
  git -C "$P_DIR/copy" update-ref refs/remotes/origin/main "$(git -C "$P_DIR/copy" rev-parse HEAD)"
  printf 'worktree=%s\nproject=%s\nkind=ship\n' "$P_DIR/copy" "$P_PROJ" >"$P_DIR/t.meta"
  mkdir -p "$P_DIR/durable" "$P_DIR/hookstate/worktree-lifecycle"
  digest=$(python3 -c 'import hashlib,os,sys; print(hashlib.sha256(os.path.realpath(sys.argv[1]).encode()).hexdigest()[:16])' "$P_DIR/copy")
  export WORKTREE_LIFECYCLE_STORE_DIR="$P_DIR/durable" CODEX_HOOK_STATE_DIR="$P_DIR/hookstate"
  out=$(fm_slot_foresee_refusals "$P_PROJ" "$P_DIR/copy" t fm/t "$P_DIR/t.meta" README.md 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "a clean old copy with no record was refused: $out"
  printf '{}' >"$P_DIR/durable/$digest.json"
  out=$(fm_slot_foresee_refusals "$P_PROJ" "$P_DIR/copy" t fm/t "$P_DIR/t.meta" README.md 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a durable collision passed the preflight of a provisioner without the check option: $out"
  assert_contains "$out" manifest_exists 'the durable collision was not named'
  assert_contains "$out" "\"manifest_path\": \"$P_DIR/durable/$digest.json\"" 'the collision file was not named in the provisioner form'
  rm -f "$P_DIR/durable/$digest.json"
  printf '{}' >"$P_DIR/hookstate/worktree-lifecycle/$digest.json"
  out=$(fm_slot_foresee_refusals "$P_PROJ" "$P_DIR/copy" t fm/t "$P_DIR/t.meta" README.md 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a legacy collision passed the preflight of a provisioner without the check option: $out"
  assert_contains "$out" manifest_exists 'the legacy collision was not named'
  # a provisioner with a same-owner arm may admit an identical declaration: not foreseen, the existing rollback stays
  printf 'import sys\ndef _same_owner_outcome():\n    pass\n' >"$P_PROJ/scripts/git-stability/provision_existing_slot.py"
  git -C "$P_PROJ" "${GITID[@]}" commit -qam 'provisioner with a same-owner arm'
  out=$(fm_slot_foresee_refusals "$P_PROJ" "$P_DIR/copy" t fm/t "$P_DIR/t.meta" README.md 2>&1); rc=$?
  unset WORKTREE_LIFECYCLE_STORE_DIR CODEX_HOOK_STATE_DIR
  [ "$rc" -eq 0 ] || fail "a provisioner with a same-owner arm was refused by guesswork: $out"
  pass "preflight: a pinned provisioner without the check option has a durable or legacy collision named before the stop; a same-owner provisioner is not guessed"
}

# D2: when a durable lifecycle record exists for the copy it is the authoritative one, the recorded pointer must name it,
# and an existing legacy record must agree with it on the identity fields; a differing shadowed record is refused by name.
test_a_shadowed_or_disagreeing_lifecycle_record_is_refused_by_name() {
  local out rc digest durable legacy
  make_world shadowed
  mkdir -p "$W_DIR/durable" "$W_DIR/hookstate/worktree-lifecycle"
  digest=$(python3 -c 'import hashlib,os,sys; print(hashlib.sha256(os.path.realpath(sys.argv[1]).encode()).hexdigest()[:16])' "$W_SLOT")
  durable="$W_DIR/durable/$digest.json"
  legacy="$W_DIR/hookstate/worktree-lifecycle/$digest.json"
  export WORKTREE_LIFECYCLE_STORE_DIR="$W_DIR/durable" CODEX_HOOK_STATE_DIR="$W_DIR/hookstate"
  point_at() { sed -i.bak "s|^slot_manifest=.*|slot_manifest=$1|" "$W_META" && rm -f "$W_META.bak"; }
  differing() { python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); m["owner_id"]="another-task"; m["branch"]="fm/another"; json.dump(m, open(sys.argv[2],"w"))' "$1" "$2"; }
  # a legacy pointer whose durable record names another owner and branch is the shadowed case
  cp "$W_MANIFEST" "$legacy"
  differing "$W_MANIFEST" "$durable"
  point_at "$legacy"
  out=$(adopt); rc=$?
  [ "$rc" -ne 0 ] || fail "a legacy pointer shadowed by a differing durable record was adopted: $out"
  assert_contains "$out" manifest_shadowed 'the shadowed pointer was not refused by name'
  # a durable pointer whose legacy record names another owner and branch is the disagreeing case
  cp "$W_MANIFEST" "$durable"
  differing "$W_MANIFEST" "$legacy"
  point_at "$durable"
  out=$(adopt); rc=$?
  [ "$rc" -ne 0 ] || fail "a durable pointer whose legacy record disagrees was adopted: $out"
  assert_contains "$out" manifest_records_disagree 'the disagreeing legacy record was not refused by name'
  # F5: two records that differ only in a creation timestamp (its formatting) are the same admission, not a disagreement
  python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); m["created_at_iso"]="2026-11-01T10:00:00Z"; json.dump(m, open(sys.argv[2],"w"))' "$W_MANIFEST" "$durable"
  python3 -c 'import json,sys; m=json.load(open(sys.argv[1])); m["created_at_iso"]="2026-11-01T10:00:00.000000+00:00"; json.dump(m, open(sys.argv[2],"w"))' "$W_MANIFEST" "$legacy"
  out=$(adopt); rc=$?
  [ "$rc" -eq 0 ] || fail "records that differ only in a timestamp's formatting were refused: $out"
  # controls: the durable pointer with an identical legacy record, and the durable pointer alone, are admitted
  cp "$W_MANIFEST" "$durable"
  cp "$W_MANIFEST" "$legacy"
  out=$(adopt); rc=$?
  [ "$rc" -eq 0 ] || fail "a durable pointer with an agreeing legacy record was refused: $out"
  rm -f "$legacy"
  out=$(adopt); rc=$?
  unset WORKTREE_LIFECYCLE_STORE_DIR CODEX_HOOK_STATE_DIR
  [ "$rc" -eq 0 ] || fail "a durable pointer alone was refused: $out"
  pass "adoption: a shadowed legacy pointer and a disagreeing legacy record are refused by name; the durable pointer, alone or with an agreeing legacy record, is admitted"
}

# D7 (e): the no-manifest route asks the adoption's custody owner before it provisions (fm-control.sh before the stop,
# fm-spawn.sh before the provisioner and before delivery): a clean copy another task's record names is refused by name.
test_the_no_manifest_route_consults_copy_custody() {
  local out rc
  make_primary noman-custody
  git clone --quiet --bare "$P_PROJ" "$P_DIR/origin.git"
  git -C "$P_PROJ" remote add origin "file://$P_DIR/origin.git"
  git -C "$P_PROJ" fetch --quiet origin
  git -C "$P_PROJ" worktree add --quiet -b fm/t "$P_DIR/copy" origin/main
  git -C "$P_DIR/copy" rm -rq scripts
  git -C "$P_DIR/copy" "${GITID[@]}" commit -qm 'old copy has no provisioner'
  git -C "$P_DIR/copy" update-ref refs/remotes/origin/main "$(git -C "$P_DIR/copy" rev-parse HEAD)"
  mkdir -p "$P_DIR/home/state" "$P_DIR/home/data"
  export FM_HOME="$P_DIR/home"
  printf 'worktree=%s\nproject=%s\nkind=ship\n' "$P_DIR/copy" "$P_PROJ" >"$P_DIR/home/state/t.meta"
  out=$(fm_slot_provision_custody "$P_PROJ" "$P_DIR/copy" t "$P_DIR/home/state/t.meta" "$P_DIR/home/state" 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "the own copy was refused by the custody consult: $out"
  # a paused task's record that names the same copy, with no lifecycle manifest anywhere
  printf 'worktree=%s\nproject=%s\nkind=ship\n' "$P_DIR/copy" "$P_PROJ" >"$P_DIR/home/state/other.meta"
  out=$(fm_slot_provision_custody "$P_PROJ" "$P_DIR/copy" t "$P_DIR/home/state/t.meta" "$P_DIR/home/state" 2>&1); rc=$?
  [ "$rc" -ne 0 ] || fail "a clean copy another task's record names reached the provisioner: $out"
  assert_contains "$out" 'slot provisioning refused: custody_other_record' 'the foreign holder was not refused by name on the provisioning route'
  rm -f "$P_DIR/home/state/other.meta"
  out=$(fm_slot_provision_custody "$P_PROJ" "$P_DIR/copy" t "$P_DIR/home/state/t.meta" "$P_DIR/home/state" 2>&1); rc=$?
  [ "$rc" -eq 0 ] || fail "the own copy was refused by the spawn-side custody consult: $out"
  pass "no-manifest route: a clean copy another task's record names is refused by name before provisioning; the own copy is admitted"
}

# D3: a tracked out-of-scope file marked assume-unchanged and then deleted is the task's own drift that status cannot show;
# a skip-worktree path that is absent (sparse checkout) is not a difference.
test_a_hidden_deletion_is_task_drift_and_a_sparse_absence_is_not() {
  local out
  make_world drift-hidden-delete
  git -C "$W_SLOT" update-ref refs/remotes/origin/main "$W_BASE"
  git -C "$W_SLOT" update-index --assume-unchanged docs/y.txt
  rm "$W_SLOT/docs/y.txt"
  [ -z "$(git -C "$W_SLOT" status --porcelain)" ] || fail 'the fixture is not hidden from status'
  out=$(drift)
  assert_contains "$out" 'drift: proven docs/y.txt' 'the hidden deletion was omitted from the drift report'
  # control: the same absence under skip-worktree is what a sparse checkout leaves on purpose
  make_world drift-sparse-absent
  git -C "$W_SLOT" update-ref refs/remotes/origin/main "$W_BASE"
  git -C "$W_SLOT" update-index --skip-worktree docs/y.txt
  rm "$W_SLOT/docs/y.txt"
  out=$(drift)
  case "$out" in *docs/y.txt*) fail "a sparse-checkout absence was listed as the task's drift: $out" ;; esac
  pass "drift: a deleted assume-unchanged tracked path is listed; an absent skip-worktree path is not"
}

# D3 R3 (Main 3659): a path that reaches HEAD only through a merged side branch, such as another task's branch, is listed
# uncertain, never proven; the task's own commit stays proven.
test_a_path_that_arrives_only_through_a_merged_peer_branch_is_uncertain_not_proven() {
  local out
  make_world drift-peer
  git -C "$W_SLOT" checkout -q -b peer "$W_BASE"
  printf 'peer\n' >"$W_SLOT/docs/peer.txt"
  git -C "$W_SLOT" add docs/peer.txt
  git -C "$W_SLOT" "${GITID[@]}" commit -qm 'peer task work'
  git -C "$W_SLOT" checkout -q fm/t
  printf 'own\n' >"$W_SLOT/docs/own.txt"
  git -C "$W_SLOT" add docs/own.txt
  git -C "$W_SLOT" "${GITID[@]}" commit -qm 'own out-of-scope work'
  git -C "$W_SLOT" "${GITID[@]}" merge -q --no-ff -m 'merge the peer branch' peer
  out=$(drift)
  assert_contains "$out" 'drift: proven docs/own.txt' "the task's own commit lost its proven label"
  assert_contains "$out" 'drift: uncertain docs/peer.txt' 'the merged peer path was not listed uncertain'
  case "$out" in *'proven docs/peer.txt'*) fail "a merged peer branch's path was labelled proven as the task's own: $out" ;; esac
  pass "drift: a path that arrives only through a merged peer branch is uncertain; the task's own commit stays proven"
}

# D3 (Main 3659): the launch artifacts Firstmate itself wrote, named by state/<id>.wiring-sha, are not the task's drift; a
# path the task really changed still is.
test_firstmate_written_wiring_is_not_reported_as_drift() {
  local out exclude
  make_world drift-wiring
  mkdir -p "$W_SLOT/.claude"
  printf '{}\n' >"$W_SLOT/.claude/settings.local.json"
  exclude=$(git -C "$W_SLOT" rev-parse --path-format=absolute --git-path info/exclude)
  mkdir -p "$(dirname "$exclude")"
  printf '.claude/\n' >>"$exclude"
  printf 'real\n' >"$W_SLOT/docs/real.txt"
  out=$(drift)
  assert_contains "$out" '.claude' 'the fixture is vacuous: the ignored wiring is not reported without its record'
  printf 'abc:100000:600 .claude/settings.local.json merged\n' >"$W_STATE/t.wiring-sha"
  out=$(STATE=$W_STATE drift)
  case "$out" in *.claude*) fail "recorded Firstmate wiring was reported as the task's drift: $out" ;; esac
  assert_contains "$out" 'drift: proven docs/real.txt' "the task's real untracked change disappeared from the report"
  pass "drift: wiring recorded in state/<id>.wiring-sha is not listed; the task's own change still is"
}

# An adopted relaunch keeps a worker-edited launch artifact as <recorded path>.fm-kept.<time>.<n> beside the fresh wiring;
# that kept copy is Firstmate's, so it is not the task's drift either.
test_a_kept_copy_of_recorded_wiring_is_not_reported_as_drift() {
  local out exclude
  make_world drift-kept
  mkdir -p "$W_SLOT/.claude"
  printf '{}\n' >"$W_SLOT/.claude/settings.local.json"
  printf '{"edited":1}\n' >"$W_SLOT/.claude/settings.local.json.fm-kept.1795.0"
  exclude=$(git -C "$W_SLOT" rev-parse --path-format=absolute --git-path info/exclude)
  mkdir -p "$(dirname "$exclude")"
  printf '.claude/settings.local.json\n.claude/settings.local.json.fm-kept.*\n' >>"$exclude"
  printf 'abc:100000:600 .claude/settings.local.json merged\n' >"$W_STATE/t.wiring-sha"
  out=$(STATE=$W_STATE drift)
  assert_contains "$out" 'no out-of-scope path changed' "Firstmate's kept copy of recorded wiring was reported as drift: $out"
  case "$out" in *fm-kept*) fail "the kept copy was listed as the task's drift: $out" ;; esac
  printf '{}\n' >"$W_SLOT/.claude/other.json"
  printf '.claude/other.json\n' >>"$exclude"
  out=$(STATE=$W_STATE drift)
  assert_contains "$out" 'drift: uncertain,ignored .claude/other.json' 'an unrecorded ignored file beside the kept copy disappeared from the report'
  pass "drift: a .fm-kept.<time>.<n> copy of recorded wiring is not listed; an unrecorded ignored file still is"
}

# The report on a copy with many git-ignored generated paths: every proven path is printed in full, the uncertain,ignored
# group past the bounded sample is counted and named in a `sampled:` line, and the complete report is written to
# STATE/<id>.drift-report.txt (mode 600, replaced by every successful write). With no STATE the complete report is
# printed, and it is line for line what the file holds.
test_many_ignored_paths_print_a_sample_and_write_the_complete_report() {
  local out full file i exclude
  make_world drift-many-ignored
  exclude=$(git -C "$W_SLOT" rev-parse --path-format=absolute --git-path info/exclude)
  mkdir -p "$(dirname "$exclude")" "$W_SLOT/build"
  printf 'build/\n*.log\n' >>"$exclude"
  for i in $(seq 1 30); do printf 'x\n' >"$W_SLOT/build/gen-$i.o"; done
  for i in $(seq 1 5); do printf 'x\n' >"$W_SLOT/run-$i.log"; done
  printf 'own\n' >"$W_SLOT/docs/own.txt"
  file=$W_STATE/t.drift-report.txt
  full=$(STATE='' drift)
  assert_contains "$full" 'relaunch drift report for t: 36 out-of-scope path(s)' 'the report did not count every path'
  [ "$(printf '%s\n' "$full" | grep -c '^  drift: uncertain,ignored ')" = 35 ] || fail "with no STATE the complete list was not printed: $full"
  [ ! -e "$file" ] || fail 'a report file was written with no STATE'
  assert_not_contains "$full" 'sampled:' 'a report with no STATE was sampled'
  out=$(STATE=$W_STATE drift)
  assert_contains "$out" 'drift: proven docs/own.txt' 'the proven path was not printed in full'
  [ "$(printf '%s\n' "$out" | grep -c '^  drift: uncertain,ignored ')" = 20 ] || fail "the stderr sample is not bounded at 20: $out"
  assert_contains "$out" "  sampled: 35 uncertain,ignored path(s); the first 20 are shown in this report, and every path of this report is listed in $file" 'the sample line did not count the group and name the file'
  assert_contains "$out" '  a relaunch is not a new scope declaration' 'the closing line was lost'
  [ -f "$file" ] || fail 'the complete report file was not written'
  # python3 reads the mode the same way on macOS and Linux (BSD and GNU stat disagree on -f)
  [ "$(python3 -c 'import os, sys; print("%o" % (os.stat(sys.argv[1]).st_mode & 0o777))' "$file")" = 600 ] || fail 'the report file is not mode 600'
  [ "$(cat "$file")" = "$full" ] || fail "the report file is not the complete report: $(diff <(printf '%s\n' "$full") "$file")"
  # every printed line is a line of the complete report, apart from the sample line
  ! grep -qvxF -f "$file" < <(printf '%s\n' "$out" | grep -v '^  sampled: ') || fail "stderr printed a line the file does not hold: $out"
  # the file is replaced on the next run, never left stale
  rm -rf "$W_SLOT/build"
  out=$(STATE=$W_STATE drift)
  assert_not_contains "$out" 'sampled:' 'a short ignored group was sampled'
  [ "$(cat "$file")" = "$out" ] || fail "the report file was not replaced by the next run: $(cat "$file")"
  # a report path that cannot be written prints the complete report
  rm -f "$file"
  mkdir "$file"
  for i in $(seq 1 30); do printf 'x\n' >"$W_SLOT/gen-$i.log"; done
  out=$(STATE=$W_STATE drift)
  assert_not_contains "$out" 'sampled:' 'a report whose file could not be written was sampled'
  [ "$(printf '%s\n' "$out" | grep -c '^  drift: uncertain,ignored ')" = 35 ] || fail "an unwritable report file did not print the complete list: $out"
  pass "drift: many ignored paths print every proven path, a bounded counted sample and the file holding the complete report"
}

# A write that fails after mktemp, here an mv that fails after the temp was replaced by a directory, leaves a temp that
# rm -f cannot remove. The callers run under set -e, so that failed removal must not end them: the complete report is
# printed and nothing claims a written file.
test_an_unremovable_temp_after_a_failed_write_still_prints_the_complete_report() {
  local out rc i exclude shim left
  make_world drift-unremovable-temp
  exclude=$(git -C "$W_SLOT" rev-parse --path-format=absolute --git-path info/exclude)
  mkdir -p "$(dirname "$exclude")"
  printf '*.log\n' >>"$exclude"
  for i in $(seq 1 25); do printf 'x\n' >"$W_SLOT/gen-$i.log"; done
  printf 'own\n' >"$W_SLOT/docs/own.txt"
  shim=$W_DIR/shim
  mkdir -p "$shim"
  # The report moves its temp with `mv -f -- <temp> <file>`; this mv turns the temp into a directory and fails.
  cat >"$shim/mv" <<'SH'
#!/bin/sh
[ "$1 $2" = '-f --' ] || exit 2
rm -f -- "$3" && mkdir -- "$3"
exit 1
SH
  chmod +x "$shim/mv"
  out=$(set -e; PATH="$shim:$PATH" drift); rc=$?
  left=$(cd "$W_STATE" && find . -maxdepth 1 -type d -name '.t.drift-report.??????' | sed 's|^\./||')
  [ -n "$left" ] || fail "the fixture is vacuous: no unremovable temp was left behind: $(ls -A "$W_STATE")"
  [ "$rc" -eq 0 ] || fail "an unremovable temp after a failed write ended the report under set -e (exit $rc): $out"
  assert_contains "$out" 'relaunch drift report for t: 26 out-of-scope path(s)' 'the complete report header was not printed'
  assert_contains "$out" 'drift: proven docs/own.txt' 'the proven path was not printed'
  [ "$(printf '%s\n' "$out" | grep -c '^  drift: uncertain,ignored ')" = 25 ] || fail "the complete ignored list was not printed: $out"
  assert_contains "$out" '  a relaunch is not a new scope declaration' 'the closing line was lost'
  assert_not_contains "$out" 'sampled:' 'a report whose write failed pointed at a file'
  [ ! -e "$W_STATE/t.drift-report.txt" ] || fail 'a failed write left a report file'
  pass "drift: a temp that cannot be removed after a failed write leaves the report going under set -e, printed in full"
}

# fm_drift_escape <path>: the path on one line in the form the report header documents: a backslash doubled, and any
# byte outside printable ASCII (a newline among them) written as a backslash, x and two hex digits.
fm_drift_escape() {
  python3 -c '
import os, sys
out = []
for byte in os.fsencode(sys.argv[1]):
    if byte == 0x5C:
        out.append("\\\\")
    elif 0x20 <= byte < 0x7F:
        out.append(chr(byte))
    else:
        out.append("\\x%02x" % byte)
print("".join(out))' "$1"
}

# fm_drift_flagged_oracle <copy>: the flagged (assume-unchanged or skip-worktree) paths whose existence, type, mode or
# bytes differ, decided one path at a time with one ls-files and one hash-object each, one path per line as the report
# prints it (fm_drift_escape), sorted.
# It reads each path's own index entry by exact name (:(literal)), as the report does, so a name git would read as a
# pathspec (one holding *, ?, [ or \, or starting with :) is judged by its own entry; the per-path report before the
# batch passed the name as a pathspec, so it could judge it by another entry the pattern matched or skip it entirely.
fm_drift_flagged_oracle() {
  local copy=$1 tag path entry mode want have
  git -C "$copy" ls-files -v -z | while IFS= read -r -d '' entry; do
    tag=${entry:0:1} path=${entry:2}
    case "$tag" in [[:lower:]]|S) ;; *) continue ;; esac
    if [ ! -e "$copy/$path" ] && [ ! -L "$copy/$path" ]; then
      case "$tag" in s) ;; [[:lower:]]) fm_drift_escape "$path" ;; esac
      continue
    fi
    entry=$(git -C "$copy" ls-files -s -- ":(literal)$path")
    mode=${entry%% *} want=${entry#* } want=${want%% *}
    if [ -L "$copy/$path" ]; then
      have=$(printf '%s' "$(readlink "$copy/$path")" | git -C "$copy" hash-object --stdin)
      [ "$mode" = 120000 ] && [ "$have" = "$want" ] || fm_drift_escape "$path"
    elif [ ! -f "$copy/$path" ]; then
      fm_drift_escape "$path"
    else
      have=$(git -C "$copy" hash-object -- "$path")
      if [ -x "$copy/$path" ]; then [ "$mode" = 100755 ] || have=; else [ "$mode" = 100644 ] || have=; fi
      [ "$have" = "$want" ] || fm_drift_escape "$path"
    fi
  done | LC_ALL=C sort
}

# fm_drift_flagged_world <name>: a copy whose tracked paths are hidden from status by assume-unchanged or skip-worktree:
# changed bytes, an exec-bit flip, a file turned into a directory, a symlink retarget and a symlink turned into a file,
# and changed names holding a space, a newline, a backslash or a leading dash; unchanged bytes, unchanged names holding
# a space, a newline or a backslash, a checkout's own line-ending conversion and a sparse absence beside them. Sets
# FM_DRIFT_FLAGGED_EXPECTED to the changed paths as the report writes them (a newline as \x0a, a backslash doubled),
# sorted.
fm_drift_flagged_world() {
  local f nl=$'docs/new\nline.txt'
  make_world "$1"
  for f in au-bytes au-same au-exec sw-bytes sw-same sw-dir crlf-same crlf-changed sw-gone; do
    printf 'line one\nline two\n' >"$W_PROJ/docs/$f.txt"
  done
  printf 'quoted\n' >"$W_PROJ/\"quoted.txt"
  printf 'star\n' >"$W_PROJ/docs/g*x"
  printf 'bang, other bytes\n' >"$W_PROJ/docs/g!x"
  printf 'colon\n' >"$W_PROJ/:colon.txt"
  printf 'dash\n' >"$W_PROJ/-dash.txt"
  # A space, a newline and a backslash in a name, each once changed and once unchanged.
  for f in 'docs/sp ace' 'docs/sp same' $'docs/new\nline' $'docs/new\nsame' 'docs/back\slash' 'docs/back\same'; do
    printf 'unusual name\n' >"$W_PROJ/$f.txt"
  done
  ln -s target-one "$W_PROJ/docs/link-retarget"
  ln -s target-two "$W_PROJ/docs/link-to-file"
  printf 'docs/crlf-*.txt text eol=crlf\n' >"$W_PROJ/.gitattributes"
  git -C "$W_PROJ" add -A
  git -C "$W_PROJ" "${GITID[@]}" commit -qm 'flagged fixture'
  git -C "$W_SLOT" "${GITID[@]}" merge -q --ff-only main
  W_BASE=$(git -C "$W_SLOT" rev-parse HEAD)
  git -C "$W_SLOT" update-ref refs/remotes/origin/main "$W_BASE"
  grep -q $'\r' "$W_SLOT/docs/crlf-same.txt" || fail 'the fixture is vacuous: checkout did not write CRLF line endings'
  git -C "$W_SLOT" update-index --assume-unchanged docs/au-bytes.txt docs/au-same.txt docs/au-exec.txt docs/link-retarget "$nl"
  git -C "$W_SLOT" update-index --skip-worktree docs/sw-bytes.txt docs/sw-same.txt docs/sw-dir.txt docs/crlf-same.txt \
    docs/crlf-changed.txt docs/sw-gone.txt docs/link-to-file '"quoted.txt' 'docs/g*x' :colon.txt ./-dash.txt \
    'docs/sp ace.txt' 'docs/sp same.txt' $'docs/new\nsame.txt' 'docs/back\slash.txt' 'docs/back\same.txt'
  [ "$(git -C "$W_SLOT" ls-files -s -- 'docs/g*x' | head -n 1 | cut -f 2)" = 'docs/g!x' ] \
    || fail 'the fixture is vacuous: the docs/g*x pathspec does not match docs/g!x first'
  [ "$(git -C "$W_SLOT" ls-files -v -- ':(literal)docs/back\slash.txt' ':(literal)docs/back\same.txt' | grep -c '^S ')" = 2 ] \
    || fail 'the fixture is vacuous: the backslash names are not skip-worktree entries'
  printf 'line one\nline 2!!\n' >"$W_SLOT/docs/au-bytes.txt"
  printf 'line one\nline 2!!\n' >"$W_SLOT/docs/sw-bytes.txt"
  chmod +x "$W_SLOT/docs/au-exec.txt"
  rm "$W_SLOT/docs/sw-dir.txt" && mkdir "$W_SLOT/docs/sw-dir.txt"
  printf 'line one\r\nline 2!!\r\n' >"$W_SLOT/docs/crlf-changed.txt"
  rm "$W_SLOT/docs/sw-gone.txt"
  rm "$W_SLOT/docs/link-retarget" && ln -s target-new "$W_SLOT/docs/link-retarget"
  rm "$W_SLOT/docs/link-to-file" && printf 'target-two' >"$W_SLOT/docs/link-to-file"
  printf 'quoted, changed\n' >"$W_SLOT/\"quoted.txt"
  printf 'colon, changed\n' >"$W_SLOT/:colon.txt"
  printf 'dash, changed\n' >"$W_SLOT/-dash.txt"
  for f in 'docs/sp ace' "${nl%.txt}" 'docs/back\slash'; do printf 'unusual name, changed\n' >"$W_SLOT/$f.txt"; done
  [ -z "$(git -C "$W_SLOT" status --porcelain)" ] || fail "the fixture is not hidden from status: $(git -C "$W_SLOT" status --porcelain)"
  FM_DRIFT_FLAGGED_EXPECTED=$(printf '%s\n' '"quoted.txt' :colon.txt -dash.txt docs/au-bytes.txt docs/au-exec.txt \
    docs/crlf-changed.txt docs/link-retarget docs/link-to-file 'docs/new\x0aline.txt' 'docs/sp ace.txt' docs/sw-bytes.txt \
    docs/sw-dir.txt 'docs/back\\slash.txt' | LC_ALL=C sort)
}

fm_drift_flagged_reported() { printf '%s\n' "$1" | sed -n 's/^  drift: proven //p' | LC_ALL=C sort; }

# The hidden changes of fm_drift_flagged_world are listed and the rest are not. The batched check decides exactly what a
# per-path check decides, including for a path git reads specially on a line (a leading quote or a newline). A name git
# would read as a pathspec is judged by its own index entry: an unchanged docs/g*x is not listed although docs/g!x,
# which its pattern also matches and which sorts first, holds other bytes, and a changed :colon.txt is listed (git reads
# ":colon.txt" as the pathspec colon.txt, which matches no entry here, so a lookup by pathspec skipped it). A name with
# a space, a newline (which the batched hash cannot name on a line) or a backslash (which a pathspec reads as an escape)
# is judged by its own entry, and a changed one is printed on one line: a newline as \x0a, a backslash doubled.
test_hidden_flagged_path_changes_are_listed_exactly_as_a_per_path_check_decides() {
  local out reported
  fm_drift_flagged_world drift-flagged
  out=$(STATE='' drift)
  reported=$(fm_drift_flagged_reported "$out")
  assert_equals "$FM_DRIFT_FLAGGED_EXPECTED" "$reported" 'the hidden changes reported are not exactly the changed flagged paths'
  assert_equals "$(fm_drift_flagged_oracle "$W_SLOT")" "$reported" 'the report decided a flagged path differently from a per-path check'
  pass "drift: hidden flagged-path changes are listed exactly as a per-path check decides; unchanged and sparse paths are not"
}

# A batched `hash-object --stdin-paths` that fails, or that answers one line short, decides nothing: every path it was
# given is hashed again on its own, so the changed paths are still listed and the unchanged ones are not.
test_a_failed_or_short_batch_hash_still_lists_every_changed_flagged_path() {
  local mode out reported shim log real
  real=$(command -v git)
  for mode in fail short; do
    fm_drift_flagged_world "drift-flagged-batch-$mode"
    shim="$W_DIR/shim" log="$W_DIR/batch-calls.log"
    mkdir -p "$shim"
    : >"$log"
    cat >"$shim/git" <<SH
#!/bin/sh
for arg in "\$@"; do
  if [ "\$arg" = --stdin-paths ]; then
    printf x >>'$log'
    case $mode in
      fail) cat >/dev/null; exit 1 ;;
      short) '$real' "\$@" | sed '\$d'; exit 0 ;;
    esac
  fi
done
exec '$real' "\$@"
SH
    chmod +x "$shim/git"
    out=$(STATE='' PATH="$shim:$PATH" drift)
    [ -s "$log" ] || fail "the fixture is vacuous: the $mode batch hash was never run"
    reported=$(fm_drift_flagged_reported "$out")
    assert_equals "$FM_DRIFT_FLAGGED_EXPECTED" "$reported" "a $mode batch hash changed which flagged paths are listed"
  done
  pass "drift: a failed or one-line-short batch hash still lists exactly the changed flagged paths"
}

# fm_drift_git_calls <flagged-count>: builds a world whose docs/many holds that many skip-worktree files, every third
# one changed, and prints how many git processes one drift report starts there (a PATH shim counts them).
fm_drift_git_calls() {
  local n=$1 i shim real log
  make_world "drift-calls-$n"
  mkdir -p "$W_PROJ/docs/many"
  for i in $(seq 1 "$n"); do printf '%s\n' "$i" >"$W_PROJ/docs/many/f$i.txt"; done
  git -C "$W_PROJ" add -A
  git -C "$W_PROJ" "${GITID[@]}" commit -qm many
  git -C "$W_SLOT" "${GITID[@]}" merge -q --ff-only main
  W_BASE=$(git -C "$W_SLOT" rev-parse HEAD)
  git -C "$W_SLOT" update-ref refs/remotes/origin/main "$W_BASE"
  git -C "$W_SLOT" ls-files -z docs/many | xargs -0 git -C "$W_SLOT" update-index --skip-worktree
  for i in $(seq 3 3 "$n"); do printf 'changed\n' >"$W_SLOT/docs/many/f$i.txt"; done
  shim="$W_DIR/shim" log="$W_DIR/git-calls.log" real=$(command -v git)
  mkdir -p "$shim"
  printf '#!/bin/sh\nprintf x >>"%s"\nexec "%s" "$@"\n' "$log" "$real" >"$shim/git"
  chmod +x "$shim/git"
  : >"$log"
  out=$(PATH="$shim:$PATH" drift)
  [ "$(printf '%s\n' "$out" | grep -c '^  drift: proven docs/many/')" = "$((n / 3))" ] \
    || fail "the report did not list the $((n / 3)) changed flagged paths: $out"
  wc -c <"$log" | tr -d ' '
}

# The hidden flagged-path check reads the index once and hashes the working bytes in one batch, so the git processes
# one report starts do not grow with the number of flagged paths (a per-path check starts two for each).
test_the_flagged_path_check_starts_a_fixed_number_of_git_processes() {
  local few many out
  few=$(fm_drift_git_calls 6)
  many=$(fm_drift_git_calls 60)
  # a failure inside the counting helper reaches here as its message, not as a number
  case "$few$many" in *[!0-9]*|'') fail "the git process count could not be taken: $few $many" ;; esac
  [ "$few" -gt 0 ] || fail 'the fixture is vacuous: the git shim counted no process'
  [ "$many" -le "$((few + 2))" ] || fail "60 flagged paths started $many git processes where 6 started $few"
  pass "drift: the flagged-path check starts a fixed number of git processes ($few for 6 flagged paths, $many for 60)"
}

# A run killed between mktemp and mv leaves STATE/.<id>.drift-report.XXXXXX behind; the next write removes this id's own
# leftovers of that exact shape and nothing else. The cleanup control is 28643d484, the PR 437 branch commit that added
# the cleanup before a failed removal was made non-fatal: there this case fails at the set -e check. At PR 437's base
# 6b775a16 it fails earlier, because the report file does not exist yet, so that base is not a control for the cleanup.
test_a_killed_runs_leftover_temp_is_removed_by_the_next_write() {
  local out keep
  make_world drift-leftover
  printf 'own\n' >"$W_SLOT/docs/own.txt"
  printf 'stale\n' >"$W_STATE/.t.drift-report.Ab3xY9"
  printf 'stale\n' >"$W_STATE/.t.drift-report.zz00ZZ"
  for keep in .t.drift-report.Ab3xY9z .t.drift-report.Ab3x .t.drift-report.Ab3-Y9 .u.drift-report.Ab3xY9 .tt.drift-report.Ab3xY9 \
    t.drift-report.Ab3xY9; do
    printf 'keep\n' >"$W_STATE/$keep"
  done
  out=$(drift)
  assert_contains "$out" 'drift: proven docs/own.txt' 'the report did not run'
  [ -f "$W_STATE/t.drift-report.txt" ] || fail 'the report file was not written'
  [ ! -e "$W_STATE/.t.drift-report.Ab3xY9" ] || fail "a leftover temp of this id survived: $W_STATE/.t.drift-report.Ab3xY9"
  [ ! -e "$W_STATE/.t.drift-report.zz00ZZ" ] || fail "a leftover temp of this id survived: $W_STATE/.t.drift-report.zz00ZZ"
  for keep in .t.drift-report.Ab3xY9z .t.drift-report.Ab3x .t.drift-report.Ab3-Y9 .u.drift-report.Ab3xY9 .tt.drift-report.Ab3xY9 \
    t.drift-report.Ab3xY9; do
    [ -f "$W_STATE/$keep" ] || fail "a file that is not this id's leftover temp was removed: $keep"
  done
  assert_equals $'.t.drift-report.Ab3-Y9\n.t.drift-report.Ab3x\n.t.drift-report.Ab3xY9z' \
    "$(cd "$W_STATE" && find . -maxdepth 1 -name '.t.drift-report.*' | sed 's|^\./||' | LC_ALL=C sort)" 'the write left its own temp behind'
  # A leftover the cleanup cannot remove (here a directory of that shape) stays, and the write goes on: the callers run
  # under set -e, so a failed removal must not end them before the report is printed.
  mkdir "$W_STATE/.t.drift-report.dir123"
  printf 'stale\n' >"$W_STATE/.t.drift-report.Qq1234"
  out=$(set -e; drift); rc=$?
  [ "$rc" -eq 0 ] || fail "an unremovable leftover ended the report under set -e (exit $rc): $out"
  assert_contains "$out" 'drift: proven docs/own.txt' 'an unremovable leftover stopped the printed report'
  [ -d "$W_STATE/.t.drift-report.dir123" ] || fail "the unremovable leftover was not left in place: $W_STATE/.t.drift-report.dir123"
  [ ! -e "$W_STATE/.t.drift-report.Qq1234" ] || fail "a removable leftover beside it survived: $W_STATE/.t.drift-report.Qq1234"
  pass "drift: a killed run's leftover temp is removed by the next write; other ids and other names are kept; one that cannot be removed stays and the report goes on"
}

# B1 (exact-head read of 6acb4545): a governed task's own valid manifest is adopted. The record check must not overwrite
# the manifest verdict, so the repository root the adoption judged is the manifest's own repo root, not the word ok.
test_a_governed_tasks_own_manifest_is_adopted_with_the_manifest_repo_root() {
  local out rc want
  make_world adopt-own
  want=$(python3 -c 'import json,os,sys; print(os.path.realpath(json.load(open(sys.argv[1]))["repo_root"]))' "$W_MANIFEST")
  FM_SLOT_ADOPT_ROOT=
  fm_slot_adopt_check "$W_PROJ" "$W_SLOT" t fm/t "$W_META" "$W_STATE" >"$W_DIR/adopt.out" 2>&1; rc=$?
  out=$(cat "$W_DIR/adopt.out")
  [ "$rc" -eq 0 ] || fail "a governed task's own valid manifest was refused: $out"
  [ "${FM_SLOT_ADOPTED:-0}" = 1 ] || fail 'the own manifest was not marked adopted'
  [ "$FM_SLOT_ADOPT_ROOT" = "$want" ] || fail "the judged repository root is '$FM_SLOT_ADOPT_ROOT', not the manifest's '$want'"
  pass "adoption: a governed task's own valid manifest is adopted and the judged root is the manifest's repo root"
}

# B2 (exact-head read of 6acb4545): the record check fails closed. A pointer whose record store is not one of the stores this
# relaunch computes cannot be checked against the other record, so it is refused by name; the same pointer under the
# matching store configuration is adopted.
test_a_pointer_in_an_unknown_record_store_is_refused_and_a_known_one_adopted() {
  local out rc digest
  make_world store-unknown
  mkdir -p "$W_DIR/hookA/worktree-lifecycle" "$W_DIR/durableA" "$W_DIR/hookB" "$W_DIR/durableB"
  digest=$(python3 -c 'import hashlib,os,sys; print(hashlib.sha256(os.path.realpath(sys.argv[1]).encode()).hexdigest()[:16])' "$W_SLOT")
  cp "$W_MANIFEST" "$W_DIR/hookA/worktree-lifecycle/$digest.json"
  sed -i.bak "s|^slot_manifest=.*|slot_manifest=$W_DIR/hookA/worktree-lifecycle/$digest.json|" "$W_META" && rm -f "$W_META.bak"
  # the relaunch runs under another store configuration than the one the legacy pointer was written under
  out=$(WORKTREE_LIFECYCLE_STORE_DIR="$W_DIR/durableB" CODEX_HOOK_STATE_DIR="$W_DIR/hookB" adopt); rc=$?
  [ "$rc" -ne 0 ] || fail "a pointer in a record store this relaunch does not compute was adopted: $out"
  assert_contains "$out" manifest_store_unknown 'the unknown record store was not refused by name'
  # the same pointer under the matching configuration is adopted
  out=$(WORKTREE_LIFECYCLE_STORE_DIR="$W_DIR/durableA" CODEX_HOOK_STATE_DIR="$W_DIR/hookA" adopt); rc=$?
  [ "$rc" -eq 0 ] || fail "the same pointer under the matching store configuration was refused: $out"
  pass "adoption: a pointer in a record store the relaunch does not compute is refused by name; the same pointer under the matching stores is adopted"
}

# fm_slot_rerecord_verdict is the read-only replay of rerecord-slot's three content verdicts against a renewed manifest:
# a forward-merged branch whose renewal adds the directory of a new file is admitted with its labels, and a renewal that
# adds an untouched tracked file, or keeps a base that is no longer the merge-base, is refused by name. Nothing is written.
test_the_rerecord_replay_verdict_judges_a_renewed_manifest() {
  local m1 out rc
  make_world rerecord-replay
  mkdir -p "$W_PROJ/lib"
  printf 'a\n' >"$W_PROJ/lib/a.txt"
  printf 'doc2\n' >"$W_PROJ/docs/y.txt"
  git -C "$W_PROJ" add -A
  git -C "$W_PROJ" "${GITID[@]}" commit -qm 'main M1'
  git -C "$W_PROJ" push --quiet origin main
  git -C "$W_PROJ" fetch --quiet origin
  m1=$(git -C "$W_PROJ" rev-parse HEAD)
  printf 'owned2\n' >"$W_SLOT/src/a.txt"
  git -C "$W_SLOT" "${GITID[@]}" commit -qam 'own change'
  git -C "$W_SLOT" "${GITID[@]}" merge -q --no-edit origin/main
  mkdir -p "$W_SLOT/lib"
  printf 'new\n' >"$W_SLOT/lib/new.txt"
  git -C "$W_SLOT" add -A
  git -C "$W_SLOT" "${GITID[@]}" commit -qm 'new lib file'
  renew() { # <base> <owned-path>...
    python3 - "$W_MANIFEST" "$1" "${@:2}" <<'PY2'
import json, sys
path, base = sys.argv[1:3]
record = json.load(open(path))
record.update(base_sha=base, base_ref="origin/main", owned_paths=sys.argv[3:])
json.dump(record, open(path, "w"))
PY2
  }
  renew "$m1" src lib
  out=$(fm_slot_rerecord_verdict "$W_MANIFEST" "$W_SLOT" "$W_PROJ" t fm/t "$W_BASE" src)
  [ "$(printf '%s\n' "$out" | head -n 1)" = ok ] || fail "the forward-merged renewal was refused: $out"
  assert_contains "$out" 'added_scope=lib rule=c' 'the new directory was not admitted by rule (c)'
  assert_contains "$out" 'scope_split=prior:1 changed:0 ancestor:1' 'the scope split is wrong'
  renew "$m1" src lib docs
  out=$(fm_slot_rerecord_verdict "$W_MANIFEST" "$W_SLOT" "$W_PROJ" t fm/t "$W_BASE" src)
  assert_contains "$out" 'scope_entry_not_own_work' 'an untouched tracked directory was admitted'
  renew "$W_BASE" src lib
  out=$(fm_slot_rerecord_verdict "$W_MANIFEST" "$W_SLOT" "$W_PROJ" t fm/t "$W_BASE" src)
  assert_contains "$out" 'base_not_merge_base' 'a base that is no longer the merge-base was admitted'
  # A copy whose own line or uncommitted set cannot be read is refused by name, never reported ok with every added entry
  # labelled side-branch. The copy is made unreadable to git only for the one read under test.
  renew "$m1" src lib
  # shellcheck disable=SC2329 # stub invoked indirectly by fm_slot_rerecord_verdict
  out=$(fm_slot_own_line_paths() { return 1; }; fm_slot_rerecord_verdict "$W_MANIFEST" "$W_SLOT" "$W_PROJ" t fm/t "$W_BASE" src); rc=$?
  [ "$rc" -ne 0 ] || fail "an unreadable own line still exited 0: $out"
  [ "$out" = "scope_entry_not_own_work"$'\t'"the task's own first-parent line could not be read from the copy, so no entry can be attributed" ] \
    || fail "an unreadable own line was not refused by name: $out"
  # shellcheck disable=SC2329 # stub invoked indirectly by fm_slot_rerecord_verdict
  out=$(fm_slot_rerecord_uncommitted_paths() { return 1; }; fm_slot_rerecord_verdict "$W_MANIFEST" "$W_SLOT" "$W_PROJ" t fm/t "$W_BASE" src); rc=$?
  [ "$rc" -ne 0 ] || fail "an unreadable uncommitted set still exited 0: $out"
  [ "${out%%$'\t'*}" = scope_release_strands_work ] || fail "an unreadable uncommitted set was not refused by name: $out"
  # The identity, base and scope verdicts print exactly ok on success, so a first line that only starts with ok is
  # malformed: an identity verdict printing ok<TAB>x is refused, and the same stand-in printing exactly ok is admitted.
  # shellcheck disable=SC2329 # stub invoked indirectly by fm_slot_rerecord_verdict
  out=$(fm_slot_rerecord_identity_verdict() { printf 'ok\tx\n'; }; fm_slot_rerecord_verdict "$W_MANIFEST" "$W_SLOT" "$W_PROJ" t fm/t "$W_BASE" src)
  [ "$out" = "manifest_unreadable"$'\t'"the verdict printed a malformed ok line" ] \
    || fail "an identity verdict printing ok<TAB>x was not refused: $out"
  # An ok without its newline, and ok followed by a NUL, are not byte for byte ok and one newline either.
  # shellcheck disable=SC2329 # stub invoked indirectly by fm_slot_rerecord_verdict
  out=$(fm_slot_rerecord_identity_verdict() { printf 'ok'; }; fm_slot_rerecord_verdict "$W_MANIFEST" "$W_SLOT" "$W_PROJ" t fm/t "$W_BASE" src)
  [ "$out" = "manifest_unreadable"$'\t'"the verdict printed a malformed ok line" ] \
    || fail "an identity verdict printing an unterminated ok was not refused: $out"
  # shellcheck disable=SC2329 # stub invoked indirectly by fm_slot_rerecord_verdict
  out=$(fm_slot_rerecord_identity_verdict() { printf 'ok\000\n'; }; fm_slot_rerecord_verdict "$W_MANIFEST" "$W_SLOT" "$W_PROJ" t fm/t "$W_BASE" src)
  [ "$out" = "manifest_unreadable"$'\t'"the verdict printed a malformed ok line" ] \
    || fail "an identity verdict printing ok and a NUL was not refused: $out"
  # shellcheck disable=SC2329 # stub invoked indirectly by fm_slot_rerecord_verdict
  out=$(fm_slot_rerecord_identity_verdict() { printf 'ok\n'; }; fm_slot_rerecord_verdict "$W_MANIFEST" "$W_SLOT" "$W_PROJ" t fm/t "$W_BASE" src)
  [ "$(printf '%s\n' "$out" | head -n 1)" = ok ] || fail "an identity verdict printing exactly ok was refused: $out"
  # The whole-file mode the post-publish owner re-read uses: exactly ok and one newline passes, a trailing blank line does
  # not, and neither does a file the compare cannot read.
  printf 'ok\n' > "$W_DIR/verdict-exact"
  printf 'ok\n\n' > "$W_DIR/verdict-blank"
  fm_slot_rerecord_verdict_ok "$W_DIR/verdict-exact" manifest_unreadable whole || fail 'the whole-file mode refused exactly ok'
  ! fm_slot_rerecord_verdict_ok "$W_DIR/verdict-blank" manifest_unreadable whole || fail 'the whole-file mode passed ok and a blank line'
  ! fm_slot_rerecord_verdict_ok "$W_DIR/verdict-missing" manifest_unreadable whole || fail 'the whole-file mode passed a missing file'
  ! fm_slot_rerecord_verdict_ok "$W_DIR/verdict-missing" manifest_unreadable || fail 'the first-line mode passed a missing file'
  fm_slot_rerecord_verdict_ok "$W_DIR/verdict-blank" manifest_unreadable || fail 'the first-line mode refused a first line of exactly ok'
  printf 'ok\nmore\n' > "$W_DIR/verdict-more"
  fm_slot_rerecord_verdict_ok "$W_DIR/verdict-more" manifest_unreadable || fail 'the first-line mode refused ok followed by report lines'
  ! fm_slot_rerecord_verdict_ok "$W_DIR/verdict-more" manifest_unreadable whole || fail 'the whole-file mode passed ok followed by more lines'
  # A file the compare cannot read refuses in both modes.
  printf 'ok\n' > "$W_DIR/verdict-unreadable"
  chmod 000 "$W_DIR/verdict-unreadable"
  if [ -r "$W_DIR/verdict-unreadable" ]; then
    chmod 600 "$W_DIR/verdict-unreadable"
    fail 'the fixture is vacuous: an unreadable verdict file is still readable here'
  fi
  ! fm_slot_rerecord_verdict_ok "$W_DIR/verdict-unreadable" manifest_unreadable || fail 'the first-line mode passed an unreadable file'
  ! fm_slot_rerecord_verdict_ok "$W_DIR/verdict-unreadable" manifest_unreadable whole || fail 'the whole-file mode passed an unreadable file'
  chmod 600 "$W_DIR/verdict-unreadable"
  # Both statuses of the compare's pipeline are read: a producer that writes ok and one newline and then returns 1
  # refuses in both modes. The fault control is a copy of the function without the producer's status check, which
  # accepts the same input, so that status check is what refuses.
  # shellcheck disable=SC2329,SC2059 # the stub shadows printf for the function under test and passes its arguments on
  out=$(printf() { builtin printf "$@"; return 1; }
    fm_slot_rerecord_verdict_ok "$W_DIR/verdict-exact" manifest_unreadable && echo first-passed
    fm_slot_rerecord_verdict_ok "$W_DIR/verdict-exact" manifest_unreadable whole && echo whole-passed
    true)
  [ -z "$out" ] || fail "a producer that returned 1 after writing ok and one newline passed: $out"
  # shellcheck disable=SC2016 # the sed pattern names the literal ${st[0]} in the function's source
  eval "$(declare -f fm_slot_rerecord_verdict_ok | sed -e '1s/^fm_slot_rerecord_verdict_ok /fm_rr_verdict_ok_no_producer_status /' \
    -e 's/\[ "\${st\[0\]}" = 0 \] && //')"
  [ "$(declare -f fm_rr_verdict_ok_no_producer_status | grep -c 'st\[0\]')" = 0 ] \
    || fail 'the fault control is vacuous: the copy still checks the producer status'
  # shellcheck disable=SC2329,SC2059 # the stub shadows printf for the function under test and passes its arguments on
  out=$(printf() { builtin printf "$@"; return 1; }
    fm_rr_verdict_ok_no_producer_status "$W_DIR/verdict-exact" manifest_unreadable && echo first-passed
    fm_rr_verdict_ok_no_producer_status "$W_DIR/verdict-exact" manifest_unreadable whole && echo whole-passed
    true)
  [ "$out" = "first-passed"$'\n'"whole-passed" ] || fail "the fault control without the producer status check did not accept: $out"
  [ -z "$(git -C "$W_SLOT" status --porcelain)" ] || fail 'the replay changed the copy'
  pass "rerecord replay: a forward-merged renewal is admitted with its labels; an untouched entry, a stale base, an unreadable own line or uncommitted set, and a malformed ok verdict (ok<TAB>x, an unterminated ok, ok and a NUL) are refused by name; an exact ok verdict is admitted; the whole-file mode refuses ok and a blank line; the copy is unchanged"
}

CASES=(
test_same_task_claim_from_another_home_is_not_this_tasks_own
test_an_unreadable_foreign_record_is_an_error_not_no_conflict
test_a_governed_tasks_own_manifest_is_adopted_with_the_manifest_repo_root
test_a_pointer_in_an_unknown_record_store_is_refused_and_a_known_one_adopted
test_a_shadowed_or_disagreeing_lifecycle_record_is_refused_by_name
test_a_hidden_symlink_retarget_is_task_drift
test_a_hidden_deletion_is_task_drift_and_a_sparse_absence_is_not
test_a_path_that_arrives_only_through_a_merged_peer_branch_is_uncertain_not_proven
test_firstmate_written_wiring_is_not_reported_as_drift
test_a_kept_copy_of_recorded_wiring_is_not_reported_as_drift
test_many_ignored_paths_print_a_sample_and_write_the_complete_report
test_hidden_flagged_path_changes_are_listed_exactly_as_a_per_path_check_decides
test_a_failed_or_short_batch_hash_still_lists_every_changed_flagged_path
test_the_flagged_path_check_starts_a_fixed_number_of_git_processes
test_a_killed_runs_leftover_temp_is_removed_by_the_next_write
test_an_unremovable_temp_after_a_failed_write_still_prints_the_complete_report
test_a_change_the_default_branch_absorbed_and_reverted_is_still_task_drift
test_a_forged_cached_module_never_runs_and_a_substitution_is_detected
test_old_copy_preflight_asks_the_provisioner_that_would_really_run
test_a_second_adoption_refusal_says_the_wiring_and_record_were_written
test_a_refused_provision_leaves_no_export_directory
test_a_refused_first_provisioning_recovery_never_takes_the_primary_provisioner
test_a_pinned_provisioner_without_the_check_option_still_has_its_collision_named
test_the_no_manifest_route_consults_copy_custody
test_the_rerecord_replay_verdict_judges_a_renewed_manifest
)

fm_test_run_cases "${CASES[@]}" -- "$@"
echo "# all fm-slot-adopt tests passed"
