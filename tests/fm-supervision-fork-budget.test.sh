#!/usr/bin/env bash
# tests/fm-supervision-fork-budget.test.sh - helper-level supervision budgets.
# The counter measures subshell-depth transitions, not all process starts;
# its bounds are helper-level budgets. For exact fork and spawn counts and
# host process-creation rates before/after, see:
# data/fm-supervision-fork-budget/evidence/R1-evidence.md
#
# User-supplied measurements from that evidence report compare main fd9b8b02
# with branch 400ec4b5, counting every fork and posix_spawn (not this counter):
#   quiet watcher poll cycle: 2,157 -> 366 process starts (-83%);
#   scan_signals quiet pass: 1,375 -> 83 starts;
#   owner-watchdog tick: 38 -> 13 starts;
#   crew-state pass over 44 live tasks: 12,203 -> 8,216 starts, with all 44
#     outputs byte-identical;
#   fleet snapshot on a frozen home: 13,756 -> 12,774 starts (summary),
#     14,404 -> 13,421 (json), byte-identical after dropping time fields.
# Host rates used the same sampler (host-rate.sh 240 5), the same 240-second
# window, and 8 lab watchers on a frozen copy of the same 38 tasks, in 3 paired
# rounds. Idle host rates ranged from 2,197 to 2,529 process starts/second;
# watchers added +221/second on main versus +37/second on the branch on average
# (-83%). Live homes have no after sample until rollout.
#
# These fixtures guard against per-row and per-task subshell growth in the hot
# helpers; they do not reproduce the whole-cycle measurements above.
#
# The optimized helpers must also answer exactly as the pipelines they replace
# did, because the same functions gate teardown and liveness decisions. The
# equivalence cases embed the replaced pipelines as references and compare both
# on the same inputs under the distinct Bash versions selected below, in C and
# an available UTF-8 locale.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

TMP_ROOT=$(fm_test_tmproot fm-supervision-fork-budget)
fm_git_identity fmtest fmtest@example.invalid

# Every distinct Bash this host offers: the running one, stock /bin/bash, and
# whatever `bash` resolves to on PATH.
test_interpreters() {
  local seen='' candidate version
  for candidate in "${BASH:-bash}" /bin/bash "$(command -v bash 2>/dev/null || true)"; do
    [ -n "$candidate" ] && [ -x "$candidate" ] || continue
    # shellcheck disable=SC2016 # Expanded by the candidate interpreter.
    version=$("$candidate" -c 'printf "%s" "$BASH_VERSION"' 2>/dev/null) || continue
    case " $seen " in *" $version "*) continue ;; esac
    seen="$seen $version"
    printf '%s\n' "$candidate"
  done
}

test_locales() {
  printf '%s\n' C
  if locale -a 2>/dev/null | grep -qx 'C.UTF-8'; then
    printf '%s\n' C.UTF-8
  elif locale -a 2>/dev/null | grep -qx 'en_US.UTF-8'; then
    printf '%s\n' en_US.UTF-8
  fi
}

# Run <script> under every interpreter and locale; any output is a mismatch
# report and fails the case.
run_everywhere() {  # <label> <script> [args...]
  local label=$1 script=$2 interpreter loc out
  shift 2
  while IFS= read -r interpreter; do
    while IFS= read -r loc; do
      out=$(LC_ALL=$loc "$interpreter" "$script" "$ROOT" "$@" 2>&1) \
        || fail "$label failed under $interpreter ($loc): $out"
      [ -z "$out" ] || fail "$label differs under $interpreter ($loc):"$'\n'"$out"
    done < <(test_locales)
  done < <(test_interpreters)
}

# The counter mechanism for the helper-level budgets described in the header.
# A measured script sources this after setup. The inherited DEBUG trap appends
# one byte to $FMB_LOG whenever BASH_SUBSHELL exceeds that shell's previous
# observed depth; the log length counts those transitions, not process starts.
COUNTER="$TMP_ROOT/counter.sh"
cat > "$COUNTER" <<'SH'
set -T
_FMB_PREV=0
trap '_fmb_d=$BASH_SUBSHELL; [ "$_fmb_d" -le "$_FMB_PREV" ] || printf x >> "$FMB_LOG"; _FMB_PREV=$_fmb_d' DEBUG
SH

# Run <script> once and print its measured subshell-depth transition count.
subshells_of() {  # <script> [args...]
  local script=$1 log="$TMP_ROOT/fmb.log" out
  shift
  : > "$log"
  out=$(FMB_LOG="$log" COUNTER="$COUNTER" "${BASH:-bash}" "$script" "$ROOT" "$@" 2>&1) \
    || fail "measured script failed: $out"
  [ -z "$out" ] || fail "measured script printed: $out"
  wc -c < "$log" | tr -d ' '
}

# --- the no-mistakes run ledger ----------------------------------------------

test_status_signature_matches_the_od_pipeline() {
  local dir="$TMP_ROOT/sig" script="$TMP_ROOT/sig.sh"
  mkdir -p "$dir/dir"
  printf 'working [at=1]: hi\n' > "$dir/a.status"
  : > "$dir/empty.status"
  printf 'x' > "$dir/sp ace.status"
  ln -s "$dir/a.status" "$dir/link.status"
  ln -s "$dir/nowhere" "$dir/dangling.status"
  ln -s "$dir/caf"$'\303\251' "$dir/utf-link.status"
  ln -s "$dir/a"$'\t'"b" "$dir/ctl-link.status"
  cat > "$script" <<'SH'
root=$1 dir=$2
. "$root/bin/fm-wake-lib.sh"
. "$root/bin/fm-classify-lib.sh"
_fm_wake_require_status
# A runner can carry any IFS; the helpers must not depend on the default one.
IFS=$'\t\n'

# The replaced signature, verbatim: separate stats and an od pipeline.
ref_signature() {
  local f=$1 size=${2-} ident=${3-} path_state link_target=- access kind encoded
  path_state=$(_status_observed_path_state "$f") || path_state=stat-error
  if [ -L "$f" ]; then
    link_target=$(readlink "$f" 2>/dev/null) || link_target=readlink-error
    kind=symlink
  elif [ ! -e "$f" ]; then
    kind=absent
  elif [ ! -f "$f" ]; then
    kind=nonregular
  elif [ -r "$f" ]; then
    kind=readable
  else
    kind=unreadable
  fi
  if [ -z "$size" ]; then
    size=$(_fm_status_file_size "$f") || size='size-error'
    size=${size//[[:space:]]/}
    case "$size" in ''|*[!0-9]*) size='size-error' ;; esac
  fi
  if [ -z "$ident" ]; then
    ident=$(_fm_open_decisions_file_ident "$f") || ident=identity-error
    [ -n "$ident" ] || ident=identity-error
  fi
  if [ -r "$f" ]; then access=readable; else access=unreadable; fi
  encoded=$(printf '%s\0%s\0%s\0%s\0%s\0%s' \
    "$size" "$ident" "$path_state" "$link_target" "$access" "$kind" \
    | LC_ALL=C od -An -v -tx1 | tr -d ' \n') || return 1
  printf 'r1:%s' "$encoded"
}

for f in "$dir/a.status" "$dir/empty.status" "$dir/sp ace.status" "$dir/missing.status" "$dir/dir" \
  "$dir/link.status" "$dir/dangling.status" "$dir/utf-link.status" "$dir/ctl-link.status"; do
  want=$(ref_signature "$f"; echo " rc=$?")
  got=$(status_observed_signature "$f"; echo " rc=$?")
  [ "$want" = "$got" ] || printf 'signature of %s: reference %q, helper %q\n' "$f" "$want" "$got"
  want=$(ref_signature "$f" 12 weak:1:2; echo " rc=$?")
  got=$(status_observed_signature "$f" 12 weak:1:2; echo " rc=$?")
  [ "$want" = "$got" ] || printf 'signature of %s with size and identity: reference %q, helper %q\n' "$f" "$want" "$got"
done
SH
  run_everywhere "status signature" "$script" "$dir"
  pass "the reported-state signature is byte-identical to the od pipeline for every file kind"
}

# --- the watcher's per-cycle scans -------------------------------------------

test_quiet_signal_scan_costs_one_stat_per_log() {
  local dir="$TMP_ROOT/scan" script="$TMP_ROOT/scan.sh" i count
  mkdir -p "$dir/state" "$dir/home"
  i=0
  while [ "$i" -lt 12 ]; do
    i=$((i + 1))
    printf 'working [at=%s]: step\n' "$i" > "$dir/state/task-$i.status"
  done
  cat > "$script" <<'SH'
root=$1 dir=$2
export FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/home"
# The watcher's source guard returns before its lock and loop: only functions load.
. "$root/bin/fm-watch.sh"
STATE="$dir/state"
for f in "$STATE"/*.status; do fm_wake_status_mark_current "$STATE" "$f" || echo "mark failed: $f"; done
out=$(scan_signals)
[ -z "$out" ] || echo "the scan was not quiet: $out"
. "$COUNTER"
scan_signals > /dev/null
trap - DEBUG
SH
  count=$(subshells_of "$script" "$dir")
  # One stat per log reads everything the signature needs; the old scan entered
  # about 19 subshells per log (233 for these 12). 12 logs plus a few constant reads.
  [ "$count" -le 40 ] \
    || fail "a quiet scan of 12 status logs entered $count subshells; the bound is 40 (the old cost was 233)"
  pass "a quiet scan of 12 status logs enters $count subshells (bound 40)"
}

# Twelve quiet status logs under <dir>/state, plus the helpers the marker
# budgets share. marker-setup.sh pins the constant identity held in
# <dir>/identity (strong by default), so a result does not depend on the host
# file system recording birth times, and offers mark_all, grow_logs and
# quiet_scan.
write_marker_fixture() {  # <dir>
  local dir=$1 i=0
  mkdir -p "$dir/state" "$dir/home"
  while [ "$i" -lt 12 ]; do
    i=$((i + 1))
    printf 'working [at=%s]: step\n' "$i" > "$dir/state/task-$i.status"
  done
  printf 'strong:16777232:123:2026-10-09 12:34:56' > "$dir/identity"
  cat > "$dir/identity-reader" <<SH
#!/bin/sh
cat "$dir/identity"
SH
  chmod +x "$dir/identity-reader"
  cat > "$TMP_ROOT/marker-setup.sh" <<'SH'
root=$1 dir=$2
export FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/home"
export FM_STATUS_IDENTITY_READER="$dir/identity-reader"
. "$root/bin/fm-watch.sh"
STATE="$dir/state"
mark_all() {  # also commit each heartbeat marker when asked
  local f task hb size ident
  for f in "$STATE"/*.status; do
    fm_wake_status_mark_current "$STATE" "$f" || echo "mark failed: $f"
    [ "${1-}" = heartbeat ] || continue
    task=${f##*/}; task=${task%.status}
    status_heartbeat_seen_marker_path_to hb "$STATE" "$task"
    _fm_status_file_size "$f" size
    _fm_open_decisions_file_ident "$f" ident
    status_presentation_marker_commit "$hb" "$f" "$size" "$ident" || echo "heartbeat mark failed: $f"
  done
}
grow_logs() {  # every log gains a line; only the seen marker follows it
  local f
  for f in "$STATE"/*.status; do printf 'working [at=9]: more\n' >> "$f"; done
  mark_all
}
quiet_scan() {
  local out
  out=$(scan_signals)
  [ -z "$out" ] || echo "the scan was not quiet: $out"
}
SH
}

# The heartbeat marker lags its log between heartbeats (it is rewritten only
# then), so a quiet scan meets a lagging marker on nearly every log. A lagging
# marker that no device migration can apply to must cost a handful of commands,
# not the per-byte signature decode: on an unchanged strong device, on a host
# without birth times (a weak identity), and after a device shift has already
# migrated the classified position of a marker whose reported size is stale.
# Prints "<current-marker commands> <lagging-marker commands>" for one scan.
lagging_scan_commands() {  # <dir> strong|weak|shifted
  local dir=$1 mode=$2 script="$TMP_ROOT/lagging-$2.sh" log="$TMP_ROOT/lagging-$2.log" out
  write_marker_fixture "$dir"
  [ "$mode" != weak ] || printf 'weak:16777232:123' > "$dir/identity"
  cat > "$script" <<'SH'
mode=$3
. "${0%/*}/marker-setup.sh"
mark_all heartbeat
quiet_scan
_FMB_COMMANDS=0
set -T
trap '_FMB_COMMANDS=$((_FMB_COMMANDS + 1))' DEBUG
scan_signals > /dev/null
trap - DEBUG
quiet=$_FMB_COMMANDS
grow_logs
if [ "$mode" = shifted ]; then
  printf 'strong:16777233:123:2026-10-09 12:34:56' > "$dir/identity"
  quiet_scan
  case "$(cat "$STATE/.hb-surfaced-task-1")" in
    *@strong:16777233:*) ;;
    *) echo "the scan did not migrate the classified heartbeat position to the new device" ;;
  esac
fi
quiet_scan
hb_before=$(cat "$STATE/.hb-surfaced-task-1")
_FMB_COMMANDS=0
trap '_FMB_COMMANDS=$((_FMB_COMMANDS + 1))' DEBUG
scan_signals > /dev/null
trap - DEBUG
[ "$(cat "$STATE/.hb-surfaced-task-1")" = "$hb_before" ] || echo "the scan rewrote a lagging $mode heartbeat marker it could not migrate"
printf '%s %s' "$quiet" "$_FMB_COMMANDS" > "$FMB_LOG"
SH
  : > "$log"
  out=$(FMB_LOG="$log" "${BASH:-bash}" "$script" "$ROOT" "$dir" "$mode" 2>&1) || fail "measured $mode script failed: $out"
  [ -z "$out" ] || fail "measured $mode script printed: $out"
  cat "$log"
}

test_lagging_marker_scan_costs_no_signature_decode() {
  local dir="$TMP_ROOT/lagging" script="$TMP_ROOT/lagging.sh" mode measured quiet lagging count added=''
  # 12 logs: a bound of 150 commands per log over the current-marker scan. The
  # per-byte decode this guards against added about 1100 per log.
  for mode in strong weak shifted; do
    measured=$(lagging_scan_commands "$dir-$mode" "$mode")
    read -r quiet lagging <<< "$measured"
    [ "$((lagging - quiet))" -le $((12 * 150)) ] \
      || fail "lagging $mode heartbeat markers added $((lagging - quiet)) commands to a quiet scan of 12 logs; the bound is $((12 * 150))"
    added="$added $mode=$((lagging - quiet))"
  done
  write_marker_fixture "$dir"
  cat > "$script" <<'SH'
. "${0%/*}/marker-setup.sh"
unset FM_STATUS_IDENTITY_READER
mark_all heartbeat
grow_logs
quiet_scan
. "$COUNTER"
scan_signals > /dev/null
trap - DEBUG
SH
  count=$(subshells_of "$script" "$dir")
  [ "$count" -le 40 ] \
    || fail "a quiet scan of 12 logs with lagging heartbeat markers entered $count subshells; the bound is 40"
  pass "lagging heartbeat markers add commands$added (bound $((12 * 150)) each) and keep the scan at $count subshells (bound 40)"
}

# The heartbeat backstop walks every status log, so a log with nothing past its
# classified offset must be answered without the owned capture a real read
# gets: each capture creates its output file with mktemp and costs about 200 ms,
# so 38 quiet logs would block the poll shell for seconds every heartbeat. A
# mktemp on PATH records those starts; a log with unread bytes is the control
# that proves the capture still runs, and still finds nothing to wake for.
test_quiet_heartbeat_scan_starts_no_owned_capture() {
  local dir="$TMP_ROOT/hb-quiet" script="$TMP_ROOT/hb-quiet.sh" log="$TMP_ROOT/hb-quiet.log" out quiet unread
  write_marker_fixture "$dir"
  mkdir -p "$dir/shim"
  cat > "$dir/shim/mktemp" <<SH
#!/bin/sh
printf x >> "\$FMB_MKTEMP_LOG"
exec $(command -v mktemp) "\$@"
SH
  chmod +x "$dir/shim/mktemp"
  cat > "$script" <<'SH'
. "${0%/*}/marker-setup.sh"
unset FM_STATUS_IDENTITY_READER
mark_all heartbeat
PATH="$dir/shim:$PATH"
export FMB_MKTEMP_LOG="$dir/mktemp.log"
captures() { wc -c < "$FMB_MKTEMP_LOG" | tr -d ' '; }
: > "$FMB_MKTEMP_LOG"
heartbeat_scan_finds_actionable
rc=$?
[ "$rc" -eq 1 ] || echo "a quiet heartbeat scan found work (rc=$rc): $FM_HEARTBEAT_SURFACE_ENDPOINTS"
quiet=$(captures)
printf 'working [at=9]: more\n' >> "$STATE/task-1.status"
: > "$FMB_MKTEMP_LOG"
heartbeat_scan_finds_actionable
rc=$?
[ "$rc" -eq 1 ] || echo "a heartbeat scan of one routine append found work (rc=$rc): $FM_HEARTBEAT_SURFACE_ENDPOINTS"
printf '%s %s' "$quiet" "$(captures)" > "$FMB_LOG"
SH
  out=$(FMB_LOG="$log" "${BASH:-bash}" "$script" "$ROOT" "$dir" 2>&1) || fail "measured script failed: $out"
  [ -z "$out" ] || fail "measured script printed: $out"
  read -r quiet unread < "$log"
  [ "$quiet" = 0 ] || fail "a quiet heartbeat scan of 12 status logs started $quiet owned captures; it needs none"
  [ "$unread" = 1 ] || fail "a heartbeat scan with one unread log started $unread owned captures; it needs exactly one"
  pass "a quiet heartbeat scan of 12 status logs starts no owned capture; one unread log starts one"
}

test_heartbeat_marker_path_matches_the_tr_pipeline() {
  local script="$TMP_ROOT/hb-path.sh"
  cat > "$script" <<'SH'
root=$1
. "$root/bin/fm-classify-lib.sh"
for task in task a.b x:y/z.w 'with space' trailing. .lead 'back\slash' '*' '[x]' 'café.id' $'tab\there' ''; do
  want=$(printf '%s/.hb-surfaced-%s' /state "$(printf '%s' "$task" | tr ':/.' '___')")
  got=$(status_heartbeat_seen_marker_path /state "$task")
  [ "$want" = "$got" ] || printf 'marker path of %q: reference %q, helper %q\n' "$task" "$want" "$got"
  status_heartbeat_seen_marker_path_to direct /state "$task"
  [ "$want" = "$direct" ] || printf 'marker path _to of %q: reference %q, helper %q\n' "$task" "$want" "$direct"
done
SH
  run_everywhere "heartbeat marker path" "$script"
  pass "the heartbeat marker path is byte-identical to the tr pipeline for every task id shape"
}

test_recorded_windows_reads_each_task_without_a_subshell() {
  local dir="$TMP_ROOT/windows" script="$TMP_ROOT/windows.sh" i count
  mkdir -p "$dir/state" "$dir/home"
  i=0
  while [ "$i" -lt 20 ]; do
    i=$((i + 1))
    fm_write_meta "$dir/state/task-$i.meta" "window=firstmate:fm-task-$i" "kind=ship"
  done
  cat > "$script" <<'SH'
root=$1 dir=$2
export FM_STATE_OVERRIDE="$dir/state" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/home"
. "$root/bin/fm-watch.sh"
STATE="$dir/state"
. "$COUNTER"
recorded_windows > "$dir/windows.out"
trap - DEBUG
SH
  count=$(subshells_of "$script" "$dir")
  [ "$(wc -l < "$dir/windows.out" | tr -d ' ')" -eq 20 ] \
    || fail "recorded_windows must still list every task's window: $(cat "$dir/windows.out")"
  [ "$count" -le 4 ] \
    || fail "listing 20 task windows entered $count subshells; the bound is 4 (the old cost was 80)"
  pass "listing 20 task windows enters $count subshells (bound 4)"
}

# --- the record scan behind every window lookup ------------------------------

# fm_backend_meta_for_window as it stood at commit 93f53b082: one command
# substitution for each of the two fields of every record it scans. The cases
# below source this as their reference.
WINDOW_REFERENCE="$TMP_ROOT/window-reference.sh"
cat > "$WINDOW_REFERENCE" <<'SH'
ref_meta_get() {
  local line value=''
  if [ -f "$1" ]; then
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        "$2="*) value=${line#*=} ;;
      esac
    done < "$1" 2>/dev/null || true
  fi
  printf '%s' "$value"
}
ref_meta_for_window() {
  local target=$1 state=$2 meta window terminal
  for meta in "$state"/*.meta; do
    [ -e "$meta" ] || continue
    window=$(ref_meta_get "$meta" window)
    terminal=$(ref_meta_get "$meta" terminal)
    { [ -n "$window" ] && [ "$window" = "$target" ]; } || { [ -n "$terminal" ] && [ "$terminal" = "$target" ]; } || continue
    printf '%s' "$meta"
    return 0
  done
  return 1
}
SH

# Task records whose windows are shared, missing, repeated, unterminated, or
# spelled with characters a shell treats specially.
write_window_fixture() {  # <state-dir>
  local state=$1
  mkdir -p "$state/o-dir.meta"
  printf 'window=sess:fm-dup\nkind=secondmate\nbackend=herdr\nharness=codex\n' > "$state/a-dup.meta"
  printf 'window=sess:fm-dup\nkind=ship\n' > "$state/b-dup.meta"
  printf 'backend=orca\nwindow=fm-orca\nterminal=term_1\nharness=claude\n' > "$state/c-orca.meta"
  printf 'terminal=sess:fm-dup\nwindow=sess:fm-other\n' > "$state/d-term.meta"
  printf 'kind=ship\nharness=pi\n' > "$state/e-nowindow.meta"
  : > "$state/f-empty.meta"
  printf 'window=old\nwindow=sess:fm-two\nkind=scout\nkind=ship\nbackend=\n' > "$state/g-two.meta"
  printf 'window=sess:fm-noeol' > "$state/h-noeol.meta"
  printf 'window=a=b=c\nharness=omp\n' > "$state/i-equals.meta"
  printf 'window=my session:fm odd\n' > "$state/j-space.meta"
  printf 'window=*:fm-[x]?\nbackend=cmux\n' > "$state/k-glob.meta"
  printf 'window=s\303\251ss:fm-\303\274n\303\257\nkind=secondmate\n' > "$state/l-utf.meta"
  printf 'window=sess:fm-a.b\nbackend=herdr\n' > "$state/m-collide.meta"
  printf 'window=sess:fm-a_b\nbackend=zellij\n' > "$state/n-collide.meta"
  # shellcheck disable=SC2016 # The window is spelled with a literal dollar sign.
  printf '%s\n' 'window=it'\''s "q" $HOME \ back' > "$state/p-quote.meta"
  printf 'window=\nterminal=t9\n' > "$state/q-emptywin.meta"
  printf 'window=___\n' > "$state/r-under.meta"
  printf 'window=sess:fm-cr\r\n' > "$state/s-cr.meta"
  printf 'window=-n\n' > "$state/t-dash.meta"
  printf 'window=  lead and trail  \nterminal=\t\n' > "$state/u-blank.meta"
  {
    # shellcheck disable=SC2016 # The same literal dollar sign as the record above.
    printf '%s\n' sess:fm-dup fm-orca term_1 sess:fm-other old sess:fm-two sess:fm-noeol \
      a=b=c a 'my session:fm odd' '*:fm-[x]?' '*' sess:fm-a.b sess:fm-a_b sess:fm-a-b \
      'it'\''s "q" $HOME \ back' t9 ___ _ sess:fm-cr -n sess:fm-none unknown o-dir \
      '  lead and trail  ' 'lead and trail' ''
    printf 's\303\251ss:fm-\303\274n\303\257\nsess:fm-cr\r\n\t\n'
  } > "$state/targets"
}

test_window_record_scan_answers_as_the_substitution_scan_did() {
  local script="$TMP_ROOT/window-scan.sh" state="$TMP_ROOT/window-scan"
  cat > "$script" <<'SH'
root=$1 dir=$2
. "$root/bin/fm-backend.sh"
. "$3"
n=0
while IFS= read -r t || [ -n "$t" ]; do
  n=$((n + 1))
  got=$(fm_backend_meta_for_window "$t" "$dir"; printf ' rc=%s' "$?")
  want=$(ref_meta_for_window "$t" "$dir"; printf ' rc=%s' "$?")
  [ "$got" = "$want" ] || printf 'record of %q: %q, reference %q\n' "$t" "$got" "$want"
done < "$dir/targets"
# The comparison is empty of meaning unless the targets were read and some hit.
[ "$n" -ge 30 ] || printf 'only %s targets were compared\n' "$n"
got=$(fm_backend_meta_for_window sess:fm-dup "$dir")
[ "$got" = "$dir/a-dup.meta" ] || printf 'a shared window did not resolve to its first record: %q\n' "$got"
got=$(fm_backend_meta_for_window sess:fm-none "$dir"; printf ' rc=%s' "$?")
[ "$got" = ' rc=1' ] || printf 'an unrecorded window resolved: %q\n' "$got"
# A record that cannot be read answers as an empty one in both scans; both
# print the shell's own complaint, which every caller discards.
chmod 000 "$dir/g-two.meta"
got=$(fm_backend_meta_for_window sess:fm-two "$dir" 2>/dev/null; printf ' rc=%s' "$?")
want=$(ref_meta_for_window sess:fm-two "$dir" 2>/dev/null; printf ' rc=%s' "$?")
chmod 644 "$dir/g-two.meta"
[ "$got" = "$want" ] || printf 'unreadable record: %q, reference %q\n' "$got" "$want"
SH
  mkdir -p "$state"
  write_window_fixture "$state"
  run_everywhere "window record scan" "$script" "$state" "$WINDOW_REFERENCE"
  pass "the window record scan answers byte for byte as the substitution scan did"
}

# Every window of 20 records is looked up once, as a watcher pass does. Each
# lookup is one command substitution of the caller; the scan inside it must add
# none. The reference scan adds two for each record it reads up to the match,
# 2 * (1 + 2 + ... + 20) = 420, so it enters 440 and proves the counter sees them.
test_window_record_scan_starts_no_process_per_record() {
  local script="$TMP_ROOT/window-work.sh" dir="$TMP_ROOT/window-work" i=0 new ref
  cat > "$script" <<'SH'
root=$1 dir=$2 mode=$3
. "$root/bin/fm-backend.sh"
. "$4"
. "$COUNTER"
while IFS= read -r w; do
  if [ "$mode" = reference ]; then
    meta=$(ref_meta_for_window "$w" "$dir/state")
  else
    meta=$(fm_backend_meta_for_window "$w" "$dir/state")
  fi
  [ -f "$meta" ] || { trap - DEBUG; echo "no record for $w"; exit 1; }
done < "$dir/windows"
trap - DEBUG
SH
  mkdir -p "$dir/state"
  : > "$dir/windows"
  while [ "$i" -lt 20 ]; do
    i=$((i + 1))
    fm_write_meta "$dir/state/task-$(printf '%02d' "$i").meta" "window=firstmate:fm-task-$i" kind=ship harness=claude backend=tmux
    printf 'firstmate:fm-task-%s\n' "$i" >> "$dir/windows"
  done
  new=$(subshells_of "$script" "$dir" scan "$WINDOW_REFERENCE") || exit 1
  ref=$(subshells_of "$script" "$dir" reference "$WINDOW_REFERENCE") || exit 1
  [ "$ref" -ge 400 ] \
    || fail "the counter does not see the per-record substitutions: the reference scan entered $ref subshells over 20 records"
  [ "$new" -le 24 ] \
    || fail "looking up 20 windows entered $new subshells; the bound is 24, one per lookup (the substitution scan entered $ref)"
  pass "looking up 20 windows enters $new subshells (bound 24; the substitution scan entered $ref)"
}

# --- the process-event owner watchdog ----------------------------------------

test_owner_watchdog_tick_subshell_budget() {
  local dir="$TMP_ROOT/tick" script="$TMP_ROOT/tick.sh" count
  mkdir -p "$dir/state/procevent"
  chmod 700 "$dir/state"
  cat > "$script" <<'SH'
root=$1 dir=$2
STATE="$dir/state"
. "$root/bin/fm-wake-lib.sh"
. "$root/bin/fm-pr-lib.sh"
. "$root/bin/fm-procevent-lib.sh"
pid=$$
identity=$(fm_pid_identity "$pid") || { echo "no identity"; exit 0; }
fm_procevent_owner_lease_touch "$STATE" || { echo "no lease"; exit 0; }
state_identity=$(fm_procevent_claim_state_root_identity "$STATE") || { echo "no state identity"; exit 0; }
IFS=$'\t' read -r _ state_device state_inode _ _ <<< "$state_identity"
. "$COUNTER"
# The owner watchdog's per-tick checks, as bin/fm-procevent.sh cmd_owner_watchdog runs them.
for _ in 1 2 3 4 5; do
  fm_procevent_pid_state "$pid" "$identity" || echo "runner not live"
  state_identity=$(fm_procevent_claim_state_root_identity "$STATE" 2>/dev/null || true)
  IFS=$'\t' read -r _ current_device current_inode _ _ <<< "$state_identity"
  [ "$current_device" = "$state_device" ] && [ "$current_inode" = "$state_inode" ] || echo "state root identity moved"
  fm_procevent_owner_alive "$STATE" 600 || echo "lease not fresh"
done
trap - DEBUG
SH
  count=$(subshells_of "$script" "$dir")
  # The old tick entered about 23 subshells (38 processes), 115 for five. The
  # identity read, the state-root stat and the lease age are the only readers
  # left; the bound leaves room for the /proc form of the identity read on Linux.
  [ "$count" -le 80 ] \
    || fail "five owner-watchdog ticks entered $count subshells; the bound is 80 (the old cost was 115)"
  pass "five owner-watchdog ticks enter $count subshells (bound 80)"
}

# A detached runner is started with its own IFS. The state-root checks split one
# stat line into fields, and a split that trusted the default IFS read a
# one-field line, saw no owner, and refused every claim.
test_state_root_checks_do_not_depend_on_ifs() {
  local dir="$TMP_ROOT/ifs" script="$TMP_ROOT/ifs.sh"
  mkdir -p "$dir/state"
  chmod 700 "$dir/state"
  cat > "$script" <<'SH'
root=$1 dir=$2
. "$root/bin/fm-wake-lib.sh"
. "$root/bin/fm-pr-lib.sh"
. "$root/bin/fm-procevent-lib.sh"
IFS=$'\t\n'
fm_procevent_state_root_resolve "$dir/state" > /dev/null || echo "resolve refused the state root under a tab-and-newline IFS"
identity=$(fm_procevent_claim_state_root_identity "$dir/state") || echo "identity refused the state root under a tab-and-newline IFS"
case "$identity" in *"$dir/state"*) ;; *) echo "identity did not name the state root: $identity" ;; esac
SH
  run_everywhere "state root checks" "$script" "$dir"
  pass "the state-root checks work under a tab-and-newline IFS"
}

# --- process identity ---------------------------------------------------------

test_pid_identity_trim_matches_sed_for_multiline_commands() {
  local dir="$TMP_ROOT/ident" script="$TMP_ROOT/ident.sh" shim="$TMP_ROOT/ident-shim"
  mkdir -p "$dir" "$shim"
  # A ps whose command column holds newlines and leading blanks.
  cat > "$shim/ps" <<'SH'
#!/bin/sh
printf '  Thu Oct  8 12:00:00 2026 bash -c first\n   second line\n\n    third\n'
SH
  chmod +x "$shim/ps"
  cat > "$script" <<'SH'
root=$1 shim=$2
PATH="$shim:$PATH"
FM_PROC_ROOT_OVERRIDE="$shim/no-proc"
. "$root/bin/fm-wake-lib.sh"
got=$(fm_pid_identity "$$"; echo "|rc=$?")
want=$(printf '%s\n' "$(printf '  Thu Oct  8 12:00:00 2026 bash -c first\n   second line\n\n    third\n')" | sed 's/^[[:space:]]*//'; echo "|rc=0")
[ "$got" = "$want" ] || printf 'identity: reference %q, helper %q\n' "$want" "$got"
SH
  run_everywhere "pid identity" "$script" "$shim"
  pass "a multi-line ps command column is trimmed line by line, exactly as sed did"
}

# --- pass-scoped window cache & lock owner cleanup --------------------------

test_window_pass_cache_equivalence_and_subshells() {
  local script="$TMP_ROOT/pass-cache.sh" budget="$TMP_ROOT/pass-cache-budget.sh"
  local dir="$TMP_ROOT/pass-cache" state="$TMP_ROOT/pass-cache/state" i=0 count
  mkdir -p "$state" "$dir/home"
  write_window_fixture "$state"
  cat > "$script" <<'SH'
root=$1 dir=$2 state="$2/state"
export FM_STATE_OVERRIDE="$state" FM_HOME="$dir/home" FM_ROOT_OVERRIDE="$dir/home"
. "$root/bin/fm-watch.sh"
STATE="$state"
while IFS= read -r t || [ -n "$t" ]; do
  want_task=$(window_to_task "$t" "$state")
  want_kind=$(window_kind "$t")
  want_backend=$(window_backend "$t")
  want_harness=$(window_harness "$t")
  want_label=$(window_label "$t")
  fm_window_cache_build "$state"
  got_task=$(window_to_task "$t" "$state")
  got_kind=$(window_kind "$t")
  got_backend=$(window_backend "$t")
  got_harness=$(window_harness "$t")
  got_label=$(window_label "$t")
  fm_window_cache_clear
  [ "$got_task" = "$want_task" ] || printf 'task %q: cached %q != uncached %q\n' "$t" "$got_task" "$want_task"
  [ "$got_kind" = "$want_kind" ] || printf 'kind %q: cached %q != uncached %q\n' "$t" "$got_kind" "$want_kind"
  [ "$got_backend" = "$want_backend" ] || printf 'backend %q: cached %q != uncached %q\n' "$t" "$got_backend" "$want_backend"
  [ "$got_harness" = "$want_harness" ] || printf 'harness %q: cached %q != uncached %q\n' "$t" "$got_harness" "$want_harness"
  [ "$got_label" = "$want_label" ] || printf 'label %q: cached %q != uncached %q\n' "$t" "$got_label" "$want_label"
done < "$state/targets"
fm_window_cache_build "$state"
printf 'window=sess:fm-midpass\nkind=scout\nbackend=herdr\nharness=codex\n' > "$state/z-midpass.meta"
mid_task=$(window_to_task sess:fm-midpass "$state")
mid_kind=$(window_kind sess:fm-midpass)
mid_backend=$(window_backend sess:fm-midpass)
mid_harness=$(window_harness sess:fm-midpass)
rm -f "$state/z-midpass.meta"
fm_window_cache_clear
[ "$mid_task:$mid_kind:$mid_backend:$mid_harness" = 'z-midpass:scout:herdr:codex' ] \
  || printf 'midpass miss failed: %s\n' "$mid_task:$mid_kind:$mid_backend:$mid_harness"
printf 'window=sess:fm-rep\nkind=ship\nkind=secondmate\nkind=\nbackend=\nbackend=herdr\nharness=pi\nharness=omp\n' \
  > "$state/z-rep.meta"
want_rep=$'ship\nsecondmate|\nherdr|pi\nomp'
got_rep="$(window_kind sess:fm-rep)|$(window_backend sess:fm-rep)|$(window_harness sess:fm-rep)"
[ "$got_rep" = "$want_rep" ] || printf 'uncached repeated keys: %q\n' "$got_rep"
fm_window_cache_build "$state"
got_rep="$(window_kind sess:fm-rep)|$(window_backend sess:fm-rep)|$(window_harness sess:fm-rep)"
fm_window_cache_clear
rm -f "$state/z-rep.meta"
[ "$got_rep" = "$want_rep" ] || printf 'cached repeated keys: %q\n' "$got_rep"
printf 'window=sess:fm-sym\nkind=ship\nbackend=tmux\n' > "$dir/sym-target.meta"
ln -s "$dir/sym-target.meta" "$state/z-sym.meta"
fm_window_cache_build "$state"
sym_task=$(window_to_task sess:fm-sym "$state")
rm -f "$state/z-sym.meta" "$dir/sym-target.meta"
# Mid-pass reassignment: old record removed/replaced and endpoint assigned to another task.
printf 'window=sess:fm-reassign\nkind=ship\nbackend=tmux\n' > "$state/z-old.meta"
fm_window_cache_build "$state"
[ "$(window_to_task sess:fm-reassign "$state")" = 'z-old' ] || printf 'pre-reassign mismatch\n'
printf 'window=sess:fm-moved\nkind=ship\nbackend=tmux\n' > "$state/z-old.meta.tmp"
mv "$state/z-old.meta.tmp" "$state/z-old.meta"
printf 'window=sess:fm-reassign\nkind=secondmate\nbackend=herdr\n' > "$state/z-new.meta"
re_task=$(window_to_task sess:fm-reassign "$state")
re_kind=$(window_kind sess:fm-reassign)
re_back=$(window_backend sess:fm-reassign)
rm -f "$state/z-old.meta" "$state/z-new.meta"
[ "$re_task:$re_kind:$re_back" = 'z-new:secondmate:herdr' ] \
  || printf 'reassigned cached endpoint mismatch: %s\n' "$re_task:$re_kind:$re_back"
fm_window_cache_clear
[ "$sym_task" = 'z-sym' ] || printf 'symlinked meta failed: %s\n' "$sym_task"
SH
  run_everywhere "window pass cache" "$script" "$dir"

  mkdir -p "$dir/budget-state" "$dir/budget-home"
  : > "$dir/budget-windows"
  while [ "$i" -lt 20 ]; do
    i=$((i + 1))
    fm_write_meta "$dir/budget-state/task-$(printf '%02d' "$i").meta" \
      "window=firstmate:fm-task-$i" kind=ship harness=claude backend=tmux
    printf 'firstmate:fm-task-%s\n' "$i" >> "$dir/budget-windows"
  done
  cat > "$budget" <<'SH'
root=$1 dir=$2
export FM_STATE_OVERRIDE="$dir/budget-state" FM_HOME="$dir/budget-home" FM_ROOT_OVERRIDE="$dir/budget-home"
. "$root/bin/fm-watch.sh"
STATE="$dir/budget-state"
. "$COUNTER"
fm_window_cache_build "$STATE"
while IFS= read -r w; do
  window_kind_to k "$w"
  window_to_task_to t "$w" "$STATE"
  window_backend_to b "$w"
  window_harness_to h "$w"
  window_label_to l "$w"
  [ -n "$t" ] && [ -n "$k" ] && [ -n "$b" ] && [ -n "$h" ] && [ -n "$l" ] || { trap - DEBUG; echo "missing $w"; exit 1; }
done < "$dir/budget-windows"
fm_window_cache_clear
trap - DEBUG
SH
  count=$(subshells_of "$budget" "$dir")
  [ "$count" -le 2 ] || fail "cached 20-window pass entered $count subshells; bound is 2"
  pass "the pass-scoped window cache matches uncached lookups (including mid-pass records) in $count subshells"
}

test_lock_discard_owner_cleans_nested_owner_symlinks() {
  local dir="$TMP_ROOT/lock-discard" state="$TMP_ROOT/lock-discard/state"
  local stray_dot stray_plain target keep_dir sym_owner real_target
  mkdir -p "$state"
  (
    export FM_STATE_OVERRIDE="$state"
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_lock_try_create "$state/.watch.lock" || exit 1
    [ -n "$FM_LOCK_OWNER_DIR" ] && [ -d "$FM_LOCK_OWNER_DIR" ] || exit 1
    target=$(mktemp -d "$state/.watch.lock.owner.XXXXXX")
    stray_dot="$FM_LOCK_OWNER_DIR/.watch.lock.owner.nested1"
    stray_plain="$FM_LOCK_OWNER_DIR/plain.lock.owner.nested2"
    ln -s "$target" "$stray_dot"
    ln -s "$target" "$stray_plain"
    fm_lock_remove_path "$state/.watch.lock" || exit 1
    [ ! -e "$FM_LOCK_OWNER_DIR" ] || { echo "owner dir leaked: $FM_LOCK_OWNER_DIR"; exit 1; }
    [ -d "$target" ] || { echo "stray target dir should remain untouched"; exit 1; }
    rmdir "$target"
    keep_dir=$(mktemp -d "$state/.keep.lock.owner.XXXXXX")
    mkdir -p "$keep_dir/sub.owner.dir"
    fm_lock_discard_owner "$keep_dir"
    [ -d "$keep_dir/sub.owner.dir" ] || { echo "non-symlink dir removed"; exit 1; }
    rm -rf "$keep_dir"
    real_target="$dir/real-target"
    mkdir -p "$real_target"
    : > "$real_target/pid"
    sym_owner="$state/.sym.lock.owner.fake"
    ln -s "$real_target" "$sym_owner"
    fm_lock_discard_owner "$sym_owner"
    [ -f "$real_target/pid" ] || { echo "symlinked ownerdir target was touched"; exit 1; }
  ) || fail "fm_lock_discard_owner nested-symlink hygiene check failed"
  pass "fm_lock_discard_owner removes nested owner symlinks without traversing non-owner or symlink targets"
}

test_lock_concurrent_try_create_release_leaves_no_owner_dirs() {
  local dir="$TMP_ROOT/lock-contend" state="$TMP_ROOT/lock-contend/state" p pids=() leaked
  mkdir -p "$state"
  for p in 1 2 3 4; do
    FM_STATE_OVERRIDE="$state" bash -c '
      . "$1"
      i=0
      while [ "$i" -lt 25 ]; do
        i=$((i + 1))
        if fm_lock_try_create "$2"; then
          fm_lock_release "$2"
        fi
      done
    ' _ "$ROOT/bin/fm-wake-lib.sh" "$state/.contend.lock" &
    # shellcheck disable=SC2031 # $! is read in the shell that started the job.
    pids+=("$!")
  done
  for p in "${pids[@]}"; do
    wait "$p" || fail "lock contention worker failed"
  done
  leaked=$(find "$state" -maxdepth 1 -name '*.owner.*' -print)
  [ -z "$leaked" ] || fail "concurrent try_create/release leaked owner dirs: $leaked"
  [ ! -e "$state/.contend.lock" ] && [ ! -L "$state/.contend.lock" ] \
    || fail "concurrent try_create/release left lock behind"
  pass "concurrent fm_lock_try_create and fm_lock_release leave zero owner directories"
}

fm_test_only

test_status_signature_matches_the_od_pipeline
test_quiet_signal_scan_costs_one_stat_per_log
test_lagging_marker_scan_costs_no_signature_decode
test_quiet_heartbeat_scan_starts_no_owned_capture
test_heartbeat_marker_path_matches_the_tr_pipeline
test_recorded_windows_reads_each_task_without_a_subshell
test_window_record_scan_answers_as_the_substitution_scan_did
test_window_record_scan_starts_no_process_per_record
test_owner_watchdog_tick_subshell_budget
test_state_root_checks_do_not_depend_on_ifs
test_pid_identity_trim_matches_sed_for_multiline_commands
test_window_pass_cache_equivalence_and_subshells
test_lock_discard_owner_cleans_nested_owner_symlinks
test_lock_concurrent_try_create_release_leaves_no_owner_dirs
