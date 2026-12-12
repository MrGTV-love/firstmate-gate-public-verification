#!/usr/bin/env bash
# tests/fm-idle-session-reap-slow.test.sh - bin/fm-idle-session-reap.sh.
#
# A teardown that is slow but keeps working is never cut by the stall interval.
# Split from fm-idle-session-reap.test.sh; same fixture shape: the real sweep
# script against a fixture home with a recording stand-in for bin/fm-teardown.sh.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
unset FM_HOME

REAP="$ROOT/bin/fm-idle-session-reap.sh"
TMP_ROOT=$(fm_test_tmproot fm-idle-session-reap-slow)
NOW=$(date +%s)
OLD=$((NOW - 7200))

STUB="$TMP_ROOT/teardown-stub.sh"
STUB_LOG="$TMP_ROOT/teardown-calls.log"
export STUB_LOG
cat > "$STUB" <<'SH'
#!/usr/bin/env bash
# Stand-in for bin/fm-teardown.sh: records how it was called, then works for
# twelve seconds. A completed teardown removes the task's state records.
printf '%s|argc=%s|args=%s|home=%s\n' "$$" "$#" "$*" "${FM_HOME:-}" >> "$STUB_LOG"
for i in 1 2 3 4 5 6 7 8 9 10 11 12; do echo "teardown step $i"; sleep 1; done
rm -f "$FM_STATE_OVERRIDE/$1".*
exit 0
SH
chmod +x "$STUB"
export FM_IDLE_REAP_TEARDOWN_BIN="$STUB"

make_home() {
  local home="$TMP_ROOT/$1"
  mkdir -p "$home/state" "$home/data" "$home/config"
  printf 'backend = "markdown"\n\n[markdown]\npath = "data/backlog.md"\n' > "$home/.tasks.toml"
  printf '%s\n' "$home"
}

# mk_task <home> <id> <kind> <busy> <status-line>... [-- <extra meta line>...]
mk_task() {
  local home=$1 id=$2 kind=$3 busy=$4 line
  shift 4
  fm_write_meta "$home/state/$id.meta" "window=w:$id" "kind=$kind" "harness=claude" "backend=herdr"
  : > "$home/state/$id.status"
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    printf '%s\n' "$1" >> "$home/state/$id.status"
    shift
  done
  [ "${1:-}" != -- ] || shift
  for line in "$@"; do printf '%s\n' "$line" >> "$home/state/$id.meta"; done
  printf 'g1.1.1\n' > "$home/state/$id.busy-gen"
  case "$busy" in
    none) rm -f "$home/state/$id.busy-state" "$home/state/$id.busy-gen" ;;
    *) printf 'v1 gen=g1.1.1 seq=1 state=%s source=claude-hook event=Stop ts=%s\n' "$busy" "$NOW" > "$home/state/$id.busy-state" ;;
  esac
}

scout_report() {  # <home> <id>
  mkdir -p "$1/data/$2"
  printf '# report\nfindings\n' > "$1/data/$2/report.md"
  fm_touch_epoch "$OLD" "$1/data/$2/report.md"
}

run_reap() {  # <home> <scan|reap>
  local home=$1
  shift
  FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_DATA_OVERRIDE="$home/data" "$REAP" "$@"
}

row_class() {  # <scan-output> <id>
  local out=$1 id=$2 line
  while IFS= read -r line; do
    case "$line" in *$'\t'"$id"$'\t'*) printf '%s' "${line%%$'\t'*}"; return 0 ;; esac
  done <<EOF
$out
EOF
}

expect_class() {  # <scan-output> <id> <class> <label>
  local got
  got=$(row_class "$1" "$2")
  [ "$got" = "$3" ] || fail "$4: expected class $3 for $2, got '${got:-none}' in:"$'\n'"$1"
}

# The same sweep on a slow host. The stand-in teardown works for twelve seconds,
# six times the stall interval, saying something every second; the cap this used
# to run under is accelerated so it would have fired long before the end (the
# `sleep 600` that the bash fallback of the old cap waited on becomes two seconds).
# A teardown that is slow but working must complete and retire its task.
test_slow_working_teardown_is_not_cut() {
  local home out fakebin
  home=$(make_home slow-working)
  fakebin=$(fm_fakebin "$home")
  cat > "$fakebin/sleep" <<'SH'
#!/usr/bin/env bash
if [ "${1:-}" = 600 ]; then
  exec /bin/sleep 2
fi
exec /bin/sleep "$@"
SH
  chmod +x "$fakebin/sleep"
  : > "$STUB_LOG"
  mk_task "$home" scout-busy scout idle "done [at=$OLD]: report written"
  scout_report "$home" scout-busy
  out=$(PATH="$fakebin:$PATH" FM_TIMEOUT_MECHANISM_OVERRIDE=bash FM_IDLE_REAP_TEARDOWN_STALL_SECS=2 run_reap "$home" reap) \
    || fail "reap failed: $out"
  expect_class "$out" scout-busy reaped "a slow, working teardown completes"
  assert_absent "$home/state/.idle-reap/scout-busy.refused" "a working teardown is not remembered as refused"
  assert_absent "$home/state/scout-busy.meta" "the completed teardown retired the task"
  pass "a teardown that is slow but working is never cut and retires its task"
}
test_slow_working_teardown_is_not_cut
