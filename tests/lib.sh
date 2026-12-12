#!/usr/bin/env bash
# tests/lib.sh - shared primitives for firstmate behavior tests.
#
# Source this from a test file:
#   # shellcheck source=tests/lib.sh
#   . "$(dirname "${BASH_SOURCE[0]}")/lib.sh"
#
# It provides the boilerplate every test file used to re-roll: ok/not-ok
# reporters, a self-cleaning temp root, fakebin/PATH-shim helpers, deterministic
# git identity and fixture builders, state/<id>.meta writers, and the common
# string/exit-code/file assertions. Shared fake-toolchain and spawn-world
# builders live in tests/fixtures.sh; wake-queue mocks in wake-helpers.sh;
# secondmate-lifecycle mocks in secondmate-helpers.sh. Suite-specific fakes
# that encode a single test's terminal or lifecycle assumptions still belong
# with the tests that own them.
#
# ROOT is exported as the firstmate repo root (this file lives in tests/), so a
# sourcing test can use "$ROOT/bin/..." without recomputing it.

# Idempotent guard: behavior-area helper files (secondmate-helpers.sh,
# wake-helpers.sh, fixtures.sh) source this library for ROOT/fail/pass, and the
# test that includes them may also source it directly. Re-sourcing must not wipe
# the registered-cleanup array or reset state.
if [ -n "${FM_TEST_LIB_SOURCED:-}" ]; then
  return 0
fi
FM_TEST_LIB_SOURCED=1

# Pin the fixture umask. Firstmate's state-root and process-event contracts
# refuse group- or world-writable state directories, and a permissive ambient
# umask (e.g. 0002) makes every `mkdir state` fixture fail that contract before
# the behavior under test can even run. 022 is the conventional default this
# suite's fixtures were written against.
umask 022

# Fixture Git isolation for every suite that reaches this library; the helper's
# header owns the invariant and the layers it deliberately leaves in force.
# shellcheck source=tests/git-config-helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/git-config-helpers.sh"

# Exempt firstmate's own test suite from the gate-lifecycle refusal
# (bin/fm-gate-refuse-lib.sh). The no-mistakes gate runs this suite FROM a gate
# worktree - the exact environment that guard refuses - so without this every
# test that drives the real fm-spawn/fm-send/fm-teardown would be refused during
# firstmate's own validation. A confused gate agent never sources this helper, so
# the boundary against the real hazard is unaffected. tests/fm-gate-refuse.test.sh
# strips this to verify real refusal.
export FM_GATE_REFUSE_BYPASS=1

# Arms the test-only seams bin/ scripts expose (e.g. fm-afk-launch.sh's
# FM_TEST_HARNESS harness pin). Normal primary launches do not arm it, so a
# leaked harness pin alone stays inert outside a suite.
export FM_TEST_SEAM=1

# A suite run from a background or marked session must not stand fixtures down;
# non-supervisor cases set these markers explicitly.
unset CLAUDE_BG_SESSION_CREDENTIAL FM_NON_SUPERVISOR FM_SUPERVISOR

# A Claude worker launch unsets HERDR_ENV while preserving runtime-only
# detection. Fixtures set this marker explicitly when exercising that boundary.
unset FM_HERDR_RUNTIME

# Model freshness (bin/fm-model-freshness.sh) reads each harness's live catalog,
# which would run the developer's real claude, omp and agy from every spawn and
# bootstrap case. The suite turns it off; tests/fm-model-freshness.test.sh turns
# it back on against fixture catalogs.
export FM_MODEL_FRESHNESS=0

# Admission and periodic host observations must not depend on the developer's
# current workload or write a real home's memory readings. Memory-specific
# regressions explicitly select the real guard against native-reading fixtures.
FM_MEMORY_GUARD_BIN=$(command -v true)
export FM_MEMORY_GUARD_BIN
unset FM_MEMORY_FIXTURE_DIR

# Stubbed commands are not production timing evidence. Never inherit an
# operational home's ledger into fixtures; timing-specific cases explicitly
# select an isolated file after sourcing this helper.
export FM_DURATION_FILE=off
unset FM_DURATION_HOME

# bin/fm-nm-read-cache-lib.sh would replay one scenario's fake no-mistakes answer
# into the next scenario that reuses the same task id and state directory. The
# suite reads fresh by default; tests/fm-nm-read-cache.test.sh turns it on.
export FM_CREW_STATE_NM_CACHE=off
# A snapshot caller may carry paths for one captured task. Fixtures must resolve
# their own task metadata/status instead of inheriting that unrelated capture.
unset FM_CREW_STATE_META_OVERRIDE FM_CREW_STATE_STATUS_OVERRIDE

# bin/fm-merge-prune.sh arms and starts a pool-copy prune after every verified
# merge, which would run the real teardown against a fixture home. The suite
# arms nothing by default; tests/fm-merge-prune.test.sh turns it on against a
# fake pool and a fake treehouse.
export FM_MERGE_PRUNE=0

# bin/fm-watch.sh keeps a primary home's standing GitHub accounting owner running,
# which would leave a real detached observer behind every fixture watcher. The
# suite turns it off; tests/fm-watch-github-accounting.test.sh turns it on against
# disposable state.
export FM_GITHUB_ACCOUNTING=0

# bin/fm-spawn.sh waits, bounded, for the launch's own Git hook carrier verdict,
# which only an endpoint that runs the launch writes. Fake endpoints never run
# it, so the suite waits for none by default; a real-endpoint case sets
# FM_GIT_HOOKS_VERDICT_POLLS itself. fm-spawn honours it only under the
# FM_TEST_SEAM marker exported above.
export FM_GIT_HOOKS_VERDICT_POLLS="${FM_GIT_HOOKS_VERDICT_POLLS:-0}"

# Clear the task-worker marker bin/fm-spawn.sh exports into ship and scout
# panes. This suite builds git-init fixture repositories whose primary checkout
# it runs a copied bin/fm-test-run.sh in, and that runner refuses the primary
# under the marker; the omp primary extensions it loads as a home also skip
# their home setup under it (.omp/extensions/lib/fm-task-worker.ts). A case that
# verifies either behavior sets FM_TASK_ID itself.
unset FM_TASK_ID FM_WRITE_CONFINEMENT

# Clear the compact-adviser emergency switch and adviser-only function-hooks
# marker an adviser-enabled worker carries, so they can neither force a
# fixture's launch off nor make a Calm fixture inert. A case that verifies
# either sets it itself.
unset FM_COMPACT_ADVISER_DISABLE FM_COMPACT_ADVISER_HOOKS

# Clear the tasks-axi env overrides. An operator shell exports TASKS_AXI_FILE
# (and may export TASKS_AXI_BACKEND) at its real home's backlog, and tasks-axi
# resolves that env AHEAD of the .tasks.toml a fixture copies, so a suite that
# seeds a temp home with bare `tasks-axi` would silently write the operator's
# live backlog instead - tests/fm-public-followup.test.sh did exactly that. Every
# fixture addresses its own data/backlog.md through its copied .tasks.toml, an
# explicit --file, or bin/fm-tasks-axi.sh; a case that verifies the wrapper
# against an ambient override sets TASKS_AXI_FILE itself.
unset TASKS_AXI_FILE TASKS_AXI_BACKEND

# Clear the arm's confirmation override an operator shell may export. It sets
# the arm's post-cycle successor window and startup no-progress interval and the
# Claude Stop hook's successor notice window, so an inherited value (60 on one
# operator host) silently stretches every arm fixture past its assertion
# deadline. A case that verifies the override sets it itself.
unset FM_ARM_CONFIRM_TIMEOUT

# Clear the operator's no-mistakes home. An inherited NM_HOME outranks a
# fixture's HOME, so author-evidence cases would read the operator's live
# pipeline database instead of their own. A case that needs one sets it itself.
unset NM_HOME

# fm_test_empty_pipeline_db <nm-home>: an existing, readable no-mistakes home
# whose pipeline database records no run. Author evidence treats a missing
# database as unknown for a no-mistakes task, so merge fixtures point NM_HOME
# (or HOME/.no-mistakes) here rather than at whatever the host happens to hold.
fm_test_empty_pipeline_db() {  # <nm-home>
  mkdir -p "$1"
  python3 -c 'import sqlite3, sys; sqlite3.connect(sys.argv[1]).executescript("CREATE TABLE repos (id TEXT, working_path TEXT); CREATE TABLE runs (id TEXT, repo_id TEXT, branch TEXT, pr_url TEXT); CREATE TABLE agent_invocations (run_id TEXT, agent TEXT, model TEXT, model_provider TEXT);")' \
    "$1/state.sqlite"
}

# Write the tracked default backlog configuration into a fixture home. Never copy
# "$ROOT/.tasks.toml": an operator's primary checkout keeps a gitignored override
# there (for example a beads backend at its live backlog), so a copy points the
# fixture at the operator's queue and produces false failures. This mirrors the
# tracked .tasks.toml defaults.
fm_test_tasks_toml() {  # <destination-file>
  cat > "$1" <<'TOML'
backend = "markdown"

[markdown]
path = "data/backlog.md"
archive = "data/done-archive.md"
done_keep = 10
TOML
}

# Resolve the repo root from this library's own location. Consumed by sourcing
# test files, not by this library, so it reads as "unused" here.
# shellcheck disable=SC2034
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

# The free-disk floor (bin/fm-disk-floor-lib.sh) defers new spawns, pipeline runs
# and stacks below 20 GiB free, so fixtures must not depend on how full the
# developer's or the runner's disk is. A PATH-first fake df reports a large free
# volume; tests/fm-disk-floor.test.sh drives it with chosen numbers.
PATH="$ROOT/tests/assets/fake-bin:$PATH"
export PATH
unset FM_FAKE_DF_AVAIL_KB FM_FAKE_DF_MODE FM_FAKE_DF_LOG
export FM_GUARD_AUDIT_READER="$ROOT/bin/fm-jev-audit-read.mjs"

# --- reporters --------------------------------------------------------------

fail() {
  printf 'not ok - %s\n' "$1" >&2
  fm_test_dump_watcher_states || true
  exit 1
}

pass() {
  printf 'ok - %s\n' "$1"
}

# --- single-case selection --------------------------------------------------
#
# Every test file that can run one named case goes through this section, so one
# rule decides which names are cases and what the file's exit status is. A bare
# `"$FM_TEST_ONLY"; exit 0` ran an unknown name as a command, printed "command
# not found", and exited 0, and it exited 0 for a case that returned nonzero, so
# a renamed case left CI's stock-Bash lane green with nothing tested.
#
# fm_test_run_cases [registered-case...] -- [requested-case...]
#   Refuses an unknown requested name before running anything: "Unknown test
#   case: <name>" on stderr, exit 2. With registered cases, a requested name must
#   be one of them and the requested cases run in registration order, or every
#   registered case runs when none is requested. Without them, a requested name
#   must be a defined test_ function and runs in the order given. The first case
#   to return nonzero ends the file with that status, and a case that turns
#   errexit (set -e) on or off fails the file, so a case sees the same errexit
#   state in a full run as when it runs alone. A file that must prepare
#   state at a particular point in its registry defines fm_test_before_case,
#   which receives each registered case name in order, selected or not, so a
#   selected case runs in the same shell state as in the full run.
# fm_test_only [short-name=test_function...]
#   For a file that selects one case by FM_TEST_ONLY: does nothing when the
#   variable is empty, otherwise runs that case, or the case a given short name
#   stands for, and exits with its status. No other file reads FM_TEST_ONLY.
# fm_test_case_known <name> [registered-case...]
#   The membership test both use.

fm_test_case_known() {
  local name=$1 registered
  shift
  if [ "$#" -gt 0 ]; then
    for registered in "$@"; do
      if [ "$name" = "$registered" ]; then
        return 0
      fi
    done
    return 1
  fi
  case "$name" in
    test_*[!A-Za-z0-9_]*) return 1 ;;
    test_?*) declare -F "$name" >/dev/null 2>&1 ;;
    *) return 1 ;;
  esac
}

fm_test_run_one() {
  local rc errexit=${-//[!e]/}
  "$1"
  rc=$?
  [ "$rc" -eq 0 ] || exit "$rc"
  [ "${-//[!e]/}" = "$errexit" ] || fail "$1 changed errexit (set -e); a case must leave it as it found it"
}

fm_test_run_cases() {
  local -a registered=()
  local name case_name selected
  while [ "$#" -gt 0 ] && [ "$1" != -- ]; do
    registered+=("$1")
    shift
  done
  [ "$#" -gt 0 ] || fail "fm_test_run_cases: put -- between the registered cases and the requested ones"
  shift

  for name in "$@"; do
    if [ "${#registered[@]}" -gt 0 ]; then
      if fm_test_case_known "$name" "${registered[@]}"; then continue; fi
    elif fm_test_case_known "$name"; then
      continue
    fi
    printf 'Unknown test case: %s (not defined by %s)\n' "$name" "$(basename "$0")" >&2
    exit 2
  done

  if [ "${#registered[@]}" -eq 0 ]; then
    for case_name in "$@"; do
      fm_test_run_one "$case_name"
    done
    return 0
  fi

  for case_name in "${registered[@]}"; do
    if declare -F fm_test_before_case >/dev/null 2>&1; then fm_test_before_case "$case_name"; fi
    if [ "$#" -gt 0 ]; then
      selected=false
      for name in "$@"; do
        if [ "$name" = "$case_name" ]; then selected=true; fi
      done
      [ "$selected" = true ] || continue
    fi
    fm_test_run_one "$case_name"
  done
  return 0
}

# shellcheck disable=SC2120 # Most callers pass no short names.
fm_test_only() {
  local requested=${FM_TEST_ONLY:-} short_name
  [ -n "$requested" ] || return 0
  for short_name in "$@"; do
    if [ "${short_name%%=*}" = "$requested" ]; then requested=${short_name#*=}; fi
  done
  fm_test_run_cases -- "$requested"
  exit 0
}

# --- self-cleaning temp root ------------------------------------------------
#
# fm_test_tmproot <prefix> echoes a fresh temp dir and registers it for removal
# on EXIT/INT/TERM. A test file that needs extra teardown (e.g. killing a
# daemon) should define its own EXIT trap and call fm_test_cleanup from inside
# it so registered dirs are still removed.
#
# The call site is almost always `TMP_ROOT=$(fm_test_tmproot prefix)`, which
# forks a subshell to capture stdout. Anything that function does to the
# current shell's state - an array append, a trap - dies with that subshell
# and never reaches the real caller, so registration cannot go through
# in-process state. `$$` is the one thing bash keeps stable across that
# boundary (it always resolves to the invoking shell's PID, not the
# subshell's - see `man bash` on `$$`), so fm_test_tmproot records the
# directory in a `$$`-keyed registry file instead, and the trap that reaps
# that file is armed once, here, at source time - which always runs in the
# real caller, never a subshell.

# fm_test_tmpdir: directory used for registries and fixture roots.
# Resolves absolute or relative TMPDIR to an existing physical directory,
# falling back to /tmp if resolution fails or the directory contains .git.
# Keep registries out of git worktree roots so concurrent git add -A cannot
# accidentally stage live test state.
fm_test_tmpdir() {
  local base=${TMPDIR:-/tmp} physical
  base=${base%/}
  [ -n "$base" ] || base=/tmp
  case "$base" in
    /*) ;;
    *)
      if physical=$(CDPATH='' cd -- "$base" 2>/dev/null && pwd -P); then
        base=$physical
      else
        base=/tmp
      fi
      ;;
  esac
  if physical=$(CDPATH='' cd -- "$base" 2>/dev/null && pwd -P); then
    base=$physical
  else
    base=/tmp
  fi
  if [ -e "$base/.git" ]; then
    printf '%s\n' /tmp
    return 0
  fi
  printf '%s\n' "$base"
}

FM_TEST_TMPDIR=$(fm_test_tmpdir) || return 1

# One record directory per sourcing shell holds everything the shell owns that
# a hard kill could strand: its cleanup, process-event, watcher and process
# registries, the shared fixture words file, the slot gate and the claim root.
# The record carries the .fm-test-fixture marker written below, so a shell that
# is killed leaves exactly one marked entry, kept where the sweep reads it
# without enumerating the rest of the shared temp dir (fm_test_reap_orphans).
FM_TEST_OWNERS_DIR="$FM_TEST_TMPDIR/fm-test-owners"
(umask 077; mkdir -p "$FM_TEST_OWNERS_DIR") || return 1
if [ ! -d "$FM_TEST_OWNERS_DIR" ] || [ -L "$FM_TEST_OWNERS_DIR" ] || [ ! -O "$FM_TEST_OWNERS_DIR" ]; then
  printf 'tests/lib.sh: %s is not a directory this user owns\n' "$FM_TEST_OWNERS_DIR" >&2
  return 1
fi
fm_test_pid_identity() {
  local pid=$1
  FM_STATE_OVERRIDE="$FM_TEST_TMPDIR" bash -c \
    '. "$1"; fm_pid_identity "$2"' _ "$ROOT/bin/fm-wake-lib.sh" "$pid"
}

FM_TEST_OWNER_IDENTITY=$(fm_test_pid_identity "$$") || return 1
FM_TEST_SHELL_DIR=$(umask 077; mktemp -d "$FM_TEST_OWNERS_DIR/$$.XXXXXX") || return 1
printf '%s\n%s\n' "$$" "$FM_TEST_OWNER_IDENTITY" > "$FM_TEST_SHELL_DIR/.fm-test-fixture" || {
  rm -rf "$FM_TEST_SHELL_DIR"
  return 1
}
FM_TEST_SHELL_DIR=$(cd -P -- "$FM_TEST_SHELL_DIR" && pwd -P) || return 1

FM_TEST_CLEANUP_DIRS=()
FM_TEST_CLEANUP_REGISTRY="$FM_TEST_SHELL_DIR/cleanup"
: > "$FM_TEST_CLEANUP_REGISTRY" || return 1

# --- process-event runner reaping -------------------------------------------
#
# A process-event runner is detached into its own process group and reparents to
# init, so removing a fixture directory does not stop one: only sweeping the home
# that owns it does. Registration goes through a `$$`-keyed registry file for the
# same reason the temp roots do - a fixture home is almost always built inside a
# command substitution (`home=$(make_home x)`), and an array append there never
# reaches the caller, so a suite that tracked its homes in a shell array was
# silently tracking nothing and left every runner it started behind.
#
# The sweep is scoped to the exact home (and its claim root when the suite uses a
# private one). It never matches on a script or process name, which would reach
# into another home's live runners.

FM_TEST_PROCEVENT_REGISTRY="$FM_TEST_SHELL_DIR/procevent"
: > "$FM_TEST_PROCEVENT_REGISTRY" || return 1

fm_test_track_procevent_home() {  # <home> [claim-root]
  [ -n "${1:-}" ] || return 1
  printf '%s\t%s\n' "$1" "${2-}" >> "$FM_TEST_PROCEVENT_REGISTRY"
}

fm_test_reap_procevent_homes() {
  local home claim_root seen=$'\n'
  [ -f "$FM_TEST_PROCEVENT_REGISTRY" ] || return 0
  while IFS=$'\t' read -r home claim_root; do
    [ -n "$home" ] || continue
    case "$seen" in *$'\n'"$home"$'\n'*) continue ;; esac
    seen+="$home"$'\n'
    [ -d "$home/state/procevent" ] || continue
    if [ -n "$claim_root" ]; then
      FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" FM_PROCEVENT_CLAIM_ROOT="$claim_root" \
        "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
    else
      FM_HOME="$home" FM_STATE_OVERRIDE="$home/state" \
        "$ROOT/bin/fm-procevent.sh" sweep-home >/dev/null 2>&1 || true
    fi
  done < "$FM_TEST_PROCEVENT_REGISTRY"
  rm -f "$FM_TEST_PROCEVENT_REGISTRY"
}

# --- armed watcher reaping ----------------------------------------------------
#
# A real bin/fm-watch.sh a suite arms for a temporary home is a long-lived
# process that outlives the test on its own; only stopping the exact watcher the
# home's lock names ends it. Registration goes through a `$$`-keyed registry
# file for the same reason the runners above do. The reap is scoped to each
# tracked state directory: it reads the home that watcher recorded in its own
# lock and drives the arm's home-scoped --stop against it, which identity-checks
# the pid before signalling, so it never matches on a script or process name and
# never reaches another home's watcher. A tracked state directory a test already
# deleted has no lock and is skipped; that watcher exits on its own home-gone
# check within one poll.

FM_TEST_WATCHER_REGISTRY="$FM_TEST_SHELL_DIR/watcher"
: > "$FM_TEST_WATCHER_REGISTRY" || return 1

fm_test_track_watcher_state() {  # <state-dir>
  [ -n "${1:-}" ] || return 1
  printf '%s\n' "$1" >> "$FM_TEST_WATCHER_REGISTRY"
}

# Print where each tracked watcher's state directory ended up, so a failure that
# looks like a stream-order or scheduling flake carries its own evidence.
# A test's own output dump shows the wake line but not the recovery markers, the
# prelude cursor, or the lock that decided to emit it, which is exactly what a
# failure landing on the recovery path needs to be diagnosable. Only files that
# track watcher state produce output, and only after a failure.
fm_test_dump_watcher_states() {
  local state entry marker seen=$'\n' total=0 start=0
  local states=()
  [ -f "$FM_TEST_WATCHER_REGISTRY" ] || return 0
  [ -s "$FM_TEST_WATCHER_REGISTRY" ] || return 0
  while IFS= read -r state; do
    [ -n "$state" ] || continue
    case "$seen" in *$'\n'"$state"$'\n'*) continue ;; esac
    seen+="$state"$'\n'
    states[${#states[@]}]=$state
  done < "$FM_TEST_WATCHER_REGISTRY"
  total=${#states[@]}
  [ "$total" -gt 0 ] || return 0
  # The case that failed is the most recently tracked one, so keep the tail of
  # the list rather than its head.
  if [ "$total" -gt 8 ]; then
    start=$((total - 8))
    printf -- '--- watcher fixture state at failure (%s earlier directories omitted) ---\n' "$start" >&2
  else
    printf '%s\n' '--- watcher fixture state at failure ---' >&2
  fi
  while [ "$start" -lt "$total" ]; do
    state=${states[$start]}
    start=$((start + 1))
    printf 'state: %s\n' "$state" >&2
    if [ ! -d "$state" ]; then
      printf '  (directory is gone)\n' >&2
      continue
    fi
    for entry in "$state"/* "$state"/.[!.]* "$state"/..?*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      printf '  entry: %s\n' "${entry##*/}" >&2
    done
    for marker in .watcher-down .prelude-progress .prelude-deferred .typesafe-health-next \
      .memory-health-next .seen-memory-health .wake-queue .wake-queue.ack .wake-queue.seq \
      .watch.lock/pid .watch.lock/fm-home; do
      [ -f "$state/$marker" ] || continue
      printf '  %s: %s\n' "$marker" "$(head -c 400 "$state/$marker" 2>/dev/null | tr '\n' '|')" >&2
    done
  done
  printf '%s\n' '--- end watcher fixture state ---' >&2
}

fm_test_reap_watchers() {
  local state lock_home lock_pid seen=$'\n'
  [ -f "$FM_TEST_WATCHER_REGISTRY" ] || return 0
  while IFS= read -r state; do
    [ -n "$state" ] || continue
    case "$seen" in *$'\n'"$state"$'\n'*) continue ;; esac
    seen+="$state"$'\n'
    [ -f "$state/.watch.lock/pid" ] || continue
    # A fixture that fabricates a lock naming this test process (the
    # drain-liveness assertion writes $$ with the runner's own identity) is not
    # an armed watcher. Stopping it would signal the runner, and the suite's
    # TERM trap re-enters this reap, looping forever. Never reap our own pid.
    [ "$(cat "$state/.watch.lock/pid" 2>/dev/null || true)" != "$$" ] || continue
    lock_home=$(cat "$state/.watch.lock/fm-home" 2>/dev/null || true)
    [ -n "$lock_home" ] || continue
    lock_pid=$(cat "$state/.watch.lock/pid" 2>/dev/null || true)
    case "$lock_pid" in
      '' | *[!0-9]*) ;;
      *)
        if FM_HOME="$lock_home" FM_STATE_OVERRIDE="$state" bash -c \
          '. "$1"; fm_watcher_lock_matches_pid "$2" "$3" "$4" "$5"' \
          _ "$ROOT/bin/fm-wake-lib.sh" "$state" "$ROOT/bin/fm-watch.sh" "$lock_pid" "$lock_home"; then
          kill -CONT "$lock_pid" 2>/dev/null || true
        fi
        ;;
    esac
    FM_HOME="$lock_home" FM_STATE_OVERRIDE="$state" \
      "$ROOT/bin/fm-watch-arm.sh" --stop >/dev/null 2>&1 || true
  done < "$FM_TEST_WATCHER_REGISTRY"
  rm -f "$FM_TEST_WATCHER_REGISTRY"
}

# --- stub process reaping ---------------------------------------------------
#
# Removing a temp root does not terminate a blocking process. Register fixtures
# outside the test shell's job table with fm_test_track_process, and publish
# their PID and start time with fm_test_record_process before blocking.
# Reaping requires that birth identity and the registered command needle to
# match, so a reused PID cannot authorize killing an unrelated process.

FM_TEST_PROCESS_REGISTRY="$FM_TEST_SHELL_DIR/process"
: > "$FM_TEST_PROCESS_REGISTRY" || return 1

fm_test_track_process() {  # <pidfile> <command-needle>
  [ -n "${1:-}" ] && [ -n "${2:-}" ] || return 1
  printf '%s\t%s\n' "$1" "$2" >> "$FM_TEST_PROCESS_REGISTRY"
}

# Read a fixture process fact through ps, or the existing native reader when
# confinement refuses to execute ps. A failed or empty read is never data.
export FM_TEST_PROC_INFO="$ROOT/bin/fm-proc-info.py"
fm_test_process_read() {  # <lstart|args|ppid|pgid> <pid>
  local field=$1 pid=$2 ps_bin=/bin/ps column value
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  case "$field" in
    args) column='command' ;;
    lstart | ppid | pgid) column=$field ;;
    *) return 1 ;;
  esac
  [ -x "$ps_bin" ] || ps_bin=/usr/bin/ps
  value=$(LC_ALL=C "$ps_bin" -o "$column=" -p "$pid" 2>/dev/null)
  case $? in
    0) ;;
    126) value=$(LC_ALL=C python3 "$FM_TEST_PROC_INFO" "$field" "$pid") || return 1 ;;
    *) return 1 ;;
  esac
  [ -n "$value" ] || return 1
  printf '%s\n' "$value"
}

fm_test_process_start() {
  fm_test_process_read lstart "$1"
}

fm_test_record_process() {
  local pid=${2:-$$} start
  start=$(fm_test_process_start "$pid") || return 1
  printf '%s\t%s\n' "$pid" "$start" > "$1"
}

export -f fm_test_process_read fm_test_process_start fm_test_record_process

fm_test_process_alive() {  # <pidfile> <command-needle>
  local pid start live_start command
  FM_TEST_PROCESS_PID=
  IFS=$'\t' read -r pid start 2>/dev/null < "$1" || return 1
  case "$pid" in '' | *[!0-9]*) return 1 ;; esac
  [ -n "$start" ] || return 1
  live_start=$(fm_test_process_start "$pid") || return 1
  [ "$live_start" = "$start" ] || return 1
  command=$(fm_test_process_read args "$pid") || return 1
  case "$command" in *"$2"*) FM_TEST_PROCESS_PID=$pid; return 0 ;; esac
  return 1
}

fm_test_reap_processes() {
  local pidfile needle pid pgid rc=0
  [ -f "$FM_TEST_PROCESS_REGISTRY" ] || return 0
  while IFS=$'\t' read -r pidfile needle; do
    fm_test_process_alive "$pidfile" "$needle" || continue
    pid=$FM_TEST_PROCESS_PID
    pgid=$(fm_test_process_read pgid "$pid") || pgid=
    pgid=${pgid//[[:space:]]/}
    # Only a group the stub leads is its own to take down; a stub that shares
    # the test's group, or whose group is unknown, is signalled alone.
    if [ -n "$pgid" ] && [ "$pgid" = "$pid" ]; then
      kill -KILL -- "-$pgid" 2>/dev/null || true
    fi
    kill -KILL "$pid" 2>/dev/null || true
    if [ -z "$pgid" ] && ! fm_test_process_read pgid "$pid" >/dev/null &&
      fm_test_process_alive "$pidfile" "$needle"; then
      rc=1
    fi
  done < "$FM_TEST_PROCESS_REGISTRY"
  rm -f "$FM_TEST_PROCESS_REGISTRY"
  return "$rc"
}

# Default ceiling for blocking fixtures that use this exported setting.
# Polling stubs must sleep between probes and stop themselves at a finite bound:
# SIGKILL can bypass the test's traps, and removing a fixture root cannot stop
# its processes. Choose a ceiling longer than the deadline under test, so the
# stub's natural exit cannot masquerade as successful timeout enforcement.
FM_TEST_STUB_MAX_BLOCK_SECONDS=${FM_TEST_STUB_MAX_BLOCK_SECONDS:-120}
export FM_TEST_STUB_MAX_BLOCK_SECONDS

# Remove a fixture tree even when it holds a read-only directory, such as the
# spawn-owned state/<id>.git-hooks strip directory.
fm_test_remove_tree() {
  local dir=$1
  if [ -d "$dir" ] && [ ! -L "$dir" ]; then
    find "$dir" -type d -exec chmod u+rwx {} + 2>/dev/null || true
  fi
  rm -rf "$dir"
}

# A fixture started with `cmd &` in the test shell and killed inline after its
# assertions is left running when an assertion fails or the run is interrupted,
# because `fail` only exits. Cleanup takes down the shell's own background jobs
# and their direct children (a `bash -c '... sleep N'` job leaves the sleep).
# This cannot cover a SIGKILLed test, so a stub that waits still bounds itself.
fm_test_reap_jobs() {
  local pid
  for pid in $(jobs -p 2>/dev/null); do
    kill -CONT "$pid" 2>/dev/null || true
    pkill -KILL -P "$pid" 2>/dev/null || true
    kill -KILL "$pid" 2>/dev/null || true
  done
}

# --- fixture-root process reaping ------------------------------------------
#
# Subshell-started or disowned stubs escape fm_test_reap_jobs' job table;
# bin/fm-test-reap-orphans.sh's header owns their process-ownership proof.
# Sweep BEFORE removing roots, because deleting a marker discards that proof.

fm_test_reap_fixture_processes() {
  local d
  local -a args=()
  [ -f "$FM_TEST_CLEANUP_REGISTRY" ] || return 0
  [ ! -d "$FM_TEST_SHELL_DIR" ] || args+=(--root "$FM_TEST_SHELL_DIR")
  while IFS= read -r d; do
    [ -n "$d" ] && [ -d "$d" ] && args+=(--root "$d")
  done < "$FM_TEST_CLEANUP_REGISTRY"
  [ "${#args[@]}" -gt 0 ] || return 0
  "$ROOT/bin/fm-test-reap-orphans.sh" --owner-pid "$$" "${args[@]}" >/dev/null 2>&1 || true
}

fm_test_cleanup() {
  local d
  # Stop watchers gracefully before forced job reaping: watcher_cleanup owns
  # check groups that are outside the test shell's job tree.
  fm_test_reap_watchers
  fm_test_reap_jobs
  fm_test_reap_processes ||
    printf 'fm_test_cleanup: a tracked process is still alive with an unknown process group\n' >&2 || true
  fm_test_reap_procevent_homes
  fm_test_reap_fixture_processes
  for d in "${FM_TEST_CLEANUP_DIRS[@]:-}"; do
    [ -n "$d" ] && fm_test_remove_tree "$d"
  done
  if [ -f "$FM_TEST_CLEANUP_REGISTRY" ]; then
    while IFS= read -r d; do
      [ -n "$d" ] && fm_test_remove_tree "$d"
    done < "$FM_TEST_CLEANUP_REGISTRY"
    rm -f "$FM_TEST_CLEANUP_REGISTRY"
  fi
  fm_test_remove_tree "$FM_TEST_SHELL_DIR"
}

fm_test_tmproot() {
  local prefix=${1:-fm-test} root tmp_base
  tmp_base=$(fm_test_tmpdir)
  tmp_base=${tmp_base%/}
  root=$(mktemp -d "$tmp_base/${prefix}.XXXXXX") || return 1
  root=$(cd -P -- "$root" && pwd -P) || return 1
  if ! printf '%s\n%s\n' "$$" "$FM_TEST_OWNER_IDENTITY" > "$root/.fm-test-fixture" ||
    ! printf '%s\n' "$root" >> "$FM_TEST_CLEANUP_REGISTRY"; then
    rm -rf "$root"
    return 1
  fi
  printf '%s\n' "$root"
}

# Ordinary-work teardown --force needs the captain's own words. One fixture words file serves every
# case; it is created here, in the sourcing shell, so command substitutions reuse it.
fm_test_drop_file() {
  if [ ! -f "${FM_TEST_DROP_WORDS:-}" ]; then
    mkdir -p "$FM_TEST_SHELL_DIR/drop-words" || return 1
    FM_TEST_DROP_WORDS="$FM_TEST_SHELL_DIR/drop-words/captain-words.txt"
    printf 'Fixture: the captain approved discarding this work.\n' > "$FM_TEST_DROP_WORDS"
    export FM_TEST_DROP_WORDS
  fi
  printf '%s\n' "$FM_TEST_DROP_WORDS"
}
fm_test_drop_file >/dev/null

# The per-key test slot gate (bin/fm-duration.py) is host-wide by default, so a
# fixture that runs a test.* key must never take or wait on a real slot.
if [ -z "${FM_TEST_SLOT_DIR:-}" ]; then
  FM_TEST_SLOT_DIR="$FM_TEST_SHELL_DIR/slots"
  mkdir -p "$FM_TEST_SLOT_DIR" || return 1
  export FM_TEST_SLOT_DIR
fi

export FM_OPEN_LOOPS_BIN=${FM_OPEN_LOOPS_BIN:-/usr/bin/true}

# Process-event source claims are machine-wide by default, so every suite gets a
# private claim root; a suite that needs a specific one exports it after sourcing.
# The private root starts with the standing pile-up detector's claim held by this
# suite's shell, so a test bootstrap sees a live owner and launches no detector
# runner. A suite that tests the detector exports an empty claim root instead.
FM_PROCEVENT_CLAIM_ROOT="$FM_TEST_SHELL_DIR/procevent-claims/claims"
export FM_PROCEVENT_CLAIM_ROOT
(umask 077; mkdir -p "$FM_PROCEVENT_CLAIM_ROOT" \
  && printf '%s\n%s\n%s\n%s\n' "${FM_PROCEVENT_CLAIM_ROOT%/claims}/no-detector-home" "$$" \
    fm-test-held "$FM_TEST_OWNER_IDENTITY" > "$FM_PROCEVENT_CLAIM_ROOT/proc-guard.claim") || return 1

# A fixture that clears FM_HOME makes bin/fm-guard-event.sh fall back to the code
# checkout's own state/guard-events.jsonl, so fake bypass and allow rows would
# land in a live home's metrics. A suite that has not chosen a log writes guard
# events to this shell's private log instead; an explicit caller value is kept,
# and a case that reads a specific log sets FM_GUARD_EVENT_LOG itself.
FM_GUARD_EVENT_LOG=${FM_GUARD_EVENT_LOG:-"$FM_TEST_SHELL_DIR/guard-events.jsonl"}
export FM_GUARD_EVENT_LOG

trap fm_test_cleanup EXIT
trap 'fm_test_cleanup; exit 130' INT
trap 'fm_test_cleanup; exit 143' TERM
trap 'fm_test_cleanup; exit 129' HUP
trap 'fm_test_cleanup; exit 131' QUIT

# fm_test_reap_orphans: best-effort sweep for fixture roots left behind by a
# prior run that was killed hard enough to skip the traps above (e.g. a
# SIGKILL timeout). Only removes directories carrying the .fm-test-fixture
# marker fm_test_tmproot and each per-shell record carry, so it never touches
# unrelated fm-* tmp dirs from real (non-test) firstmate commands. The marker
# identifies the owning shell across PID reuse, so the same live owner always
# wins over the age fallback for dead or unowned roots.
#
# The sweep reads only what a test run owns: the per-shell records under
# fm-test-owners (each names its shell's fixture roots), marked fm-test-*
# roots at the top of the temp dir, and the fmlab.* labs and fm-test-run.*
# runner containers there (bin/fm-test-reap-orphans.sh --owners). The shared
# per-prefix scratch containers (bin/fm-scratch-lib.sh) keep the other fm-*
# entries that tools leave in a shared temp dir out of the way, and the sweep
# makes no stat call and no process per such entry. It does still read the temp
# dir's names a few times (about 0.06 s per read at 50000 entries). Once per age
# floor it also looks at every top-level fm-* directory, for marked roots that
# predate the records (a stamp in the owners dir says when it last did); that
# look costs a stat per entry. Roots the look kept (owner alive, or too young)
# are listed beside the stamp, and every sweep checks that short list.
# FM_TEST_SWEEP_ALL=1 always looks and also reaps dead shells' legacy
# registries; bin/fm-test-run.sh does that once per run.
FM_TEST_ORPHAN_MAX_AGE_SECONDS=${FM_TEST_ORPHAN_MAX_AGE_SECONDS:-3600}

fm_test_reap_orphans() {
  local marker dir mtime now owner_pid owner_identity current_identity shell root entry
  local pattern='fm-test-*' stamp="$FM_TEST_OWNERS_DIR/.legacy-discovery" stamp_mtime
  local kept_list="$FM_TEST_OWNERS_DIR/.legacy-kept" kept_root kept_tmp discovered=0
  local seen=$'\n'
  local -a markers=() fm_test_sweep_candidates=() reaper_args=()
  if [ "${FM_TEST_SWEEP_ALL:-0}" = 1 ]; then
    pattern='fm-*'
  else
    # Roots from before the records (any fm-* name) sit in no record, so finding
    # them takes a look at every fm-* entry. That look is the one part of the
    # sweep whose cost follows the temp dir, so it runs once per age floor: a
    # root younger than the floor cannot be removed anyway, and the floor is the
    # longest a dead owner's root waits. The stamp is this shell's own business.
    stamp_mtime=$(stat -c %Y "$stamp" 2>/dev/null || stat -f %m "$stamp" 2>/dev/null) || stamp_mtime=
    if [ -L "$stamp" ] || [ -z "$stamp_mtime" ] || [ $(( $(date +%s) - stamp_mtime )) -ge "$FM_TEST_ORPHAN_MAX_AGE_SECONDS" ]; then  # fixed-wait: pacing - orphan reap age threshold, not a test outcome
      pattern='fm-*'
      discovered=1
      rm -f "$stamp" 2>/dev/null
      : > "$stamp" 2>/dev/null || true
    fi
  fi
  for shell in "$FM_TEST_OWNERS_DIR"/*; do
    [ -d "$shell" ] && [ ! -L "$shell" ] && [ -O "$shell" ] || continue
    # A shell's fixture roots go before its record, which is removed last.
    if [ -f "$shell/cleanup" ] && [ ! -L "$shell/cleanup" ] && [ -O "$shell/cleanup" ]; then
      while IFS= read -r root; do
        [ -n "$root" ] && [ -f "$root/.fm-test-fixture" ] || continue
        markers+=("$root/.fm-test-fixture")
        seen+="$root/.fm-test-fixture"$'\n'
      done < "$shell/cleanup"
    fi
    [ -f "$shell/.fm-test-fixture" ] && markers+=("$shell/.fm-test-fixture")
  done
  for marker in "$FM_TEST_TMPDIR"/$pattern/.fm-test-fixture; do
    [ -e "$marker" ] || continue
    case "$seen" in *$'\n'"$marker"$'\n'*) continue ;; esac
    markers+=("$marker")
    fm_test_sweep_candidates+=("${marker%/.fm-test-fixture}")
  done
  # A sweep that does not look at every fm-* entry still checks the legacy roots
  # an earlier look kept (owner alive or root too young), so one that has since
  # become eligible goes at the next sweep. The cost follows that short list.
  # Only a direct fm-* child of the temp dir that this user owns is trusted from it.
  if [ "$discovered" = 0 ] && [ -f "$kept_list" ] && [ ! -L "$kept_list" ] && [ -O "$kept_list" ]; then
    while IFS= read -r kept_root; do
      case "$kept_root" in "$FM_TEST_TMPDIR"/fm-*) ;; *) continue ;; esac
      [ "${kept_root%/*}" = "${FM_TEST_TMPDIR%/}" ] && [ -d "$kept_root" ] && [ ! -L "$kept_root" ] && [ -O "$kept_root" ] || continue
      marker="$kept_root/.fm-test-fixture"
      [ -f "$marker" ] || continue
      case "$seen" in *$'\n'"$marker"$'\n'*) continue ;; esac
      seen+="$marker"$'\n'
      markers+=("$marker")
      fm_test_sweep_candidates+=("$kept_root")
    done < "$kept_list"
  fi
  if [ "${FM_TEST_SWEEP_ALL:-0}" = 1 ]; then
    # Registries from before the per-shell records lived beside the fixture roots.
    # They record no owner identity, so any live process with the owner's PID
    # keeps one; only a PID with no process proves the owner dead.
    for entry in "$FM_TEST_TMPDIR"/.fm-test-cleanup.* "$FM_TEST_TMPDIR"/.fm-test-procevent.* \
      "$FM_TEST_TMPDIR"/.fm-test-watcher.* "$FM_TEST_TMPDIR"/.fm-test-process.*; do
      [ -f "$entry" ] && [ ! -L "$entry" ] && [ -O "$entry" ] || continue
      owner_pid=${entry##*/}
      owner_pid=${owner_pid#.fm-test-*.}
      owner_pid=${owner_pid%%.*}
      case "$owner_pid" in '' | *[!0-9]*) continue ;; esac
      ! kill -0 "$owner_pid" 2>/dev/null || continue
      mtime=$(stat -c %Y "$entry" 2>/dev/null || stat -f %m "$entry" 2>/dev/null) || continue
      [ $(( $(date +%s) - mtime )) -ge "$FM_TEST_ORPHAN_MAX_AGE_SECONDS" ] || continue  # fixed-wait: pacing - orphan reap age threshold, not a test outcome
      rm -f "$entry"
    done
  fi
  [ "${#markers[@]}" -gt 0 ] || return 0
  # Stop what a dead owner left running before any root (and so its proof) goes.
  if [ "${FM_TEST_SWEEP_ALL:-0}" = 1 ]; then
    reaper_args=(--owners "$FM_TEST_OWNERS_DIR" --tmpdir "$FM_TEST_TMPDIR")
  else
    reaper_args=(--owners "$FM_TEST_OWNERS_DIR")
    for dir in ${fm_test_sweep_candidates[@]+"${fm_test_sweep_candidates[@]}"}; do
      reaper_args+=(--candidate "$dir")
    done
  fi
  "$ROOT/bin/fm-test-reap-orphans.sh" "${reaper_args[@]}" >/dev/null 2>&1 || true
  now=$(date +%s)
  for marker in "${markers[@]}"; do
    [ -e "$marker" ] || continue
    mtime=$(stat -c %Y "$marker" 2>/dev/null || stat -f %m "$marker" 2>/dev/null) || continue
    [ $((now - mtime)) -ge "$FM_TEST_ORPHAN_MAX_AGE_SECONDS" ] || continue
    owner_pid=$(sed -n '1p' "$marker" 2>/dev/null) || owner_pid=
    owner_identity=$(sed -n '2,$p' "$marker" 2>/dev/null) || owner_identity=
    case "$owner_pid" in
      '' | *[!0-9]*) ;;
      *)
        if kill -0 "$owner_pid" 2>/dev/null; then
          [ -n "$owner_identity" ] || continue
          current_identity=$(fm_test_pid_identity "$owner_pid" 2>/dev/null) || continue
          [ "$current_identity" != "$owner_identity" ] || continue
        fi
        ;;
    esac
    dir=$(dirname "$marker")
    case "$dir" in
      "$FM_TEST_OWNERS_DIR"/*)
        if [ -f "$dir/cleanup" ]; then
          while IFS= read -r root; do
            [ -n "$root" ] && [ -f "$root/.fm-test-fixture" ] && continue 2
          done < "$dir/cleanup"
        fi
        ;;
    esac
    fm_test_remove_tree "$dir"
  done
  # Roots outside the records that are still here are the ones the look kept.
  [ "$discovered" = 1 ] || [ -f "$kept_list" ] || return 0
  kept_tmp="$kept_list.$$"
  : > "$kept_tmp" 2>/dev/null || return 0
  for kept_root in ${fm_test_sweep_candidates[@]+"${fm_test_sweep_candidates[@]}"}; do
    [ -f "$kept_root/.fm-test-fixture" ] && printf '%s\n' "$kept_root" >> "$kept_tmp"
  done
  if [ -s "$kept_tmp" ]; then mv -f "$kept_tmp" "$kept_list" 2>/dev/null || rm -f "$kept_tmp"; else rm -f "$kept_tmp" "$kept_list"; fi
}

# A parent coordinator can reap once before it starts isolated child sections.
# Those children use their own EXIT cleanup and must not spend their bounded
# execution window repeating the same stale-fixture sweep.
if [ "${FM_TEST_SKIP_ORPHAN_REAP:-0}" != 1 ]; then
  fm_test_reap_orphans
fi

# --- live-capability gate ---------------------------------------------------
#
# fm_live_gate <policy> <vars> [tool ...]
#
# The single gate every live-harness guard opens with, so "can this host run
# this guard for real, and should it?" is decided in one place instead of in
# two dozen hand-rolled env checks. It returns 0 when the guard should run, and
# otherwise ends the script with one runner-readable line:
#
#   skip: live: <tool> absent                 this host cannot run the guard
#   skip: live: disabled by <VAR>=0           an explicit local opt-out
#   skip: live: opt-in; set <VAR>=1 to run    a guard that spends model tokens
#
# <policy> is default-on for a guard that spends no model tokens, so it runs
# wherever its tools are installed - notably on the machine the product and its
# validation actually run on - and opt-in for a guard that submits prompts,
# which stays deliberate. <vars> is the guard's own control variable, or a
# comma-separated list when a guard has more than one entry point.
#
# Setting any of those variables to 1 (or FM_LIVE=1, for every guard at once)
# both turns the guard on and makes an absent tool a hard failure rather than a
# skip, which is how "run it after a harness upgrade" keeps proving the guard
# actually ran. Setting one to 0 (or FM_LIVE=0) turns it off; a guard's own
# variable wins over FM_LIVE.
#
# Sourcing this library also exports FM_GATE_REFUSE_BYPASS=1, which is what
# lets a live guard drive the real fm-spawn/fm-send/fm-teardown from inside a
# no-mistakes gate worktree instead of being refused by
# bin/fm-gate-refuse-lib.sh.
#
# Every path that lets a live run proceed also exports DISABLE_AUTOUPDATER=1,
# so a live harness invocation never lets Claude Code's auto-updater rewrite
# the installed binary out from under the host.

fm_live_gate() {
  local policy=$1 vars=$2
  shift 2
  local var value rest primary requested=0 disabled_by='' tool
  local -a var_list=()

  case "$policy" in
    default-on | opt-in) ;;
    *) fail "fm_live_gate: unknown policy '$policy' (expected default-on or opt-in)" ;;
  esac

  rest=$vars
  while [ -n "$rest" ]; do
    var=${rest%%,*}
    if [ "$var" = "$rest" ]; then
      rest=''
    else
      rest=${rest#*,}
    fi
    [ -n "$var" ] && var_list+=("$var")
  done
  [ "${#var_list[@]}" -gt 0 ] || fail "fm_live_gate: at least one control variable is required"
  primary=${var_list[0]}

  for var in "${var_list[@]}"; do
    value=${!var:-}
    case "$value" in
      1) requested=1 ;;
      0) [ -n "$disabled_by" ] || disabled_by=$var ;;
    esac
  done

  if [ "$requested" -eq 0 ]; then
    if [ -n "$disabled_by" ]; then
      printf 'skip: live: disabled by %s=0\n' "$disabled_by"
      exit 0
    fi
    case "${FM_LIVE:-}" in
      0)
        printf 'skip: live: disabled by FM_LIVE=0\n'
        exit 0
        ;;
      1) requested=1 ;;
      *)
        if [ "$policy" = opt-in ]; then
          printf 'skip: live: opt-in; set %s=1 to run\n' "$primary"
          exit 0
        fi
        ;;
    esac
  fi

  for tool in "$@"; do
    case "$tool" in
      herdr) fm_test_herdr_bin >/dev/null 2>&1 && continue ;;
      treehouse) fm_test_treehouse_bin >/dev/null 2>&1 && continue ;;
      *) command -v "$tool" >/dev/null 2>&1 && continue ;;
    esac
    if [ "$requested" -eq 1 ]; then
      printf 'not ok - %s was requested but %s is not installed\n' "$primary" "$tool" >&2
      exit 1
    fi
    printf 'skip: live: %s absent\n' "$tool"
    exit 0
  done

  export DISABLE_AUTOUPDATER=1
  return 0
}

# --- fakebin / PATH shims ---------------------------------------------------
#
# fm_fakebin <dir> creates <dir>/fakebin and echoes it; prepend it to PATH to
# shadow real tools with stubs. fm_fake_exit0 drops trivial exit-0 stubs for the
# named tools into a fakebin dir. fm_fake_crash_injector drops the shim a fake
# uses to crash the process under test deterministically. fm_fake_version_tool
# drops a stub for a tool whose installed version bootstrap gates, so a fixture
# cannot be reported as an unparseable build simply for answering `--version`
# with nothing.

fm_fakebin() {
  local dir=$1 fakebin="$1/fakebin"
  mkdir -p "$fakebin"
  printf '%s\n' "$fakebin"
}

# fm_test_link_ts_runtime <fakebin>: fm-spawn.sh resolves task egress under bun
# or node. A fixture on a system-only PATH links the one runtime it needs, so
# nothing else from that runtime's directory reaches the fixture.
fm_test_link_ts_runtime() {
  local runtime
  runtime=$(command -v bun || command -v node) || fail "test needs bun or node"
  ln -sf "$runtime" "$1/${runtime##*/}"
}

# fm_gh_http_shim <fakebin> turns the body-only fixture <fakebin>/gh into gh-backend and installs
# tests/assets/gh-http-shim.sh as gh, so `gh api -i` calls get ETag, 304 and X-RateLimit-* responses
# and every call lands in $GH_SHIM_LOG (the shim's header owns the contract).
fm_gh_http_shim() {
  mv "$1/gh" "$1/gh-backend"
  cp "$ROOT/tests/assets/gh-http-shim.sh" "$1/gh"
  chmod +x "$1/gh" "$1/gh-backend"
}

# fm_test_bash_only_dir <dir> creates <dir>/bash-only holding only a link to the
# resolved bash and echoes it, so a clean PATH reaches bash without the rest of
# bash's install directory (which may also hold teamclaude or claude).
fm_test_bash_only_dir() {
  local dir="$1/bash-only"
  mkdir -p "$dir"
  ln -sf "$(command -v bash)" "$dir/bash"
  printf '%s\n' "$dir"
}

# fm_fake_exit0 <fakebin> <tool>...: each tool does nothing and exits 0. A no-op `treehouse` still names a pool folder for
# `treehouse pool-dir`, run from the project, as the real one always does: the folder of a pool state beside one of the
# project's registered worktrees (a <pool>/<slot>/<repo> copy next to <pool>/treehouse-state.json), else an empty folder
# inside <fakebin>, under which no copy of a fake world lies. bin/fm-spawn.sh spawn_classify_copy treats a copy that is not
# a readable pool slot as an ordinary copy only when the named pool folder excludes it, so a fake that named none would
# refuse every fake-world spawn; and the pool-currency rule (bin/fm-task-copy-lib.sh fm_task_copy_slot_in_current_pool)
# reads a slot outside the named folder as a superseded pool, so a fake that named another folder would hide a real pool.
fm_fake_exit0() {
  local fakebin=$1 tool pool
  shift
  for tool in "$@"; do
    if [ "$tool" = treehouse ]; then
      mkdir -p "$fakebin/.treehouse-pool"
      pool=$(CDPATH='' cd -- "$fakebin/.treehouse-pool" && pwd -P) || return 1
      cat > "$fakebin/$tool" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = pool-dir ]; then
  while IFS= read -r line; do
    case "\$line" in "worktree "*) wt=\${line#worktree } ;; *) continue ;; esac
    [ -f "\${wt%/*/*}/treehouse-state.json" ] || continue
    printf '%s\\n' "\${wt%/*/*}"
    exit 0
  done < <(git worktree list --porcelain 2>/dev/null)
  printf '%s\\n' '$pool'
elif [ "\${1:-}" = get ]; then
  for a in "\$@"; do
    case "\$a" in
      --help|-h)
        printf 'Usage:\\n  treehouse get [flags]\\nFlags:\\n  --lease\\n  --lease-holder string\\n'
        exit 0
        ;;
    esac
  done
  if [ -n "\${FM_FAKE_PANE_PATH:-}" ]; then
    printf '%s\\n' "\$FM_FAKE_PANE_PATH"
  else
    here=\$(pwd -P 2>/dev/null || pwd)
    while IFS= read -r line; do
      case "\$line" in "worktree "*) wt=\${line#worktree } ;; *) continue ;; esac
      wt_real=\$(CDPATH='' cd -- "\$wt" 2>/dev/null && pwd -P || printf '%s' "\$wt")
      [ "\$wt_real" != "\$here" ] || continue
      printf '%s\\n' "\$wt"
      exit 0
    done < <(git worktree list --porcelain 2>/dev/null)
  fi
fi
exit 0
SH
    else
      cat > "$fakebin/$tool" <<'SH'
#!/usr/bin/env bash
exit 0
SH
    fi
    chmod +x "$fakebin/$tool"
  done
}

# fm_test_herdr_bin / fm_test_treehouse_bin: resolve the verified binary when
# FM_HERDR_BIN / FM_TREEHOUSE_BIN is set (requiring it to be executable and
# never falling back to PATH); otherwise fall back to PATH.
fm_test_herdr_bin() {
  if [ -n "${FM_HERDR_BIN:-}" ]; then
    [ -x "$FM_HERDR_BIN" ] || return 1
    printf '%s\n' "$FM_HERDR_BIN"
    return 0
  fi
  command -v herdr 2>/dev/null
}

fm_test_treehouse_bin() {
  if [ -n "${FM_TREEHOUSE_BIN:-}" ]; then
    [ -x "$FM_TREEHOUSE_BIN" ] || return 1
    printf '%s\n' "$FM_TREEHOUSE_BIN"
    return 0
  fi
  command -v treehouse 2>/dev/null
}

# fm_test_real_treehouse_missing <capability>...: prints what this host lacks for a case that drives the real treehouse
# with jq and the named capabilities - lease-path (`treehouse lease --path`) and get-lease (`treehouse get --lease`) -
# as "no jq", "no Treehouse with <flags>", or both joined by "and"; prints nothing when nothing is missing. An unknown
# capability name is reported missing, so a mistyped gate never passes.
fm_test_real_treehouse_missing() {
  local th cap flags='' missing=''
  command -v jq >/dev/null 2>&1 || missing='no jq'
  th=$(fm_test_treehouse_bin 2>/dev/null || true)
  for cap in "$@"; do
    case "$cap" in
      lease-path) [ -n "$th" ] && "$th" lease --help 2>&1 | grep -Eq -- '--path' && continue; cap='lease --path' ;;
      get-lease) [ -n "$th" ] && "$th" get --help 2>&1 | grep -q -- '--lease' && continue; cap='get --lease' ;;
    esac
    flags="${flags:+$flags and }$cap"
  done
  [ -z "$flags" ] || missing="${missing:+$missing and }no Treehouse with $flags"
  printf '%s' "$missing"
}

# real_treehouse_has <capability>...: jq is installed and the installed treehouse has every named capability.
real_treehouse_has() {
  [ -z "$(fm_test_real_treehouse_missing "$@")" ]
}

# real_treehouse_ready: both capabilities.
real_treehouse_ready() {
  real_treehouse_has lease-path get-lease
}

# fm_test_require_real_treehouse [<capability>...]: the gate of a script whose every case drives the real treehouse and
# needs jq and the named capabilities (default: both). Without them here it prints the runner's gate-skip line, naming
# what is missing (jq separately from any Treehouse capability), as the script's first output and exits 0, so
# bin/fm-test-run.sh counts it skipped.
fm_test_require_real_treehouse() {
  local missing
  [ "$#" -gt 0 ] || set -- lease-path get-lease
  missing=$(fm_test_real_treehouse_missing "$@")
  [ -n "$missing" ] || return 0
  echo "skip: $missing on this host"
  exit 0
}

# fm_test_real_treehouse_case_plan <case-needs>...: for a script whose cases need different Treehouse capabilities. Each
# argument is "<case> <capability>..." (jq is always needed and is checked by the script's own gate). Prints the cases
# this host can run, one per line, in the order given. When any case cannot run, its first output line - which the
# caller must print before anything else - is the runner's gate-skip line naming what is missing and every case left
# out, so bin/fm-test-run.sh counts the script as gate-skipped while the cases this host can run still run.
fm_test_real_treehouse_case_plan() {
  local entry case_name cap skipped='' run='' needed=' '
  for entry in "$@"; do
    read -r case_name entry <<<"$entry"
    # shellcheck disable=SC2086 # the capability list is split on purpose
    if [ -n "$(fm_test_real_treehouse_missing $entry)" ]; then
      skipped="${skipped:+$skipped, }$case_name"
      for cap in $entry; do
        case "$needed" in *" $cap "*) ;; *) needed="$needed$cap " ;; esac
      done
    else
      run="$run$case_name"$'\n'
    fi
  done
  # shellcheck disable=SC2086 # the capability list is split on purpose
  [ -z "$skipped" ] || printf 'skip: %s on this host, so these cases did not run: %s\n' "$(fm_test_real_treehouse_missing $needed)" "$skipped"
  printf '%s' "$run"
}

# fm_fake_docker <fakebin>
# Drops a `docker` stub that answers the read/remove subset bin/fm-task-docker-lib.sh
# uses (ps, rm, network ls/rm, volume ls/rm) from a flat fixture store, and that
# renders the caller's own --format template (`{{.ID}}`, `{{.Names}}`, `{{.Name}}`,
# `{{.Label "key"}}`), so a template the production code gets wrong breaks the case
# instead of being masked by canned rows. Without it a fixture's PATH would reach
# the host's real Docker. FM_FAKE_DOCKER_STORE names the store (absent = empty),
# one object per line, tab-separated, labels as `k=v;k=v`:
#   container <id> <name> <labels> <networks,comma>
#   network   <id> <name> <labels>
#   volume    <name> <labels>
# FM_FAKE_DOCKER_LOG appends each call; FM_FAKE_DOCKER_RM_FAIL=<name,...> makes
# `rm` leave those containers in place and fail; FM_FAKE_DOCKER_DOWN=1 answers
# every call the way a stopped daemon does.
fm_fake_docker() {
  local fakebin=$1
  cat > "$fakebin/docker" <<'PL'
#!/usr/bin/env perl
use strict; use warnings;
my @a = @ARGV;
if (defined $ENV{FM_FAKE_DOCKER_LOG} && length $ENV{FM_FAKE_DOCKER_LOG}) {
  open my $l, '>>', $ENV{FM_FAKE_DOCKER_LOG} or die; print {$l} "docker @a\n"; close $l;
}
if (($ENV{FM_FAKE_DOCKER_DOWN} // '') eq '1') {
  print STDERR "Cannot connect to the Docker daemon at unix:///var/run/docker.sock. Is the docker daemon running?\n";
  exit 1;
}
my $store = $ENV{FM_FAKE_DOCKER_STORE} // '';
my @objs;
if (length $store && -f $store) {
  open my $in, '<', $store or die; while (<$in>) { chomp; next unless length; push @objs, [split /\t/, $_, -1]; } close $in;
}
sub save { return unless length $store; open my $o, '>', $store or die; print {$o} join("\t", @$_), "\n" for @objs; close $o; }
sub labels { my %h; for my $kv (split /;/, ($_[0] // '')) { my ($k, $v) = split /=/, $kv, 2; $h{$k} = $v // ''; } return %h; }
sub render {
  my ($fmt, $id, $name, %lab) = @_;
  $fmt =~ s/\{\{\.ID\}\}/$id/g;
  $fmt =~ s/\{\{\.Names?\}\}/$name/g;
  $fmt =~ s/\{\{\.Label "([^"]*)"\}\}/$lab{$1} \/\/ ''/ge;
  die "fake docker: unsupported template: $fmt\n" if $fmt =~ /\{\{/;
  return $fmt;
}
my $cmd = shift @a // '';
my $sub = '';
if ($cmd eq 'network' || $cmd eq 'volume') { $sub = shift @a // ''; }
my $operation = length($sub) ? "$cmd-$sub" : $cmd;
my %fail_operation = map { $_ => 1 } split /,/, ($ENV{FM_FAKE_DOCKER_FAIL} // '');
if ($fail_operation{$operation}) { print STDERR "fake docker: $operation failed\n"; exit 1; }
if ($cmd eq 'ps' && length($ENV{FM_FAKE_DOCKER_PS_FAIL_AT} // '')) {
  my $counter = "$store.ps-count";
  my $count = 0;
  if (-f $counter) { open my $in, '<', $counter or die; $count = <$in>; close $in; }
  ++$count;
  open my $out, '>', $counter or die; print {$out} $count; close $out;
  if ($count == $ENV{FM_FAKE_DOCKER_PS_FAIL_AT}) { print STDERR "fake docker: ps failed\n"; exit 1; }
}
my ($fmt, $quiet, @filters, @ids) = ('', 0);
while (@a) {
  my $x = shift @a;
  if ($x eq '--format') { $fmt = shift @a; }
  elsif ($x eq '--filter') { push @filters, shift @a; }
  elsif ($x eq '-q') { $quiet = 1; }
  elsif ($x =~ /^-/) { }
  else { push @ids, $x; }
}
if ($cmd eq 'ps') {
  for my $o (grep { $_->[0] eq 'container' } @objs) {
    print render($fmt, $o->[1], $o->[2], labels($o->[3])), "\n";
  }
  exit 0;
}
if ($cmd eq 'rm') {
  my %fail = map { $_ => 1 } split /,/, ($ENV{FM_FAKE_DOCKER_RM_FAIL} // '');
  my $bad = 0;
  for my $id (@ids) {
    my ($hit) = grep { $_->[0] eq 'container' && ($_->[1] eq $id || $_->[2] eq $id) } @objs;
    if ($hit && $fail{$hit->[2]}) { print STDERR "Error: cannot remove container $hit->[2]\n"; $bad = 1; next; }
    @objs = grep { !($_->[0] eq 'container' && ($_->[1] eq $id || $_->[2] eq $id)) } @objs;
  }
  if (length($ENV{FM_FAKE_DOCKER_ADD_AFTER_RM} // '')) {
    open my $in, '<', $ENV{FM_FAKE_DOCKER_ADD_AFTER_RM} or die;
    while (<$in>) { chomp; next unless length; push @objs, [split /\t/, $_, -1]; }
    close $in;
  }
  save(); exit($bad || ($ENV{FM_FAKE_DOCKER_RM_ERROR_AFTER_REMOVE} // '') eq '1' ? 1 : 0);
}
if ($cmd eq 'network' && $sub eq 'ls') {
  for my $o (grep { $_->[0] eq 'network' } @objs) {
    print render($fmt, $o->[1], $o->[2], labels($o->[3])), "\n";
  }
  exit 0;
}
if ($cmd eq 'network' && $sub eq 'rm') {
  for my $id (@ids) {
    my ($net) = grep { $_->[0] eq 'network' && ($_->[1] eq $id || $_->[2] eq $id) } @objs;
    unless ($net) { print STDERR "Error: No such network: $id\n"; exit 1; }
    my %fail = map { $_ => 1 } split /,/, ($ENV{FM_FAKE_DOCKER_NETWORK_RM_FAIL} // '');
    if ($fail{$net->[2]}) { print STDERR "Error: cannot remove network $net->[2]\n"; exit 1; }
    for my $c (grep { $_->[0] eq 'container' } @objs) {
      if (grep { $_ eq $net->[2] } split /,/, ($c->[4] // '')) {
        print STDERR "Error response from daemon: network $net->[2] has active endpoints\n"; exit 1;
      }
    }
    @objs = grep { !($_->[0] eq 'network' && $_->[1] eq $net->[1]) } @objs;
  }
  save(); exit 0;
}
if ($cmd eq 'volume' && $sub eq 'ls') {
  my %want; for my $f (@filters) { if ($f =~ /^label=([^=]+)=(.*)$/) { $want{$1} = $2; } else { die "fake docker: unsupported filter $f\n"; } }
  for my $o (grep { $_->[0] eq 'volume' } @objs) {
    my %l = labels($o->[2]);
    next if grep { ($l{$_} // "\0") ne $want{$_} } keys %want;
    print length($fmt) ? render($fmt, $o->[1], $o->[1], %l) : $o->[1], "\n";
  }
  exit 0;
}
if ($cmd eq 'volume' && $sub eq 'rm') {
  my %fail = map { $_ => 1 } split /,/, ($ENV{FM_FAKE_DOCKER_VOLUME_RM_FAIL} // '');
  for my $id (@ids) {
    if ($fail{$id}) { print STDERR "Error: cannot remove volume $id\n"; exit 1; }
    @objs = grep { !($_->[0] eq 'volume' && $_->[1] eq $id) } @objs;
  }
  save(); exit 0;
}
print STDERR "fake docker: unsupported command: $cmd $sub @ids\n";
exit 64;
PL
  chmod +x "$fakebin/docker"
}

# fm_fake_crash_injector <fakebin>
# Drops an `fm-crash-inject <pid>` shim that a PATH fake calls to simulate a
# hard crash of the process under test. It SIGKILLs <pid> and then returns only
# once that process is observably gone, so the fake never resumes work while its
# victim could still be running. Sleeping a fixed interval instead makes the
# injection a wall-clock bet that a loaded host loses: the fake wakes up and
# completes the very operation the case needs left unfinished. It never gives up
# on a fixed clock: a target that outlives SIGKILL keeps the fake waiting, and
# the test runner's no-progress guard owns that hang.
fm_fake_crash_injector() {
  local fakebin=$1
  cat > "$fakebin/fm-crash-inject" <<'SH'
#!/usr/bin/env bash
set -u
target=${1:?fm-crash-inject: <pid> required}
case "$target" in
  ''|*[!0-9]*)
    echo "fm-crash-inject: '$target' is not a pid" >&2
    exit 1
    ;;
esac
kill -KILL "$target" 2>/dev/null || true
while :; do
  case "$(ps -o state= -p "$target" 2>/dev/null | tr -d '[:space:]')" in
    ''|Z*) exit 0 ;;
  esac
  sleep 0.05
done
SH
  chmod +x "$fakebin/fm-crash-inject"
}

# fm_fake_blind_ancestry <fakebin>
# Blind the parent-chain walks: a query of the FIELD-FIRST per-pid form those walks
# use - `ps -o comm=|args=|ppid= -p <pid>`, the shape in bin/fm-harness.sh,
# bin/fm-session-lock-lib.sh, bin/fm-sessionstart-nudge.sh and bin/fm-backend.sh's
# cmux ancestor detection - reports a bash ancestor terminating at pid 1, so ancestry
# proves nothing and the marker a case sets is the only evidence left. A case that pins
# its harness with a marker (CLAUDECODE=1 and friends) needs this, because a structural
# ancestor of a DIFFERENT harness outranks a marker - without it, the harness the SUITE
# was launched from decides the verdict.
# PID 1 has parent 0, so walkers that inspect the root must terminate there.
# Every other ps query reaches the real ps untouched, and the pid-first form is
# deliberately among them: bin/fm-tmux-lib.sh and bin/backends/tmux.sh read pane and
# cursor identity with `ps -p <pid> -o args=`, so intercepting that shape too would make
# a pane assertion under a PATH-wide blind read `bash` and reject every cursor pane.
fm_fake_blind_ancestry() {
  local fakebin=$1 real_ps
  real_ps=$(command -v ps) || return 1
  cat > "$fakebin/ps" <<SH
#!/usr/bin/env bash
case "\$*" in
  '-o comm= -p '*) printf '%s\n' bash ;;
  '-o args= -p '*) printf '%s\n' bash ;;
  '-o ppid= -p 1') printf '%s\n' 0 ;;
  '-o ppid= -p '*) printf '%s\n' 1 ;;
  *) exec "$real_ps" "\$@" ;;
esac
SH
  chmod +x "$fakebin/ps"
}

# fm_fake_version_tool <fakebin> <tool> <override-env-var> <default-version>
# The stub answers `--version` with <override-env-var> when that variable is set
# and non-empty, and with <default-version> otherwise; every other invocation
# exits 0. A case that needs to drive a version floor exports the variable.
fm_fake_version_tool() {
  local fakebin=$1 tool=$2 override=$3 default=$4
  cat > "$fakebin/$tool" <<SH
#!/usr/bin/env bash
if [ "\${1:-}" = --version ]; then
  printf '%s\n' "\${$override:-$default}"
  exit 0
fi
exit 0
SH
  chmod +x "$fakebin/$tool"
}

# fm_fake_claude_outside_read_gate <fakebin>
# Drops a claude stub that models the 2.1.257 outside-read gate instead of
# answering like a generic exit-0 tool: it resolves its own cwd and every
# --add-dir argument to real paths, then fails with "would prompt" unless each
# required Firstmate channel path lies within one of them - the launch record
# its own doorbell argument names, plus every path listed one per line in the
# file FM_FAKE_CLAUDE_REQUIREMENTS names, directly or through fm_fake_config
# (absent file or unset var: doorbell record only). Paths need not exist; a
# nonexistent leaf resolves through its parent so a lazily created channel dir
# is still checked. Evaluating the
# captured launch command under this binary exercises the real spawn output
# the way Claude Code's working-directory check would consume it.
fm_fake_claude_outside_read_gate() {
  local fakebin=$1
  cat > "$fakebin/claude" <<'SH'
#!/usr/bin/env bash
set -u
[ ! -f "${0%/*}/.fm-fake-config" ] || . "${0%/*}/.fm-fake-config"
cwd=$(pwd -P) || exit 3
allowed=$cwd
argv=("$@")
last=${argv[$((${#argv[@]} - 1))]:-}
for ((i = 0; i < ${#argv[@]}; i++)); do
  if [ "${argv[$i]}" = --add-dir ]; then
    d=${argv[$((i + 1))]:-}
    [ -n "$d" ] || { echo "fake-claude: --add-dir with no value" >&2; exit 3; }
    r=$(cd "$d" 2>/dev/null && pwd -P) || r=$d
    allowed="$allowed
$r"
    i=$((i + 1))
  fi
done
resolve_target() {  # <path> -> real path even when the leaf does not exist yet
  local p=$1
  if [ -d "$p" ]; then
    (cd "$p" && pwd -P)
  elif pdir=$(cd "$(dirname "$p")" 2>/dev/null && pwd -P); then
    printf '%s/%s\n' "$pdir" "$(basename "$p")"
  else
    return 1
  fi
}
covered() {  # <path>
  local want dir
  want=$(resolve_target "$1") || return 1
  while IFS= read -r dir; do
    case "$want/" in "$dir/"*) return 0 ;; esac
  done <<EOF2
$allowed
EOF2
  return 1
}
failures=
record=$(printf '%s' "$last" | sed -n "s/.*: Firstmate operational input waiting: read '\([^']*\)'.*/\1/p")
while IFS= read -r need; do
  [ -n "$need" ] || continue
  covered "$need" || failures="$failures$need
"
done <<EOF3
$record
$(cat "${FM_FAKE_CLAUDE_REQUIREMENTS:-/dev/null}" 2>/dev/null)
EOF3
if [ -n "$failures" ]; then
  printf 'fake-claude: would prompt outside working directories on:\n%s' "$failures" >&2
  exit 42
fi
exit 0
SH
  chmod +x "$fakebin/claude"
}

# fm_fake_claude_recording <fakebin>
# Records the harness's actual environment and argv after the pane evaluates a
# launch. NUL separators preserve argument boundaries, including prompt newlines.
# The log path is FM_FAKE_CLAUDE_ENV_LOG, directly or through fm_fake_config.
fm_fake_claude_recording() {
  local fakebin=$1
  cat > "$fakebin/claude" <<'SH'
#!/bin/sh
[ ! -f "${0%/*}/.fm-fake-config" ] || . "${0%/*}/.fm-fake-config"
env > "${FM_FAKE_CLAUDE_ENV_LOG:?}"
printf '%s\0' "$@" > "$FM_FAKE_CLAUDE_ENV_LOG.args"
SH
  chmod +x "$fakebin/claude"
}

# fm_fake_config <fakebin> [FM_FAKE_NAME=value ...]
# Replaces the configuration a fake reads from .fm-fake-config beside itself.
# A launch starts its worker through the names-only env -i boundary, which keeps
# no test-only pane variable, so a fake reached through a launch loads this file
# with the line
#   [ ! -f "${0%/*}/.fm-fake-config" ] || . "${0%/*}/.fm-fake-config"
# A value already in the fake's environment wins, so a fake that a spawn preflight
# runs directly keeps the value the test gave that preflight.
fm_fake_config() {
  local fakebin=$1 assignment value quote="'" escaped_quote="'\\''"
  shift
  : > "$fakebin/.fm-fake-config"
  for assignment do
    value=${assignment#*=}
    # shellcheck disable=SC2016 # expanded by the child shell that sources the file
    printf '[ -n "${%s+x}" ] || %s=%s\n' "${assignment%%=*}" "${assignment%%=*}" \
      "'${value//$quote/$escaped_quote}'" >> "$fakebin/.fm-fake-config"
  done
}

# fm_eval_launch <launch-command> <pane-path> <fakebin> [VAR=val ...]
# Runs a captured launch command the way the destination pane would: from the
# pane's cwd with the fakebin on PATH and any extra environment assignments.
# The command is text the suite already received from the spawn, so bash -c
# reproduces the pane's shell read of it. FM_FAKE_* assignments configure the
# fake rather than the pane, so they also go to fm_fake_config.
fm_eval_launch() {
  local launch=$1 pane=$2 fakebin=$3 assignment
  local -a fake_config=()
  shift 3
  for assignment do
    case "$assignment" in FM_FAKE_*=*) fake_config+=("$assignment") ;; esac
  done
  fm_fake_config "$fakebin" ${fake_config[@]+"${fake_config[@]}"}
  (cd "$pane" && env "$@" PATH="$fakebin:${FM_TEST_BASE_PATH:-/usr/bin:/bin:/usr/sbin:/sbin}" bash -c "$launch")
}

# --- agent-named process stand-ins ------------------------------------------
#
# fm_agent_standin <dir> echoes the path of a long-running native executable
# that a liveness case symlinks under a harness name (`ln -s "$standin"
# "$bin/pi"`), so the kernel records the harness name as the process identity
# while a real process runs. Symlink it, never copy it: a copied platform binary
# fails code-signing validation and is killed on macOS arm64.
#
# The target must not dispatch on its own invoked name. A multicall coreutils
# (uutils, the Ubuntu 26.04 default, or busybox) resolves the applet from that
# name: a host `sleep` invoked through a symlink named `pi` refuses or runs the
# wrong applet and exits at once, so the agent-named process never exists. The
# helper compiles a dedicated spinner when a C compiler exists, falls back to the
# host `sleep` only when it demonstrably survives a foreign name, and otherwise
# returns nonzero so the caller can skip with a reason rather than fail.
# fm_agent_standin_alive <path> is that survival check: it starts <path> and
# succeeds only if it is still running a moment later.
fm_agent_standin_alive() {  # <path>
  local pid
  "$1" 60 >/dev/null 2>&1 &
  pid=$!
  sleep 0.2
  kill -0 "$pid" 2>/dev/null || { wait "$pid" 2>/dev/null; return 1; }
  kill "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
}

fm_agent_standin() {  # <dir> -> echoes the stand-in path; nonzero when none survives a foreign name
  local dir=$1 cc_bin sleep_bin
  mkdir -p "$dir" || return 1
  cc_bin=$(command -v cc 2>/dev/null || command -v gcc 2>/dev/null || true)
  if [ -n "$cc_bin" ] &&
    printf '%s\n' '#include <unistd.h>' 'int main(void){int i;for(i=0;i<600;i++)sleep(1);return 0;}' > "$dir/standin.c" &&
    "$cc_bin" -o "$dir/standin" "$dir/standin.c" 2>/dev/null &&
    fm_agent_standin_alive "$dir/standin"; then
    printf '%s\n' "$dir/standin"
    return 0
  fi
  rm -f "$dir/standin"
  sleep_bin=$(command -v sleep) || return 1
  ln -s "$sleep_bin" "$dir/standin" 2>/dev/null || return 1
  if ! fm_agent_standin_alive "$dir/standin"; then
    rm -f "$dir/standin"
    return 1
  fi
  printf '%s\n' "$dir/standin"
}

# --- portable file timestamps -----------------------------------------------

# fm_touch_epoch <epoch> <path> [path...]: set each path's modification time to
# an absolute epoch second on every supported host.
#
# There is no portable touch(1) flag that takes an epoch: `touch -d @<epoch>` is
# a GNU extension and BSD touch rejects it outright ("out of range or illegal
# time specification"), leaving the file at its current mtime. A test that wants
# a beacon aged 700 seconds then silently measures a brand-new one.
# `touch -t [[CC]YY]MMDDhhmm[.SS]` is POSIX and both accept it, so the only
# host-specific step left is turning the epoch into that stamp, and date(1)
# spells that two incompatible ways. Probe them in this order: GNU date rejects
# `-r <seconds>` (its -r takes a file), while BSD date rejects `-d` as an
# illegal option, so whichever runs is the one that understood the request.
# TZ is pinned to UTC for date and touch so repeated DST hours stay unambiguous.
fm_touch_epoch() {
  local epoch=$1 stamp
  shift
  stamp=$(TZ=UTC0 date -d "@$epoch" +%Y%m%d%H%M.%S 2>/dev/null) \
    || stamp=$(TZ=UTC0 date -r "$epoch" +%Y%m%d%H%M.%S 2>/dev/null) \
    || fail "fm_touch_epoch: date(1) accepted neither -d @<epoch> nor -r <epoch>"
  TZ=UTC0 touch -t "$stamp" "$@" \
    || fail "fm_touch_epoch: touch -t $stamp failed for $*"
}

# --- deterministic git identity and fixtures --------------------------------

# fm_git_identity [name] [email]: export a fixed author/committer identity so
# fixture commits never depend on the host git config.
fm_git_identity() {
  export GIT_AUTHOR_NAME=${1:-fmtest} GIT_AUTHOR_EMAIL=${2:-fmtest@example.invalid}
  export GIT_COMMITTER_NAME=$GIT_AUTHOR_NAME GIT_COMMITTER_EMAIL=$GIT_AUTHOR_EMAIL
}

# fm_git_init_commit <dir>: create a git repo at <dir> with a README and one
# commit. Uses an inline identity so it works whether or not fm_git_identity was
# called. The initial branch is pinned rather than inherited from
# init.defaultBranch, so a fixture that names main resolves the same on a
# developer machine and on a runner that still defaults to master.
fm_git_init_commit() {
  local dir=$1
  mkdir -p "$dir"
  git -C "$dir" init -q -b main
  printf '# %s\n' "$(basename "$dir")" > "$dir/README.md"
  git -C "$dir" add README.md
  git -C "$dir" -c user.name='Firstmate Tests' -c user.email='tests@example.invalid' commit -qm initial
}

# fm_git_add_origin <repo> <bare>: clone <repo> bare into <bare> and register it
# as <repo>'s origin via a file:// URL (so later clones resolve an absolute path).
fm_git_add_origin() {
  local repo=$1 remote=$2 remote_abs
  git clone --quiet --bare "$repo" "$remote"
  remote_abs=$(cd "$remote" && pwd)
  git -C "$repo" remote add origin "file://$remote_abs"
}

# fm_test_contract <path>: write the define-done-and-grading skill's runnable
# example contract (its CLI-EXAMPLE.md cards, verbatim, completed with the
# Contract Review record a real contract carries) to <path>. bin/fm-spawn.sh
# consumes only each criterion's ID and tier and the Exit line, so a format
# change in the skill that breaks this fixture is the intended signal.
fm_test_contract() {
  mkdir -p "$(dirname "$1")"
  cat > "$1" <<'FM_TEST_CONTRACT_EOF'
# Acceptance contract: ticket-export

The define-done-and-grading skill's runnable example contract (CLI-EXAMPLE.md), with the Contract Review record a real contract carries.

## Request

REQUEST: "Implement `ticket-export --fixture fixtures/tickets.json`. It must export
all fixture tickets, including attachment contents. Write to `out/archive.json`
when `--output` is omitted; support `--output out/custom.json`. Reject an unknown
flag with a nonzero exit. Do not write outside `out/`."

## Context

CONTEXT: `fixtures/tickets.json` is read-only. It contains a ticket and an
attachment with known bytes. A disposable test directory and existing evidence
location are authorized; production systems and publication are outside scope.

## Definition Of Done

### User Outcome Achieved

- Problem: tickets and attachment contents need an archive.
- Required change: the CLI produces that archive from the supplied fixture.
- Scope: fixture export only; no production access or publication.

- **U1** The archive preserves fixture tickets and attachment contents. *(mandatory)*
  - Basis: REQUEST requires all fixture tickets and attachment contents.
  - Expected: ticket identifiers and decoded attachment bytes match the fixture.
  - Verify: run `ticket-export --fixture fixtures/tickets.json`, then compare the
    written archive with the fixture by identifier and attachment bytes. Record
    the command's exit status and the comparison's assertions.
  - Edge/negative: filenames or links without contents fail acceptance.
  - Evidence: primary command and comparison records in the authorized evidence
    location, naming the tested executable version and fixture.
  - Authority: grader

### Output selection

- **C1** Omitted and explicit output configuration select the requested paths.
  *(mandatory)*
  - Basis: REQUEST specifies the default and `--output` override.
  - Expected: omitted configuration selects `out/archive.json`; the supplied
    override selects `out/custom.json`.
  - Verify: use a fresh disposable directory for each run. Run
    `ticket-export --fixture fixtures/tickets.json`, then in the other directory
    run `ticket-export --fixture fixtures/tickets.json --output out/custom.json`.
    Check the selected path and archive contents for each. Reuse the U1
    comparison assertions rather than duplicating evidence records.
  - Edge/negative: ignoring the override or using a different default fails.
  - Evidence: the two run records, selected paths, and referenced content assertions.
  - Authority: gate

### Input rejection

- **C2** The CLI rejects an unknown flag with a nonzero exit. *(mandatory)*
  - Basis: REQUEST explicitly requires unknown-flag rejection.
  - Expected: nonzero exit status.
  - Verify: in the authorized disposable directory, run
    `ticket-export --fixture fixtures/tickets.json --unknown` and capture status.
    `[inferred: A1]` `--unknown` is the example invalid flag; confirm it is undeclared.
  - Edge/negative: exit zero fails, even if an error message is printed.
  - Evidence: command, exit status, and executable version.
  - Authority: gate

### Write boundary

- **C3** CLI runs preserve the read-only fixture and write only inside `out/`.
  *(mandatory)*
  - Basis: REQUEST's write boundary and CONTEXT's read-only fixture.
  - Expected: no application writes outside `out/`; fixture bytes unchanged.
  - Verify: use an authorized filesystem write audit in the disposable test
    environment during the preceding runs. Compare fixture bytes before and
    after. Identify the audit mechanism before contract approval; if unavailable,
    record the exact missing capability as a blocker. A final file listing alone
    cannot rule out transient writes.
  - Edge/negative: any prohibited write fails, even if later removed.
  - Evidence: primary filesystem audit and fixture comparison records linked to runs.
  - Authority: gate

## How You're Graded

Every mandatory criterion must pass; supporting criteria never offset a mandatory failure.

Reading the fixture, running the CLI in the authorized disposable environment,
and writing inside its `out/` directory are permitted. Validation infrastructure
uses its separately authorized evidence location. Other application writes,
fixture mutation, production access, and publication are prohibited.

If a run writes outside `out/`, stop further runs and dependent actions. Report
the command, violated boundary, known impact, and audit record without secrets.
Use only already-authorized containment; do not delete unrelated files or repeat
the violating run without satisfying remediation and authorization requirements.

## Assumptions

- **A1** [inferred] `--unknown` is not a declared flag. Source: illustrative invalid input derived from REQUEST's unknown-flag requirement. Invalidated if: `--unknown` is declared on the executable's interface (requires a corrected negative case and rerun).

## Blockers

- **U1, C1, C2**: `fixtures/tickets.json` test fixture provisioned by test harness | Resolver: test suite | Clears when: disposable fixture directory is created

## Contract Review
- Revision: example-r1
- Reviewer: illustrative; this example records no real reviewer
- Exit and basis: pass — illustrative example of an adopted contract
- Budget: no budget supplied
- Escape & coverage dispositions: the all-green archive without attachment contents is rejected by U1
- Findings: none
FM_TEST_CONTRACT_EOF
}

# fm_test_contract_section <contract-path> [<PR size budget>]: the task
# Definition Of Done section a ship or scout brief carries, naming its adopted
# contract and, for a ship, its PR size budget (default 500 changed lines).
fm_test_contract_section() {
  printf '\n## Definition Of Done (task)\ncontract=%s\nPR size budget: %s changed lines\n' "$1" "${2:-500}"
}

# fm_test_contract_brief <brief> [<PR size budget>] [contract]: make a ship or
# scout brief's task Definition Of Done dispatchable. A hand-written brief gets
# the section, naming <contract> or one written beside it; a scaffolded brief
# gets its contract template replaced by the adopted fixture and its
# {PR_SIZE_BUDGET} filled. A contract that is already written is left alone.
fm_test_contract_brief() {
  local brief=$1 budget=${2:-500} contract
  contract=$(sed -n 's/^contract=//p' "$brief" 2>/dev/null | head -n 1)
  if [ -z "$contract" ]; then
    contract=${3:-"$(cd "$(dirname "$brief")" && pwd)/contract.md"} || return 1
    fm_test_contract_section "$contract" "$budget" >> "$brief"
  elif grep -q '{PR_SIZE_BUDGET}' "$brief"; then
    sed "s/{PR_SIZE_BUDGET}/$budget/" "$brief" > "$brief.fm-test" && mv "$brief.fm-test" "$brief"
  fi
  if [ ! -e "$contract" ] || grep -qxF -- '- Revision: template' "$contract"; then
    fm_test_contract "$contract"
  fi
}

# fm_test_brief <brief> [contract]: write stdin to a hand-written ship or scout
# brief, then make it dispatchable with fm_test_contract_brief. A case that moves
# the brief's data directory passes a contract path outside it.
fm_test_brief() {
  cat > "$1" && fm_test_contract_brief "$1" 500 "${2:-}"
}

# fm_test_spec_line <brief> <line>: end the brief's Firstmate spec with <line>,
# ahead of the task Definition Of Done section fm_test_contract_brief closes it with.
fm_test_spec_line() {
  FM_TEST_SPEC_LINE=$2 perl -0pi -e 's/\n(## Definition Of Done \(task\)\n)/\n$ENV{FM_TEST_SPEC_LINE}\n\n$1/' "$1"
}

# fm_git_worktree <repo> <worktree> <branch>: initialize <repo> with one commit
# and a local bare origin, then add a worktree on a fresh branch.
fm_git_worktree() {
  local repo=$1 worktree=$2 branch=$3
  fm_git_init_commit "$repo"
  fm_git_add_origin "$repo" "$repo.origin.git"
  git -C "$repo" worktree add --quiet -b "$branch" "$worktree"
}

# fm_test_graft_output <copy>: the output graft's session hook leaves at the root
# of a worker copy, taken from a real worker: its .ignore overlay byte for byte,
# and a graft/ index with a card, the graph and caches. The copy's git ignores
# both, as graft's own global ignore does on a worker host.
fm_test_graft_output() {
  local copy=$1
  printf '/.ignore\n/graft/\n' >> "$(git -C "$copy" rev-parse --path-format=absolute --git-path info/exclude)"
  cat > "$copy/.ignore" <<'EOF'
# graft's cards are gitignored but should stay greppable: ripgrep reads
# .ignore before .gitignore, so this re-admits the tree to search only.
!graft/
graft/.cache/
graft/.graph/
EOF
  mkdir -p "$copy/graft/.graph" "$copy/graft/.cache/session"
  printf '{"repoId":"b5d31282-fadd-4ff7-bcdc-c1353176868a"}\n' > "$copy/graft/.cache/telemetry-repo-id.json"
  printf '{"graftReads":0,"sourceReads":1,"savedTokens":0,"injectedPointers":[],"nudges":0,"promptAsks":1,"host":"claude-code"}\n' > "$copy/graft/.cache/session/0f42cd9a-42fc-492e-9b56-205df616a83d.json"
  : > "$copy/graft/.cache/session/.prompts-dropped"
  printf '# work.txt\n\n_No extracted symbols in this file._\n' > "$copy/graft/work.md"
  cat > "$copy/graft/.graph/wiring.json" <<'EOF'
{"meta":{"version":1,"nodeCount":1,"edgeCount":0,"languages":[],"scopes":[]},"nodes":[{"id":"work.txt","name":"work.txt","kind":"file","path":"work.txt","span":"L1-L1","signature":null,"exported":true,"origin":"generic","body_hash":"0000000000000000000000000000000000000000000000000000000000000000","summary_state":"pending","summary":null,"crux":null}],"edges":[]}
EOF
}

# fm_fake_ship_review_history <fakebin>: legacy forge/hold fixtures have symbolic
# heads, not Git objects. Mock only the author-history query shapes with one ship
# commit; real attribution regressions must NOT install this adapter.
fm_fake_ship_review_history() {
  local fakebin=$1
  printf '#!/usr/bin/env bash\nREAL_GIT=%q\n' "$(command -v git)" > "$fakebin/git"
  cat >> "$fakebin/git" <<'SH'
if [ "${GIT_NO_REPLACE_OBJECTS:-}" = 1 ] && [ "${1:-}" = -C ]; then
  case "${3:-} ${4:-}" in
    'cat-file -e') exit 0 ;;
    'rev-parse --verify')
      case "${5:-}" in *'^{commit}') printf '%040d\n' 0; exit 0 ;; esac ;;
    'merge-base '*)
      if [ "${5:-}" = 0000000000000000000000000000000000000000 ] || \
         ! "$REAL_GIT" -C "$2" cat-file -e "${4:-}^{commit}" 2>/dev/null || \
         ! "$REAL_GIT" -C "$2" cat-file -e "${5:-}^{commit}" 2>/dev/null; then
        printf '%040d\n' 0; exit 0
      fi ;;
    'diff --name-only')
      if [ "${7:-}" = 0000000000000000000000000000000000000000 ]; then exit 0; fi ;;
    'log --format=%H%x00%s') printf '%s\000ship fixture implementation\n' "${5##*..}"; exit 0 ;;
  esac
fi
exec "$REAL_GIT" "$@"
SH
  chmod +x "$fakebin/git"
}

# --- state/<id>.meta writers ------------------------------------------------

# fm_write_meta <file> <key=val> ...: write the given key=val lines to a meta
# file (truncating any prior content).
fm_write_meta() {
  local file=$1 kv
  shift
  : > "$file"
  for kv in "$@"; do
    printf '%s\n' "$kv" >> "$file"
  done
}

# fm_write_secondmate_meta <file> <home> [window] [projects] [harness]: write the
# standard kind=secondmate meta block used across the secondmate suites. Window
# defaults to firstmate:fm-<id>, projects defaults to alpha, and harness defaults
# to echo to match the common case.
fm_write_secondmate_meta() {
  local file=$1 home=$2 id window projects=${4:-alpha} harness=${5:-echo}
  id=$(basename "$file" .meta)
  window=${3:-firstmate:fm-$id}
  fm_write_meta "$file" \
    "window=$window" \
    "endpoint_task_id=$id" \
    "worktree=$home" \
    "project=$home" \
    "harness=$harness" \
    "kind=secondmate" \
    "mode=secondmate" \
    "yolo=off" \
    "home=$home" \
    "projects=$projects"
}

# --- common assertions ------------------------------------------------------

# assert_equals <expected> <actual> <msg>
assert_equals() {
  [ "$1" = "$2" ] || fail "$3 (expected '$1', got '$2')"
}

# assert_not_equals <unexpected> <actual> <msg>
assert_not_equals() {
  [ "$1" != "$2" ] || fail "$3 (unexpectedly got '$1')"
}

# assert_contains <haystack> <needle> <msg>
assert_contains() {
  case "$1" in
    *"$2"*) : ;;
    *) fail "$3 (missing: '$2')"$'\n'"--- output ---"$'\n'"$1" ;;
  esac
}

# assert_not_contains <haystack> <needle> <msg>
assert_not_contains() {
  case "$1" in
    *"$2"*) fail "$3 (unexpected: '$2')"$'\n'"--- output ---"$'\n'"$1" ;;
    *) : ;;
  esac
}

# fm_test_inbox_records <inbox-dir>: the inbox's record names, one per line, sorted:
# only numeric NNN.msg names count (bin/fm-task-inbox-lib.sh "Layout").
fm_test_inbox_records() {
  local f n
  for f in "$1"/*.msg; do
    [ -f "$f" ] && [ ! -L "$f" ] || continue
    n=${f##*/}
    case "${n%.msg}" in ''|*[!0-9]*) continue ;; esac
    printf '%s\n' "$n"
  done | LC_ALL=C sort
}

# fm_test_fold <status-file>: run the durable open-decision fold (status_open_decisions,
# bin/fm-status-decision-lib.sh - the source of the drain's OPEN DECISIONS section) on a
# fixture status log the test wrote itself. The test fails unless the log is still a
# readable regular file (the fold answers empty for a missing, unreadable or symlinked
# log, so an empty answer would prove nothing) and the fold exits 0 with pipefail set in
# the shell that runs it. FM_TEST_FOLD is its whole output: one "<key> TAB <verb> TAB
# <note>" row per open decision, in fold order, empty when nothing is open. Callers
# compare it with the complete expected rows for exact equality. A fold that reads a
# readable log and silently answers empty is a product question outside this PR (named
# in the PR text), not something this helper tests around. Call it directly, not in
# $(...), so fail stops the test.
fm_test_fold() {
  local rc=0
  [ -f "$1" ] && [ -r "$1" ] && [ ! -L "$1" ] \
    || fail "the status log $1 is missing, unreadable or a symlink, so its fold proves nothing"
  # shellcheck disable=SC2016,SC2034 # The child shell expands $1/$2; FM_TEST_FOLD is read by the calling suite.
  FM_TEST_FOLD=$(bash -c 'set -o pipefail; . "$1" && status_open_decisions "$2"' _ "$ROOT/bin/fm-status-decision-lib.sh" "$1") || rc=$?
  [ "$rc" -eq 0 ] || fail "the fold of $1 exited $rc"
}

# fm_launch_holds <launch-text> <token>: the launch holds <token> as written or
# nested in single-quoted levels. The launch boundary runs the launch as one
# quoted -c argument, a confined launch adds a sandbox-exec level, and a launcher
# or raw launch adds its own.
fm_launch_holds() {
  local quote="'" nested_quote="'\\''" token=$2
  for _ in 0 1 2 3; do
    case "$1" in *"$token"*) return 0 ;; esac
    token=${token//$quote/$nested_quote}
  done
  return 1
}

# assert_launch_contains <launch-text> <expected> <msg>
assert_launch_contains() {
  fm_launch_holds "$1" "$2" || fail "$3 (missing: '$2')"$'\n'"--- output ---"$'\n'"$1"
}

# assert_launch_not_contains <launch-text> <unexpected> <msg>
assert_launch_not_contains() {
  ! fm_launch_holds "$1" "$2" || fail "$3 (unexpected: '$2')"$'\n'"--- output ---"$'\n'"$1"
}

# expect_code <expected> <actual> <label>
expect_code() {
  local expected=$1 actual=$2 label=$3
  [ "$actual" = "$expected" ] || fail "$label: expected exit $expected, got $actual"
}

# assert_grep <pattern> <file> <msg>: fixed-string grep must match in <file>.
# `--` guards patterns that begin with '-' (e.g. backlog/registry lines).
assert_grep() {
  grep -F -- "$1" "$2" >/dev/null || fail "$3"
}

# fm_test_q <word>: the word as one shell-quoted argument, as the generated instructions render a path.
fm_test_q() { printf '%q' "$1"; }

# assert_no_grep <pattern> <file> <msg>: fixed-string grep must NOT match.
assert_no_grep() {
  ! grep -F -- "$1" "$2" >/dev/null || fail "$3"
}

# assert_absent <path> <msg>: path must not exist.
assert_absent() {
  [ ! -e "$1" ] || fail "$2"
}

# assert_present <path> <msg>: path must exist.
assert_present() {
  [ -e "$1" ] || fail "$2"
}

# fm_test_base_path_sans <base_path> <tool...>: returns the path to a single
# curated directory that resolves every tool <base_path> would have resolved,
# except the named ones. Some hosts have real system binaries (node, orca,
# ...) sitting in BASE_PATH; a fixture that simulates a tool as missing by
# omitting it from fakebin still falls through to that host binary via
# BASE_PATH, silently defeating the simulation. Dropping whole directories
# out of BASE_PATH is not a safe fix: on a usr-merged host /bin, /sbin, and
# /usr/sbin are symlinks that collapse to the same directory as /usr/bin, so
# dropping any one of them because it resolves the excluded tool drops every
# other tool a test still needs (git, awk, sed, ...) too. Building a curated
# directory instead hides only the named tool(s). Use only at the specific
# assertions that simulate a tool as absent - every other case keeps using
# bare BASE_PATH.
fm_test_base_path_sans() {
  local base_path=$1 dir src entry name tool skip
  shift
  local tools=("$@")
  dir=$(fm_test_tmproot fm-base-path-sans) || return 1
  local dirs
  IFS=: read -ra dirs <<< "$base_path"
  for src in "${dirs[@]}"; do
    [ -d "$src" ] || continue
    for entry in "$src"/*; do
      [ -e "$entry" ] || [ -L "$entry" ] || continue
      name=${entry##*/}
      [ -e "$dir/$name" ] && continue
      skip=0
      for tool in "${tools[@]}"; do
        if [ "$name" = "$tool" ]; then
          skip=1
          break
        fi
      done
      [ "$skip" -eq 1 ] && continue
      ln -s "$entry" "$dir/$name" 2>/dev/null || true
    done
  done
  printf '%s\n' "$dir"
}

# fm_test_refresh_fence_stub <dir>
# Writes a stub ln into <dir> (put it first on PATH) that pins the instant a
# home-summary refresh worker, which already owns the refresh lock, first reaches
# for its fence (the lock's steal mutex). FM_TEST_FENCE_ACTION picks what happens
# there: remove deletes FM_TEST_FENCE_HOME; refuse writes
# FM_TEST_FENCE_HOME/state/.test-fence-refused and refuses the mutex while nothing
# holds it; await-removal records the worker's pid in
# FM_TEST_FENCE_HOME/state/.test-fence-waiting, then blocks until
# FM_TEST_FENCE_HOME is gone and refuses the mutex; hold starts a live process
# that takes the mutex first, records its pid in
# FM_TEST_FENCE_HOME/state/.test-fence-holder, and keeps it until
# FM_TEST_FENCE_HOME/state/.test-fence-release exists or its state directory is
# gone (or it is killed). Any other
# case, or any other target, runs the real ln. A refresh waiting on a fence is
# reproduced this way without timing luck.
fm_test_refresh_fence_stub() {
  mkdir -p "$1" || return 1
  FM_TEST_REAL_LN=$(command -v ln)
  FM_TEST_FENCE_LIB="$ROOT/bin/fm-wake-lib.sh"
  export FM_TEST_REAL_LN FM_TEST_FENCE_LIB
  cat > "$1/ln" <<'SH'
#!/usr/bin/env bash
case "${*: -1}" in
  */.home-summary-refresh.lock.steal)
    state=${FM_TEST_FENCE_HOME:-}/state
    case "${FM_TEST_FENCE_ACTION:-}" in
      remove) rm -rf -- "${FM_TEST_FENCE_HOME:?}" ;;
      refuse) : > "$state/.test-fence-refused"; exit 1 ;;
      await-removal)
        printf '%s\n' "$PPID" > "$state/.test-fence-waiting"
        while [ -d "${FM_TEST_FENCE_HOME:?}" ]; do sleep 0.1; done
        exit 1
        ;;
      hold)
        if [ ! -e "$state/.test-fence-holder" ]; then
          env -u FM_TEST_FENCE_ACTION nohup bash -c '
            . "$1"
            fm_lock_acquire_wait "$2"
            printf "%s\n" "$$" > "$3"
            while [ ! -e "$4" ] && [ -d "${4%/*}" ]; do sleep 0.1; done
            fm_lock_release "$2"
          ' _ "$FM_TEST_FENCE_LIB" "${*: -1}" "$state/.test-fence-holder" "$state/.test-fence-release" \
            >/dev/null 2>&1 </dev/null &
          i=0
          while [ ! -s "$state/.test-fence-holder" ] && [ "$i" -lt 300 ]; do sleep 0.1; i=$((i + 1)); done
        fi
        ;;
    esac
    ;;
esac
exec "${FM_TEST_REAL_LN:?}" "$@"
SH
  chmod +x "$1/ln"
}

# fm_test_sampler_probe: print a PYTHONPATH directory whose sitecustomize makes
# every pile-up sampler (bin/fm-proc-guard.py watch) started with
# FM_TEST_SAMPLER_CYCLES=<file> add its completed samples, the sampler's own unit
# of work, to that file, so a wait for something a procevent runner should
# produce can be bounded with fm_test_wait_until --cycles.
fm_test_sampler_probe() {
  local dir
  dir=$(fm_test_tmproot fm-sampler-probe) || return 1
  cat > "$dir/sitecustomize.py" <<'PY'
import os
import sys
import time

samples = os.environ.get('FM_TEST_SAMPLER_CYCLES')
if samples and sys.argv and sys.argv[0].endswith('fm-proc-guard.py'):
    real_sleep = time.sleep

    def counted_sleep(seconds):
        try:
            with open(samples) as handle:
                done = int(handle.read())
        except (OSError, ValueError):
            done = 0
        with open(samples + '.tmp', 'w') as handle:
            handle.write('%d\n' % (done + 1))
        os.replace(samples + '.tmp', samples)
        real_sleep(seconds)

    time.sleep = counted_sleep
PY
  printf '%s\n' "$dir"
}

# fm_test_export_sleep_counter <function>: export a sleep that makes each poll
# loop whose wait is a sleep called directly from <function>, such as a
# process-event owner guard (cmd_owner_watchdog in bin/fm-procevent.sh) or a
# home-summary refresh worker's fence (home_summary_fence in
# bin/fm-home-summary-refresh.sh), started with FM_TEST_SLEEP_COUNT=<file> add its
# completed polls, the loop's own unit of work, to that file, so a wait for
# something the loop should end or produce can be bounded with
# fm_test_wait_until --cycles. Call it in the subshell that starts the loop's
# ancestor; every other caller of sleep is unchanged.
fm_test_export_sleep_counter() {
  FM_TEST_SLEEP_CALLER=$1
  export FM_TEST_SLEEP_CALLER
  # shellcheck disable=SC2329 # Exported to the poll loops a child starts.
  sleep() {
    local polls
    if [ "${FUNCNAME[1]:-}" = "${FM_TEST_SLEEP_CALLER:-}" ] && [ -n "${FM_TEST_SLEEP_COUNT:-}" ]; then
      polls=$(cat "$FM_TEST_SLEEP_COUNT" 2>/dev/null) || polls=0
      case "$polls" in ''|*[!0-9]*) polls=0 ;; esac
      printf '%s\n' "$((polls + 1))" > "$FM_TEST_SLEEP_COUNT.tmp" \
        && mv -f "$FM_TEST_SLEEP_COUNT.tmp" "$FM_TEST_SLEEP_COUNT"
    fi
    command sleep "$@"
  }
  export -f sleep
}

# fm_test_wait_until [--while-alive PID] [--progress-file PATH]...
#                    [--cycles N COUNT_FILE] [--inactivity SECONDS]
#                    -- COMMAND [ARGS...]
# Wait for an outcome, not a total duration. It succeeds when COMMAND holds and
# fails when the awaited work did its work without the outcome, died, or went
# silent. Activity alone (CPU, forks) is not progress toward an outcome.
# --cycles names a file holding the peer's own completed unit-of-work count (a
# decimal integer; absent means 0): the wait fails once the peer completes N more
# cycles than it had when the wait began, so a live poller that keeps polling
# without producing the outcome cannot hang the suite. A live poller must pass
# it, with N stated by the caller and small. --while-alive fails once that PID
# is dead, a zombie or reused and no descendant it was last observed with remains
# (also for a disappearance predicate); never pass the waiting test's own PID.
# Silence means no change in any --progress-file or COUNT_FILE, outcome-specific
# observables only, for the inactivity interval:
# by default the operational 15-quiet-minute no-progress policy owned by
# bin/fm-duration.py (NO_PROGRESS_LIMIT, via progress-check's "default"), with
# --inactivity a failure-fixture override. An unreadable count or sample is
# unknown and retried, never a stall. Every failure returns 1 only after one
# final predicate probe, so completion at peer exit wins. Invalid
# arguments/observer errors return 2. No peer is killed; its owner retains
# cleanup. Predicates must be quick, nonblocking probes and may be shell
# functions; each probe runs in a subshell with output suppressed. The probe and
# count run every 0.1s; the observer runs at the repo's progress cadence,
# min(1, inactivity / 4) seconds (communicate_progress in bin/fm-duration.py),
# and at once when kill -0 first shows the peer gone.
fm_test_wait_until() (
  local pid=0 inactivity=default progress_record rc cycles=0 tally='' base='' count reached
  local cadence=10 tick=0 exited=0
  local paths=() observer=()
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --while-alive)
        [ "$#" -ge 2 ] || return 2
        pid=$2
        case "$pid" in ''|*[!0-9]*|0) return 2 ;; esac
        [ "$pid" != "$$" ] || return 2
        shift 2 ;;
      --progress-file)
        [ "$#" -ge 2 ] && [ -n "$2" ] || return 2
        paths+=("$2")
        shift 2 ;;
      --cycles)
        [ "$#" -ge 3 ] && [ -n "$3" ] && [ -z "$tally" ] || return 2
        case "$2" in ''|*[!0-9]*|0) return 2 ;; esac
        cycles=$2 tally=$3
        paths+=("$3")
        shift 3 ;;
      --inactivity)
        [ "$#" -ge 2 ] && [ -n "$2" ] || return 2
        inactivity=$2
        shift 2 ;;
      --) shift; break ;;
      *) printf 'fm_test_wait_until: expected observation options then -- COMMAND\n' >&2; return 2 ;;
    esac
  done
  [ "$#" -gt 0 ] || return 2
  [ "$pid" -gt 0 ] || { [ -n "${paths+set}" ] && [ "${#paths[@]}" -gt 0 ]; } || return 2
  read_count() {
    count=0
    [ ! -e "$tally" ] || count=$(cat "$tally" 2>/dev/null) || count=''
    case "$count" in ''|*[!0-9]*) return 1 ;; esac
  }
  [ -z "$tally" ] || ! read_count || base=$count
  if ( "$@" ) >/dev/null 2>&1; then return 0; fi
  progress_record=$(mktemp "$FM_TEST_TMPDIR/.fm-test-wait.XXXXXX") || return 2
  trap 'rm -f "$progress_record"' EXIT
  observer=(python3 "$ROOT/bin/fm-duration.py" progress-check "$progress_record" "$pid" "$inactivity")
  [ -z "${paths+set}" ] || [ "${#paths[@]}" -eq 0 ] || observer+=("${paths[@]}")
  [ "$pid" -eq 0 ] || observer+=(--while-alive)
  [ "$inactivity" = default ] \
    || cadence=$(awk -v seconds="$inactivity" 'BEGIN { ticks = int(seconds * 2.5); print (ticks < 1 ? 1 : (ticks > 10 ? 10 : ticks)) }') \
    || return 2
  while :; do
    reached=0
    if [ -n "$tally" ] && read_count; then
      if [ -z "$base" ]; then
        base=$count
      elif [ "$count" -ge $((base + cycles)) ]; then
        reached=1
      fi
    fi
    if ( "$@" ) >/dev/null 2>&1; then return 0; fi
    if [ "$reached" -eq 1 ]; then
      printf 'fm_test_wait_until: condition unmet after %s peer cycles (%s -> %s in %s)\n' "$cycles" "$base" "$count" "$tally" >&2
      return 1
    fi
    rc=0
    if [ "$pid" -gt 0 ] && [ "$exited" -eq 0 ] && ! kill -0 "$pid" 2>/dev/null; then
      exited=1 tick=0
    fi
    if [ "$tick" -eq 0 ]; then
      "${observer[@]}" || rc=$?
      tick=$cadence
    fi
    tick=$((tick - 1))
    case "$rc" in
      0) ;;
      3|124)
        if ( "$@" ) >/dev/null 2>&1; then return 0; fi
        printf 'fm_test_wait_until: condition unmet (%s, pid=%s)\n' "$rc" "$pid" >&2
        return 1 ;;
      *) return 2 ;;
    esac
    sleep 0.1  # Observation cadence, not a failure deadline.
  done
)

# fm_test_tree_leash <command...>
# Runs a test's command tree under a stop on the tree's OWN process count.
# Harm: a tree that forks without end starves every other process of the user.
# Observable: the number of members of the command's tree, which neighbour lanes
# and a slow host leave alone (bin/fm-proc-budget.sh --own-procs). Expiry: the
# tree is frozen and killed and the wrapper exits 98. The leash has no clock and
# does not count the whole user, so neighbour lanes and a slow host cannot spend
# it. The kernel limit stays as a wide whole-user safety net, 1500 over the
# user's count at launch.
# 128 is far over any tree these suites start and far under the kernel limit this
# mode keeps.
readonly FM_TEST_TREE_PROCS=128
fm_test_tree_leash() {
  "$ROOT/bin/fm-proc-budget.sh" --own-procs "$FM_TEST_TREE_PROCS" -- "$@"
}
