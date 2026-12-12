#!/usr/bin/env bash
# Retirement test for spawn-brief-pr-size-budget: a ship brief needs no
# `PR size budget:` line, and a budget line a brief still carries is never
# judged, so neither stops a fresh ship spawn at the dispatch check.
# Exercise the real scaffold and the real dispatcher, not just a parser.
set -u

# shellcheck source=tests/fm-task-delivery-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/fm-task-delivery-helpers.sh"

rec=$(make_home retired-pr-size-budget)
IFS='|' read -r home proj fakebin <<EOF
$rec
EOF

id=no-budget-ship
FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
brief="$home/data/$id/brief.md"
assert_not_contains "$(cat "$brief")" "PR size budget" "the ship scaffold still asks for a PR size budget"
fill_task_subsections "$brief" "Fix the thing." "Keep it small."
fill_whole_dod "$brief"
out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
assert_not_contains "$out" "cannot be dispatched" "a ship brief with no budget line was refused"
assert_not_contains "$out" "PR size budget" "a ship spawn still judged a PR size budget"
assert_present "$home/data/$id/launch-brief.md" "a ship brief with no budget line did not get past the dispatch check"
pass "fm-spawn: a ship brief with no PR size budget line dispatches"

id=over-ceiling-ship
FM_HOME="$home" "$BRIEF" "$id" proj --mode direct-PR >/dev/null 2>&1 || fail "ship brief should scaffold"
brief="$home/data/$id/brief.md"
fill_task_subsections "$brief" "Fix the thing." "Keep it small."
fill_whole_dod "$brief"
awk '{ print } $0 == "## Definition Of Done (task)" { print "PR size budget: 9000 changed lines" }' "$brief" > "$brief.new"
mv "$brief.new" "$brief"
out=$(run_spawn "$home" "$fakebin" "$id" "$proj" claude --mode direct-PR --yolo off)
assert_not_contains "$out" "cannot be dispatched" "a ship brief with a leftover over-ceiling budget line was refused"
assert_present "$home/data/$id/launch-brief.md" "a ship brief with a leftover over-ceiling budget line did not get past the dispatch check"
pass "fm-spawn: a leftover over-ceiling PR size budget line no longer stops a ship"
