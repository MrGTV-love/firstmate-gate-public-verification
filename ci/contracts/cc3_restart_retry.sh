#!/usr/bin/env bash
# CC3 — Restart, Retry & Witnesses e0a5924ee / 2ed9dab2f coverage contract (stock Bash 3.2 safe).
# Verifies:
#   1. Wake sequence atomic rename, corrupt fail-closed, and queued-seq floor (e0a5924ee).
#   2. Drain / retry / ack non-replay across simulated restart.
#   3. Downtime resurface at prelude step 8 presents queued procevent without generic rearm-resurface (2ed9dab2f).
set -eu

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"

for req in awk python3 mktemp; do
  if ! command -v "$req" >/dev/null 2>&1; then
    printf 'CI_OUTAGE: missing required tool: %s\n' "$req" >&2
    exit 30
  fi
done

if [ -x /bin/bash ]; then
  BASH_BIN=/bin/bash
else
  BASH_BIN="$(command -v bash)"
fi
TRUE_BIN="$(command -v true)"

WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/fm-cc3.XXXXXX")"
cleanup() {
  local rc=$?
  rm -rf "$WORK_DIR" 2>/dev/null || {
    sleep 0.2
    rm -rf "$WORK_DIR" 2>/dev/null || true
  }
  return "$rc"
}
trap cleanup EXIT

fail() {
  printf 'CC3 FAIL: %s\n' "$*" >&2
  exit 10
}

stat_inode() {
  python3 -c 'import os, sys; print(os.stat(sys.argv[1]).st_ino)' "$1"
}

wake_append_in_state() {
  local st=$1 kind=$2 key=$3 payload=$4
  (
    export FM_STATE_OVERRIDE="$st"
    # shellcheck source=bin/fm-wake-lib.sh
    . "$ROOT/bin/fm-wake-lib.sh"
    fm_wake_append "$kind" "$key" "$payload"
  )
}

# Sub-check 1: Witness e0a5924ee — atomic seq rename, corrupt fail-closed, queued-seq floor.
c1_state="$WORK_DIR/c1-state"
mkdir -p "$c1_state"
chmod 700 "$c1_state"

wake_append_in_state "$c1_state" "signal" "task-a" "first-event" \
  || fail "sub-check 1: first fm_wake_append failed"
seq1="$(cat "$c1_state/.wake-queue.seq")"
[ "$seq1" = "1" ] || fail "sub-check 1: expected first seq 1, got '$seq1'"
ino1="$(stat_inode "$c1_state/.wake-queue.seq")"

wake_append_in_state "$c1_state" "signal" "task-b" "second-event" \
  || fail "sub-check 1: second fm_wake_append failed"
seq2="$(cat "$c1_state/.wake-queue.seq")"
[ "$seq2" = "2" ] || fail "sub-check 1: expected second seq 2, got '$seq2'"
ino2="$(stat_inode "$c1_state/.wake-queue.seq")"
[ "$ino1" != "$ino2" ] || fail "sub-check 1: .wake-queue.seq inode did not change (expected atomic rename)"

# Corrupt/truncate .wake-queue.seq -> must fail closed without appending.
lines_before="$(wc -l < "$c1_state/.wake-queue" | tr -d ' ')"
: > "$c1_state/.wake-queue.seq"
corrupt_rc=0
wake_append_in_state "$c1_state" "signal" "task-c" "should-refuse" \
  >/dev/null 2>&1 || corrupt_rc=$?
[ "$corrupt_rc" -ne 0 ] || fail "sub-check 1: fm_wake_append succeeded on truncated .wake-queue.seq"
lines_after="$(wc -l < "$c1_state/.wake-queue" | tr -d ' ')"
[ "$lines_before" = "$lines_after" ] || fail "sub-check 1: corrupt append mutated .wake-queue ($lines_before -> $lines_after)"

# Queued-seq floor: seed .wake-queue.seq=1 with a queued row at seq=5 -> next append must allocate 6.
c1b_state="$WORK_DIR/c1b-state"
mkdir -p "$c1b_state"
chmod 700 "$c1b_state"
printf '1\n' > "$c1b_state/.wake-queue.seq"
printf '1700000000\t5\tsignal\ttask-floor\tseeded-row\n' > "$c1b_state/.wake-queue"
wake_append_in_state "$c1b_state" "signal" "task-after-floor" "floor-event" \
  || fail "sub-check 1: floor fm_wake_append failed"
seq_floor="$(cat "$c1b_state/.wake-queue.seq")"
[ "$seq_floor" = "6" ] || fail "sub-check 1: expected queued-seq floor to allocate 6, got '$seq_floor'"

# Sub-check 2: Drain / Retry / Ack non-replay across simulated restart.
c2_home="$WORK_DIR/c2-home"
c2_state="$c2_home/state"
mkdir -p "$c2_state" "$c2_home/data" "$c2_home/config" "$c2_home/projects"
chmod 700 "$c2_state"

wake_append_in_state "$c2_state" "signal" "task-one" "first-wake" \
  || fail "sub-check 2: failed appending task-one"
wake_append_in_state "$c2_state" "signal" "task-two" "second-wake" \
  || fail "sub-check 2: failed appending task-two"

drain1="$WORK_DIR/drain1.out"
drain2="$WORK_DIR/drain2.out"
FM_HOME="$c2_home" FM_STATE_OVERRIDE="$c2_state" FM_DURATION_FILE=off \
  "$BASH_BIN" "$ROOT/bin/fm-wake-drain.sh" >"$drain1" 2>&1 || fail "sub-check 2: first drain failed"
FM_HOME="$c2_home" FM_STATE_OVERRIDE="$c2_state" FM_DURATION_FILE=off \
  "$BASH_BIN" "$ROOT/bin/fm-wake-drain.sh" >"$drain2" 2>&1 || fail "sub-check 2: second drain failed"

grep -q 'task-one' "$drain1" || fail "sub-check 2: drain 1 missing task-one"
grep -q 'task-two' "$drain1" || fail "sub-check 2: drain 1 missing task-two"
grep -q 'task-one' "$drain2" || fail "sub-check 2: drain 2 did not preserve task-one before ack"
grep -q 'task-two' "$drain2" || fail "sub-check 2: drain 2 did not preserve task-two before ack"

ack_line="$(grep 'WAKE_ACK_REQUIRED:' "$drain2" | tail -n 1 || true)"
[ -n "$ack_line" ] || fail "sub-check 2: drain 2 missing WAKE_ACK_REQUIRED line"

ack_seq="$(printf '%s\n' "$ack_line" | sed -n 's/.*--ack-through \([0-9][0-9]*\).*/\1/p')"
ack_gen="$(printf '%s\n' "$ack_line" | sed -n 's/.*--recovery-generation \([^[:space:]]*\).*/\1/p')"
[ "$ack_seq" = "2" ] || fail "sub-check 2: expected --ack-through 2, got '$ack_seq' from: $ack_line"
[ -n "$ack_gen" ] || fail "sub-check 2: missing --recovery-generation in: $ack_line"

# Append unseen 3rd wake before acking through 2.
wake_append_in_state "$c2_state" "signal" "task-three" "third-wake" \
  || fail "sub-check 2: failed appending task-three"

FM_HOME="$c2_home" FM_STATE_OVERRIDE="$c2_state" FM_DURATION_FILE=off \
  "$BASH_BIN" "$ROOT/bin/fm-wake-drain.sh" --ack-through "$ack_seq" --recovery-generation "$ack_gen" \
  >"$WORK_DIR/ack.out" 2>&1 || fail "sub-check 2: ack-through failed"

drain3="$WORK_DIR/drain3.out"
FM_HOME="$c2_home" FM_STATE_OVERRIDE="$c2_state" FM_DURATION_FILE=off \
  "$BASH_BIN" "$ROOT/bin/fm-wake-drain.sh" >"$drain3" 2>&1 || fail "sub-check 2: third drain failed"

if grep -q 'task-one' "$drain3" || grep -q 'task-two' "$drain3"; then
  cat "$drain3" >&2
  fail "sub-check 2: acknowledged rows were replayed on drain 3"
fi
grep -q 'task-three' "$drain3" || {
  cat "$drain3" >&2
  fail "sub-check 2: unseen task-three was lost after ack"
}

# Sub-check 3: Witness 2ed9dab2f — resume prelude at step 8 surfaces procevent without rearm-resurface.
c3_home="$WORK_DIR/c3-home"
c3_state="$c3_home/state"
mkdir -p "$c3_state" "$c3_home/data" "$c3_home/config" "$c3_home/projects"
chmod 700 "$c3_state"
printf '9999999999\n' > "$c3_state/.memory-health-next"
wake_append_in_state "$c3_state" "check" "procevent:ci-witness-1" "queued-procevent" \
  || fail "sub-check 3: failed queuing procevent witness"
printf 'pending:downtime:witness-2ed9dab2f\n' > "$c3_state/.watcher-down"
printf '8\n' > "$c3_state/.prelude-progress"

watch_out="$WORK_DIR/watch.out"
watch_rc=0
FM_HOME="$c3_home" \
  FM_STATE_OVERRIDE="$c3_state" \
  FM_DURATION_FILE=off \
  FM_MEMORY_GUARD_BIN="$TRUE_BIN" \
  "$BASH_BIN" "$ROOT/bin/fm-watch.sh" >"$watch_out" 2>&1 || watch_rc=$?
if [ "$watch_rc" -ne 0 ]; then
  cat "$watch_out" >&2
  fail "sub-check 3: bin/fm-watch.sh exited $watch_rc at prelude step 8"
fi
if ! grep -q 'procevent:ci-witness-1' "$watch_out"; then
  cat "$watch_out" >&2
  fail "sub-check 3: bin/fm-watch.sh did not surface procevent:ci-witness-1"
fi
if grep -q 'check: rearm-resurface' "$watch_out"; then
  cat "$watch_out" >&2
  fail "sub-check 3: bin/fm-watch.sh emitted generic check: rearm-resurface instead of queued procevent"
fi

printf 'CC3 PASS: wake sequence (e0a5924ee), drain/ack non-replay, and step-8 resurface (2ed9dab2f) verified\n'
