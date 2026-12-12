#!/usr/bin/env bash
# tests/fm-wake-drain-open-decisions.test.sh - behavior tests for the OPEN
# DECISIONS section bin/fm-wake-drain.sh prints on every drain (including the
# empty-queue fast path). The section is pure wiring around
# fm-classify-lib.sh's status_open_decisions fold (the ONE authoritative
# open/resolved statement); these tests exercise the real drain script over
# crafted status logs and assert on its printed output, not on the fold's own
# source text.
set -u

# shellcheck source=tests/wake-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/wake-helpers.sh"

DRAIN="$ROOT/bin/fm-wake-drain.sh"

TMP_ROOT=$(fm_test_tmproot fm-wake-drain-open-decisions-tests)

test_buried_decision_still_surfaces() {
  local dir state out
  dir=$(make_case buried)
  state="$dir/state"
  out="$dir/drain.out"
  # The needs-decision line sits under later routine and unrelated-key lines,
  # exactly the burial scenario the fix targets: last-line-only reads would
  # show "resolved [key=other]" and hide the still-open api-shape decision.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task1.status"
  printf 'working: continuing other work\n' >> "$state/task1.status"
  printf 'resolved [key=other]: unrelated decision closed\n' >> "$state/task1.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on a buried decision"

  grep -F 'OPEN DECISIONS' "$out" >/dev/null || fail "buried decision produced no OPEN DECISIONS section"
  grep -F 'task1' "$out" | grep -F '[key=api-shape]' | grep -F 'pick REST or RPC' >/dev/null \
    || fail "buried needs-decision was not surfaced with its task, key, and note"
  grep -F "close one by answering it: bin/fm-send.sh <task> --resolve-key <key>" "$out" >/dev/null \
    || fail "open section is missing the answerer-closes hint"
  pass "a needs-decision buried under later routine/other-key lines still reports as open"
}

test_explicit_resolution_closes_it() {
  local dir state out
  dir=$(make_case resolved)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task2.status"
  printf 'resolved [key=api-shape]: went with REST\n' >> "$state/task2.status"
  printf 'done: shipped\n' >> "$state/task2.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after an explicit resolution"

  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "an explicitly resolved decision still printed as open: $(cat "$out")"
  fi
  pass "an explicit resolved [key=X] closes the keyed decision"
}

test_reserved_key_namespace_is_owned_by_its_library() {
  local dir state out
  dir=$(make_case reserved-key)
  state="$dir/state"
  out="$dir/drain.out"
  # `pending-reply-<id>` names a decision bin/fm-pending-reply-lib.sh raises and
  # is the only writer that closes it. Every writer reaches this same stream - a
  # local mate appends into it directly, and a remote mate's lines are mirrored
  # into it verbatim - so another writer must not be able to take that key over
  # or clear it just by naming it.
  printf 'blocked [key=pending-reply-abcdef0123456789]: pending-reply-missed: task=ios pending-reply-id=abcdef0123456789 request=ship it\n' > "$state/task9.status"
  printf 'blocked [key=pending-reply-abcdef0123456789]: shipping is blocked on infra\n' >> "$state/task9.status"
  printf 'resolved [key=pending-reply-abcdef0123456789]: all good now\n' >> "$state/task9.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on reserved-key lines"

  grep -F 'pending-reply-id=abcdef0123456789' "$out" >/dev/null \
    || fail "a foreign resolution cleared a reserved decision it does not own: $(cat "$out")"
  if grep -F 'shipping is blocked on infra' "$out" >/dev/null; then
    fail "a foreign line took over a reserved decision key: $(cat "$out")"
  fi

  # The owner's own resolution, which speaks that namespace's vocabulary, closes it.
  printf 'resolved [key=pending-reply-abcdef0123456789]: pending-reply-resolved: task=ios pending-reply-id=abcdef0123456789 via=status\n' >> "$state/task9.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after the owner closed its decision"
  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "the owner's own resolution did not close its reserved decision: $(cat "$out")"
  fi
  pass "a reserved decision key can only be opened or closed by its owning library"
}

test_later_unrelated_terminal_line_does_not_close_it() {
  local dir state out
  dir=$(make_case unrelated-terminal)
  state="$dir/state"
  out="$dir/drain.out"
  # A later done: with no matching [key=...] token opens/closes only the
  # "default" key; it must never clear the still-open api-shape decision.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task3.status"
  printf 'done: unrelated later milestone\n' >> "$state/task3.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed after an unrelated terminal line"

  grep -F 'task3' "$out" | grep -F '[key=api-shape]' | grep -F 'pick REST or RPC' >/dev/null \
    || fail "a later unrelated terminal line incorrectly cleared the open decision"
  pass "a later unrelated terminal line never clears an open decision"
}

test_no_open_decisions_prints_nothing() {
  local dir state out
  dir=$(make_case none-open)
  state="$dir/state"
  out="$dir/drain.out"
  printf 'working: on it\n' > "$state/task4.status"
  printf 'resolved: shipped clean\n' > "$state/task5.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed with no open decisions"

  if grep -F 'OPEN DECISIONS' "$out" >/dev/null; then
    fail "the empty case printed an OPEN DECISIONS section: $(cat "$out")"
  fi
  [ ! -s "$out" ] || fail "the empty case with no queued wakes was not silent: $(cat "$out")"
  pass "no open decisions across the fleet prints nothing"
}

test_open_decision_surfaces_even_with_an_unrelated_queued_wake() {
  local dir state out
  dir=$(make_case fleet-wide)
  state="$dir/state"
  out="$dir/drain.out"
  # task6 has a buried, still-open decision but generates NO new queue record
  # this turn; task7 is what actually wakes the drain. The fleet-wide scan
  # must still catch task6's decision alongside task7's own raw row.
  printf 'needs-decision [key=migration]: pick the rollout plan\n' > "$state/task6.status"
  printf 'working: continuing\n' >> "$state/task6.status"
  printf 'blocked: waiting on credentials\n' > "$state/task7.status"
  append_wake "$state" signal task7.status "blocked: waiting on credentials" \
    || fail "queueing the unrelated wake failed"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed with a mixed fleet"

  grep "$(printf '\tsignal\ttask7.status\t')" "$out" >/dev/null || fail "task7's own raw row is missing"
  grep -F 'task6' "$out" | grep -F '[key=migration]' >/dev/null \
    || fail "task6's buried decision was not surfaced even though only task7 queued a wake"
  pass "the open-decision section is fleet-wide, not scoped to this drain's own queued records"
}

test_buried_decision_surfaces_on_the_empty_queue_fast_path() {
  local dir state out
  dir=$(make_case empty-queue-fast-path)
  state="$dir/state"
  out="$dir/drain.out"
  # No wake is queued at all (the empty-queue exit), but the decision is still
  # open on disk - session-start relies on exactly this path.
  printf 'needs-decision [key=api-shape]: pick REST or RPC\n' > "$state/task8.status"
  printf 'working: continuing\n' >> "$state/task8.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "empty-queue drain failed"

  grep -F 'task8' "$out" | grep -F '[key=api-shape]' >/dev/null \
    || fail "the empty-queue fast path did not surface a still-open decision"
  pass "a buried open decision surfaces even when the wake queue itself is empty"
}

test_status_symlink_is_not_followed() {
  local dir state out
  dir=$(make_case status-symlink)
  state="$dir/state"
  out="$dir/drain.out"
  mkdir -p "$dir/outside"
  printf 'needs-decision [key=local]: keep this visible\n' > "$state/local.status"
  printf 'needs-decision [key=foreign]: do not expose this\n' > "$dir/outside/foreign.status"
  ln -s ../outside/foreign.status "$state/linked.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed with a symlinked status file"

  grep -F 'local [key=local] needs-decision: keep this visible' "$out" >/dev/null \
    || fail "the valid local decision did not surface alongside a rejected status symlink"
  if grep -F 'do not expose this' "$out" >/dev/null; then
    fail "the fleet scan followed a status symlink outside the state directory"
  fi
  pass "the fleet-wide decision scan does not follow status symlinks"
}

# The per-item cut now comes from bin/fm-line-cap-lib.sh, shared with the
# session-start digest's status tails so one truncation marker means the same
# thing wherever an agent meets it. This pins the drain's own end of that
# contract: the lede survives, the marker appears, and the item still fits the
# section's per-item budget including the newline it is charged for.
test_over_long_decision_note_is_capped_with_a_marker() {
  local dir state out line longest
  dir=$(make_case long-note)
  state="$dir/state"
  out="$dir/drain.out"
  {
    printf 'needs-decision [key=api-shape]: pick REST or RPC'
    awk 'BEGIN { while (i++ < 200) printf " and-then-some" }'
    printf '\n'
  } > "$state/task-long.status"

  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on an over-long decision note"

  line=$(grep -F 'task-long' "$out")
  case "$line" in
    'task-long [key=api-shape] needs-decision: pick REST or RPC'*' [truncated]') : ;;
    *) fail "an over-long decision note was not capped with its lede intact: $line" ;;
  esac
  longest=${#line}
  [ "$longest" -le 219 ] || fail "a capped decision item ran $longest characters past its per-item budget"

  printf 'needs-decision [key=short]: brief enough to keep whole\n' > "$state/task-short.status"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on a short decision note"
  grep -F 'task-short [key=short] needs-decision: brief enough to keep whole' "$out" >/dev/null \
    || fail "a decision note already under the cap was altered"
  if grep -F 'brief enough to keep whole [truncated]' "$out" >/dev/null; then
    fail "a decision note already under the cap was marked truncated"
  fi

  pass "an over-long open decision is cut to its per-item budget with the shared truncation marker"
}

test_spec_conflict_surfaces_and_blocks_ack() {
  local home state out now
  home=$(mktemp -d "$TMP_ROOT/spec-conflict-live.XXXXXX")
  state="$home/state"
  mkdir -p "$state" "$home/data" "$home/config"
  now=$(date +%s)
  printf 'kind=ship\nmode=direct-PR\nyolo=off\nwindow=tmux:fm-t1\nworktree=/tmp/wt-t1\nproject=/tmp/proj\n' > "$state/t1.meta"
  printf 'spec-conflict [at=%s] [key=tie-break]: input={a:1,b:1} spec=A test=B\n' "$now" > "$state/t1.status"

  out="$home/drain.out"
  FM_STATE_OVERRIDE="$state" "$DRAIN" > "$out" || fail "drain failed on open spec-conflict"
  grep -F 't1 [key=tie-break] spec-conflict: input={a:1,b:1} spec=A test=B' "$out" >/dev/null \
    || fail "drain did not surface open spec-conflict: $(cat "$out")"

  # Even if open-loops.json attempts to raise spec_conflict age limit, limit_seconds stays 0 and overdue stays True.
  printf '{"age_limits_seconds":{"spec_conflict":3600}}\n' > "$home/config/open-loops.json"
  local loops_json
  loops_json=$(FM_HOME="$home" FM_BACKLOG_BACKEND=manual python3 "$ROOT/bin/fm_open_loops.py" --json) \
    || fail "fm_open_loops.py --json failed on open spec-conflict"
  python3 - "$loops_json" <<'PY' || fail "fm_open_loops.py did not emit overdue captain-visible spec_conflict row"
import json, sys
data = json.loads(sys.argv[1])
rows = [r for r in data.get("rows", []) if r.get("category") == "spec_conflict" and r.get("subject") == "t1:tie-break"]
assert len(rows) == 1, rows
row = rows[0]
assert row.get("owner") == "captain", row
assert row.get("captain_visible") is True, row
assert row.get("limit_seconds") == 0, row
assert row.get("overdue") is True, row
assert "key=tie-break" in row.get("evidence", ""), row
PY

  FM_HOME="$home" FM_BACKLOG_BACKEND=manual python3 "$ROOT/bin/fm_open_loops.py" --heartbeat >/dev/null
  local pres_out report_out check_out
  pres_out=$(FM_HOME="$home" FM_BACKLOG_BACKEND=manual python3 "$ROOT/bin/fm_open_loops.py" --present-overdue) \
    || fail "fm_open_loops.py --present-overdue failed"
  grep -q '"t1:tie-break".*,true$' <<<"$pres_out" \
    || fail "--present-overdue lost captain_visible=true for unactioned spec-conflict: $pres_out"
  report_out=$(FM_HOME="$home" FM_BACKLOG_BACKEND=manual python3 "$ROOT/bin/fm_open_loops.py" --report) \
    || fail "fm_open_loops.py --report failed"
  grep -q '"t1:tie-break".*,true$' <<<"$report_out" \
    || fail "--report lost captain_visible=true for unactioned spec-conflict: $report_out"
  check_out=$(FM_HOME="$home" FM_BACKLOG_BACKEND=manual python3 "$ROOT/bin/fm_open_loops.py" --check-actions 2>&1) \
    && fail "fm_open_loops.py --check-actions must refuse acknowledgement while spec-conflict is unactioned"
  grep -q 't1:tie-break' <<<"$check_out" \
    || fail "--check-actions refusal did not name t1:tie-break: $check_out"

  # Verify status-wake span classification marks spec-conflict as needs-decision (main-owned),
  # and flags an empty-trace spec-conflict as malformed-spec-conflict without opening a key.
  local span_nd mal_rec
  span_nd=$(bash -c '. "$1/bin/fm-status-wake-lib.sh"; rec=""; nd=0; status_span_first_actionable_record "$2" 0 rec nd; printf "%s" "$nd"' _ "$ROOT" "$state/t1.status")
  [ "$span_nd" = 1 ] || fail "status_span_first_actionable_record did not mark spec-conflict as decision-owned (nd=$span_nd)"
  printf 'spec-conflict [at=%s] [key=empty-trace]:   \n' "$now" > "$state/t-mal.status"
  mal_rec=$(bash -c '. "$1/bin/fm-status-wake-lib.sh"; rec=""; nd=0; status_span_first_actionable_record "$2" 0 rec nd; printf "%s|%s" "$nd" "$rec"' _ "$ROOT" "$state/t-mal.status")
  case "$mal_rec" in
    1\|*malformed-spec-conflict:*) ;;
    *) fail "status_span_first_actionable_record did not flag empty-trace spec-conflict as malformed: $mal_rec" ;;
  esac

  # Reopening an identical unstamped spec-conflict must produce a distinct row_digest (invalidating prior receipts).
  local reopen_home="$home/reopen"
  mkdir -p "$reopen_home/state" "$reopen_home/data" "$reopen_home/config"
  printf 'kind=ship\nmode=direct-PR\nyolo=off\nwindow=tmux:fm-r1\nworktree=/tmp/wt-r1\nproject=/tmp/proj\n' > "$reopen_home/state/r1.meta"
  printf 'spec-conflict [key=c1]: input=x spec=A test=B\n' > "$reopen_home/state/r1.status"
  local d1 d2
  d1=$(FM_HOME="$reopen_home" FM_BACKLOG_BACKEND=manual python3 -c '
import json, subprocess, sys
sys.path.insert(0, sys.argv[1])
import fm_open_loops as m
data = json.loads(subprocess.check_output(["python3", sys.argv[1] + "/fm_open_loops.py", "--json"], text=True))
row = [r for r in data["rows"] if r["category"] == "spec_conflict"][0]
print(m.row_digest(row))
' "$ROOT/bin")
  printf 'resolved [key=c1]: clarified\nspec-conflict [key=c1]: input=x spec=A test=B\n' >> "$reopen_home/state/r1.status"
  d2=$(FM_HOME="$reopen_home" FM_BACKLOG_BACKEND=manual python3 -c '
import json, subprocess, sys
sys.path.insert(0, sys.argv[1])
import fm_open_loops as m
data = json.loads(subprocess.check_output(["python3", sys.argv[1] + "/fm_open_loops.py", "--json"], text=True))
row = [r for r in data["rows"] if r["category"] == "spec_conflict"][0]
print(m.row_digest(row))
' "$ROOT/bin")
  [ -n "$d1" ] && [ -n "$d2" ] && [ "$d1" != "$d2" ] \
    || fail "reopened identical spec-conflict reused row_digest ($d1 == $d2)"

  # Live fm-crew-state.sh mapping: an idle worker with an open spec-conflict maps to spec-conflict.
  mkdir -p "$home/wt" "$home/fakebin"
  git -C "$home/wt" init -q
  printf 'kind=ship\nmode=direct-PR\nyolo=off\nharness=grok\nbackend=tmux\nwindow=firstmate:fm-t1\nworktree=%s\n' "$home/wt" > "$state/t1.meta"
  cat > "$home/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "${1:-}" in
  list-windows) printf 'fm-t1\n' ;;
  display-message) printf '%%1\n' ;;
  capture-pane) printf 'all quiet\n> \n' ;;
esac
exit 0
SH
  chmod +x "$home/fakebin/tmux"
  local crew_state_out
  crew_state_out=$(FM_HOME="$home" PATH="$home/fakebin:$PATH" "$ROOT/bin/fm-crew-state.sh" t1 2>/dev/null)
  printf '%s\n' "$crew_state_out" | grep -q 'state: spec-conflict' \
    || fail "fm-crew-state.sh did not map spec-conflict task to spec-conflict: $crew_state_out"

  # Live watcher-to-wake regression: fm-status-append.sh -> premature done: -> fm-watch.sh --once -> .wake-queue + drain.
  local wh="$TMP_ROOT/spec-conflict-watch"
  mkdir -p "$wh/state" "$wh/config" "$wh/data" "$wh/wt" "$wh/fakebin"
  git -C "$wh/wt" init -q
  printf 'kind=ship\nmode=direct-PR\nyolo=off\nharness=grok\nbackend=tmux\nwindow=firstmate:fm-tw\nworktree=%s\n' "$wh/wt" > "$wh/state/tw.meta"
  cat > "$wh/fakebin/tmux" <<'SH'
#!/usr/bin/env bash
case "$*" in
  *list-windows*) printf 'fm-tw\n' ;;
  *display-message*) printf '%%1\n' ;;
  *capture-pane*) printf 'working\nesc to interrupt\n' ;;
esac
exit 0
SH
  chmod +x "$wh/fakebin/tmux"
  "$ROOT/bin/fm-status-append.sh" "$wh/state/tw.status" "spec-conflict [at=$now] [key=kw1]: input={a:1} spec=A test=B" >/dev/null \
    || fail "fm-status-append.sh failed for spec-conflict"
  FM_HOME="$wh" FM_BACKLOG_BACKEND=manual PATH="$wh/fakebin:$PATH" "$ROOT/bin/fm-watch.sh" --once >/dev/null 2>&1 \
    || fail "live fm-watch.sh --once failed on standalone spec-conflict"
  grep -q 'tw\.status.*needs-decision:' "$wh/state/.wake-queue" \
    || fail "live fm-watch.sh --once did not enqueue a decision-owned wake for standalone spec-conflict: $(cat "$wh/state/.wake-queue" 2>/dev/null)"
  "$ROOT/bin/fm-status-append.sh" "$wh/state/tw.status" "done [at=$now]: premature workaround" >/dev/null \
    || fail "fm-status-append.sh failed for premature done"
  local watch_drain_out
  watch_drain_out=$(FM_HOME="$wh" FM_BACKLOG_BACKEND=manual "$DRAIN" 2>/dev/null) \
    || fail "drain failed after live fm-watch.sh --once"
  grep -F 'tw [key=kw1] spec-conflict: input={a:1} spec=A test=B' <<<"$watch_drain_out" >/dev/null \
    || fail "drain after live watcher did not preserve spec-conflict across premature done: $watch_drain_out"

  # Fleet-snapshot projection: busy pane retains spec-conflict in open_decisions, and resolved clears it.
  local snap_busy snap_resolved
  snap_busy=$(FM_HOME="$wh" FM_BACKLOG_BACKEND=manual PATH="$wh/fakebin:$PATH" "$ROOT/bin/fm-fleet-snapshot.sh" 2>/dev/null) \
    || fail "fm-fleet-snapshot.sh failed on busy spec-conflict task"
  printf '%s\n' "$snap_busy" | grep -q '"verb": *"spec-conflict"' \
    || fail "fm-fleet-snapshot.sh dropped spec-conflict from busy-pane open_decisions: $snap_busy"
  "$ROOT/bin/fm-status-append.sh" "$wh/state/tw.status" "resolved [at=$now] [key=kw1]: captain chose spec=A" >/dev/null
  snap_resolved=$(FM_HOME="$wh" FM_BACKLOG_BACKEND=manual PATH="$wh/fakebin:$PATH" "$ROOT/bin/fm-fleet-snapshot.sh" 2>/dev/null) \
    || fail "fm-fleet-snapshot.sh failed after resolving spec-conflict"
  if printf '%s\n' "$snap_resolved" | grep -q '"verb": *"spec-conflict"'; then
    fail "fm-fleet-snapshot.sh retained spec-conflict after resolved [key=kw1]"
  fi

  pass "spec-conflict surfaces in wake drain, maps to spec-conflict in fm-crew-state, emits overdue captain-visible open-loop row, blocks --check-actions, wakes via live watcher, and survives fleet snapshot"
}

test_buried_decision_still_surfaces
test_over_long_decision_note_is_capped_with_a_marker
test_explicit_resolution_closes_it
test_later_unrelated_terminal_line_does_not_close_it
test_reserved_key_namespace_is_owned_by_its_library
test_no_open_decisions_prints_nothing
test_open_decision_surfaces_even_with_an_unrelated_queued_wake
test_buried_decision_surfaces_on_the_empty_queue_fast_path
test_status_symlink_is_not_followed
test_spec_conflict_surfaces_and_blocks_ack
