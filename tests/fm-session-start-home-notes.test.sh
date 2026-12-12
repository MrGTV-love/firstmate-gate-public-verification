#!/usr/bin/env bash
# tests/fm-session-start-home-notes.test.sh - data/digest/*.md home notes in
# bin/fm-session-start.sh: printed whole with their write time, cut only past the
# 64 KB runaway backstop, pointed to in a context re-emit, and silent when a home
# keeps none.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

SESSION_START="$ROOT/bin/fm-session-start.sh"
BASE_PATH=${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}
TMP_ROOT=$(fm_test_tmproot fm-session-start-home-notes)
fm_git_identity fmtest fmtest@example.invalid

new_world() {
  local w="$TMP_ROOT/$1"
  mkdir -p "$w/home/state" "$w/home/data" "$w/home/config" "$w/fakebin"
  git init -q -b main "$w/root"
  git -C "$w/root" commit -q --allow-empty -m init
  fm_fake_exit0 "$w/fakebin" tmux node chrome-devtools-axi gh gh-axi treehouse no-mistakes lavish-axi
  printf '%s\n' "$w"
}

run_session_start() {  # <world> [--reemit]
  local w=$1
  shift
  env -u CLAUDECODE -u PI_CODING_AGENT -u FM_PI_HARNESS -u GROK_AGENT \
    FM_HOME="$w/home" FM_ROOT_OVERRIDE="$w/root" PATH="$w/fakebin:$BASE_PATH" \
    "$SESSION_START" "$@" 2>&1
}

# The section printed between the home-notes heading and the next section.
notes_section() {
  printf '%s\n' "$1" | awk '/Home notes \(data\/digest\/\*\.md\)/ { on = 1 } /^NETWORK CHECKS/ { on = 0 } on'
}

test_a_note_prints_with_its_write_time_before_the_context_memory() {
  local w out section
  w=$(new_world printed)
  mkdir -p "$w/home/data/digest"
  printf 'Can start now (1)\n  S1 first stage\n' > "$w/home/data/digest/plan.md"
  touch -t 202612070800 "$w/home/data/digest/plan.md"
  printf 'learning marker line\n' > "$w/home/data/learnings.md"
  out=$(run_session_start "$w")
  section=$(notes_section "$out")
  assert_contains "$section" "--- data/digest/plan.md (written 2026-12-07 08:00" "the note's write time was not printed"
  assert_contains "$section" "S1 first stage" "the note's body was not printed"
  # Fleet-state order: a truncated tail must take curated memory before the notes.
  printf '%s\n' "$out" | awk '/S1 first stage/ { n = NR } /learning marker line/ { l = NR } END { exit !(n && l && n < l) }' \
    || fail "the note did not print ahead of data/learnings.md"
  pass "a home note prints with its write time ahead of the curated memory"
}

test_a_many_line_note_under_the_backstop_prints_whole() {
  local w out section
  w=$(new_world whole)
  mkdir -p "$w/home/data/digest"
  awk 'BEGIN { for (i = 1; i <= 200; i++) printf "note line %03d\n", i }' > "$w/home/data/digest/long.md"
  out=$(run_session_start "$w")
  section=$(notes_section "$out")
  [ "$(printf '%s\n' "$section" | grep -c '^note line ')" -eq 200 ] || fail "a 200-line note did not print whole"
  assert_not_contains "$section" "NOTE CUT" "a note under 64 KB was reported as cut"
  pass "a 200-line note under 64 KB prints whole with no cut notice"
}

test_a_note_over_the_backstop_is_cut_and_names_its_file() {
  local w out section
  w=$(new_world cut)
  mkdir -p "$w/home/data/digest"
  awk 'BEGIN { for (i = 1; i <= 65536; i++) printf "a"; printf "PASTCAP" }' > "$w/home/data/digest/runaway.md"
  printf 'next note body\n' > "$w/home/data/digest/second.md"
  out=$(run_session_start "$w")
  section=$(notes_section "$out")
  [ "$(printf '%s\n' "$section" | awk '/^a+$/ { print length($0) }')" = 65536 ] \
    || fail "the cut note did not print exactly its first 65536 bytes"
  assert_not_contains "$out" "PASTCAP" "bytes past the 64 KB cap were printed"
  printf '%s\n' "$section" | grep -qxF "NOTE CUT: data/digest/runaway.md is over 64 KB, which means its writer is broken. Read $w/home/data/digest/runaway.md." \
    || fail "the cut note did not print its NOTE CUT line"
  assert_contains "$section" "next note body" "the note after a cut one was not printed"
  pass "a note over 64 KB is cut at the cap and names its file"
}

test_a_note_with_a_nul_byte_prints_its_bytes_unchanged() {
  local w
  w=$(new_world nul)
  mkdir -p "$w/home/data/digest"
  printf 'before\0after\n' > "$w/home/data/digest/nul.md"
  run_session_start "$w" > "$w/out.bin"
  grep -a -A1 '^--- data/digest/nul.md ' "$w/out.bin" | tail -n 1 > "$w/got.bin"
  printf 'before\0after\n' > "$w/want.bin"
  cmp -s "$w/want.bin" "$w/got.bin" || fail "the NUL byte in a note was not printed unchanged"
  assert_not_contains "$(notes_section "$(cat "$w/out.bin")")" "NOTE CUT" "a small note with a NUL byte was reported as cut"
  pass "a note under 64 KB with a NUL byte prints its bytes unchanged"
}

test_reemit_points_to_notes_without_inlining_them() {
  local w out section
  w=$(new_world reemit)
  mkdir -p "$w/home/data/digest"
  printf 'inline marker\n' > "$w/home/data/digest/plan.md"
  out=$(run_session_start "$w" --reemit)
  section=$(notes_section "$out")
  assert_contains "$section" "--- data/digest/plan.md" "the re-emit dropped the note's heading"
  assert_contains "$section" "read $w/home/data/digest/plan.md" "the re-emit did not point to the note"
  assert_not_contains "$out" "inline marker" "the re-emit inlined the note"
  pass "a context re-emit points to each note instead of printing it"
}

test_no_notes_folder_prints_nothing_and_other_files_are_ignored() {
  local w out
  w=$(new_world absent)
  out=$(run_session_start "$w")
  assert_not_contains "$out" "Home notes" "a home with no notes folder printed a notes heading"
  mkdir -p "$w/home/data/digest/sub.md"
  printf 'not a note\n' > "$w/home/data/digest/plan.txt"
  out=$(run_session_start "$w")
  assert_not_contains "$out" "Home notes" "a folder with no .md file printed a notes heading"
  assert_not_contains "$out" "not a note" "a non-.md file was printed"
  pass "no notes folder, or one without .md files, prints nothing"
}

test_a_note_prints_with_its_write_time_before_the_context_memory
test_a_many_line_note_under_the_backstop_prints_whole
test_a_note_over_the_backstop_is_cut_and_names_its_file
test_a_note_with_a_nul_byte_prints_its_bytes_unchanged
test_reemit_points_to_notes_without_inlining_them
test_no_notes_folder_prints_nothing_and_other_files_are_ignored
