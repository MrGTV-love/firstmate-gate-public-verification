#!/usr/bin/env bash
# tests/fm-task-inbox-dedup.test.sh - bounded candidate scan and pure-bash
# byte matching for idempotent steering-inbox enqueues and sequence allocation.
#
# Contract validation:
#   Invariant: fm_task_inbox_write_idempotent returns an existing unhandled or
#     handled record path on exact byte-and-delivery-mode equality and otherwise
#     allocates max(seq)+1 across inbox root and handled/, while launching a
#     bounded O(1) number of external processes per enqueue regardless of
#     inbox/handled history size, first-line collisions, empty bodies, NUL
#     bytes, concurrent worker mv into handled/, nested directories, symlinks,
#     or newline-containing state paths; remote fm-send steers land within the
#     default remote budget behind a 1600-record handled/ folder.
#   Authority: bin/fm-task-inbox-lib.sh steering-inbox contract ("ONE owner of
#     the steering-inbox contract: the record format, sequence allocation, the
#     idempotent re-enqueue dedup, the handled/ acknowledgement") and
#     bin/fm-send.sh remote secondmate delivery budget (FM_SEND_REMOTE_BUDGET).
#   Boundary: fm_task_inbox_write_idempotent, fm_task_inbox_write,
#     fm_task_inbox_next_seq, fm_task_inbox_is_fire_and_forget, and
#     bin/fm-send.sh -> bin/fm-on.sh -> bin/fm-remote-secondmate-control.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
# shellcheck source=bin/fm-pending-reply-lib.sh
. "$ROOT/bin/fm-pending-reply-lib.sh"
# shellcheck source=bin/fm-marker-lib.sh
. "$ROOT/bin/fm-marker-lib.sh"
# shellcheck source=bin/fm-task-inbox-lib.sh
. "$ROOT/bin/fm-task-inbox-lib.sh"

SEND="$ROOT/bin/fm-send.sh"
TMP_ROOT=$(fm_test_tmproot fm-task-inbox-dedup)
TMP_ROOT=$(cd "$TMP_ROOT" && pwd)

inbox_lib() {  # <state> <function> [args...]
  local state=$1
  shift
  FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    fn=$2
    shift 2
    "$fn" "$@"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$@"
}

seed_handled_records() {  # <state> <task> <n> [body-prefix] [shared-first-line]
  local state=$1 task=$2 n=$3 prefix=${4:-handled record} shared=${5:-} dir i f
  dir="$state/$task.inbox/handled"
  mkdir -p "$dir"
  i=0
  while [ "$i" -lt "$n" ]; do
    i=$((i + 1))
    printf -v f '%s/%04d.msg' "$dir" "$i"
    if [ -n "$shared" ]; then
      printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\n%s\n%s %s\n' "$shared" "$prefix" "$i" > "$f"
    else
      printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\n[fm-from-firstmate] corr=%016x %s %s\nsecond line\n' "$((i * 7919))" "$prefix" "$i" > "$f"
    fi
  done
}

make_launch_counter() {  # <dir> -> echoes shim dir; launches log to <dir>/launches
  local dir=$1 tool real
  mkdir -p "$dir/shims"
  : > "$dir/launches"
  for tool in awk cat cmp grep sed tr cut head tail wc rm mv mkdir mktemp chmod date ls find sleep; do
    real=$(command -v "$tool") || fail "no real $tool to shim"
    printf '#!/bin/sh\nprintf "%%s\\n" "%s" >> "%s"\nexec "%s" "$@"\n' "$tool" "$dir/launches" "$real" > "$dir/shims/$tool"
    chmod +x "$dir/shims/$tool"
  done
  printf '%s' "$dir/shims"
}

count_fn_launches() {  # <dir> <fn> <state> <text> [mode] -> shimmed tool launches
  local dir=$1 fn=$2 state=$3 text=$4 mode=${5:-} shims
  shims=$(make_launch_counter "$dir")
  PATH="$shims:$PATH" FM_STATE_OVERRIDE="$state" bash -c '
    . "$1"
    "$2" "$3" t1 "$4" "$5" >/dev/null
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$fn" "$state" "$text" "$mode" || fail "$fn failed while counting launches"
  wc -l < "$dir/launches" | tr -d ' '
}

test_idempotent_scan_launches_do_not_grow_with_handled_records() {
  local dir small large rec text
  dir="$TMP_ROOT/idem-scale"
  mkdir -p "$dir/s50" "$dir/s1600"
  seed_handled_records "$dir/s50/state" t1 50
  seed_handled_records "$dir/s1600/state" t1 1600
  small=$(count_fn_launches "$dir/s50" fm_task_inbox_write_idempotent "$dir/s50/state" $'brand new steer text\nsecond line')
  large=$(count_fn_launches "$dir/s1600" fm_task_inbox_write_idempotent "$dir/s1600/state" $'brand new steer text\nsecond line')
  # Chunked grep (500 files/batch) adds at most a few bounded grep calls across 1600 files, never O(N) per-record forks.
  [ "$((large - small))" -le 6 ] \
    || fail "dedup launches grew with handled records: $small at 50 records, $large at 1600"
  [ -f "$dir/s1600/state/t1.inbox/1601.msg" ] || fail "new steer did not land at 1601.msg"
  # Re-running a handled body past the 500-file chunk boundary (record 1200) finds handled/1200.msg with O(1) launches.
  text=$(printf '[fm-from-firstmate] corr=%016x handled record %d\nsecond line\nEND' "$((1200 * 7919))" 1200)
  text=${text%END}
  rec=$(inbox_lib "$dir/s1600/state" fm_task_inbox_write_idempotent "$dir/s1600/state" t1 "$text") \
    || fail "re-run of handled record 1200 failed"
  [ "$rec" = "$dir/s1600/state/t1.inbox/handled/1200.msg" ] \
    || fail "re-run must return handled/1200.msg, got $rec"
  pass "inbox dedup: external launches stay bounded at 50 vs 1600 handled records ($small vs $large) and find deep handled matches"
}

test_idempotent_scan_launches_do_not_grow_on_first_line_collision_empty_or_nul() {
  local dir small large i f
  # 1. All 1600 records share the exact first line.
  dir="$TMP_ROOT/idem-collide"
  mkdir -p "$dir/s50" "$dir/s1600"
  seed_handled_records "$dir/s50/state" t1 50 "old tail" "shared first line"
  seed_handled_records "$dir/s1600/state" t1 1600 "old tail" "shared first line"
  small=$(count_fn_launches "$dir/s50" fm_task_inbox_write_idempotent "$dir/s50/state" $'shared first line\nnew tail')
  large=$(count_fn_launches "$dir/s1600" fm_task_inbox_write_idempotent "$dir/s1600/state" $'shared first line\nnew tail')
  [ "$((large - small))" -le 6 ] \
    || fail "launches grew when records share the first line: $small at 50, $large at 1600"
  [ -f "$dir/s1600/state/t1.inbox/1601.msg" ] || fail "new variant did not land as 1601.msg"

  # 2. Empty text (full-scan fallback) and NUL-byte records.
  dir="$TMP_ROOT/idem-empty-nul"
  mkdir -p "$dir/s50/state/t1.inbox/handled" "$dir/s1600/state/t1.inbox/handled"
  for ((i = 1; i <= 50; i++)); do
    printf -v f '%s/s50/state/t1.inbox/handled/%04d.msg' "$dir" "$i"
    printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\nshared first line\nnul\0body %d\n' "$i" > "$f"
  done
  for ((i = 1; i <= 1600; i++)); do
    printf -v f '%s/s1600/state/t1.inbox/handled/%04d.msg' "$dir" "$i"
    printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\nshared first line\nnul\0body %d\n' "$i" > "$f"
  done
  small=$(count_fn_launches "$dir/s50" fm_task_inbox_write_idempotent "$dir/s50/state" "")
  large=$(count_fn_launches "$dir/s1600" fm_task_inbox_write_idempotent "$dir/s1600/state" "")
  [ "$((large - small))" -le 6 ] \
    || fail "launches grew on empty-text fallback over NUL records: $small at 50, $large at 1600"
  [ -f "$dir/s1600/state/t1.inbox/1601.msg" ] || fail "empty steer behind 1600 NUL records did not land as 1601.msg"
  pass "inbox dedup: external launches stay bounded on 1600 shared-first-line collisions, empty text, and NUL records"
}

idem_odd_case() {  # <name> <printf-format> <text> <mode> <same|new>
  local name=$1 fmt=$2 text=$3 mode=$4 want=$5 state inbox out expect
  state="$TMP_ROOT/idem-odd-$name/state"
  inbox="$state/t1.inbox"
  mkdir -p "$inbox"
  # shellcheck disable=SC2059 # Format intentionally carries literal record bytes for edge cases.
  printf "$fmt" > "$inbox/001.msg"
  out=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$text" "$mode") || fail "$name: idempotent write failed"
  if [ "$want" = same ]; then expect="$inbox/001.msg"; else expect="$inbox/002.msg"; fi
  [ "$out" = "$expect" ] || fail "$name: expected $expect, got $out"
}

test_idempotent_dedup_exact_outcomes_and_links() {
  local state inbox long nl=$'\n' out r1 r2 text archive head faf
  state="$TMP_ROOT/idem-outcomes/state"
  inbox="$state/t1.inbox"
  mkdir -p "$state"
  long=$(printf 'L%.0s' $(seq 1 6000))
  idem() { inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "$@" || fail "idempotent write failed for: $1"; }
  for text in 'a.*b[c]\(d\)^$ +?|{}' '-n -e --' 'host: path: value' "$long${nl}tail" $'\n\nlead\nblank' 'same text' 'handled text'; do
    inbox_lib "$state" fm_task_inbox_write "$state" t1 "$text" >/dev/null || fail "seed write failed"
  done
  mv "$inbox/007.msg" "$inbox/handled/" || fail "could not acknowledge handled seed"
  inbox_lib "$state" fm_task_inbox_write "$state" t1 'same text' fire-and-forget >/dev/null || fail "seed faf failed"
  [ "$(idem 'a.*b[c]\(d\)^$ +?|{}')" = "$inbox/001.msg" ] || fail "regex-character first line did not dedup"
  [ "$(idem '-n -e --')" = "$inbox/002.msg" ] || fail "leading-dash first line did not dedup"
  [ "$(idem 'host: path: value')" = "$inbox/003.msg" ] || fail "colon first line did not dedup"
  [ "$(idem "$long${nl}tail")" = "$inbox/004.msg" ] || fail "6000-character first line did not dedup"
  [ "$(idem $'\n\nlead\nblank')" = "$inbox/005.msg" ] || fail "leading blank lines did not dedup"
  [ "$(idem 'same text')" = "$inbox/006.msg" ] || fail "ordinary text did not dedup onto ordinary record"
  [ "$(idem 'handled text')" = "$inbox/handled/007.msg" ] || fail "acknowledged text did not dedup onto handled record"
  [ "$(idem 'same text' fire-and-forget)" = "$inbox/008.msg" ] || fail "fire-and-forget text did not dedup onto fire-and-forget record"
  out=$(idem "$long${nl}other"); [ "$out" = "$inbox/009.msg" ] || fail "near miss (long first line) was not 009: $out"
  out=$(idem $'-n -e --\nmore'); [ "$out" = "$inbox/010.msg" ] || fail "near miss (leading dash) was not 010: $out"
  out=$(idem 'schema=fm-task-inbox.v1'); [ "$out" = "$inbox/011.msg" ] || fail "header-line text was not 011: $out"
  r1=$(idem ''); r2=$(idem '')
  [ "$r1" = "$inbox/012.msg" ] && [ "$r2" = "$r1" ] || fail "empty text did not dedup onto 012: $r1 vs $r2"
  # Twin in inbox root and handled/: unhandled record wins.
  cp "$inbox/006.msg" "$inbox/handled/000.msg"
  [ "$(idem 'same text')" = "$inbox/006.msg" ] || fail "unhandled twin must win over handled twin"

  head='schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n'
  faf='delivery=fire-and-forget\n'
  idem_odd_case nul-prefix "$head--\nabc\0def" abc '' new
  idem_odd_case nul-whole "$head--\n\0" '' '' new
  idem_odd_case invalid-utf8 "$head--\n\377\376 ok" $'\377\376 ok' '' same
  idem_odd_case cr-same "$head--\nx\r" $'x\r' '' same
  idem_odd_case cr-differs "$head--\nx\r" x '' new
  idem_odd_case trailing-newline-differs "$head--\na\n" a '' new
  idem_odd_case trailing-newline-same "$head--\na\n" $'a\n' '' same
  idem_odd_case empty-body "$head--\n" '' '' same
  idem_odd_case no-newline-after-separator "$head--" '' '' new
  idem_odd_case second-separator-in-body "$head--\n--\nq" $'--\nq' '' same
  idem_odd_case second-separator-not-the-body "$head--\n--\nq" q '' new
  idem_odd_case body-line-is-not-a-mode "$head--\ndelivery=fire-and-forget" delivery=fire-and-forget '' same
  idem_odd_case body-line-is-not-a-mode-faf "$head--\ndelivery=fire-and-forget" delivery=fire-and-forget fire-and-forget new
  idem_odd_case mode-header-faf "$head$faf--\nz" z fire-and-forget same
  idem_odd_case mode-header-ordinary-asks-faf "$head--\nz" z fire-and-forget new
  idem_odd_case mode-header-faf-asks-ordinary "$head$faf--\nz" z '' new
  idem_odd_case no-separator "$head" '' '' new

  # Symlinked handled/ directory and symlinked record file.
  state="$TMP_ROOT/idem-links/state"
  inbox="$state/t1.inbox"
  archive="$TMP_ROOT/idem-links/archive"
  mkdir -p "$inbox" "$archive"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\nexisting delivery' > "$archive/001.msg"
  ln -s "$archive" "$inbox/handled" || fail "could not symlink handled/"
  out=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "existing delivery") || fail "write behind linked handled/ failed"
  [ "$out" = "$inbox/handled/001.msg" ] || fail "record in linked handled/ not found: $out"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\nlinked record' > "$TMP_ROOT/idem-links/elsewhere.msg"
  ln -s "$TMP_ROOT/idem-links/elsewhere.msg" "$inbox/005.msg" || fail "could not symlink record"
  out=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 "linked record") || fail "write behind linked record failed"
  [ "$out" = "$inbox/005.msg" ] || fail "linked record file not found: $out"
  pass "inbox dedup: exact byte-and-mode outcomes hold across special first lines, odd byte shapes, twins, and symlinks"
}

interleave_grep_shim() {  # <dir> <counter-file>
  local dir=$1 real
  real=$(type -P grep)
  mkdir -p "$dir"
  cat > "$dir/grep" <<SHIM
#!/bin/bash
real="$real"; cnt="$2"
move() { [ ! -e "\$GREP_MOVE_SRC" ] || mv "\$GREP_MOVE_SRC" "\$GREP_MOVE_DST"; }
n=\$(cat "\$cnt" 2>/dev/null); n=\${n:-0}
[ "\$n" != "\$GREP_MOVE_BEFORE" ] || move
echo \$((n + 1)) > "\$cnt"
"\$real" "\$@"
rc=\$?
n=\$(cat "\$cnt" 2>/dev/null); n=\${n:-0}
[ "\$n" != "\$GREP_MOVE_BEFORE" ] || move
exit \$rc
SHIM
  chmod +x "$dir/grep"
}

test_idempotent_write_survives_ack_nested_dirs_and_newline_paths() {
  local state base k rec r2 shims cnt body n dups
  body=$'[fm-from-firstmate] corr=0123456789abcdef acknowledged mid-scan\nsecond line'
  for k in 0 1 2; do
    state="$TMP_ROOT/idem-ack-$k/state"
    base="$state/t1.inbox"
    shims="$TMP_ROOT/idem-ack-$k/shims"
    cnt="$TMP_ROOT/idem-ack-$k/count"
    seed_handled_records "$state" t1 19
    printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\n%s' "$body" > "$base/0020.msg"
    : > "$cnt"
    interleave_grep_shim "$shims" "$cnt"
    rec=$(PATH="$shims:$PATH" FM_STATE_OVERRIDE="$state" GREP_MOVE_BEFORE="$k" \
      GREP_MOVE_SRC="$base/0020.msg" GREP_MOVE_DST="$base/handled/0020.msg" bash -c '
        . "$1"
        fm_task_inbox_write_idempotent "$2" t1 "$3"
      ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$body") \
      || fail "same-correlation recovery failed at scan point $k"
    [ ! -e "$base/0020.msg" ] && [ -e "$base/handled/0020.msg" ] || fail "scan point $k: shim did not move 0020.msg"
    case "$rec" in
      "$base/0020.msg"|"$base/handled/0020.msg") ;;
      *) fail "scan point $k: expected original record 0020.msg, got $rec" ;;
    esac
    n=$(find "$base" -name '*.msg' | wc -l | tr -d ' ')
    [ "$n" = 20 ] || fail "scan point $k: expected 20 records, found $n"
    dups=$(grep -rlF -e 'acknowledged mid-scan' "$base" | wc -l | tr -d ' ')
    [ "$dups" = 1 ] || fail "scan point $k: correlation body appears in $dups records"
    [ -z "$(find "$base" -maxdepth 1 \( -name '.dedup.*' -o -name '.seq.lock*' \) | head -1)" ] \
      || fail "scan point $k: temp file or lock left behind"
  done

  # Fire-and-forget ack race across scan points AND mode-reader open failure
  # (matching fire-and-forget must dedup onto handled/; mismatched ordinary mode
  # must NOT collapse onto a fire-and-forget record that moved before open).
  for k in 0 1 2; do
    state="$TMP_ROOT/idem-ack-faf-$k/state"
    base="$state/t1.inbox"
    shims="$TMP_ROOT/idem-ack-faf-$k/shims"
    cnt="$TMP_ROOT/idem-ack-faf-$k/count"
    seed_handled_records "$state" t1 19
    printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\ndelivery=fire-and-forget\n--\n%s' "$body" > "$base/0020.msg"
    : > "$cnt"
    interleave_grep_shim "$shims" "$cnt"
    rec=$(PATH="$shims:$PATH" FM_STATE_OVERRIDE="$state" GREP_MOVE_BEFORE="$k" \
      GREP_MOVE_SRC="$base/0020.msg" GREP_MOVE_DST="$base/handled/0020.msg" bash -c '
        . "$1"
        fm_task_inbox_write_idempotent "$2" t1 "$3" fire-and-forget
      ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$body") \
      || fail "fire-and-forget recovery failed at scan point $k"
    [ "$rec" = "$base/handled/0020.msg" ] || [ "$rec" = "$base/0020.msg" ] \
      || fail "fire-and-forget scan point $k: expected 0020.msg, got $rec"
    [ "$(find "$base" -name '*.msg' | wc -l | tr -d ' ')" = 20 ] \
      || fail "fire-and-forget scan point $k wrote a duplicate record"

    # Mismatched ordinary write when fire-and-forget 0020.msg moves at scan point k.
    state="$TMP_ROOT/idem-ack-mismatch-$k/state"
    base="$state/t1.inbox"
    shims="$TMP_ROOT/idem-ack-mismatch-$k/shims"
    cnt="$TMP_ROOT/idem-ack-mismatch-$k/count"
    seed_handled_records "$state" t1 19
    printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\ndelivery=fire-and-forget\n--\n%s' "$body" > "$base/0020.msg"
    : > "$cnt"
    interleave_grep_shim "$shims" "$cnt"
    r2=$(PATH="$shims:$PATH" FM_STATE_OVERRIDE="$state" GREP_MOVE_BEFORE="$k" \
      GREP_MOVE_SRC="$base/0020.msg" GREP_MOVE_DST="$base/handled/0020.msg" bash -c '
        . "$1"
        fm_task_inbox_write_idempotent "$2" t1 "$3"
      ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state" "$body") \
      || fail "mismatched ordinary write failed at scan point $k"
    [ "$r2" = "$base/021.msg" ] \
      || fail "mismatched ordinary write collapsed onto fire-and-forget record at scan point $k: $r2"
  done

  # Root-only candidate interleaving across every [ check on 0020.msg (m=1..6):
  # candidate selection finishes with 0020.msg only in the inbox root, and the
  # worker moves 0020.msg -> handled/0020.msg immediately after the m-th [ test
  # on 0020.msg (covering post-stat/pre-open windows in candidate, mode, and
  # body checks) for both matching fire-and-forget and mismatched ordinary writes.
  run_stat_open_race() {  # <state-dir> <move-at> <write-mode> [override-snippet]
    local sdir=$1 m=$2 wmode=$3 snippet=${4:-}
    mkdir -p "$sdir/t1.inbox/handled"
    seed_handled_records "$sdir" t1 19
    printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\ndelivery=fire-and-forget\n--\n%s' "$body" > "$sdir/t1.inbox/0020.msg"
    FM_STATE_OVERRIDE="$sdir" RACE_SRC="$sdir/t1.inbox/0020.msg" \
      RACE_DST="$sdir/t1.inbox/handled/0020.msg" RACE_MOVE_AT="$m" \
      OVERRIDE_SNIPPET="$snippet" bash -c '
        . "$1"
        [ -z "$OVERRIDE_SNIPPET" ] || eval "$OVERRIDE_SNIPPET"
        function [ {
          builtin [ "$@"
          local rc=$? a
          if builtin [ -e "$RACE_SRC" ]; then
            for a in "$@"; do
              if builtin [ "$a" = "$RACE_SRC" ]; then
                RACE_HITS=$(( ${RACE_HITS:-0} + 1 ))
                if builtin [ "$RACE_HITS" -ge "$RACE_MOVE_AT" ]; then
                  mv "$RACE_SRC" "$RACE_DST"
                fi
                break
              fi
            done
          fi
          return "$rc"
        }
        fm_task_inbox_write_idempotent "$2" t1 "$3" "$4"
      ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$sdir" "$body" "$wmode"
  }

  for k in 1 2 3 4 5 6; do
    state="$TMP_ROOT/idem-stat-race-faf-$k/state"
    rec=$(run_stat_open_race "$state" "$k" fire-and-forget) \
      || fail "stat-open race m=$k matching fire-and-forget failed"
    [ "$rec" = "$state/t1.inbox/handled/0020.msg" ] || [ "$rec" = "$state/t1.inbox/0020.msg" ] \
      || fail "stat-open race m=$k matching fire-and-forget wrote duplicate: $rec"
    [ "$(find "$state/t1.inbox" -name '*.msg' | wc -l | tr -d ' ')" = 20 ] \
      || fail "stat-open race m=$k matching fire-and-forget left != 20 records"

    state="$TMP_ROOT/idem-stat-race-ord-$k/state"
    r2=$(run_stat_open_race "$state" "$k" "") \
      || fail "stat-open race m=$k mismatched ordinary failed"
    [ "$r2" = "$state/t1.inbox/021.msg" ] \
      || fail "stat-open race m=$k mismatched ordinary collapsed onto fire-and-forget: $r2"
  done

  # Sensitivity controls: verify the m=1..6 sweep rejects pre-check/open mutants
  # that return 1 or 2 on root open failure without retrying handled/.
  local mut_rc mutant_caught
  for mut_rc in 1 2; do
    mutant_caught=0
    for k in 1 2 3 4 5 6; do
      state="$TMP_ROOT/idem-mut-$mut_rc-$k/state"
      rec=$(run_stat_open_race "$state" "$k" fire-and-forget "
        fm_task_inbox_is_fire_and_forget() {
          local t=\$1 line found=1
          if [ ! -f \"\$t\" ]; then t=\"\${t%/*}/handled/\${t##*/}\"; [ -f \"\$t\" ] || return $mut_rc; fi
          while IFS= read -r line || [ -n \"\$line\" ]; do
            [ \"\$line\" != -- ] || break
            [ \"\$line\" != delivery=fire-and-forget ] || found=0
          done 2>/dev/null < \"\$t\" || return $mut_rc
          return \"\$found\"
        }") || true
      if [ "$rec" != "$state/t1.inbox/handled/0020.msg" ] && [ "$rec" != "$state/t1.inbox/0020.msg" ]; then
        mutant_caught=1
        break
      fi
    done
    [ "$mutant_caught" = 1 ] \
      || fail "stat-open race sweep failed to catch pre-check/open mutant returning $mut_rc"
  done

  # Nested directories inside inbox or handled/ are ignored.
  state="$TMP_ROOT/idem-nested/state"
  base="$state/t1.inbox"
  seed_handled_records "$state" t1 6
  mkdir -p "$base/extra" "$base/handled/extra"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\nnested twin\nsecond' > "$base/extra/001.msg"
  printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\n--\nnested twin\nsecond' > "$base/handled/extra/002.msg"
  rec=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'nested twin\nsecond') || fail "enqueue beside nested dirs failed"
  [ "$rec" = "$base/007.msg" ] || fail "nested dir file treated as record: $rec"
  r2=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'nested twin\nsecond') || fail "resend beside nested dirs failed"
  [ "$r2" = "$base/007.msg" ] || fail "resend did not match 007.msg: $r2"

  # State path containing a literal newline works on both candidate and fallback paths.
  state="$TMP_ROOT/idem-newline"$'\n'"state"
  base="$state/t1.inbox"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 $'same body\nsecond') || fail "write into newline path failed"
  r2=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'same body\nsecond') || fail "resend into newline path failed"
  [ "$r2" = "$rec" ] || fail "newline path candidate resend failed: $r2 vs $rec"
  mv "$rec" "$base/handled/001.msg"
  r2=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'same body\nsecond') || fail "handled resend into newline path failed"
  [ "$r2" = "$base/handled/001.msg" ] || fail "newline path handled resend failed: $r2"
  rec=$(inbox_lib "$state" fm_task_inbox_write "$state" t1 $'\nempty-first-line body') || fail "empty-first-line write into newline path failed"
  r2=$(inbox_lib "$state" fm_task_inbox_write_idempotent "$state" t1 $'\nempty-first-line body') || fail "empty-first-line resend into newline path failed"
  [ "$r2" = "$rec" ] || fail "newline path fallback resend failed: $r2 vs $rec"
  pass "inbox dedup: concurrent ack moves, nested directories, and newline state paths preserve exact dedup"
}

test_next_seq_and_plain_write_do_not_fork_per_record() {
  local state seq log dir small large
  state="$TMP_ROOT/seq-scale/state"
  log="$TMP_ROOT/seq-scale/forks.log"
  seed_handled_records "$state" t1 120
  : > "$state/t1.inbox/notes.msg"
  : > "$state/t1.inbox/12x.msg"
  : > "$state/t1.inbox/handled/abc.msg"
  : > "$log"
  seq=$(FM_STATE_OVERRIDE="$state" FORK_LOG="$log" bash -c '
    . "$1"
    fm_task_inbox_seq_of() { printf "x\n" >> "$FORK_LOG"; return 0; }
    fm_task_inbox_next_seq "$2"
  ' _ "$ROOT/bin/fm-task-inbox-lib.sh" "$state/t1.inbox") || fail "next_seq failed"
  [ "$seq" = 121 ] || fail "next_seq after 120 records should be 121, got $seq"
  [ ! -s "$log" ] || fail "next_seq invoked fm_task_inbox_seq_of per record"
  : > "$state/t1.inbox/handled/0998.msg"
  seq=$(inbox_lib "$state" fm_task_inbox_next_seq "$state/t1.inbox") || fail "next_seq high-seq failed"
  [ "$seq" = 999 ] || fail "next_seq after handled/0998.msg should be 999, got $seq"

  dir="$TMP_ROOT/plain-scale"
  mkdir -p "$dir/s50" "$dir/s1600"
  seed_handled_records "$dir/s50/state" t1 50
  seed_handled_records "$dir/s1600/state" t1 1600
  small=$(count_fn_launches "$dir/s50" fm_task_inbox_write "$dir/s50/state" "plain steer")
  large=$(count_fn_launches "$dir/s1600" fm_task_inbox_write "$dir/s1600/state" "plain steer")
  [ "$large" = "$small" ] || fail "plain write launches grew with handled records: $small vs $large"
  pass "inbox dedup: next_seq and plain write launch constant processes across 50 vs 1600 records"
}

test_remote_steer_lands_behind_1600_handled_records() {
  local dir fb rhome home inbox i f delivery first rc err pend corr before
  dir="$TMP_ROOT/remote-1600"
  fb="$dir/fakebin"
  mkdir -p "$fb"
  cat > "$fb/herdr" <<'SH'
#!/bin/sh
echo 'error: herdr server is not running (test fixture)' >&2
exit 1
SH
  cat > "$fb/fake-ssh" <<'SH'
#!/usr/bin/env bash
set -u
cat > /dev/null
while [ "$#" -gt 0 ]; do
  case "$1" in -o) shift 2 ;; --) shift; break ;; *) exit 90 ;; esac
done
shift 2
remote_home=$(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$3")
rargs=()
while IFS= read -r -d '' a; do rargs+=("$a"); done \
  < <(perl -MMIME::Base64=decode_base64 -e 'print decode_base64($ARGV[0])' "$4")
exec env FM_HOME="$remote_home" FM_ROOT_OVERRIDE="$FM_REMOTE_CODE_ROOT" \
  HERDR_SOCKET_PATH="$FM_TEST_NO_HERDR_SOCK" FM_BACKEND_HERDR_BIN="$FM_TEST_HERDR_BIN" \
  "$FM_REMOTE_CODE_ROOT/bin/${rargs[0]}" "${rargs[@]:1}"
SH
  chmod +x "$fb/herdr" "$fb/fake-ssh"

  rhome="$dir/rhome"
  home="$dir/home"
  mkdir -p "$rhome/state/parent-route" "$rhome/bin" "$home/state" "$home/data"
  printf 'rsm\n' > "$rhome/.fm-secondmate-home"
  printf '# remote secondmate home fixture\n' > "$rhome/AGENTS.md"
  fm_write_meta "$rhome/state/parent-route/rsm.meta" \
    "window=fm-remote:p1" "worktree=-" "project=-" "backend=herdr" \
    "endpoint_task_id=rsm" "harness=claude" "herdr_session=fm-remote" \
    "herdr_workspace_id=w1" "herdr_tab_id=t1" "herdr_pane_id=p1"
  fm_write_meta "$home/state/rsm.meta" \
    "window=fm-remote:p1" "endpoint_task_id=rsm" "harness=claude" \
    "kind=secondmate" "mode=secondmate" "yolo=off" "remote_host=remote-mac" \
    "remote_root=/remote/root" "remote_backend=herdr" \
    "remote_herdr_session=fm-remote" "remote_target=fm-remote:p1"
  printf '%s\n' "- rsm - remote test domain (host: remote-mac; root: /remote/root; home: $rhome; scope: remote testing; projects: alpha; added 2026-08-02)" \
    > "$home/data/secondmates.md"

  run_remote_send() {
    env -u HERDR_ENV -u HERDR_SESSION -u HERDR_TAB_ID -u HERDR_WORKSPACE_ID -u HERDR_CLIENT_SESSION -u FM_HERDR_RUNTIME \
      PATH="$fb:$PATH" FM_ROOT_OVERRIDE="$ROOT" FM_HOME="$home" FM_SEND_SETTLE=0 \
      FM_SSH_BIN="$fb/fake-ssh" FM_REMOTE_CODE_ROOT="$ROOT" \
      FM_TEST_NO_HERDR_SOCK="$dir/no-herdr.sock" FM_TEST_HERDR_BIN="$fb/herdr" \
      "$SEND" "$@"
  }

  # Probe once to capture the exact wire first line for fire-and-forget delivery.
  delivery=ddddeeeeffff0000
  run_remote_send rsm --fire-and-forget "$delivery" $'shared first line\nnew tail' >"$dir/p.out" 2>"$dir/p.err" \
    || fail "probe remote send failed: $(cat "$dir/p.err")"
  inbox="$rhome/state/parent-route/rsm.inbox"
  first=$(fm_task_inbox_body "$inbox/001.msg" | head -1)
  rm -f "$inbox/001.msg"
  mkdir -p "$inbox/handled"
  for ((i = 1; i <= 1600; i++)); do
    printf -v f '%s/handled/%04d.msg' "$inbox" "$i"
    printf 'schema=fm-task-inbox.v1\nat=2026-11-20T00:00:00Z\ndelivery=fire-and-forget\n--\n%s\nold tail %d\n' "$first" "$i" > "$f"
  done

  rc=0
  run_remote_send rsm "please rename the metric" >"$dir/out" 2>"$dir/err" || rc=$?
  err=$(cat "$dir/err")
  [ "$rc" -eq 0 ] || fail "remote steer behind 1600 handled records failed (rc $rc): $err"
  [ -f "$inbox/1601.msg" ] || fail "remote steer did not land at 1601.msg"
  pend=$(find "$home/state/pending-replies" -maxdepth 1 -type f ! -name '.*' | head -1)
  [ -n "$pend" ] || fail "marked remote steer created no pending-reply record"
  corr=$(fm_pending_reply_get "$pend" corr_id)
  [ "$(fm_task_inbox_body "$inbox/1601.msg")" = "${FM_FROMFIRST_MARK}$(fm_pending_reply_corr_token "$corr") please rename the metric" ] \
    || fail "1601.msg body mismatch"

  run_remote_send rsm --fire-and-forget "$delivery" $'shared first line\nnew tail' >"$dir/faf1.out" 2>"$dir/faf1.err" \
    || fail "fire-and-forget send behind 1600 shared-first-line records failed: $(cat "$dir/faf1.err")"
  [ -f "$inbox/1602.msg" ] || fail "fire-and-forget steer did not land at 1602.msg"
  before=$(cat "$inbox/1602.msg")
  run_remote_send rsm --fire-and-forget "$delivery" $'shared first line\nnew tail' >"$dir/faf2.out" 2>"$dir/faf2.err" \
    || fail "same-id resend behind 1600 shared-first-line records failed: $(cat "$dir/faf2.err")"
  [ "$(find "$inbox" -maxdepth 1 -name '*.msg' | wc -l | tr -d ' ')" = 2 ] \
    || fail "same-id resend did not dedup onto 1602.msg"
  [ "$(cat "$inbox/1602.msg")" = "$before" ] || fail "same-id resend rewrote 1602.msg"
  [ -z "$(find "$inbox" -maxdepth 1 \( -name '.dedup.*' -o -name '.staging.*' -o -name '.seq.lock*' \))" ] \
    || fail "remote steer left temporary or lock files behind"
  pass "fm-send remote: steer and same-id resend land within default budget behind 1600 handled records sharing its first line"
}

test_idempotent_scan_launches_do_not_grow_with_handled_records
test_idempotent_scan_launches_do_not_grow_on_first_line_collision_empty_or_nul
test_idempotent_dedup_exact_outcomes_and_links
test_idempotent_write_survives_ack_nested_dirs_and_newline_paths
test_next_seq_and_plain_write_do_not_fork_per_record
test_remote_steer_lands_behind_1600_handled_records
echo "all fm-task-inbox-dedup tests passed"
