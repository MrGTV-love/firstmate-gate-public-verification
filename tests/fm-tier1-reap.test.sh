#!/usr/bin/env bash
# Behavior tests for bin/fm-tier1-reap.sh (bounded retention for remaining Tier 1
# leak buckets) and every hard safety invariant: age floor (including macOS find
# -mmin rounding boundary), exact-path-boundary ps matching, mid-run ps/lsof
# re-verification, active state/*.meta and *.omp-session.json records from every
# local home (including runs from a secondmate home), fail-closed record loading,
# socket/daemon/nested-symlink protection, live WAL SQLite DB (*.sqlite*) protection, operational
# markdown/record and enclosing protected-root protection, real-layout per-project
# OMP session retention, advisory-only uv cache reporting, and fail-closed ps/lsof.
set -u

# shellcheck source=tests/lib.sh
. "$(dirname "${BASH_SOURCE[0]}")/lib.sh"

REAP="$ROOT/bin/fm-tier1-reap.sh"
TMP_ROOT=$(fm_test_tmproot fm-tier1-reap)

# Set mtime of <path> to <seconds> ago using portable Python (macOS + Linux).
set_age_secs() { # <path> <seconds>
  python3 -c '
import os, sys, time
p, s = sys.argv[1], int(sys.argv[2])
t = time.time() - s
if os.path.islink(p):
    os.utime(p, (t, t), follow_symlinks=False)
else:
    os.utime(p, (t, t))
' "$1" "$2"
}

set_age_hours() { # <path> <hours>
  set_age_secs "$1" "$(($2 * 3600))"
}

make_world() { # <name>
  local w="$TMP_ROOT/$1"
  mkdir -p \
    "$w/home/state" "$w/home/data" "$w/home/config" \
    "$w/tmp/claude-999" \
    "$w/claude/jobs" \
    "$w/claude/logs/harness-telemetry" \
    "$w/omp/agent/sessions" \
    "$w/graft/projects" \
    "$w/uv" \
    "$w/go-build" \
    "$w/bin"
  cat > "$w/bin/uv" <<'SH'
#!/usr/bin/env bash
printf 'uv %s\n' "$*" >> "${FM_TEST_UV_LOG:-/dev/null}"
exit 0
SH
  chmod +x "$w/bin/uv"
  printf '%s\n' "$w"
}

run_reap() { # <world> <ps-cmd> <lsof-cmd> [reap-args...]
  local w=$1 ps_cmd=$2 lsof_cmd=$3
  shift 3
  FM_HOME="$w/home" \
  FM_STATE_OVERRIDE="$w/home/state" \
  FM_DATA_OVERRIDE="$w/home/data" \
  FM_TIER1_UID=999 \
  FM_TIER1_TMPDIR="$w/tmp" \
  FM_TIER1_CLAUDE_DIR="$w/claude" \
  FM_TIER1_OMP_DIR="$w/omp" \
  FM_TIER1_GRAFT_CACHE="$w/graft" \
  FM_TIER1_UV_CACHE="$w/uv" \
  FM_TEST_UV_LOG="$w/uv.log" \
  FM_TIER1_GO_CACHE="$w/go-build" \
  FM_TIER1_PS_CMD="$ps_cmd" \
  FM_TIER1_LSOF_CMD="$lsof_cmd" \
  PATH="$w/bin:$PATH" \
  bash "$REAP" "$@" 2>&1
}

test_dry_run_and_apply_across_all_buckets() {
  local w out rc=0
  w=$(make_world all-buckets)
  mkdir -p "$w/tmp/claude-999/old-proj"
  printf 'x\n' > "$w/tmp/claude-999/old-proj/a.log"
  set_age_hours "$w/tmp/claude-999/old-proj/a.log" 30
  set_age_hours "$w/tmp/claude-999/old-proj" 30

  mkdir -p "$w/claude/jobs/old-job"
  printf 'x\n' > "$w/claude/jobs/old-job/out.txt"
  set_age_hours "$w/claude/jobs/old-job/out.txt" 30
  set_age_hours "$w/claude/jobs/old-job" 30

  printf 'x\n' > "$w/claude/logs/harness-telemetry/old-tel.jsonl"
  set_age_hours "$w/claude/logs/harness-telemetry/old-tel.jsonl" 60

  # Real OMP layout: one project directory holding BOTH a recent (<7d) session
  # whose sibling asset directory is >7d old (must keep BOTH parts!) AND an
  # ancient (>=7d) session with its own >7d sibling directory (must remove BOTH!).
  mkdir -p "$w/omp/agent/sessions/proj-active/recent" "$w/omp/agent/sessions/proj-active/ancient"
  printf 'recent\n' > "$w/omp/agent/sessions/proj-active/recent.jsonl"
  set_age_hours "$w/omp/agent/sessions/proj-active/recent.jsonl" 96
  printf 'old-blob\n' > "$w/omp/agent/sessions/proj-active/recent/blob.dat"
  set_age_hours "$w/omp/agent/sessions/proj-active/recent/blob.dat" 240
  set_age_hours "$w/omp/agent/sessions/proj-active/recent" 240
  printf 'ancient\n' > "$w/omp/agent/sessions/proj-active/ancient.jsonl"
  set_age_hours "$w/omp/agent/sessions/proj-active/ancient.jsonl" 200
  printf 'ancient-blob\n' > "$w/omp/agent/sessions/proj-active/ancient/blob.dat"
  set_age_hours "$w/omp/agent/sessions/proj-active/ancient/blob.dat" 200
  set_age_hours "$w/omp/agent/sessions/proj-active/ancient" 200
  : > "$w/omp/agent/sessions/proj-active/.recent.jsonl.lock.os"
  set_age_hours "$w/omp/agent/sessions/proj-active/.recent.jsonl.lock.os" 240
  : > "$w/omp/agent/sessions/proj-active/.recent.jsonl.owner.lock"
  set_age_hours "$w/omp/agent/sessions/proj-active/.recent.jsonl.owner.lock" 240
  : > "$w/omp/agent/sessions/proj-active/.ancient.jsonl.lock.os"
  set_age_hours "$w/omp/agent/sessions/proj-active/.ancient.jsonl.lock.os" 200

  mkdir -p "$w/graft/projects/dead-wt"
  printf 'x\n' > "$w/graft/projects/dead-wt/index.bin"
  set_age_hours "$w/graft/projects/dead-wt/index.bin" 60
  set_age_hours "$w/graft/projects/dead-wt" 60

  # uv-cache is advisory-only: create a file inside it and verify it is never deleted.
  printf 'keep-uv\n' > "$w/uv/entry.bin"
  set_age_hours "$w/uv/entry.bin" 60
  set_age_hours "$w/uv" 60

  mkdir -p "$w/go-build/ab"
  printf 'x\n' > "$w/go-build/ab/obj"
  set_age_hours "$w/go-build/ab/obj" 60
  set_age_hours "$w/go-build/ab" 60
  printf 'keep\n' > "$w/go-build/README"
  set_age_hours "$w/go-build/README" 60

  # Dry-run: prints would-remove / would-run and deletes nothing.
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'") || rc=$?
  expect_code 0 "$rc" "dry-run failed: $out"
  assert_contains "$out" "would-remove claude-tmp $w/tmp/claude-999/old-proj" "dry-run missed claude-tmp"
  assert_contains "$out" "would-remove omp-sessions $w/omp/agent/sessions/proj-active/ancient.jsonl" "dry-run missed ancient omp session in active project"
  assert_contains "$out" "kept omp-sessions $w/omp/agent/sessions/proj-active/recent.jsonl reason=young-or-unreadable" "recent omp session was not kept"
  assert_contains "$out" "advisory uv-cache $w/uv" "dry-run did not print uv-cache advisory"
  assert_contains "$out" "uv cache prune --cache-dir $w/uv" "dry-run uv advisory did not target measured cache dir"
  assert_present "$w/tmp/claude-999/old-proj" "dry-run deleted claude-tmp entry"
  assert_present "$w/uv/entry.bin" "dry-run touched advisory uv-cache"
  assert_absent "$w/uv.log" "dry-run invoked uv binary"

  # Apply: removes all eligible entries across the 6 automated buckets, keeps uv-cache untouched, recent session, and README.
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --apply) || rc=$?
  expect_code 0 "$rc" "--apply failed: $out"
  assert_absent "$w/tmp/claude-999/old-proj" "apply did not remove claude-tmp"
  assert_absent "$w/claude/jobs/old-job" "apply did not remove claude-jobs"
  assert_absent "$w/claude/logs/harness-telemetry/old-tel.jsonl" "apply did not remove claude-telemetry"
  assert_absent "$w/omp/agent/sessions/proj-active/ancient.jsonl" "apply did not remove ancient omp session"
  assert_absent "$w/omp/agent/sessions/proj-active/ancient" "apply did not remove ancient omp session sibling dir"
  assert_present "$w/omp/agent/sessions/proj-active/recent.jsonl" "apply removed <7d omp session"
  assert_present "$w/omp/agent/sessions/proj-active/recent/blob.dat" "apply removed >7d sibling dir of recent <7d omp session"
  assert_present "$w/omp/agent/sessions/proj-active/.recent.jsonl.lock.os" "apply removed >7d lock file of recent <7d omp session"
  assert_present "$w/omp/agent/sessions/proj-active/.recent.jsonl.owner.lock" "apply removed >7d owner lock of recent <7d omp session"
  assert_absent "$w/omp/agent/sessions/proj-active/.ancient.jsonl.lock.os" "apply did not remove ancient omp session lock file"
  assert_absent "$w/graft/projects/dead-wt" "apply did not remove graft-projects"
  assert_absent "$w/go-build/ab" "apply did not remove go-build-cache"
  assert_present "$w/go-build/README" "apply removed non-hex go-build README"
  assert_present "$w/uv/entry.bin" "apply mutated advisory-only uv-cache"
  assert_absent "$w/uv.log" "apply invoked uv binary for advisory-only uv-cache"
  assert_contains "$out" "uv cache prune --cache-dir $w/uv" "apply uv advisory did not target measured cache dir"

  # Advisory uv-cache with spaces in path emits shell-quoted --cache-dir.
  mkdir -p "$w/uv cache"
  rc=0
  out=$(FM_HOME="$w/home" FM_STATE_OVERRIDE="$w/home/state" FM_DATA_OVERRIDE="$w/home/data" \
    FM_TIER1_UV_CACHE="$w/uv cache" FM_TEST_UV_LOG="$w/uv-space.log" PATH="$w/bin:$PATH" \
    bash "$REAP" --bucket uv-cache --apply 2>&1) || rc=$?
  expect_code 0 "$rc" "space-path uv advisory failed: $out"
  assert_contains "$out" "uv cache prune --cache-dir $w/uv\ cache" "uv advisory did not shell-quote path with spaces"
  assert_absent "$w/uv-space.log" "space-path uv advisory invoked uv"
  pass "dry-run and --apply enforce age floors, real-layout OMP retention, and shell-quoted advisory-only uv-cache across all Tier 1 buckets"
}

test_exact_path_boundary_ps_and_mid_run_lsof_recheck() {
  local w out rc=0 canon_s1 canon_s10 canon_race
  w=$(make_world ps-boundary)
  mkdir -p "$w/tmp/claude-999/slot-1" "$w/tmp/claude-999/slot-10"
  set_age_hours "$w/tmp/claude-999/slot-1" 48
  set_age_hours "$w/tmp/claude-999/slot-10" 48
  canon_s1=$(cd "$w/tmp/claude-999/slot-1" && pwd -P)
  canon_s10=$(cd "$w/tmp/claude-999/slot-10" && pwd -P)

  # Process referencing slot-10/work keeps slot-10 and does NOT keep shorter sibling slot-1.
  out=$(run_reap "$w" "printf 'python3 --cwd=%s/work\n' '$canon_s10'" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 0 "$rc" "ps boundary run failed: $out"
  assert_present "$w/tmp/claude-999/slot-10" "active sibling slot-10 was wrongly removed"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/slot-10 reason=active-ps" "slot-10 not kept by active-ps"
  assert_absent "$w/tmp/claude-999/slot-1" "shorter sibling slot-1 was falsely protected by slot-10 substring"

  # Fault control: process referencing slot-1 itself keeps slot-1.
  mkdir -p "$w/tmp/claude-999/slot-1"
  set_age_hours "$w/tmp/claude-999/slot-1" 48
  rc=0
  out=$(run_reap "$w" "printf 'worker %s/sub\n' '$canon_s1'" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 0 "$rc" "ps fault control failed: $out"
  assert_present "$w/tmp/claude-999/slot-1" "actively referenced slot-1 was removed"

  # Mid-run activation: first lsof snapshot is clean, second (pre-remove) snapshot
  # reports an open handle on race-dir -> must keep race-dir!
  mkdir -p "$w/tmp/claude-999/race-dir"
  set_age_hours "$w/tmp/claude-999/race-dir" 48
  canon_race=$(cd "$w/tmp/claude-999/race-dir" && pwd -P)
  cat > "$w/bin/racy-lsof" <<SH
#!/usr/bin/env bash
if [ ! -f "$w/lsof-called" ]; then
  : > "$w/lsof-called"
  printf 'n/unrelated\n'
else
  printf 'n%s/opened-late.log\n' "$canon_race"
fi
SH
  chmod +x "$w/bin/racy-lsof"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "$w/bin/racy-lsof" --bucket claude-tmp --apply) || rc=$?
  expect_code 0 "$rc" "mid-run lsof recheck failed: $out"
  assert_present "$w/tmp/claude-999/race-dir" "candidate opened after initial lsof snapshot was removed"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/race-dir reason=open-handle" "mid-run open handle was not reported"

  # Late-opening OMP session group: initial lsof is clean, shared pre-remove
  # lsof reports the SECOND member (late/blob.dat, not late.jsonl) open ->
  # kills any per-member recheck mutant that would remove late.jsonl before
  # checking late/, and keeps all three companions (jsonl, sibling dir, lock).
  mkdir -p "$w/omp/agent/sessions/proj-race/late"
  printf 'x\n' > "$w/omp/agent/sessions/proj-race/late.jsonl"
  printf 'b\n' > "$w/omp/agent/sessions/proj-race/late/blob.dat"
  set_age_hours "$w/omp/agent/sessions/proj-race/late.jsonl" 200
  set_age_hours "$w/omp/agent/sessions/proj-race/late/blob.dat" 200
  set_age_hours "$w/omp/agent/sessions/proj-race/late" 200
  : > "$w/omp/agent/sessions/proj-race/.late.jsonl.lock.os"
  set_age_hours "$w/omp/agent/sessions/proj-race/.late.jsonl.lock.os" 200
  local canon_omp_dir
  canon_omp_dir=$(cd "$w/omp/agent/sessions/proj-race/late" && pwd -P)
  cat > "$w/bin/racy-omp-lsof" <<SH
#!/usr/bin/env bash
printf '1\n' >> "$w/omp-lsof-count"
n=\$(wc -l < "$w/omp-lsof-count" | tr -d ' ')
if [ "\$n" -eq 1 ]; then
  printf 'n/unrelated\n'
else
  printf 'n%s/blob.dat\n' "$canon_omp_dir"
fi
SH
  chmod +x "$w/bin/racy-omp-lsof"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "$w/bin/racy-omp-lsof" --bucket omp-sessions --apply) || rc=$?
  expect_code 0 "$rc" "late-opening OMP group check failed: $out"
  assert_present "$w/omp/agent/sessions/proj-race/late.jsonl" "late-opened OMP jsonl was removed before sibling check"
  assert_present "$w/omp/agent/sessions/proj-race/late/blob.dat" "sibling dir of late-opened OMP group was removed"
  assert_present "$w/omp/agent/sessions/proj-race/.late.jsonl.lock.os" "lock file of late-opened OMP group was removed"
  assert_contains "$out" "kept omp-sessions $w/omp/agent/sessions/proj-race/late.jsonl reason=open-handle" "OMP jsonl not kept on sibling late open"
  assert_contains "$out" "kept omp-sessions $w/omp/agent/sessions/proj-race/late reason=open-handle" "OMP sibling dir not kept on late open"
  assert_equals "2" "$(wc -l < "$w/omp-lsof-count" | tr -d ' ')" "group recheck must take one shared lsof snapshot (2 total calls: initial + shared recheck)"

  # Post-lsof process-start interleaving on an OMP session group: initial ps
  # (call 1) and pre-lsof ps (call 2) are clean, lsof is clean, and a process
  # starts during lsof naming pslate.jsonl on post-lsof ps (call 3) -> all
  # three companions stay intact with reason=active-ps.
  rm -rf "$w/omp/agent/sessions/proj-race"
  mkdir -p "$w/omp/agent/sessions/proj-psrace/pslate"
  printf 'x\n' > "$w/omp/agent/sessions/proj-psrace/pslate.jsonl"
  printf 'b\n' > "$w/omp/agent/sessions/proj-psrace/pslate/blob.dat"
  set_age_hours "$w/omp/agent/sessions/proj-psrace/pslate.jsonl" 200
  set_age_hours "$w/omp/agent/sessions/proj-psrace/pslate/blob.dat" 200
  set_age_hours "$w/omp/agent/sessions/proj-psrace/pslate" 200
  : > "$w/omp/agent/sessions/proj-psrace/.pslate.jsonl.lock.os"
  set_age_hours "$w/omp/agent/sessions/proj-psrace/.pslate.jsonl.lock.os" 200
  local canon_ps_jsonl
  canon_ps_jsonl=$(cd "$w/omp/agent/sessions/proj-psrace" && pwd -P)/pslate.jsonl
  cat > "$w/bin/racy-omp-ps" <<SH
#!/usr/bin/env bash
printf '1\n' >> "$w/omp-ps-count"
n=\$(wc -l < "$w/omp-ps-count" | tr -d ' ')
if [ "\$n" -ge 3 ]; then
  printf 'omp --session %s\n' "$canon_ps_jsonl"
else
  printf 'init\n'
fi
SH
  chmod +x "$w/bin/racy-omp-ps"
  rc=0
  out=$(run_reap "$w" "$w/bin/racy-omp-ps" "printf 'n/unrelated\n'" --bucket omp-sessions --apply) || rc=$?
  expect_code 0 "$rc" "post-lsof ps interleaving check failed: $out"
  assert_present "$w/omp/agent/sessions/proj-psrace/pslate.jsonl" "post-lsof active-ps OMP jsonl was removed"
  assert_present "$w/omp/agent/sessions/proj-psrace/pslate/blob.dat" "post-lsof active-ps OMP sibling dir was removed"
  assert_present "$w/omp/agent/sessions/proj-psrace/.pslate.jsonl.lock.os" "post-lsof active-ps OMP lock file was removed"
  assert_contains "$out" "kept omp-sessions $w/omp/agent/sessions/proj-psrace/pslate.jsonl reason=active-ps" "post-lsof active-ps was not reported"
  assert_equals "3" "$(wc -l < "$w/omp-ps-count" | tr -d ' ')" "group recheck must take initial + pre-lsof + post-lsof ps snapshots (3 total calls)"

  # Control: an eligible inactive OMP group (jsonl + sibling dir + lock) is
  # removed completely under --apply when both ps and lsof are clean.
  rm -rf "$w/omp/agent/sessions/proj-psrace"
  mkdir -p "$w/omp/agent/sessions/proj-dead/dead"
  printf 'x\n' > "$w/omp/agent/sessions/proj-dead/dead.jsonl"
  printf 'b\n' > "$w/omp/agent/sessions/proj-dead/dead/blob.dat"
  set_age_hours "$w/omp/agent/sessions/proj-dead/dead.jsonl" 200
  set_age_hours "$w/omp/agent/sessions/proj-dead/dead/blob.dat" 200
  set_age_hours "$w/omp/agent/sessions/proj-dead/dead" 200
  : > "$w/omp/agent/sessions/proj-dead/.dead.jsonl.lock.os"
  set_age_hours "$w/omp/agent/sessions/proj-dead/.dead.jsonl.lock.os" 200
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket omp-sessions --apply) || rc=$?
  expect_code 0 "$rc" "eligible inactive OMP group apply failed: $out"
  assert_absent "$w/omp/agent/sessions/proj-dead/dead.jsonl" "eligible inactive OMP jsonl was not removed"
  assert_absent "$w/omp/agent/sessions/proj-dead/dead" "eligible inactive OMP sibling dir was not removed"
  assert_absent "$w/omp/agent/sessions/proj-dead/.dead.jsonl.lock.os" "eligible inactive OMP lock file was not removed"
  pass "exact-path-boundary ps check, shared pre-remove lsof, and post-lsof ps re-verification protect active and newly opened entries including OMP groups"
}

test_active_meta_secondmate_and_hard_safety_invariants() {
  local w out rc=0 slug sm_slug
  w=$(make_world invariants)

  # Primary home active meta.
  mkdir -p "$w/active-wt"
  slug=$(printf '%s' "$w/active-wt" | tr -c 'A-Za-z0-9' '-')
  cat > "$w/home/state/task-live.meta" <<EOF
worktree=$w/active-wt
claude_session_id=11111111-2222-4333-8444-555555555555
EOF
  mkdir -p "$w/tmp/claude-999/$slug"
  set_age_hours "$w/tmp/claude-999/$slug" 48
  mkdir -p "$w/claude/jobs/job-11111111-2222-4333-8444-555555555555"
  set_age_hours "$w/claude/jobs/job-11111111-2222-4333-8444-555555555555" 48

  # Local secondmate home registered with authoritative `home:` format.
  mkdir -p "$w/sm-home/state" "$w/sm-active-wt"
  sm_slug=$(printf '%s' "$w/sm-active-wt" | tr -c 'A-Za-z0-9' '-')
  cat > "$w/home/data/secondmates.md" <<EOF
- mate-1 - local test mate (home: $w/sm-home; scope: test scope; projects: p1; added 2026-11-01)
EOF
  cat > "$w/sm-home/state/sm-task.meta" <<EOF
worktree=$w/sm-active-wt
EOF
  mkdir -p "$w/tmp/claude-999/$sm_slug"
  set_age_hours "$w/tmp/claude-999/$sm_slug" 48

  # Protected entries: daemons (top + nested), FIFO, nested symlink, *.sqlite*
  # (cache.sqlite3-wal), operational record, .git, enclosing protected root,
  # and macOS find -mmin rounding boundary (5h 59m 30s < 6h must stay!).
  mkdir -p "$w/tmp/claude-999/com.apple.launchd.abc" \
           "$w/tmp/claude-999/has-nested-daemon/cc-daemon-nested" \
           "$w/tmp/claude-999/has-fifo" \
           "$w/tmp/claude-999/has-nested-symlink" \
           "$w/tmp/claude-999/has-sqlite3" \
           "$w/tmp/claude-999/has-record" \
           "$w/tmp/claude-999/owner-answer-2026" \
           "$w/tmp/claude-999/has-git/.git" \
           "$w/tmp/claude-999/just-under-6h" \
           "$w/tmp/claude-999/just-over-6h"
  mkfifo "$w/tmp/claude-999/has-fifo/sock.pipe"
  ln -s "$w/active-wt" "$w/tmp/claude-999/has-nested-symlink/nested-link"
  printf 'wal' > "$w/tmp/claude-999/has-sqlite3/cache.sqlite3-wal"
  printf 'rec' > "$w/tmp/claude-999/has-record/decision-1.md"
  printf 'u' > "$w/tmp/claude-999/just-under-6h/f.txt"
  printf 'o' > "$w/tmp/claude-999/just-over-6h/f.txt"
  ln -s "$w/active-wt" "$w/tmp/claude-999/link-entry"

  for d in com.apple.launchd.abc has-nested-daemon has-fifo has-nested-symlink \
           has-sqlite3 has-record owner-answer-2026 has-git; do
    set_age_hours "$w/tmp/claude-999/$d" 72
  done
  set_age_hours "$w/tmp/claude-999/has-nested-daemon/cc-daemon-nested" 72
  set_age_hours "$w/tmp/claude-999/has-sqlite3/cache.sqlite3-wal" 72
  set_age_hours "$w/tmp/claude-999/has-record/decision-1.md" 72
  set_age_hours "$w/tmp/claude-999/has-git/.git" 72
  # 5h 59m 30s = 21570s (must be KEPT under --min-age-hours 6 even with macOS find rounding)
  set_age_secs "$w/tmp/claude-999/just-under-6h/f.txt" 21570
  set_age_secs "$w/tmp/claude-999/just-under-6h" 21570
  # 6h 2m = 21720s (must be REMOVED under --min-age-hours 6)
  set_age_secs "$w/tmp/claude-999/just-over-6h/f.txt" 21720
  set_age_secs "$w/tmp/claude-999/just-over-6h" 21720

  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --min-age-hours 6 --apply) || rc=$?
  expect_code 0 "$rc" "invariants run failed: $out"

  assert_present "$w/tmp/claude-999/$slug" "primary active meta slug was removed"
  assert_present "$w/tmp/claude-999/$sm_slug" "local secondmate active meta slug was removed"
  assert_present "$w/claude/jobs/job-11111111-2222-4333-8444-555555555555" "active meta session id was removed"
  for d in com.apple.launchd.abc has-nested-daemon has-fifo has-nested-symlink \
           has-sqlite3 has-record owner-answer-2026 has-git just-under-6h; do
    assert_present "$w/tmp/claude-999/$d" "protected entry $d was removed"
  done
  assert_absent "$w/tmp/claude-999/just-over-6h" "eligible 6h+2m entry was not removed"
  [ -L "$w/tmp/claude-999/link-entry" ] || fail "symlink entry was removed"

  # Enclosing a protected root: a candidate whose tree contains FM_DATA_OVERRIDE must be kept.
  mkdir -p "$w/tmp/claude-999/enclosing/nested-data"
  set_age_hours "$w/tmp/claude-999/enclosing/nested-data" 72
  set_age_hours "$w/tmp/claude-999/enclosing" 72
  rc=0
  out=$(FM_HOME="$w/home" FM_STATE_OVERRIDE="$w/home/state" \
    FM_DATA_OVERRIDE="$w/tmp/claude-999/enclosing/nested-data" \
    FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$REAP" --bucket claude-tmp --apply 2>&1) || rc=$?
  expect_code 0 "$rc" "enclosing protected-root check failed: $out"
  assert_present "$w/tmp/claude-999/enclosing/nested-data" "candidate enclosing protected root was removed"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/enclosing reason=protected-root" "enclosing protected root not kept with protected-root reason"
  pass "primary/secondmate meta, nested daemons/symlinks/sqlite3, enclosing protected roots, and exact 6h rounding boundary are all enforced"
}

test_fail_closed_on_ps_lsof_and_invalid_age() {
  local w out rc=0
  w=$(make_world fail-closed)
  mkdir -p "$w/tmp/claude-999/eligible"
  set_age_hours "$w/tmp/claude-999/eligible" 48

  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --min-age-hours 5) || rc=$?
  expect_code 2 "$rc" "--min-age-hours 5 must exit 2: $out"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --session-age-hours 12) || rc=$?
  expect_code 2 "$rc" "--session-age-hours 12 must exit 2: $out"
  local bad_age
  for bad_age in "--session-age-hours 024" "--min-age-hours 06" "--min-age-hours 99999999999999999999" "--session-age-hours 1000000"; do
    rc=0
    # shellcheck disable=SC2086
    out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" $bad_age) || rc=$?
    expect_code 2 "$rc" "$bad_age must exit 2: $out"
  done
  assert_present "$w/tmp/claude-999/eligible" "an invalid age argument still removed an entry"

  rc=0
  out=$(run_reap "$w" "exit 1" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 3 "$rc" "failing ps must exit 3: $out"
  assert_present "$w/tmp/claude-999/eligible" "failing ps still removed entry"
  assert_contains "$out" "reason=ps-failed" "failing ps did not report ps-failed"

  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "exit 1" --bucket claude-tmp --apply) || rc=$?
  expect_code 3 "$rc" "failing lsof must exit 3: $out"
  assert_present "$w/tmp/claude-999/eligible" "failing lsof still removed entry"
  assert_contains "$out" "reason=lsof-failed" "failing lsof did not report lsof-failed"
  pass "invalid age floors exit 2 and failing ps/lsof fail closed with exit 3"
}

test_record_loading_fails_closed_and_spans_local_homes() {
  local w out rc=0 mode p p_slug sib_slug sess
  local -a args
  w=$(make_world records)
  mkdir -p "$w/tmp/claude-999/eligible"
  set_age_hours "$w/tmp/claude-999/eligible" 48

  # A home without a state dir (a task worktree with no FM_HOME) refuses in
  # both modes, removes nothing, and does not create the state dir.
  mkdir -p "$w/bare-home"
  for mode in dry-run --apply; do
    args=(--bucket claude-tmp)
    [ "$mode" = dry-run ] || args+=("$mode")
    rc=0
    out=$(FM_HOME="$w/bare-home" FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
      FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
      bash "$REAP" "${args[@]}" 2>&1) || rc=$?
    expect_code 2 "$rc" "missing state dir must exit 2 (mode $mode): $out"
    assert_not_contains "$out" "would-remove" "missing state dir still listed candidates"
  done
  assert_present "$w/tmp/claude-999/eligible" "missing state dir still removed an entry"
  assert_absent "$w/bare-home/state" "refused run created the state dir"

  # A copy run from a linked git worktree without FM_HOME refuses even when the
  # worktree has an (empty) state dir; the same copy in a primary checkout runs.
  mkdir -p "$w/wt/bin" "$w/wt/state"
  cp "$REAP" "$ROOT/bin/fm-secondmate-registry-lib.sh" "$ROOT/bin/fm-wake-lib.sh" \
    "$ROOT/bin/fm-path-lib.sh" "$ROOT/bin/fm-secondmate-parent-lib.sh" "$w/wt/bin/"
  printf 'gitdir: %s/nowhere\n' "$w" > "$w/wt/.git"
  rc=0
  out=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$w/wt/bin/fm-tier1-reap.sh" --bucket claude-tmp --apply 2>&1) || rc=$?
  expect_code 2 "$rc" "worktree default home must exit 2: $out"
  assert_present "$w/tmp/claude-999/eligible" "worktree default home still removed an entry"
  rm -f "$w/wt/.git"
  mkdir "$w/wt/.git"
  rc=0
  out=$(env -u FM_HOME -u FM_STATE_OVERRIDE -u FM_DATA_OVERRIDE FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$w/wt/bin/fm-tier1-reap.sh" --bucket claude-tmp 2>&1) || rc=$?
  expect_code 0 "$rc" "primary-checkout default home must run: $out"
  assert_contains "$out" "would-remove claude-tmp $w/tmp/claude-999/eligible" "primary-checkout default home did not list the inactive entry"

  # A run from a local secondmate home loads the primary's and a sibling
  # secondmate's records through the parent binding.
  mkdir -p "$w/sm-a/state" "$w/sm-a/data" "$w/sm-b/state" "$w/p-wt" "$w/b-wt"
  printf 'sm-a\n' > "$w/sm-a/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' \
    "$(cd "$w/home" && pwd -P)" > "$w/sm-a/.fm-secondmate-parent"
  {
    printf -- '- sm-a - mate a (home: %s; scope: a; projects: p1; added 2026-11-01)\n' "$w/sm-a"
    printf -- '- sm-b - mate b (home: %s; scope: b; projects: p1; added 2026-11-01)\n' "$w/sm-b"
  } > "$w/home/data/secondmates.md"
  printf 'worktree=%s\n' "$w/p-wt" > "$w/home/state/p-task.meta"
  printf 'worktree=%s\n' "$w/b-wt" > "$w/sm-b/state/b-task.meta"
  p_slug=$(printf '%s' "$w/p-wt" | tr -c 'A-Za-z0-9' '-')
  sib_slug=$(printf '%s' "$w/b-wt" | tr -c 'A-Za-z0-9' '-')
  mkdir -p "$w/tmp/claude-999/$p_slug" "$w/tmp/claude-999/$sib_slug"
  set_age_hours "$w/tmp/claude-999/$p_slug" 48
  set_age_hours "$w/tmp/claude-999/$sib_slug" 48
  rc=0
  out=$(FM_HOME="$w/sm-a" FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$REAP" --bucket claude-tmp --apply 2>&1) || rc=$?
  expect_code 0 "$rc" "secondmate-home run failed: $out"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/$p_slug reason=active-meta" "secondmate-home run did not protect the primary's task"
  assert_contains "$out" "kept claude-tmp $w/tmp/claude-999/$sib_slug reason=active-meta" "secondmate-home run did not protect a sibling secondmate's task"
  assert_absent "$w/tmp/claude-999/eligible" "secondmate-home run did not remove an inactive entry"

  # A secondmate home without a parent binding refuses.
  mkdir -p "$w/tmp/claude-999/eligible"
  set_age_hours "$w/tmp/claude-999/eligible" 48
  rm -f "$w/sm-a/.fm-secondmate-parent"
  rc=0
  out=$(FM_HOME="$w/sm-a" FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" \
    FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$REAP" --bucket claude-tmp --apply 2>&1) || rc=$?
  expect_code 2 "$rc" "secondmate home without a parent binding must exit 2: $out"
  assert_present "$w/tmp/claude-999/eligible" "unbound secondmate home still removed an entry"

  # An OMP session record protects its whole aged session group; an
  # unrecorded aged group in the same project is still removed.
  sess="$w/omp/agent/sessions/proj"
  mkdir -p "$sess/kept" "$sess/gone"
  printf 'x\n' > "$sess/kept.jsonl"
  printf 'x\n' > "$sess/gone.jsonl"
  : > "$sess/.kept.jsonl.lock.os"
  for p in kept.jsonl kept .kept.jsonl.lock.os gone.jsonl gone; do
    set_age_hours "$sess/$p" 200
  done
  printf '{"version":1,"task_session_file":"%s","current_session_file":"%s"}\n' \
    "$sess/kept.jsonl" "$sess/kept.jsonl" > "$w/home/state/p-task.omp-session.json"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket omp-sessions --apply) || rc=$?
  expect_code 0 "$rc" "OMP record run failed: $out"
  assert_contains "$out" "kept omp-sessions $sess/kept.jsonl reason=active-meta" "recorded OMP session was not kept"
  assert_present "$sess/kept" "recorded OMP session dir was removed"
  assert_present "$sess/.kept.jsonl.lock.os" "recorded OMP session lock was removed"
  assert_absent "$sess/gone.jsonl" "unrecorded aged OMP session was not removed"
  assert_absent "$sess/gone" "unrecorded aged OMP session dir was not removed"

  # An unparseable OMP session record refuses and removes nothing.
  printf 'not json\n' > "$w/home/state/p-task.omp-session.json"
  rc=0
  out=$(run_reap "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket claude-tmp --apply) || rc=$?
  expect_code 2 "$rc" "unparseable OMP session record must exit 2: $out"
  assert_present "$w/tmp/claude-999/eligible" "unparseable OMP record still removed an entry"
  pass "record loading fails closed and spans the primary, sibling secondmates, and OMP session records"
}

spawn_refresh_holder() {  # <lock-path> <ready-file> -> prints pid
  local lp=$1 rf=$2 pid h=${1%/state/*}
  rm -f "$rf"
  FM_HOME="$h" FM_STATE_OVERRIDE="$h/state" FM_DATA_OVERRIDE="$h/data" FM_CONFIG_OVERRIDE="$h/config" bash -c '. "$1"; fm_lock_try_acquire "$2" && { : > "$3"; sleep 60; }' _ \
    "$ROOT/bin/fm-wake-lib.sh" "$lp" "$rf" >/dev/null 2>&1 &
  pid=$!
  fm_test_wait_until --while-alive "$pid" -- test -f "$rf" || { kill "$pid" 2>/dev/null || true; fail "failed to acquire holder lock $lp"; }
  printf '%s\n' "$pid"
}

mutate_tier1_copy() {  # <dest-dir> <old> <new>
  local dest=$1 old=$2 new=$3 f
  rm -rf "$dest"
  mkdir -p "$dest/bin"
  for f in fm-tier1-reap.sh fm-secondmate-registry-lib.sh fm-wake-lib.sh fm-path-lib.sh fm-secondmate-parent-lib.sh; do
    cp "$ROOT/bin/$f" "$dest/bin/"
  done
  python3 - "$dest/bin/fm-tier1-reap.sh" "$old" "$new" <<'PY'
import sys
p, old, new = sys.argv[1:4]
t = open(p, encoding="utf-8").read()
c = t.count(old)
if c != 1:
    sys.stderr.write(f"mutate_tier1_copy error: count={c} for {old!r}\n")
    sys.exit(2)
open(p, "w", encoding="utf-8").write(t.replace(old, new, 1))
PY
}

run_reap_script() {  # <script> <world> <ps-cmd> <lsof-cmd> [args...]
  local script=$1 w=$2 ps_cmd=$3 lsof_cmd=$4 pfx=""
  shift 4
  if [ -n "${FM_TEST_NEWEST_TOOL_BIN_DIR:-}" ] && [ -d "$FM_TEST_NEWEST_TOOL_BIN_DIR" ]; then
    pfx="$FM_TEST_NEWEST_TOOL_BIN_DIR:"
  fi
  FM_HOME="$w/home" FM_STATE_OVERRIDE="$w/home/state" FM_DATA_OVERRIDE="$w/home/data" \
  FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" FM_TIER1_CLAUDE_DIR="$w/claude" \
  FM_TIER1_OMP_DIR="$w/omp" FM_TIER1_GRAFT_CACHE="$w/graft" FM_TIER1_UV_CACHE="$w/uv" \
  FM_TIER1_GO_CACHE="$w/go-build" FM_TIER1_PS_CMD="$ps_cmd" FM_TIER1_LSOF_CMD="$lsof_cmd" \
  PATH="${pfx}$w/bin:$PATH" bash "$script" "$@" 2>&1
}

test_state_hygiene_safety_races_and_moving_inputs() {
  local w out rc=0 hpid nl_f
  w=$(make_world state-hygiene)
  mkdir -p "$w/sm/state" "$w/sm/data" "$w/sm-sym" "$w/outside-target"
  printf 'sm\n' > "$w/sm/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$(cd "$w/home" && pwd -P)" > "$w/sm/.fm-secondmate-parent"
  printf 'sm-sym\n' > "$w/sm-sym/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$(cd "$w/home" && pwd -P)" > "$w/sm-sym/.fm-secondmate-parent"
  ln -s "$w/outside-target" "$w/sm-sym/state"
  {
    printf -- '- sm - mate 1 (home: %s; scope: a; projects: p1; added 2026-11-01)\n' "$w/sm"
    printf -- '- sm-sym - mate sym (home: %s; scope: b; projects: p1; added 2026-11-01)\n' "$w/sm-sym"
  } > "$w/home/data/secondmates.md"

  # Primary state hygiene cases.
  mkdir -p "$w/home/state/dead.lock.owner.old1" \
           "$w/home/state/x.lock.steal.owner.old2.reaped.999999" \
           "$w/home/state/tomb.lock.owner.t1.reaped.$$" \
           "$w/home/state/abs.lock.owner.1" \
           "$w/home/state/rel.lock.owner.1" \
           "$w/home/state/livepid.lock.owner.1" \
           "$w/home/state/sympid.lock.owner.1" \
           "$w/home/state/build.reaped.docs.lock.owner.1" "$w/home/state/unexpected.lock.owner.1" "$w/home/state/nopid.lock.owner.1" "$w/home/state/.home-summary-stage"
  printf '999999\n' | tee "$w/home/state/build.reaped.docs.lock.owner.1/pid" "$w/home/state/x.lock.steal.owner.old2.reaped.999999/pid" > "$w/home/state/dead.lock.owner.old1/pid"
  printf 'worker\n' > "$w/home/state/dead.lock.owner.old1/role"
  ln -s "nowhere" "$w/home/state/x.lock.steal.owner.old2.reaped.999999/x.lock.steal.owner.stray"
  printf '999999\n' > "$w/home/state/tomb.lock.owner.t1.reaped.$$/pid"
  printf '999999\n' > "$w/home/state/abs.lock.owner.1/pid"
  ln -s "$w/home/state/abs.lock.owner.1" "$w/home/state/abs.lock"
  printf '999999\n' > "$w/home/state/rel.lock.owner.1/pid"
  ln -s "rel.lock.owner.1" "$w/home/state/rel.lock"
  printf '%s\n' "$$" > "$w/home/state/livepid.lock.owner.1/pid"
  ln -s nowhere "$w/home/state/sympid.lock.owner.1/pid"
  printf '999999\n' > "$w/home/state/unexpected.lock.owner.1/pid"
  printf 'data\n' > "$w/home/state/unexpected.lock.owner.1/extra"
  printf '{}\n' > "$w/home/state/home-summary.json"
  printf '{}\n' > "$w/home/state/.home-input.json.keep1"
  printf 'keep\n' > "$w/home/state/keep.txt"
  printf '{}\n' > "$w/home/state/.home-summary.json.young1"
  printf '{}\n' > "$w/home/state/.home-summary.json.dead1"
  printf 'err\n' > "$w/home/state/.home-summary-error.dead1"
  nl_f="$w/home/state/.home-summary.json.nl"$'\n'"bad"
  printf '{}\n' > "$nl_f"
  # Local secondmate + symlinked-state target entries.
  mkdir -p "$w/sm/state/smdead.lock.owner.1"
  printf '999999\n' > "$w/sm/state/smdead.lock.owner.1/pid"
  printf '{}\n' > "$w/sm/state/.home-summary.json.smdead"
  printf '{}\n' | tee "$w/home/state/.home-summary-stage/.home-input.json.stage1" > "$w/outside-target/.home-summary.json.old1"
  ln -s "$w/outside-target" "$w/sm/state/.home-summary-stage"
  local f
  for f in "$w/home/state/dead.lock.owner.old1" "$w/home/state/dead.lock.owner.old1/"* \
           "$w/home/state/x.lock.steal.owner.old2.reaped.999999" \
           "$w/home/state/x.lock.steal.owner.old2.reaped.999999/x.lock.steal.owner.stray" "$w/home/state/x.lock.steal.owner.old2.reaped.999999/pid" \
           "$w/home/state/build.reaped.docs.lock.owner.1" "$w/home/state/build.reaped.docs.lock.owner.1/pid" \
           "$w/home/state/nopid.lock.owner.1" "$w/home/state/.home-summary-stage/.home-input.json.stage1" \
           "$w/home/state/tomb.lock.owner.t1.reaped.$$" "$w/home/state/tomb.lock.owner.t1.reaped.$$/pid" \
           "$w/home/state/abs.lock.owner.1" "$w/home/state/abs.lock.owner.1/pid" \
           "$w/home/state/rel.lock.owner.1" "$w/home/state/rel.lock.owner.1/pid" \
           "$w/home/state/livepid.lock.owner.1" "$w/home/state/livepid.lock.owner.1/pid" \
           "$w/home/state/sympid.lock.owner.1" \
           "$w/home/state/unexpected.lock.owner.1" "$w/home/state/unexpected.lock.owner.1/"* \
           "$w/home/state/home-summary.json" "$w/home/state/.home-input.json.keep1" "$w/home/state/keep.txt" \
           "$w/home/state/.home-summary.json.dead1" "$w/home/state/.home-summary-error.dead1" "$nl_f" \
           "$w/sm/state/smdead.lock.owner.1" "$w/sm/state/smdead.lock.owner.1/pid" \
           "$w/sm/state/.home-summary.json.smdead" "$w/outside-target/.home-summary.json.old1"; do
    set_age_secs "$f" 3600
  done
  set_age_secs "$w/home/state/.home-summary.json.young1" 900

  # Pass 1: live paused .home-summary-refresh.lock blocks summary temps across dry-run & --apply while reaping dead lock owners.
  hpid=$(spawn_refresh_holder "$w/home/state/.home-summary-refresh.lock" "$w/holder.ready")
  out=$(run_reap_script "$REAP" "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket state-hygiene) || rc=$?
  expect_code 0 "$rc" "state-hygiene dry-run failed: $out"
  assert_contains "$out" "would-remove state-hygiene $w/home/state/dead.lock.owner.old1" "dead owner in dry-run"
  assert_contains "$out" "would-remove state-hygiene $w/home/state/x.lock.steal.owner.old2.reaped.999999" "dead reaper w/ stray symlink in dry-run"
  assert_contains "$out" "kept state-hygiene $w/home/state/.home-summary.json.dead1 reason=active-producer-lock" "producer lock keeps temp in dry-run"
  assert_contains "$out" "kept state-hygiene $w/sm-sym/state reason=symlinked-state-dir" "symlinked state dir kept"
  assert_not_contains "$out" "would-remove state-hygiene $w/home/state/.home-summary.json.dead1" "dry-run must not emit would-remove under producer lock"

  out=$(run_reap_script "$REAP" "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket state-hygiene --apply) || rc=$?
  expect_code 0 "$rc" "state-hygiene apply failed: $out"
  kill "$hpid" 2>/dev/null || true; wait "$hpid" 2>/dev/null || true
  rm -rf "$w/home/state/.home-summary-refresh.lock"*

  assert_absent "$w/home/state/dead.lock.owner.old1" "dead owner removed"
  assert_absent "$w/home/state/build.reaped.docs.lock.owner.1" "dead owner of a task ID containing .reaped. removed"
  assert_absent "$w/home/state/x.lock.steal.owner.old2.reaped.999999" "dead reaper tomb removed"
  assert_absent "$w/sm/state/smdead.lock.owner.1" "secondmate dead owner removed"
  assert_absent "$w/sm/state/.home-summary.json.smdead" "secondmate unlocked summary temp removed"
  assert_present "$w/home/state/tomb.lock.owner.t1.reaped.$$" "live reaper tomb kept"
  assert_present "$w/home/state/abs.lock.owner.1" "abs symlink target kept"
  assert_present "$w/home/state/rel.lock.owner.1" "rel symlink target kept"
  assert_present "$w/home/state/livepid.lock.owner.1" "live pid owner kept"
  assert_present "$w/home/state/sympid.lock.owner.1" "unreadable/symlink pid owner kept"
  assert_present "$w/home/state/unexpected.lock.owner.1" "unexpected child owner kept"
  assert_present "$w/home/state/nopid.lock.owner.1" "owner dir without a pid kept"
  assert_present "$w/home/state/home-summary.json" "live home-summary.json kept"
  assert_present "$w/home/state/.home-input.json.keep1" ".home-input.* excluded and kept"
  assert_present "$w/home/state/keep.txt" "unrelated regular file kept"
  assert_present "$w/home/state/.home-summary.json.young1" "<1800s temp kept"
  assert_present "$w/home/state/.home-summary.json.dead1" "summary temp kept while producer lock live"
  assert_present "$w/home/state/.home-summary-error.dead1" "summary error temp kept while producer lock live"
  assert_present "$nl_f" "newline-named temp preserved"
  assert_present "$w/outside-target/.home-summary.json.old1" "symlinked state target file kept"

  # Pass 2: unlocked summary temps removed cleanly once refresh lock is gone.
  out=$(run_reap_script "$REAP" "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket state-hygiene --apply) || rc=$?
  expect_code 0 "$rc" "state-hygiene unlocked pass failed: $out"
  assert_absent "$w/home/state/.home-summary.json.dead1" "unlocked summary temp removed"
  assert_absent "$w/home/state/.home-summary-error.dead1" "unlocked summary error temp removed"
  assert_absent "$w/home/state/.home-summary-stage/.home-input.json.stage1" "orphaned staged input temp removed"
  assert_present "$w/home/state/home-summary.json" "home-summary.json still intact"
  assert_present "$w/home/state/.home-input.json.keep1" ".home-input.* still intact"

  # Synchronized post-scan --apply producer-lock race + ps/lsof races + PROTECTED_ROOTS under claude-tmp.
  local w2 rpid canon_ps
  w2=$(make_world state-races)
  printf '{}\n' > "$w2/home/state/.home-summary.json.race2"
  set_age_secs "$w2/home/state/.home-summary.json.race2" 3600
  cat > "$w2/bin/lsof-lock-race" <<SH
#!/usr/bin/env bash
if [ ! -e "$w2/home/state/.home-summary-refresh.lock" ]; then
  . "$ROOT/bin/fm-wake-lib.sh"
  bash -c '. "\$1"; fm_lock_try_acquire "\$2" && { : > "\$3"; sleep 30; }' _ "$ROOT/bin/fm-wake-lib.sh" "$w2/home/state/.home-summary-refresh.lock" "$w2/lrace.ready" >/dev/null 2>&1 &
  holder=\$!; echo "\$holder" > "$w2/lrace.pid"
  while [ ! -f "$w2/lrace.ready" ] && kill -0 "\$holder" 2>/dev/null; do sleep 0.05; done
fi
printf 'n/unrelated\n'
SH
  chmod +x "$w2/bin/lsof-lock-race"
  out=$(run_reap_script "$REAP" "$w2" "printf 'init\n'" "$w2/bin/lsof-lock-race" --bucket state-hygiene --apply) || rc=$?
  rpid=$(cat "$w2/lrace.pid" 2>/dev/null || true)
  [ -z "$rpid" ] || { kill "$rpid" 2>/dev/null || true; wait "$rpid" 2>/dev/null || true; }
  expect_code 0 "$rc" "post-scan producer-lock race apply failed: $out"
  assert_present "$w2/home/state/.home-summary.json.race2" "post-scan producer lock preserved temp file"
  assert_contains "$out" "kept state-hygiene $w2/home/state/.home-summary.json.race2 reason=active-producer-lock" "reported active-producer-lock"

  mkdir -p "$w2/home/state/psrace.lock.owner.1" "$w2/tmp/claude-999/state-protected"
  printf '999999\n' > "$w2/home/state/psrace.lock.owner.1/pid"
  set_age_secs "$w2/home/state/psrace.lock.owner.1" 3600
  set_age_secs "$w2/home/state/psrace.lock.owner.1/pid" 3600
  set_age_hours "$w2/tmp/claude-999/state-protected" 48
  canon_ps=$(cd "$w2/home/state/psrace.lock.owner.1" && pwd -P)
  cat > "$w2/bin/racy-hygiene-ps" <<SH
#!/usr/bin/env bash
printf '1\n' >> "$w2/ps-count"
if [ "\$(wc -l < "$w2/ps-count" | tr -d ' ')" -ge 3 ]; then
  printf 'worker %s\n' "$canon_ps"
else
  printf 'init\n'
fi
SH
  chmod +x "$w2/bin/racy-hygiene-ps"
  out=$(run_reap_script "$REAP" "$w2" "$w2/bin/racy-hygiene-ps" "printf 'n/unrelated\n'" --bucket state-hygiene --apply) || rc=$?
  expect_code 0 "$rc" "ps race failed: $out"
  assert_present "$w2/home/state/psrace.lock.owner.1" "post-lsof ps race preserved owner dir"
  assert_contains "$out" "kept state-hygiene $w2/home/state/psrace.lock.owner.1 reason=active-ps" "ps race reason"

  out=$(FM_HOME="$w2/home" FM_STATE_OVERRIDE="$w2/tmp/claude-999/state-protected" FM_DATA_OVERRIDE="$w2/home/data" \
    FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w2/tmp" FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$REAP" --bucket claude-tmp --apply 2>&1) || rc=$?
  expect_code 0 "$rc" "protected root check failed: $out"
  assert_present "$w2/tmp/claude-999/state-protected" "PROTECTED_ROOTS state dir under claude-tmp kept"
  assert_contains "$out" "reason=protected-root" "protected-root reason"
  pass "state-hygiene safety, races, secondmates, symlinked state dirs, and moving inputs pass"
}

check_hygiene_dp() {  # <id> <old> <new>
  local id=$1 old=$2 new=$3 mdir="$TMP_ROOT/mut-$1" rc=0
  mutate_tier1_copy "$mdir" "$old" "$new" || fail "$id: could not mutate"
  bash -n "$mdir/bin/fm-tier1-reap.sh" || fail "$id: mutant does not parse"
  "run_$id" "$REAP" || fail "$id: intact check failed"
  ( "run_$id" "$mdir/bin/fm-tier1-reap.sh" ) > "$mdir/mutant.log" 2>&1 || rc=$?
  [ "$rc" -eq 10 ] || fail "$id: mutant exited $rc instead of a behavioral mismatch (0=masked, else broken run): $(cat "$mdir/mutant.log")"
  pass "$id: intact passes and single-fault mutation falsifies invariant"
}

run_dp_tier1_state_hygiene_candidate() {
  local s=$1 w out
  w=$(make_world "dpc-${s//\//_}")
  printf '{}\n' > "$w/home/state/.home-summary.json.young1"
  set_age_secs "$w/home/state/.home-summary.json.young1" 900
  out=$(run_reap_script "$s" "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket state-hygiene --apply) || { printf '%s\n' "$out"; return 1; }
  [ -f "$w/home/state/.home-summary.json.young1" ] && [[ "$out" == *"reason=young-or-unreadable"* ]] || { printf '%s\n' "$out"; return 10; }
}

run_dp_tier1_state_hygiene_lock_owner() {
  local s=$1 w out
  w=$(make_world "dplo-${s//\//_}")
  mkdir -p "$w/home/state/a.lock.owner.1.reaped.$$"
  printf '999999\n' > "$w/home/state/a.lock.owner.1.reaped.$$/pid"
  set_age_secs "$w/home/state/a.lock.owner.1.reaped.$$" 3600
  set_age_secs "$w/home/state/a.lock.owner.1.reaped.$$/pid" 3600
  out=$(run_reap_script "$s" "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket state-hygiene --apply) || { printf '%s\n' "$out"; return 1; }
  [ -d "$w/home/state/a.lock.owner.1.reaped.$$" ] && [[ "$out" == *"reason=live-reaper-pid"* ]] || { printf '%s\n' "$out"; return 10; }
}

run_dp_tier1_state_hygiene_producer_lock() {
  local s=$1 w out hpid
  w=$(make_world "dppl-${s//\//_}")
  printf '{}\n' > "$w/home/state/.home-summary.json.tmp1"
  set_age_secs "$w/home/state/.home-summary.json.tmp1" 3600
  hpid=$(spawn_refresh_holder "$w/home/state/.home-summary-refresh.lock" "$w/hr")
  out=$(run_reap_script "$s" "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket state-hygiene) || {
    kill "$hpid" 2>/dev/null || true; return 1
  }
  kill "$hpid" 2>/dev/null || true; wait "$hpid" 2>/dev/null || true
  [[ "$out" == *"reason=active-producer-lock"* ]] && [[ "$out" != *"would-remove"* ]] || { printf '%s\n' "$out"; return 10; }
}

run_dp_tier1_state_hygiene_apply_producer_lock() {
  local s=$1 w out lpid
  w=$(make_world "dpapl-${s//\//_}")
  printf '{}\n' > "$w/home/state/.home-summary.json.tmp2"
  set_age_secs "$w/home/state/.home-summary.json.tmp2" 3600
  cat > "$w/bin/lsof-acq-race" <<SH
#!/usr/bin/env bash
if [ ! -e "$w/home/state/.home-summary-refresh.lock" ]; then
  bash -c '. "\$1"; fm_lock_try_acquire "\$2" && { : > "\$3"; sleep 30; }' _ "$ROOT/bin/fm-wake-lib.sh" "$w/home/state/.home-summary-refresh.lock" "$w/rdy" >/dev/null 2>&1 &
  holder=\$!; echo "\$holder" > "$w/rdy.pid"
  while [ ! -f "$w/rdy" ] && kill -0 "\$holder" 2>/dev/null; do sleep 0.05; done
fi
printf 'n/unrelated\n'
SH
  chmod +x "$w/bin/lsof-acq-race"
  local rc=0
  out=$(run_reap_script "$s" "$w" "printf 'init\n'" "$w/bin/lsof-acq-race" --bucket state-hygiene --apply) || rc=$?
  lpid=$(cat "$w/rdy.pid" 2>/dev/null || true)
  [ -z "$lpid" ] || { kill "$lpid" 2>/dev/null || true; wait "$lpid" 2>/dev/null || true; }
  [ "$rc" -eq 0 ] || { printf '%s\n' "$out"; return 1; }
  [ -f "$w/home/state/.home-summary.json.tmp2" ] && [[ "$out" == *"reason=active-producer-lock"* ]] || { printf '%s\n' "$out"; return 10; }
}

run_dp_tier1_state_hygiene_remove() {
  local s=$1 w out canon
  w=$(make_world "dprm-${s//\//_}")
  mkdir -p "$w/home/state/dead.lock.owner.r1"
  printf '999999\n' > "$w/home/state/dead.lock.owner.r1/pid"
  set_age_secs "$w/home/state/dead.lock.owner.r1" 3600
  set_age_secs "$w/home/state/dead.lock.owner.r1/pid" 3600
  canon=$(cd "$w/home/state/dead.lock.owner.r1" && pwd -P)
  cat > "$w/bin/racy-ps" <<SH
#!/usr/bin/env bash
printf '1\n' >> "$w/n"
if [ "\$(wc -l < "$w/n" | tr -d ' ')" -ge 3 ]; then
  printf 'worker %s\n' "$canon"
else
  printf 'init\n'
fi
SH
  chmod +x "$w/bin/racy-ps"
  out=$(run_reap_script "$s" "$w" "$w/bin/racy-ps" "printf 'n/unrelated\n'" --bucket state-hygiene --apply) || { printf '%s\n' "$out"; return 1; }
  [ -d "$w/home/state/dead.lock.owner.r1" ] && [[ "$out" == *"reason=active-ps"* ]] || { printf '%s\n' "$out"; return 10; }
}

run_dp_tier1_state_hygiene_bucket() {
  local s=$1 w out
  w=$(make_world "dpbk-${s//\//_}")
  mkdir -p "$w/sm-sym" "$w/outside-tgt"
  printf 'sm-sym\n' > "$w/sm-sym/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$(cd "$w/home" && pwd -P)" > "$w/sm-sym/.fm-secondmate-parent"
  ln -s "$w/outside-tgt" "$w/sm-sym/state"
  printf -- '- sm-sym - mate (home: %s; scope: a; projects: p1; added 2026-11-01)\n' "$w/sm-sym" > "$w/home/data/secondmates.md"
  printf '{}\n' > "$w/outside-tgt/.home-summary.json.old1"
  set_age_secs "$w/outside-tgt/.home-summary.json.old1" 3600
  out=$(run_reap_script "$s" "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket state-hygiene --apply) || { printf '%s\n' "$out"; return 1; }
  [ -f "$w/outside-tgt/.home-summary.json.old1" ] && [[ "$out" == *"reason=symlinked-state-dir"* ]] || { printf '%s\n' "$out"; return 10; }
}

# shellcheck disable=SC2016 # Single-quoted code snippets match literal variable syntax in fm-tier1-reap.sh.
test_state_hygiene_sensitivity_controls() {
  check_hygiene_dp dp_tier1_state_hygiene_candidate \
    '  if [ "$m" -gt "$now" ] || [ $((now - m)) -lt "$min_age" ]; then' \
    '  if false; then'
  check_hygiene_dp dp_tier1_state_hygiene_lock_owner \
    '      if ! state_hygiene_pid_dead "$reaper"; then' \
    '      if false; then'
  check_hygiene_dp dp_tier1_state_hygiene_producer_lock \
    'state_hygiene_producer_lock_active() { # <sdir>' \
    $'state_hygiene_producer_lock_active() { return 1; }\norig_state_hygiene_producer_lock_active() { # <sdir>'
  check_hygiene_dp dp_tier1_state_hygiene_apply_producer_lock \
    'state_hygiene_acquire_producer_lock() { # <sdir>' \
    $'state_hygiene_acquire_producer_lock() { return 0; }\norig_state_hygiene_acquire_producer_lock() { # <sdir>'
  check_hygiene_dp dp_tier1_state_hygiene_remove \
    $'  if ! recheck_live_before_remove "$canon"; then\n    [ "$lock_held" -eq 0 ]' \
    $'  if false; then\n    [ "$lock_held" -eq 0 ]'
  check_hygiene_dp dp_tier1_state_hygiene_bucket \
    '    if [ -L "$bare" ]; then' \
    '    if false; then'
}

test_state_hygiene_refresh_lock_protocol() {
  local w out owner lock rbin
  w=$(make_world state-lock-protocol)
  owner="$w/home/state/.home-summary-refresh.lock.owner.dead01"
  lock="$w/home/state/.home-summary-refresh.lock"
  mkdir -p "$owner"
  printf '999999\n' > "$owner/pid"
  ln -s "$owner" "$lock"
  printf '{}\n' > "$w/home/state/.home-summary.json.dead1"
  set_age_secs "$owner/pid" 3600
  set_age_secs "$owner" 3600
  set_age_secs "$lock" 3600
  set_age_secs "$w/home/state/.home-summary.json.dead1" 3600

  # A dead but still published refresh lock is never reclaimed by the reaper: its owner and the temps stay.
  out=$(run_reap_script "$REAP" "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket state-hygiene --apply) \
    || fail "state-hygiene apply failed: $out"
  [ -L "$lock" ] && [ "$(readlink "$lock")" = "$owner" ] || fail "reaper reclaimed a published dead refresh lock"
  assert_present "$owner/pid" "referenced lock owner kept"
  assert_present "$w/home/state/.home-summary.json.dead1" "summary temp kept while the refresh lock exists"
  assert_contains "$out" "kept state-hygiene $w/home/state/.home-summary.json.dead1 reason=active-producer-lock" "skip reported"

  # A refresh trigger that lost to the reaper's hold left .pending; releasing the lock must re-run the refresh.
  rm -rf "$lock" "$owner"
  printf '' > "$w/home/state/.home-summary-refresh.pending"
  rbin="$w/copy"
  mkdir -p "$rbin"
  cp -R "$ROOT/bin" "$rbin/"
  cat > "$rbin/bin/fm-home-summary-refresh.sh" <<SH
#!/usr/bin/env bash
printf '%s|%s|%s|%s\n' "\$*" "\$FM_HOME" "\${FM_STATE_OVERRIDE:-}" "\${FM_DATA_OVERRIDE:-}" >> "$w/refresh.log"
SH
  chmod +x "$rbin/bin/fm-home-summary-refresh.sh"
  out=$(run_reap_script "$rbin/bin/fm-tier1-reap.sh" "$w" "printf 'init\n'" "printf 'n/unrelated\n'" --bucket state-hygiene --apply) \
    || fail "state-hygiene apply with pending marker failed: $out"
  assert_absent "$w/home/state/.home-summary.json.dead1" "unlocked summary temp removed"
  assert_present "$w/refresh.log" "pending refresh was not re-triggered after the lock release"
  assert_contains "$(cat "$w/refresh.log")" "--detach|$w/home|$w/home/state|$w/home/data" "refresh re-run targets the swept state dir"

  # A state override outside the home keeps the supplied roots; another swept home resolves its own.
  mkdir -p "$w/ext-state" "$w/sm/state" "$w/sm/data"
  printf 'sm\n' > "$w/sm/.fm-secondmate-home"
  printf 'schema=fm-secondmate-parent.v1\nroute=local\nparent_home=%s\n' "$(cd "$w/home" && pwd -P)" > "$w/sm/.fm-secondmate-parent"
  printf -- '- sm - mate (home: %s; scope: a; projects: p1; added 2026-11-01)\n' "$w/sm" > "$w/home/data/secondmates.md"
  for out in "$w/ext-state" "$w/sm/state"; do
    : > "$out/.home-summary-refresh.pending"
    printf '{}\n' > "$out/.home-summary.json.dead2"
    set_age_secs "$out/.home-summary.json.dead2" 3600
  done
  rm -f "$w/refresh.log"
  out=$(FM_HOME="$w/home" FM_STATE_OVERRIDE="$w/ext-state" FM_DATA_OVERRIDE="$w/home/data" \
    FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$rbin/bin/fm-tier1-reap.sh" --bucket state-hygiene --apply 2>&1) || fail "external state apply failed: $out"
  assert_contains "$(cat "$w/refresh.log")" "--detach|$w/home|$w/ext-state|$w/home/data" "supplied roots preserved for an external state dir"
  assert_contains "$(cat "$w/refresh.log")" "--detach|$(cd "$w/sm" && pwd -P)||" "another swept home resolves its own roots"
  ln -s "$w/ext-state" "$w/linked"
  printf '{}\n' > "$w/ext-state/.home-summary.json.dead3"
  set_age_secs "$w/ext-state/.home-summary.json.dead3" 3600
  out=$(FM_HOME="$w/home" FM_STATE_OVERRIDE="$w/linked/" FM_DATA_OVERRIDE="$w/home/data" \
    FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
    bash "$rbin/bin/fm-tier1-reap.sh" --bucket state-hygiene --apply 2>&1) || fail "symlinked state apply failed: $out"
  assert_present "$w/ext-state/.home-summary.json.dead3" "a symlinked state dir with a trailing slash is never swept"

  local held="$w/home/state/.home-summary-refresh.lock" rc=0
  printf '{}\n' > "$w/home/state/.home-summary.json.dead4"
  set_age_secs "$w/home/state/.home-summary.json.dead4" 3600
  rm -f "$w/refresh.log"
  out=$(run_reap_script "$rbin/bin/fm-tier1-reap.sh" "$w" "printf 'init\n'" \
    "if [ -L '$held' ]; then : > '$w/home/state/.home-summary-refresh.pending'; kill -TERM \"\$(cat '$held/pid')\"; fi; printf 'n/unrelated\n'" \
    --bucket state-hygiene --apply) || rc=$?
  expect_code 143 "$rc" "the interrupted reaper exits on TERM: $out"
  [ ! -L "$held" ] || fail "an interrupted apply left the refresh lock published"
  assert_present "$w/refresh.log" "an interrupted apply dropped the pending refresh"

  printf '{}\n' > "$w/home/state/.home-summary.json.dead5"
  set_age_secs "$w/home/state/.home-summary.json.dead5" 3600
  : > "$w/home/state/.home-summary-refresh.pending"
  rm -f "$w/refresh.log"
  # shellcheck disable=SC2016 # $* and $PPID expand in the generated rm shim, not here.
  printf '#!/bin/sh\ncase "$*" in *refresh.lock) [ -f "%s/second" ] || { : > "%s/second"; kill -TERM "$PPID"; } ;; esac\nexec /bin/rm "$@"\n' "$w" "$w" > "$w/bin/rm"
  chmod +x "$w/bin/rm"
  rc=0
  out=$(run_reap_script "$rbin/bin/fm-tier1-reap.sh" "$w" "printf 'init\n'" \
    "if [ -L '$held' ]; then kill -TERM \"\$(cat '$held/pid')\"; fi; printf 'n/unrelated\n'" \
    --bucket state-hygiene --apply) || rc=$?
  assert_present "$w/second" "the second stop signal was not delivered during cleanup"
  assert_present "$w/refresh.log" "a second stop signal aborted the pending-refresh retrigger"
  rm -f "$w/bin/rm"

  if [ "$(id -u)" -ne 0 ]; then
    chmod 000 "$w/home/state"
    rc=0
    out=$(FM_HOME="$w/home" FM_STATE_OVERRIDE="$w/home/state/." FM_DATA_OVERRIDE="$w/home/data" \
      FM_TIER1_UID=999 FM_TIER1_TMPDIR="$w/tmp" FM_TIER1_PS_CMD="printf 'init\n'" FM_TIER1_LSOF_CMD="printf 'n/unrelated\n'" \
      bash "$rbin/bin/fm-tier1-reap.sh" --bucket state-hygiene --apply 2>&1) || rc=$?
    chmod 700 "$w/home/state"
    expect_code 2 "$rc" "an unsearchable state dir spelled with a trailing dot is refused: $out"
  fi

  pass "state-hygiene never reclaims a published refresh lock and re-triggers a refresh left pending behind its hold"
}

tier1_reap_test_cases=(
test_dry_run_and_apply_across_all_buckets
test_exact_path_boundary_ps_and_mid_run_lsof_recheck
test_active_meta_secondmate_and_hard_safety_invariants
test_fail_closed_on_ps_lsof_and_invalid_age
test_record_loading_fails_closed_and_spans_local_homes
test_state_hygiene_safety_races_and_moving_inputs
test_state_hygiene_refresh_lock_protocol
test_state_hygiene_sensitivity_controls
)

fm_test_run_cases "${tier1_reap_test_cases[@]}" -- "$@"
