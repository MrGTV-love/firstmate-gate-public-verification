# shellcheck shell=bash
# fm-control.sh <id> rerecord-slot: re-record a governed task's renewed slot identity.
#
# Every case runs the real entry point, bin/fm-control.sh, in a hermetic fixture home: a governed ship task admitted by
# the fixture provisioner (tests/fm-control-relaunch-slot-helpers.sh), whose project main then moves forward, whose
# branch merges it and adds work, and whose durable slot record is then renewed (fixture F below). Each observation is
# read independently of the verb's exit code and message: the record's slot lines, the audit records and archives
# under data/<id>/slot-rerecord/, an inventory of the record and the verb's temporaries, the manifest directory, the
# provisioner sentinel, and the stub endpoint's send-keys log.
# Faults and sensitivity controls run a copy of bin/ with one override appended to the copied library that defines the
# function (the shim), so shipped code carries no seam and no bypass. A control passes only when the harm it names is
# positively observed.
# Each case and control appends one "<ID><TAB><result><TAB><observation>" line to $FM_RR_RESULTS when that is set.
# Shim overrides are single-quoted on purpose (they expand in the verb's shell), most runs pass no arguments to the run
# helpers, and an observation chain may fail on either side, so these hold for the whole file:
# shellcheck disable=SC2016,SC2119,SC2015,SC2031

# shellcheck source=tests/fm-control-relaunch-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-relaunch-helpers.sh"
# shellcheck source=tests/fm-control-relaunch-slot-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-control-relaunch-slot-helpers.sh"
# shellcheck source=/dev/null
. "$ROOT/bin/fm-backend.sh"

FM_REAL_MV=$(command -v mv)
RR_NOTE='Main 2345 ruling: re-record the renewed slot after the authorized forward merge'
RR_RESULTS=${FM_RR_RESULTS:-}
RR_CONTROL=
RR_TASK_ID=
RR_ACTOR=

rr_record() { # <id> <result> <observation>
  [ -z "$RR_RESULTS" ] || printf '%s\t%s\t%s\n' "$1" "$2" "$3" >> "$RR_RESULTS"
}

rr_once_ok() { # <id>: fails the case when a run in it named one outcome more than once
  [ ! -s "$TMP_ROOT/rr-once-violations" ] ||
    fail "$1: a run named one outcome more than once"$'\n'"$(cat "$TMP_ROOT/rr-once-violations")"
}
rr_pass() { rr_once_ok "$1"; pass "$2"; } # <id> <message>: every passing case ends here or in rr_ok

rr_ok() { # <id> <observation>
  rr_once_ok "$1"
  rr_record "$1" pass "$2"
  pass "$1: $2"
}

# Every run of the verb names each outcome at most once; rr_run records any output that repeats one, and rr_pass fails
# the case that produced it. A failed restore publish prints its own error ("task <id>'s prior record could not be
# restored (...)") before the run's outcome line, so each of the two is counted on its own.
RR_ONCE_PHRASES=('this run stopped' 'reconciled earlier interrupted runs' 'the prior record could not be restored'
  "'s prior record could not be restored (")
rr_once_check() { # <output>
  local phrase n
  for phrase in "${RR_ONCE_PHRASES[@]}"; do
    n=$(printf '%s\n' "$1" | grep -c -- "$phrase" || true)
    [ "$n" -le 1 ] || printf '%s: "%s" printed %s times:\n%s\n' "${RR_DIR##*/}" "$phrase" "$n" "$1" >> "$TMP_ROOT/rr-once-violations"
  done
}
fm_test_before_case() { rm -f "$TMP_ROOT/rr-once-violations"; }

rr_commit() { # <dir> <message>
  git -C "$1" add -A
  git -C "$1" -c user.name=Tests -c user.email=tests@example.invalid commit -qm "$2"
}

# The bash on PATH runs the EXIT trap at once when TERM reaches a shell whose foreground child is still running (bash
# 3.2.57 does). Cases whose observation depends on that order branch on this probe (review note N6).
RR_TERM_IMMEDIATE=
rr_term_runs_trap_with_child() {
  local d
  if [ -z "$RR_TERM_IMMEDIATE" ]; then
    d="$TMP_ROOT/sigprobe-$RANDOM"
    mkdir -p "$d"
    printf '%s\n' 'trap '"'"'echo trap >> "$1/log"'"'"' EXIT' '/bin/sleep 3' 'echo after >> "$1/log"' > "$d/p.sh"
    bash "$d/p.sh" "$d" &
    local pid=$! start=$SECONDS
    /bin/sleep 0.5
    kill -TERM "$pid" 2>/dev/null
    wait "$pid" 2>/dev/null
    if [ "$((SECONDS - start))" -lt 2 ] && grep -qx trap "$d/log" 2>/dev/null; then
      RR_TERM_IMMEDIATE=1
    else
      RR_TERM_IMMEDIATE=0
    fi
  fi
  [ "$RR_TERM_IMMEDIATE" = 1 ]
}

# --- stubs ---------------------------------------------------------------------------------------

rr_start_spawn_lock_holder() {
  start_spawn_lock_holder "$RR_DIR/home/state" "$RR_ID" "$RR_DIR/holder-ready.$RANDOM"
  RR_HOLDER_PID=$SPAWN_LOCK_HOLDER_PID
}

rr_stop_spawn_lock_holder() {
  kill "$RR_HOLDER_PID" 2>/dev/null
  wait "$RR_HOLDER_PID" 2>/dev/null
  return 0
}

# --- fixture F ----------------------------------------------------------------------------------

# rr_renew [--owner-id <id>] [--base-sha <sha>] [--worktree-path <path>] [--owned-path <path>]...: the live renewal:
# move the current manifest aside, then run the fixture provisioner again. Defaults: this task, M1, the copy, and
# src, lib, tools/x.sh.
rr_renew() {
  local owner=$RR_ID base=$RR_M1 wt="$RR_DIR/wt"
  local -a paths=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --owner-id) owner=$2; shift 2 ;;
      --base-sha) base=$2; shift 2 ;;
      --worktree-path) wt=$2; shift 2 ;;
      --owned-path) paths+=(--owned-path "$2"); shift 2 ;;
      *) fail "rr_renew: unknown argument $1" ;;
    esac
  done
  [ "${#paths[@]}" -gt 0 ] || paths=(--owned-path src --owned-path lib --owned-path tools/x.sh)
  mv "$RR_MANIFEST" "$RR_DIR/manifests/moved-aside.$RANDOM.json"
  FM_TEST_PROVISION_CALLED=$ADOPT_SENTINEL FM_TEST_SLOT_RECORD=$RR_MANIFEST \
    python3 "$RR_DIR/proj/scripts/git-stability/provision_existing_slot.py" \
    --repo-root "$RR_DIR/proj" --worktree-path "$wt" --owner-id "$owner" --branch "fm/$RR_ID" \
    --base-sha "$base" "${paths[@]}" >/dev/null || fail "fixture renewal failed"
  : > "$ADOPT_SENTINEL"
}

# rr_main_commit <message> <file=content>...: a commit on the project's main, pushed and seen by the copy as origin/main.
rr_main_commit() {
  local msg=$1 pair
  shift
  for pair in "$@"; do
    mkdir -p "$(dirname "$RR_DIR/proj/${pair%%=*}")"
    printf '%s\n' "${pair#*=}" > "$RR_DIR/proj/${pair%%=*}"
  done
  rr_commit "$RR_DIR/proj" "$msg"
  git -C "$RR_DIR/proj" push -q origin HEAD:main
  git -C "$RR_DIR/wt" update-ref refs/remotes/origin/main "$(git -C "$RR_DIR/proj" rev-parse HEAD)"
  git -C "$RR_DIR/proj" rev-parse HEAD
}

rr_branch_commit() { # <message> <file=content>...
  local msg=$1 pair
  shift
  for pair in "$@"; do
    mkdir -p "$(dirname "$RR_DIR/wt/${pair%%=*}")"
    printf '%s\n' "${pair#*=}" > "$RR_DIR/wt/${pair%%=*}"
  done
  rr_commit "$RR_DIR/wt" "$msg"
}

rr_branch_merge_main() {
  git -C "$RR_DIR/wt" -c user.name=Tests -c user.email=tests@example.invalid merge -q --no-edit refs/remotes/origin/main
}

# rr_make_f <name> [--no-renew]: fixture F. Sets RR_DIR, RR_ID, RR_META, RR_MANIFEST, RR_M0, RR_M1, RR_H.
rr_make_f() {
  local name=$1 renew=1
  [ "${2:-}" != --no-renew ] || renew=0
  RR_ID=rrt
  make_adopt_case "rr-$name" "$RR_ID" src
  RR_DIR=$ADOPT_DIR
  RR_META=$ADOPT_META
  RR_MANIFEST=$ADOPT_MANIFEST
  RR_CONTROL=
  RR_TASK_ID=
  RR_ACTOR=
  make_mv_failure_stub "$RR_DIR"
  fm_fake_crash_injector "$RR_DIR/fakebin"
  RR_M0=$(git -C "$RR_DIR/proj" rev-parse HEAD)
  RR_M1=$(rr_main_commit 'main M1' docs.txt=docs-at-m1 lib/a.py=a tools/x.sh=x tools/y.sh=y tools/sub/z.sh=z src/other.txt=other)
  git -C "$RR_DIR/wt" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/main
  rr_branch_commit 'own change K' src/owned.txt=owned-by-k
  rr_branch_merge_main
  rr_branch_commit 'new lib file and tools change' lib/new.py=new tools/x.sh=x-changed
  RR_H=$(git -C "$RR_DIR/wt" rev-parse HEAD)
  [ "$renew" = 0 ] || rr_renew
  stage_gone "$RR_DIR" "$RR_ID" server-dead
  make_continuation_owner_fixture "$RR_DIR"
}

rr_alive() { rm -f "$RR_DIR/fake/server-dead"; printf 'claude' > "$RR_DIR/fake/command"; }
rr_dead_pane() { rm -f "$RR_DIR/fake/server-dead"; printf 'zsh' > "$RR_DIR/fake/command"; }

rr_manifest_set() { # <field> <json-value>
  python3 - "$RR_MANIFEST" "$1" "$2" <<'PY'
import json, sys
path, field, value = sys.argv[1:4]
record = json.load(open(path, encoding="utf-8"))
record[field] = json.loads(value)
open(path, "w", encoding="utf-8").write(json.dumps(record, sort_keys=True))
PY
}

# rr_record_slots <base> <entry>...: rewrite the record's slot lines in place (a hand edit).
rr_record_slots() {
  python3 - "$RR_META" "$@" <<'PY'
import sys
path, base = sys.argv[1:3]
scope = sys.argv[3:]
lines = open(path, "rb").read().splitlines(keepends=True)
block = ("slot_base_sha=%s\n" % base + "".join("slot_owned_path=%s\n" % e for e in scope)).encode()
out, done = [], False
for line in lines:
    if line.startswith(b"slot_base_sha=") or line.startswith(b"slot_owned_path="):
        if not done:
            out.append(block)
            done = True
        continue
    out.append(line)
open(path, "wb").write(b"".join(out))
PY
}

rr_journal() { # <phase-line-or-empty> [extra-line]...: state/<id>.control-relaunch, write_relaunch_journal's shape
  local phase=$1 line
  shift
  {
    printf 'v1\ntask=%s\n' "$RR_ID"
    [ -z "$phase" ] || printf '%s\n' "$phase"
    printf 'ts=2026-01-01T00:00:00Z\nbackend=tmux\nendpoint=fmses:fm-%s\nworktree=%s\nkind=ship\n' "$RR_ID" "$RR_DIR/wt"
    for line in "$@"; do printf '%s\n' "$line"; done
  } > "$RR_DIR/home/state/$RR_ID.control-relaunch"
}

# --- runs ----------------------------------------------------------------------------------------

rr_msha() { shasum -a 256 "$RR_MANIFEST" | awk '{print $1}'; }

rr_run() { # <args...>: the verb, through the shim when RR_CONTROL is set; its output is judged by rr_once_check
  local out rc
  out=$(
    unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    [ -z "$RR_TASK_ID" ] || export FM_TASK_ID="$RR_TASK_ID"
    [ -z "$RR_ACTOR" ] || export FM_SUPERVISION_ACTOR="$RR_ACTOR"
    if [ -n "$RR_CONTROL" ]; then
      export FM_ROOT_OVERRIDE=$ROOT
      CONTROL=$RR_CONTROL
    fi
    run_control "$RR_DIR" "$RR_ID" rerecord-slot "$@"
  ); rc=$?
  # A sensitivity control (rr_once_control) plants one outcome line twice, as a run that repeated it would print.
  [ -z "${RR_PLANT_DUPLICATE:-}" ] || out=$(printf '%s\n%s\n%s' "$out" "$RR_PLANT_DUPLICATE" "$RR_PLANT_DUPLICATE")
  [ -z "$out" ] || printf '%s\n' "$out"
  rr_once_check "$out"
  return "$rc"
}

# shellcheck disable=SC2120 # most cases pass no extra arguments
rr_write() { rr_run --manifest-sha "$(rr_msha)" --note "$RR_NOTE" "$@"; }

rr_relaunch() {
  (
    unset FM_TASK_ID FM_SUPERVISION_ACTOR PI_CODING_AGENT CLAUDE_PID CLAUDE_CODE_SESSION_ID
    FM_TEST_PROVISION_CALLED=$ADOPT_SENTINEL FM_TEST_SLOT_RECORD=$RR_MANIFEST \
      run_control "$RR_DIR" "$RR_ID" relaunch --note 'resume after the slot renewal'
  )
}

# rr_shim <library> <override>: append <override> to the case's copy of bin/<library>; later runs use the copy.
rr_shim() {
  local root="$RR_DIR/shim-root"
  if [ ! -d "$root/bin" ]; then
    mkdir -p "$root"
    cp -R "$ROOT/bin" "$root/bin"
  fi
  printf '\n%s\n' "$2" >> "$root/bin/$1"
  RR_CONTROL="$root/bin/fm-control.sh"
}

rr_shim_allow() { # <function> [success-line]: an allow-override printing exactly the success output callers parse
  if [ -n "${2:-}" ]; then
    rr_shim fm-slot-provision-lib.sh "$1() { printf '%s\\n' '$2'; return 0; }"
  else
    rr_shim fm-slot-provision-lib.sh "$1() { return 0; }"
  fi
}

rr_wrap() { # <library> <function>: rename <function> to real_<function> in the copy, so an override can call it
  rr_shim "$1" "eval \"\$(declare -f $2 | sed '1s/^$2 /real_$2 /')\""
}

# --- observations --------------------------------------------------------------------------------

rr_sha() { shasum -a 256 "$1" | awk '{print $1}'; }
rr_slot_lines() { grep -E '^(slot_base_sha|slot_owned_path)=' "$RR_META"; }
rr_other_lines() { grep -vE '^(slot_base_sha|slot_owned_path)=' "$1"; }
rr_audit_dir() { printf '%s\n' "$RR_DIR/home/data/$RR_ID/slot-rerecord"; }
rr_audits() { ls "$(rr_audit_dir)"/*.record 2>/dev/null; }
rr_archives() { ls "$(rr_audit_dir)"/prior-meta.* 2>/dev/null; }
rr_count() { if [ -z "$1" ]; then echo 0; else printf '%s\n' "$1" | wc -l | tr -d ' '; fi; }
rr_field() { sed -n "s/^$2=//p" "$1" | head -n 1; }
rr_audit_for() { # <prior-sha>: the audit record of the run that started from that record
  local a
  for a in $(rr_audits); do
    [ "$(rr_field "$a" prior_sha256)" != "$1" ] || { printf '%s\n' "$a"; return 0; }
  done
  return 1
}
rr_results() { local a; for a in $(rr_audits); do rr_field "$a" result; done | sort | tr '\n' ' ' | sed 's/ $//'; }
rr_leftovers() {
  local entry
  for entry in "$RR_DIR/home/state/.$RR_ID.meta.rerecord"*; do
    [ -e "$entry" ] || [ -L "$entry" ] || continue
    printf '%s\n' "${entry##*/}"
  done
}
rr_block_sha() { { grep -E '^(slot_base_sha|slot_owned_path)=' "$1" || true; } | shasum -a 256 | awk '{print $1}'; }

# rr_agrees <audit>: the audit record's result agrees with the record's current bytes.
rr_agrees() {
  local a=$1 result
  result=$(rr_field "$a" result)
  case "$result" in
    published|published-recovered) [ "$(rr_block_sha "$RR_META")" = "$(rr_field "$a" staged_block_sha256)" ] ;;
    refused|abandoned|rolled-back) [ "$(rr_sha "$RR_META")" = "$(rr_field "$a" prior_sha256)" ] ;;
    superseded-new) [ "$(rr_block_sha "$RR_META")" = "$(rr_field "$a" staged_block_sha256)" ] ;;
    superseded-prior) [ "$(rr_block_sha "$RR_META")" = "$(rr_field "$a" prior_block_sha256)" ] ;;
    superseded-other)
      [ "$(rr_block_sha "$RR_META")" != "$(rr_field "$a" staged_block_sha256)" ] &&
        [ "$(rr_block_sha "$RR_META")" != "$(rr_field "$a" prior_block_sha256)" ] ;;
    *) return 1 ;;
  esac
}

# rec_inventory: the record's identity (inode, mode, size, sha256, mtime_ns, ctime_ns), the audit directory listing
# (absent counts as one) and this task's temporaries under state/; "unchanged" means identical, so a same-byte rewrite
# of the record or a created-then-deleted entry changes it.
rec_inventory() {
  python3 - "$RR_META" "$(rr_audit_dir)" "$RR_DIR/home/state" ".$RR_ID.meta.rerecord" <<'PY'
import hashlib, os, sys
meta, audit, state, prefix = sys.argv[1:5]
def row(path):
    info = os.lstat(path)
    digest = "-"
    if os.path.isfile(path) and not os.path.islink(path):
        digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
    return "%s ino=%d mode=%o size=%d sha=%s mtime=%d ctime=%d" % (path, info.st_ino, info.st_mode, info.st_size, digest, info.st_mtime_ns, info.st_ctime_ns)
print(row(meta))
if os.path.lexists(audit):
    print(row(audit))
    for name in sorted(os.listdir(audit)):
        print(row(os.path.join(audit, name)))
else:
    print("audit-dir absent")
for name in sorted(os.listdir(state)):
    if name.startswith(prefix):
        print(row(os.path.join(state, name)))
PY
}

rr_manifest_inventory() {
  python3 - "$(dirname "$RR_MANIFEST")" <<'PY'
import hashlib, os, sys
root = sys.argv[1]
def row(path):
    info = os.lstat(path)
    digest = "-"
    if os.path.isfile(path) and not os.path.islink(path):
        digest = hashlib.sha256(open(path, "rb").read()).hexdigest()
    return "%s ino=%d mode=%o size=%d sha=%s mtime=%d ctime=%d" % (path, info.st_ino, info.st_mode, info.st_size, digest, info.st_mtime_ns, info.st_ctime_ns)
print(row(root))
for name in sorted(os.listdir(root)):
    print(row(os.path.join(root, name)))
PY
}

rr_sendkeys() { cat "$RR_DIR/fake/literal" "$RR_DIR/fake/keys" 2>/dev/null; }

# rr_expect_refusal <id> <reason> [run args...]: a write run (or the given args) refuses by name and writes nothing.
rr_expect_refusal() {
  local id=$1 reason=$2 before mbefore out rc
  shift 2
  before=$(rec_inventory)
  mbefore=$(rr_manifest_inventory)
  if [ "$#" -gt 0 ]; then out=$(rr_run "$@"); rc=$?; else out=$(rr_write); rc=$?; fi
  [ "$rc" != 0 ] || fail "$id: the run was expected to refuse $reason"$'\n'"$out"
  assert_contains "$out" "error: slot rerecord refused: $reason" "$id: the refusal must name $reason"
  assert_not_contains "$out" "slot adoption refused" "$id: the verb must not print an adoption refusal"
  assert_not_contains "$out" "slot provisioning refused" "$id: the verb must not print a provisioning refusal"
  [ "$before" = "$(rec_inventory)" ] || fail "$id: a refused run changed the record, wrote an archive or audit record, or left a temporary"$'\n'"$before"$'\n---\n'"$(rec_inventory)"
  [ "$mbefore" = "$(rr_manifest_inventory)" ] || fail "$id: a refused run changed the manifest directory"
  [ ! -s "$ADOPT_SENTINEL" ] || fail "$id: the provisioner ran"
  [ -z "$(rr_sendkeys)" ] || fail "$id: lifecycle input was sent"
  RR_OUT=$out
  rr_ok "$id" "refuses $reason; rec_inventory, manifest inventory, sentinel and send-keys log unchanged"
}

# rr_expect_published <id> <base> <entry>...: a write that published exactly these slot lines.
rr_assert_published() {
  local id=$1 base=$2 expected
  shift 2
  expected=$(printf 'slot_base_sha=%s\n' "$base"; printf 'slot_owned_path=%s\n' "$@")
  [ "$(rr_slot_lines)" = "$expected" ] || fail "$id: slot lines are not the renewal's"$'\n'"$(rr_slot_lines)"
}

# rr_control_harm <control> <case>: the shimmed run published (the harm), so slot_lines differ from before.
rr_control_published() { # <control> <case> <before-slot-lines> <out> <rc>
  local control=$1 case_id=$2 before=$3 out=$4 rc=$5
  [ "$rc" = 0 ] || fail "$control/$case_id: the shimmed run did not publish (rc $rc), so the control has no result"$'\n'"$out"
  [ "$before" != "$(rr_slot_lines)" ] || fail "$control/$case_id: slot_lines unchanged under the control"
  [ "$(rr_results)" = published ] || fail "$control/$case_id: audit_result is '$(rr_results)', not published"
  assert_not_contains "$out" "slot rerecord refused" "$control/$case_id: the shimmed run refused"
}

# --- the oracle ---------------------------------------------------------------------------------

# --- the shared journal classifier (supplement) ---------------------------------------------------

# --- legitimate cases -----------------------------------------------------------------------------

rr_assert_l1() { # <id> <out> <prior-record-copy>
  local id=$1 out=$2 prior=$3 a
  rr_assert_published "$id" "$RR_M1" src lib tools/x.sh
  [ "$(rr_other_lines "$prior")" = "$(rr_other_lines "$RR_META")" ] || fail "$id: a line other than the slot lines changed"
  [ "$(rr_count "$(rr_archives)")" = 1 ] || fail "$id: expected one archive"
  [ "$(rr_sha "$(rr_archives)")" = "$(rr_sha "$prior")" ] || fail "$id: the archive is not the prior record"
  a=$(rr_audits)
  [ "$(rr_results)" = published ] || fail "$id: audit_result is '$(rr_results)'"
  rr_agrees "$a" || fail "$id: the audit record disagrees with the record"
  assert_contains "$out" 'added_scope=lib rule=c' "$id"
  assert_contains "$out" 'added_scope=tools/x.sh rule=b' "$id"
  assert_contains "$out" 'rule_c_entry=lib added=1 tracked_newly_covered=1 untouched=1 uncommitted_newly_covered=0' "$id"
  assert_contains "$out" 'added_uncommitted_newly_covered=0' "$id"
  assert_not_contains "$out" 'side_branch_' "$id"
  [ ! -s "$ADOPT_SENTINEL" ] || fail "$id: the provisioner ran"
  [ -z "$(rr_sendkeys)" ] || fail "$id: lifecycle input was sent"
  [ -z "$(rr_leftovers)" ] || fail "$id: temporaries left: $(rr_leftovers)"
}

rr_setup_L5() { rr_make_f "$1"; rr_renew --owned-path src/owned.txt --owned-path lib --owned-path tools/x.sh; }

rr_setup_L6() {
  local peer
  rr_make_f "$1" --no-renew
  git -C "$RR_DIR/wt" branch -q peer "$RR_M1"
  peer="$RR_DIR/peer"
  git -C "$RR_DIR/proj" worktree add -q "$peer" peer
  printf 'y-peer\n' > "$peer/tools/y.sh"
  printf 'peer\n' > "$peer/lib/peer.py"
  rr_commit "$peer" 'peer work'
  git -C "$RR_DIR/wt" -c user.name=Tests -c user.email=tests@example.invalid merge -q --no-ff --no-edit peer
  RR_H=$(git -C "$RR_DIR/wt" rev-parse HEAD)
  rr_renew --owned-path src --owned-path lib --owned-path tools/x.sh --owned-path tools/y.sh
}

rr_setup_L7() {
  rr_make_f "$1" --no-renew
  rr_branch_commit 'nested new file' tools/sub/new.sh=new
  rr_renew --owned-path src --owned-path lib --owned-path tools/x.sh --owned-path "${2:-tools/sub}"
}

rr_setup_L8() { rr_make_f "$1"; rr_record_slots "$RR_M1" src lib tools/x.sh; }

rr_setup_L10() {
  rr_make_f "$1"
  rr_journal phase=failed:launching rollback=none-new-record-kept
  { grep -vE '^(slot_base_sha|slot_owned_path)=' "$RR_META"; printf 'slot_base_sha=%s\nslot_owned_path=src\n' "$RR_M0"; } \
    > "$RR_DIR/home/state/$RR_ID.control-relaunch.meta-prior"
}

# rr_setup_crashed <name>: a write SIGKILLed after its publish leaves the staged record under a pending audit record
# (R6a). Sets RR_L13_AUDIT.
rr_setup_crashed() {
  local p
  rr_make_f "$1"
  p=$(rr_sha "$RR_META")
  rr_crash_run "$RR_META" after 1
  RR_L13_AUDIT=$(rr_audit_for "$p") || fail "$1: no audit record after the crash"
  [ "$(rr_field "$RR_L13_AUDIT" result)" = pending ] && [ "$(rr_sha "$RR_META")" = "$(rr_field "$RR_L13_AUDIT" staged_sha256)" ] \
    || fail "$1: the crash did not leave the staged bytes under a pending audit record"
}

# rr_setup_L13 <name>: rr_setup_crashed, then the copy's HEAD moves inside the scope, so the write's reconciliation must
# roll the staged record back.
rr_setup_L13() {
  rr_setup_crashed "$1"
  rr_branch_commit 'own change after the crash' src/owned.txt=owned-after-the-crash
}

# rr_expect_write_rolls_back_the_crash <id>: the write the --check reports on: it rolls the crashed write back, then
# publishes its own.
rr_expect_write_rolls_back_the_crash() {
  local id=$1 out rc
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "$id write"$'\n'"$out"
  assert_not_contains "$out" 'already recorded' "$id write"
  [ "$(rr_field "$RR_L13_AUDIT" result)" = rolled-back ] || fail "$id: the crashed write's audit is '$(rr_field "$RR_L13_AUDIT" result)'"
  [ "$(rr_results)" = 'published rolled-back' ] || fail "$id: audit results are '$(rr_results)'"
}

# rr_check_pending <id> <state>: --check with the agent alive and the one pending audit record RR_L13_AUDIT in <state>:
# exit 0, the pre-reconcile proof and basis lines, the digest and the command, and nothing written. Sets RR_OUT.
rr_check_pending() {
  local id=$1 state=$2 out rc before
  before=$(rec_inventory)
  out=$(rr_run --check); rc=$?
  expect_code 0 "$rc" "$id"$'\n'"$out"
  assert_contains "$out" "pending_audit=$RR_L13_AUDIT result=pending state=$state" "$id"
  assert_contains "$out" 'stopped_proof=agent_not_proven_stopped' "$id"
  assert_contains "$out" 'verdict_basis=pre-reconcile' "$id"
  assert_contains "$out" "manifest_sha256=$(rr_msha)" "$id"
  assert_contains "$out" "command: bin/fm-control.sh $RR_ID rerecord-slot --manifest-sha $(rr_msha) --note" "$id"
  assert_not_contains "$out" 'already recorded' "$id"
  [ "$before" = "$(rec_inventory)" ] || fail "$id: --check wrote something"
  RR_OUT=$out
}

rr_expect_bare_pending_verdict() { # <id>
  grep -qxF "write_would=reconcile-pending:${RR_L13_AUDIT##*/}" <<<"$RR_OUT" \
    || fail "$1: expected write_would=reconcile-pending:${RR_L13_AUDIT##*/} with nothing after it"$'\n'"$RR_OUT"
}

# rr_expect_write_keeps_the_crash <id> <audit-result>: the write reconciles the crashed write by keeping its slot lines,
# then stops at the no-op without judging the live agent.
rr_expect_write_keeps_the_crash() {
  local id=$1 out rc
  out=$(rr_write); rc=$?
  expect_code 0 "$rc" "$id write"$'\n'"$out"
  assert_contains "$out" "rerecord-slot $RR_ID: already recorded" "$id write"
  [ "$(rr_field "$RR_L13_AUDIT" result)" = "$2" ] || fail "$id: the crashed write's audit is '$(rr_field "$RR_L13_AUDIT" result)', not $2"
}

# rr_expect_rollback_tail <id> <output> <audit>: a refusal after step 3 rolled <audit> back names that audit and the
# restored record, and does not claim that no record was changed.
rr_expect_rollback_tail() {
  assert_contains "$2" "audit $3 rolled-back (the task record was restored to the prior record's bytes)" "$1: the refusal tail must name the rolled-back audit and the restored record"
  assert_contains "$2" "; no manifest, copy or journal was changed" "$1: the refusal tail must say what was not changed"
  assert_not_contains "$2" "no record, manifest, copy or journal was changed" "$1: the refusal tail must not claim the record was unchanged"
}

# rr_fail_mktemp <pattern>: the verb's mktemp fails for every argument list the case pattern <pattern> matches.
rr_fail_mktemp() {
  printf '#!/usr/bin/env bash\ncase "$*" in %s) exit 1 ;; esac\nexec %s "$@"\n' "$1" "$(command -v mktemp)" > "$RR_DIR/fakebin/mktemp"
  chmod +x "$RR_DIR/fakebin/mktemp"
}

# --- end to end -----------------------------------------------------------------------------------

# rr_replay <root>: fm_slot_rerecord_verdict from <root>/bin on the case's live manifest, judged against the record as it
# is before the write (its base and scope), as RR_REPLAY and its exit status as RR_REPLAY_RC.
rr_replay() {
  local base line
  local -a prior=()
  base=$(rr_field "$RR_META" slot_base_sha)
  while IFS= read -r line; do prior+=("$line"); done < <(sed -n 's/^slot_owned_path=//p' "$RR_META")
  RR_REPLAY=$(bash -c '. "$1/bin/fm-task-copy-lib.sh" && . "$1/bin/fm-slot-provision-lib.sh" && shift && fm_slot_rerecord_verdict "$@"' \
    _ "$1" "$RR_MANIFEST" "$RR_DIR/wt" "$RR_DIR/proj" "$RR_ID" "fm/$RR_ID" "$base" ${prior[@]+"${prior[@]}"}); RR_REPLAY_RC=$?
}

rr_replay_before_write() { # <id>: rr_replay of the shipped bin/, which must run
  rr_replay "$ROOT"
  [ "$RR_REPLAY_RC" = 0 ] || fail "$1: the replay could not run (exit $RR_REPLAY_RC): $RR_REPLAY"
}

# rr_copy_journal_fp: the copy's HEAD, status and every working file's bytes, and the relaunch journal's bytes (or its
# absence), so a run that changes either changes the fingerprint.
rr_copy_journal_fp() {
  local journal="$RR_DIR/home/state/$RR_ID.control-relaunch"
  git -C "$RR_DIR/wt" rev-parse HEAD
  git -C "$RR_DIR/wt" status --porcelain --untracked-files=all
  (cd "$RR_DIR/wt" && find . -path ./.git -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256)
  if [ -e "$journal" ]; then shasum -a 256 "$journal"; else echo 'journal absent'; fi
}

# What a rollback reports comes from the record's bytes at print time. A restore publish whose rename lands but whose
# post-rename check fails leaves the prior record: the run fails, and says the prior record was restored and names the
# publisher's error. A restore publish that leaves no readable record is reported as unreadable, not as other bytes.
rr_restore_publish_shim() { # <body run in place of the restore's publish>
  rr_wrap fm-backlog-transition-lib.sh fm_backlog_atomic_transition
  rr_shim fm-backlog-transition-lib.sh "fm_backlog_atomic_transition() { case \"\${2:-}\" in *.meta.rerecord-restore.*) $1 ;; esac; real_fm_backlog_atomic_transition \"\$@\"; }"
}
# --- harmful cases (H) and their setups -------------------------------------------------------------
# Each rr_setup_<ID> builds F and changes its decisive fact; the sensitivity controls reuse the same setups.

rr_setup_H1() { rr_make_f "$1"; rr_renew --owner-id other-task; }
rr_setup_H2() {
  rr_make_f "$1" --no-renew
  git -C "$RR_DIR/proj" worktree add -q "$RR_DIR/wt2" -b other-copy "$RR_M1"
  rr_renew --worktree-path "$RR_DIR/wt2"
}
rr_setup_H3() {
  local side
  rr_make_f "$1"
  side=$(git -C "$RR_DIR/proj" -c user.name=Tests -c user.email=tests@example.invalid commit-tree -p "$RR_M0" -m side "$RR_M0^{tree}")
  git -C "$RR_DIR/proj" update-ref refs/heads/side "$side"
  rr_record_slots "$side" src
}
rr_setup_H4() { rr_make_f "$1"; rr_renew --base-sha "$RR_H" --owned-path src; }
rr_setup_H5() {
  rr_make_f "$1"
  RR_M2=$(rr_main_commit 'main M2' lib/a.py=a-at-m2)
  rr_branch_merge_main
}
rr_setup_H6() { rr_make_f "$1"; rr_renew --owned-path src --owned-path lib --owned-path tools/x.sh --owned-path docs.txt; }
rr_setup_H7() { rr_make_f "$1"; rr_renew --owned-path src --owned-path lib --owned-path tools; }
rr_setup_H8() { rr_make_f "$1"; rr_renew --owned-path src --owned-path lib; }
rr_setup_H9() { rr_setup_L5 "$1"; printf 'uncommitted edit\n' > "$RR_DIR/wt/src/other.txt"; }
rr_setup_H9b() {
  rr_setup_L5 "$1"
  git -C "$RR_DIR/wt" update-index --assume-unchanged src/other.txt
  printf 'hidden edit\n' > "$RR_DIR/wt/src/other.txt"
}
# SF2: a recorded entry with a trailing slash is normalized before the coverage and strand tests.
rr_setup_H9c() {
  rr_setup_L5 "$1"
  rr_record_slots "$RR_M0" src/
  printf 'uncommitted edit\n' > "$RR_DIR/wt/src/other.txt"
}
rr_setup_H10() {
  local durable
  rr_make_f "$1"
  durable=$(bash -c '. "$1/bin/fm-slot-provision-lib.sh" && fm_slot_record_paths "$2" "$3" | head -n 1' _ "$ROOT" "$RR_DIR/proj" "$RR_DIR/wt")
  mkdir -p "$(dirname "$durable")"
  cp "$RR_MANIFEST" "$durable"
}
rr_setup_H11() { rr_make_f "$1"; rr_alive; }
rr_setup_H12() { rr_setup_L10 "$1"; rr_journal phase=launching rollback=none-new-record-kept; }
rr_setup_H12b() { rr_setup_L10 "$1"; rr_journal '' rollback=none-new-record-kept; }
rr_setup_H13a() { rr_make_f "$1"; RR_TASK_ID=some-worker; }
rr_setup_H13b() { rr_make_f "$1"; printf '%s\n' 999999 > "$RR_DIR/home/state/.lock"; }
rr_setup_H13c() { rr_make_f "$1"; }
rr_setup_H14() {
  rr_make_f "$1"
# shellcheck disable=SC2034
  RR_STALE_SHA=$(rr_msha)
  rr_manifest_set created_at_iso '"2099-01-01T00:00:00+00:00"'
}
rr_setup_H15() { rr_make_f "$1"; printf 'slot_source_ref=refs/heads/main\n' >> "$RR_META"; }
rr_setup_H17() { rr_setup_L7 "$1" tools; }
rr_setup_H18() {
  rr_setup_L8 "$1"
  RR_M2=$(rr_main_commit 'main M2' lib/a.py=a-at-m2)
  rr_branch_merge_main
}
rr_setup_H19() { rr_setup_L10 "$1"; rr_alive; }
rr_setup_H19b() { rr_make_f "$1"; rr_journal phase=failed:launching rollback=none-new-agent-confirmed; rr_alive; }
rr_setup_H20() { rr_setup_L10 "$1"; rr_start_spawn_lock_holder; }
rr_setup_H21() {
  local j
  rr_make_f "$1"
  rr_journal phase=complete
  j="$RR_DIR/home/state/$RR_ID.control-relaunch"
  mv "$j" "$RR_DIR/closed-journal"
  ln -s "$RR_DIR/closed-journal" "$j"
}
rr_setup_H22() { rr_make_f "$1"; : > "$RR_DIR/home/state/$RR_ID.backlog-close"; }

rr_h() { # <id> <reason> [run args...]
  local id=$1
  shift
  "rr_setup_$id" "$id"
  rr_expect_refusal "$id" "$@"
}

# A flagged path that the flag read lists but the one index read omits cannot be compared, so it counts as changed: the
# narrowing that releases it refuses. The copy's git answers ls-files -s -z without src/other.txt's entry.
rr_setup_H9d() {
  local real
  rr_setup_L5 "$1"
  git -C "$RR_DIR/wt" update-index --assume-unchanged src/other.txt
  real=$(command -v git)
  cat > "$RR_DIR/fakebin/git" <<SH
#!/usr/bin/env bash
case " \$* " in
  *" ls-files -s -z "*)
    '$real' "\$@" | python3 -I -c 'import sys; rows = sys.stdin.buffer.read().split(b"\\0"); sys.stdout.buffer.write(b"\\0".join(r for r in rows if not r.endswith(b"\\tsrc/other.txt")))'
    exit "\${PIPESTATUS[0]}" ;;
esac
exec '$real' "\$@"
SH
  chmod +x "$RR_DIR/fakebin/git"
}
# A hidden edit under a name holding a space strands like any other.
rr_setup_H9e() {
  rr_make_f "$1" --no-renew
  RR_M2=$(rr_main_commit 'main M2' 'src/sp ace.txt=spaced')
  rr_branch_merge_main
  rr_renew --base-sha "$RR_M2" --owned-path src/owned.txt --owned-path lib --owned-path tools/x.sh
  git -C "$RR_DIR/wt" update-index --assume-unchanged 'src/sp ace.txt'
  printf 'hidden edit\n' > "$RR_DIR/wt/src/sp ace.txt"
}
# --- named refusals (N) -----------------------------------------------------------------------------

rr_setup_N1() { rr_make_f "$1"; printf 'kind=ship\n' >> "$RR_META"; }
rr_setup_N2() { rr_make_f "$1"; grep -v '^slot_base_sha=' "$RR_META" > "$RR_META.tmp" && cat "$RR_META.tmp" > "$RR_META" && rm -f "$RR_META.tmp"; }
rr_setup_N3() { rr_make_f "$1"; printf 'recovery=slot-provision-refused\n' >> "$RR_META"; }
rr_setup_N4() {
  rr_make_f "$1"
  ln -s "$RR_MANIFEST" "$RR_DIR/manifests/link.json"
  sed "s#^slot_manifest=.*#slot_manifest=$RR_DIR/manifests/link.json#" "$RR_META" > "$RR_META.tmp" && cat "$RR_META.tmp" > "$RR_META" && rm -f "$RR_META.tmp"
}
rr_setup_N5() { rr_make_f "$1"; rr_manifest_set lifecycle_state '"worktree_released"'; }
rr_setup_N6() { rr_make_f "$1"; rr_manifest_set branch '"fm/other"'; }
rr_setup_N7() {
  rr_make_f "$1"
  fm_git_init_commit "$RR_DIR/unrelated"
  rr_manifest_set repo_root "\"$RR_DIR/unrelated\""
}
rr_setup_N8() {
  rr_make_f "$1"
  sed "s#^worktree=.*#worktree=$RR_DIR/proj#" "$RR_META" > "$RR_META.tmp" && cat "$RR_META.tmp" > "$RR_META" && rm -f "$RR_META.tmp"
  rr_manifest_set worktree_path "\"$(cd "$RR_DIR/proj" && pwd -P)\""
}
rr_setup_N9() { rr_make_f "$1"; git -C "$RR_DIR/wt" rev-parse HEAD > "$(git -C "$RR_DIR/wt" rev-parse --path-format=absolute --git-path MERGE_HEAD)"; }
rr_setup_N10() {
  rr_make_f "$1"
  git -C "$RR_DIR/wt" symbolic-ref --delete refs/remotes/origin/HEAD
  git -C "$RR_DIR/wt" update-ref -d refs/remotes/origin/main
  git -C "$RR_DIR/proj" show-ref --verify --quiet refs/heads/main || fail "N10: the project has no local main"
}
rr_setup_N11() { rr_make_f "$1"; rr_manifest_set base_ref '"origin/develop"'; }
rr_setup_N12() { rr_make_f "$1"; rr_manifest_set base_sha "\"${RR_M1:0:12}\""; }
rr_setup_N13() {
  rr_make_f "$1"
  RR_M2=$(rr_main_commit 'main M2' lib/a.py=a-at-m2)
  rr_renew --base-sha "$RR_M2"
}
rr_setup_N14() { rr_make_f "$1"; rr_manifest_set owned_paths '["src", "lib", "tools/x.sh", "../outside"]'; }
rr_setup_N15() { rr_make_f "$1"; rr_manifest_set owned_paths '["src", "lib/", "tools/x.sh"]'; }
rr_setup_N16() { rr_make_f "$1"; rr_manifest_set owned_paths '["src", "lib", "tools/x.sh", "newdir"]'; }
rr_setup_N17() { rr_make_f "$1"; RR_ACTOR=branch; }
rr_setup_N18() { rr_make_f "$1"; printf '{not json' > "$RR_MANIFEST"; }

# --- faults, crashes and signals (R) ----------------------------------------------------------------

# rr_hook <name> <script body>: a fixture script a shim override runs, so the override text stays one line.
rr_hook() {
  local path="$RR_DIR/hook-$1.sh"
  {
    printf '#!/usr/bin/env bash\nset -eu\n'
    printf 'RR_DIR=%q\nRR_ID=%q\nRR_META=%q\nRR_MANIFEST=%q\n' "$RR_DIR" "$RR_ID" "$RR_META" "$RR_MANIFEST"
    printf '%s\n' "$2"
  } > "$path"
  chmod +x "$path"
  printf '%s\n' "$path"
}

# The merge of a new main commit M2 into the branch, run from inside the verb by a shim (R1a, SF4).
RR_MERGE_M2_BODY='
printf "docs-at-m2\n" > "$RR_DIR/proj/docs.txt"
git -C "$RR_DIR/proj" add -A
git -C "$RR_DIR/proj" -c user.name=Tests -c user.email=tests@example.invalid commit -qm "main M2"
git -C "$RR_DIR/proj" push -q origin HEAD:main
git -C "$RR_DIR/wt" update-ref refs/remotes/origin/main "$(git -C "$RR_DIR/proj" rev-parse HEAD)"
git -C "$RR_DIR/wt" -c user.name=Tests -c user.email=tests@example.invalid merge -q --no-edit refs/remotes/origin/main
'

rr_after_archive() { # <hook-path>: a shim that runs <hook-path> right after the real archive
  rr_wrap fm-slot-provision-lib.sh fm_slot_rerecord_archive
  rr_shim fm-slot-provision-lib.sh "fm_slot_rerecord_archive() { real_fm_slot_rerecord_archive \"\$@\" || return; bash '$1' >/dev/null 2>&1; }"
}

rr_setup_R1a() { rr_make_f "$1"; rr_after_archive "$(rr_hook r1a "$RR_MERGE_M2_BODY")"; }
rr_setup_R1b() {
  rr_make_f "$1"
  rr_after_archive "$(rr_hook r1b 'python3 - "$RR_MANIFEST" <<'"'"'PY'"'"'
import json, sys
r = json.load(open(sys.argv[1])); r["owned_paths"].append("docs.txt"); open(sys.argv[1], "w").write(json.dumps(r))
PY')"
}
rr_setup_R4() { rr_make_f "$1"; rr_after_archive "$(rr_hook r4 'printf "x_note=1\n" >> "$RR_META"')"; }

rr_expect_refused_after_archive() { # <id>: input_changed_during_rerecord, the record as the prior plus <extra>
  local id=$1 out rc
  cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "$id: expected a refusal"$'\n'"$out"
  assert_contains "$out" 'error: slot rerecord refused: input_changed_during_rerecord' "$id"
  [ "$(rr_results)" = refused ] || fail "$id: audit_result is '$(rr_results)'"
  [ -z "$(rr_leftovers)" ] || fail "$id: temporaries left"
  RR_OUT=$out
}

rr_setup_R2() { rr_make_f "$1"; }
rr_custody_fails_second_call() {
  rr_wrap fm-slot-provision-lib.sh fm_slot_custody_check
  rr_shim fm-slot-provision-lib.sh "fm_slot_custody_check() { local n; n=\$(cat '$RR_DIR/custody-calls' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$RR_DIR/custody-calls'; if [ \"\$n\" = 2 ]; then fm_slot_custody_fail custody_slot_claim 'injected second-call refusal'; return 1; fi; real_fm_slot_custody_check \"\$@\"; }"
}
rr_setup_R3() { rr_make_f "$1"; rr_custody_fails_second_call; }
rr_stage_rewrite() { # <sed-expression>: a shim rewriting the staged record right after the real staging
  rr_wrap fm-slot-provision-lib.sh fm_slot_rerecord_stage
  rr_shim fm-slot-provision-lib.sh "fm_slot_rerecord_stage() { real_fm_slot_rerecord_stage \"\$@\" || return; sed '$1' \"\$3\" > \"\$3.x\" && cat \"\$3.x\" > \"\$3\" && rm -f \"\$3.x\"; }"
}
rr_setup_R5() { rr_make_f "$1"; rr_stage_rewrite 's#^slot_owned_path=lib$#slot_owned_path=docs.txt#'; }
rr_setup_R5b() { rr_make_f "$1"; rr_stage_rewrite 's#^model=.*#model=injected#'; }
rr_expect_precheck_refusal() { # <id>
  local id=$1 before out rc
  before=$(rec_inventory)
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "$id: expected a refusal"$'\n'"$out"
  assert_contains "$out" 'error: slot rerecord refused: adopt_precheck_failed' "$id"
  [ "$before" = "$(rec_inventory)" ] || fail "$id: something was written (an archive, an audit record or a staged file)"
  rr_ok "$id" "adopt_precheck_failed; rec_inventory unchanged; no archive, no staged file, no audit record"
}
# rr_crash_run <target> <before|after> <nth> [run args]: a write run SIGKILLed by the mv stub around its <nth> mv onto
# <target>.
rr_crash_run() {
  local target=$1 when=$2 nth=$3 out rc
  rm -f "$RR_DIR/fake/mv-target-count"
  out=$(FM_FAKE_MV_CRASH_TARGET=$target FM_FAKE_MV_CRASH_WHEN=$when FM_FAKE_MV_CRASH_NTH=$nth rr_write); rc=$?
  [ "$rc" = 137 ] || fail "crash run: expected the verb to be killed (137), got $rc"$'\n'"$out"
}

rr_setup_R6d() { rr_make_f "$1"; rr_custody_fails_second_call; }
rr_signal_in_postcheck() { # <SIG>
  rr_shim fm-slot-provision-lib.sh "fm_slot_rerecord_postcheck() { kill -$1 \$\$; }"
}
# A signal from inside the adoption check that the real post-publish check runs under "2> <snapshot>/adopt-err": the
# trap must still print its outcome to the verb's own stderr, not into that snapshot file, which it then deletes.
rr_signal_in_adopt_check() { # <SIG>
  rr_wrap fm-slot-provision-lib.sh fm_slot_adopt_check
  rr_shim fm-slot-provision-lib.sh "fm_slot_adopt_check() { local rc=0; real_fm_slot_adopt_check \"\$@\" || rc=\$?; [ \"\$RERECORD_STAGE\" != published ] || kill -$1 \$\$; return \$rc; }"
}
rr_expect_signal_rollback() { # <id> <SIG> <rc> [signal installer, default rr_signal_in_postcheck]
  local id=$1 out rc
  rr_make_f "$id"
  "${4:-rr_signal_in_postcheck}" "$2"
  if [ "${RR_SIGINT_DEFAULT:-0}" = 1 ]; then
    printf '#!/bin/sh\nexec perl -e %s /bin/bash %s "$@"\n' "'\$SIG{INT} = \"DEFAULT\"; exec @ARGV or die'" "'$RR_CONTROL'" > "$RR_DIR/sigint-default.sh"
    chmod +x "$RR_DIR/sigint-default.sh"
    RR_CONTROL="$RR_DIR/sigint-default.sh"
  fi
  cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  expect_code "$3" "$rc" "$id"$'\n'"$out"
  [ "$(rr_sha "$RR_META")" = "$(rr_sha "$RR_DIR/prior.meta")" ] || fail "$id: not rolled back"
  [ "$(rr_sha "$(rr_archives)")" = "$(rr_sha "$RR_DIR/prior.meta")" ] || fail "$id: archive is not P"
  [ "$(rr_results)" = rolled-back ] || fail "$id: audit is '$(rr_results)'"
  rr_agrees "$(rr_audits)" || fail "$id: audit disagrees"
  assert_contains "$out" "rerecord-slot $RR_ID: this run published task $RR_ID's record and then restored the prior record from $(rr_field "$(rr_audits)" archive); the audit record $(rr_audits) is rolled-back; no manifest, copy or journal was changed" "$id: the trap must say what the run did"
  assert_not_contains "$out" 'reconciled earlier interrupted runs' "$id: a run with no step 3 entries must name none"
  rr_ok "$id" "exit $3 under $2 in stage published; rolled back; archive P; audit rolled-back; audit_agrees; the trap says the run published and restored the prior record (BASH_VERSION $(bash -c 'echo "$BASH_VERSION"'))"
}
# A signal before this run's own publish leaves through the EXIT trap, which names what step 3 did exactly once; with no
# step 3 entries it names none.
rr_signal_in_shape() { # <SIG>
  rr_shim fm-slot-provision-lib.sh "fm_slot_rerecord_prove_shape() { kill -$1 \$\$; }"
}
# rr_signal_run [match-line]: TERM sent by the mv stub to the verb while its publish mv (or, with a match line, the mv
# whose source holds that line) is still to land; the stub waits for the verb to exit before its mv lands.
rr_signal_run() {
  local match=${1:-} out rc
  rm -f "$RR_DIR/fake/mv-target-count" "$RR_DIR/fake/mv-signal-matched"
  out=$(FM_FAKE_MV_SIGNAL=TERM FM_FAKE_MV_CRASH_TARGET=$RR_META FM_FAKE_MV_CRASH_NTH=1 FM_FAKE_MV_SIGNAL_MATCH=$match \
    FM_FAKE_MV_SIGNAL_WAIT=$RR_TERM_IMMEDIATE rr_write); rc=$?
  RR_OUT=$out
# shellcheck disable=SC2034
  RR_RC=$rc
}

# --- review should-fix cases -------------------------------------------------------------------------

# SF4: an input changed after the rebind returned is caught by the post-publish comparison.
rr_after_rebind() { # <hook-path>: run <hook-path> right after the first (rebind) call of fm_slot_rerecord_inputs_unchanged
  rr_wrap fm-slot-provision-lib.sh fm_slot_rerecord_inputs_unchanged
  rr_shim fm-slot-provision-lib.sh "fm_slot_rerecord_inputs_unchanged() { local n; n=\$(cat '$RR_DIR/inputs-calls' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$RR_DIR/inputs-calls'; real_fm_slot_rerecord_inputs_unchanged \"\$@\" || return; if [ \"\$n\" = 1 ]; then bash '$1' >/dev/null 2>&1; fi; }"
}
rr_setup_SF4head() { rr_make_f "$1"; rr_after_rebind "$(rr_hook sf4 "$RR_MERGE_M2_BODY")"; }
rr_after_rebind_binding() { # <hook-path>: run <hook-path> right after the rebind's fm_slot_rerecord_binding_ok (its second call)
  rr_wrap fm-slot-provision-lib.sh fm_slot_rerecord_binding_ok
  rr_shim fm-slot-provision-lib.sh "fm_slot_rerecord_binding_ok() { local n; n=\$(cat '$RR_DIR/binding-calls' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$RR_DIR/binding-calls'; real_fm_slot_rerecord_binding_ok \"\$@\" || return; if [ \"\$n\" = 2 ]; then bash '$1' >/dev/null 2>&1; fi; }"
}
rr_setup_SF4owner() { rr_make_f "$1"; rr_after_rebind_binding "$(rr_hook sf4o 'python3 - "$RR_MANIFEST" <<'"'"'PY'"'"'
import json, sys
r = json.load(open(sys.argv[1])); r["owner_id"] = "other-task"; open(sys.argv[1], "w").write(json.dumps(r))
PY')"; }
rr_expect_postcheck_rollback() { # <id>
  local id=$1 out rc
  cp "$RR_META" "$RR_DIR/prior.meta"
  out=$(rr_write); rc=$?
  [ "$rc" != 0 ] || fail "$id: expected a refusal"$'\n'"$out"
  assert_contains "$out" 'error: slot rerecord refused: adopt_postcheck_failed' "$id"
  [ "$(rr_sha "$RR_META")" = "$(rr_sha "$RR_DIR/prior.meta")" ] || fail "$id: not rolled back"
  [ "$(rr_results)" = rolled-back ] || fail "$id: audit is '$(rr_results)'"
  RR_OUT=$out
}
# rr_expect_restored_tail <id> <output>: the refusal of a run that published its own record and then restored the prior
# record says so, names its rolled-back audit record, and never says that no record was changed.
rr_expect_restored_tail() {
  local a found=
  for a in $(rr_audits); do [ "$(rr_field "$a" result)" != rolled-back ] || found=$a; done
  [ -n "$found" ] || fail "$1: no rolled-back audit record"
  a=$found
  assert_contains "$2" "error: slot rerecord refused: adopt_postcheck_failed: " "$1"
  assert_contains "$2" "this run published task $RR_ID's record and then restored the prior record from $(rr_field "$a" archive); the audit record $a is rolled-back" "$1"
  assert_contains "$2" "; no manifest, copy or journal was changed" "$1"
  assert_not_contains "$2" "no record, manifest, copy or journal was changed" "$1: the refusal must not say that no record was changed"
}
# rr_expect_l20_stop <id> <output> <first-audit>: the stop after L20's failed resumed restore names the audit step 3 closed
# and the audit it was closing (RR_L13_AUDIT, left rolling-back), each exactly once, in one line.
rr_expect_l20_stop() {
  assert_contains "$2" "error: before stopping, this run reconciled earlier interrupted runs: audit $3 superseded-other (the audit was closed with the task record left unchanged), audit $RR_L13_AUDIT reads rolling-back (this run stopped while closing it); no manifest, copy or journal was changed" "$1"
  [ "$(printf '%s\n' "$2" | grep -c 'reconciled earlier interrupted runs')" = 1 ] || fail "$1: the step 3 entries were not named in exactly one line"$'\n'"$2"
  [ "$(printf '%s\n' "$2" | grep -c -F "audit $3 ")" = 1 ] || fail "$1: the first audit was not named exactly once"$'\n'"$2"
  [ "$(printf '%s\n' "$2" | grep -c -F "audit $RR_L13_AUDIT ")" = 1 ] || fail "$1: the audit being closed was not named exactly once"$'\n'"$2"
  [ "$(printf '%s\n' "$2" | grep -c 'this run stopped while')" = 1 ] || fail "$1: expected only the closing entry's 'this run stopped while'"$'\n'"$2"
}
# --- sensitivity controls (S) ---------------------------------------------------------------------
# Each control runs a named case through the shim with every enforcement point that reads the decisive fact set to
# allow, and passes only when the named assertion fails with the expected observation (the harm itself). A shimmed run
# that refuses, rolls back or fails for any other reason fails the control.

# shellcheck disable=SC2034
rr_adopt_verdict_allow='fm_slot_adopt_verdict() { printf "ok\t%s\n" "$(python3 -c "import json,sys; print(json.load(open(sys.argv[1])).get(\"repo_root\", \"\"))" "$1")"; }'

# rr_control_run <control> <case> [run args]: run the case's write through the shim and require that it published.
rr_control_run() {
  local control=$1 case_id=$2 before out rc
  shift 2
  before=$(rr_slot_lines)
  if [ "$#" -gt 0 ]; then out=$(rr_run "$@"); rc=$?; else out=$(rr_write); rc=$?; fi
  rr_control_published "$control" "$case_id" "$before" "$out" "$rc"
  RR_OUT=$out
}

rr_rollback_noop() { rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_rollback() { return 0; }'; }
rr_reconcile_noop() { rr_shim fm-slot-provision-lib.sh 'fm_slot_rerecord_reconcile_pending() { return 0; }'; }
# rr_once_control <case-function> <id>: the case fails with the once-check message when one outcome line is planted
# twice in its runs' output, and passes without the plant. Each run is in a subshell, so neither result is recorded.
rr_once_control() {
  local out rc
  out=$( (RR_RESULTS=; RR_PLANT_DUPLICATE="error: this run stopped (planted by the once-check sensitivity control)"; "$1") 2>&1 ); rc=$?
  rm -f "$TMP_ROOT/rr-once-violations"
  [ "$rc" != 0 ] || fail "$2: the case passed with a planted duplicate outcome line"$'\n'"$out"
  assert_contains "$out" "a run named one outcome more than once" "$2: the case did not fail on the once-check"
  out=$( (RR_RESULTS=; "$1") 2>&1 ); rc=$?
  rm -f "$TMP_ROOT/rr-once-violations"
  expect_code 0 "$rc" "$2: the case failed without the plant"$'\n'"$out"
}
# Should-fix 2: the post-publish owner re-read is decisive on its own. The owner changes after the rebind returned, and
# only the post-publish comparison is removed, so the identity re-read is the one check that can see it.
rr_skip_post_publish_comparison() {
  rr_wrap fm-slot-provision-lib.sh fm_slot_rerecord_inputs_unchanged
  rr_shim fm-slot-provision-lib.sh "fm_slot_rerecord_inputs_unchanged() { local n; n=\$(cat '$RR_DIR/inputs-calls' 2>/dev/null || echo 0); n=\$((n + 1)); echo \$n > '$RR_DIR/inputs-calls'; if [ \"\$n\" = 1 ]; then real_fm_slot_rerecord_inputs_unchanged \"\$@\"; return; fi; return 0; }"
}
#__REGISTRY__
