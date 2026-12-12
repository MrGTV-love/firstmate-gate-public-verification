#!/usr/bin/env bash
# fm-test-run.sh - single owner of Firstmate's behavior-test runner, lane
# composition for portable CI shards, local --jobs for proven-concurrent work,
# timing markers, and the complete-regression coverage guard.
#
# Selection modes (exactly one of: --all, --family, --changed, --lane,
# --proven-isolated, or script paths):
#   fm-test-run.sh --all
#   fm-test-run.sh --family <name>
#   fm-test-run.sh --changed [--base <git-ref>]
#   fm-test-run.sh --lane portable-parallel-<k>|portable-serial
#   fm-test-run.sh --lane portable-serial-<k>of<n>   (one CI serial shard)
#   fm-test-run.sh --lane portable-family-parallel[-<k>of<n>]   (concurrent-safe families)
#   fm-test-run.sh --lane real-herdr-gated[-<k>of<n>]   (real-Herdr family)
#   fm-test-run.sh --proven-isolated
#   fm-test-run.sh tests/<name>.test.sh [more scripts...]
#
# Inspection (no execution):
#   fm-test-run.sh --list --all
#   fm-test-run.sh --list --family <name>
#   fm-test-run.sh --list --lane portable-parallel-1
#   fm-test-run.sh --list-scheduled --family <name>
#   fm-test-run.sh --list-scheduled --lane portable-parallel-1
#   fm-test-run.sh --list-families
#   fm-test-run.sh --list-concurrent-safe-families
#   fm-test-run.sh --concurrent-safe-family-jobs-max <name>
#   fm-test-run.sh --list-lanes
#   fm-test-run.sh --list-lanes --only-file <path>   (lanes holding a listed test)
#   fm-test-run.sh --check-coverage
#
# Aggregation (no suite execution):
#   fm-test-run.sh --aggregate-json <out.json> <lane.json> [more lane.json...]
#
# Leftovers: after each script finishes, the runner invokes the reaper beside it
# in its own checkout, including when running from a scratch copy. The
# bin/fm-test-reap-orphans.sh header owns ended lab/test ownership proof.
# A script killed before cleanup completes can leave stubs behind; the sweep
# logs its reaper output and never changes the script's result.
#
# Options:
#   --json <path>   write a deterministic timing artifact after the run. Each
#                   script record carries its family, expected gate-skip class,
#                   exit, duration, CPU (cpu_ms, null when unmeasured), whether
#                   it gate-skipped, and the reason it gave (empty when it ran),
#                   so a lane can say which harness or tool this host could not
#                   exercise. docs/fm-test-portable-shards.md "Timing artifacts"
#                   owns what cpu_ms does and does not show.
#   --list          print selected script paths (one per line) and exit 0
#   --list-scheduled
#                   print selected paths longest-hint-first and exit 0.
#                   A concurrent run starts its scripts in this order.
#                   Portable parallel lanes use parallel hints; portable
#                   family-parallel lanes use three-abreast family hints.
#                   Both fall back to serial weights if missing. Every other
#                   selection uses serial weights alone.
#                   Equal weights are ordered by path under LC_ALL=C.
#   --no-inherited  select no inherited-only script (add_inherited_script), so
#                   --family and --changed do not add the real-Treehouse holder
#                   of moved cases; bin/fm-test-isolation-proof.sh uses it to
#                   keep a family pool inside that family
#   --base <ref>    with --changed, compare against this ref (default: origin/main)
#   --only-file <path>
#                   after selection, keep only the scripts this file lists (one
#                   test path per line, as --list prints them); the file must
#                   name only existing tests/*.test.sh scripts. A selection the
#                   list leaves empty runs nothing and exits 0. With
#                   --list-lanes, print only the lanes that hold a listed
#                   script. The CI planner in .github/workflows/ci.yml lists
#                   the lanes a PR's changed-test selection needs this way,
#                   and each planned lane runs filtered to that selection.
#   --exclude-family <name>
#                   drop scripts whose primary family matches <name> after selection
#                   (repeatable; portable CI lanes exclude real-herdr-gated so the
#                   dedicated required Herdr lane owns that coverage)
#   --fail-on-gate-skip <token>
#                   repeatable; after each script, fail the run if any output line
#                   contains "skip: <token>" (e.g. --fail-on-gate-skip 'herdr not found').
#                   The required Herdr CI lane uses this so a missing pin cannot
#                   silently pass as a gate skip.
#   --jobs N        run the selected scripts with up to N concurrent workers.
#                   Plain --changed and a plain list of script paths use
#                   min(4, cpus) workers when multiple selected scripts are
#                   admissible; --lane, --family, and --all stay serial unless
#                   asked for concurrency explicitly.
#                   N>1 is allowed only when every selected script is proven
#                   safe to run concurrently: individually in the proven-isolated
#                   set (bin/fm-test-isolation-proof.sh --list), or in a family
#                   carrying a recorded concurrent proof
#                   (list_concurrent_safe_families below). A script that
#                   entered only as the holder of moved real-Treehouse cases
#                   (add_inherited_script) is not refused; it
#                   runs in the serial phase. Overall cap is 8;
#                   family proofs may impose a lower cap. Individually proven
#                   scripts share one phase; scripts admitted only by a family
#                   proof run in a separate phase for each family. Concurrent
#                   phases start scripts longest-hint-first in the --list-scheduled
#                   order. Unproven stateful scripts run serially after all
#                   concurrent phases. Default is 1 (serial) except for plain
#                   --changed and a plain list of script paths, which use the
#                   bounded automatic scheduler.
#   --per-script-timeout-secs N
#                   terminate a script that runs longer than N seconds, raised
#                   to its measured test.<script> p99 x 3 from bin/fm-duration.py
#                   when that is larger, and record it as exit 124 (0
#                   disables, the default). --changed and every --lane run
#                   instead apply a progress guard with no fixed duration: a
#                   script stops only after 15 minutes with no output and no
#                   process-tree CPU progress, so a healthy but
#                   slow suite keeps running and only a wedged one fails, as
#                   exit 124 with a not ok line naming the script and its last
#                   output line. CPU counts as progress above the guard's idle
#                   floor, so a wait loop that forks a probe every 0.1 s spends
#                   enough CPU to keep running; such a wait needs its own
#                   liveness condition (fm_test_wait_until --while-alive in
#                   tests/lib.sh). A native Windows bash has no POSIX progress
#                   runner and runs it unguarded.
#                   --max-wall-ms is checked after the run and so cannot catch
#                   a hang on its own.
#                   HUP, INT and TERM remove this runner's scratch directory
#                   before it exits; configured per-script bounds remain authoritative.
#   --max-wall-ms N fail the run when its measured invocation wall clock exceeds
#                   N milliseconds, including an empty selection. It is
#                   evaluated after selection and suite execution and cannot
#                   interrupt a running script; per-script hangs are
#                   bounded by --per-script-timeout-secs, or by the progress
#                   guard on --changed and --lane. Pathological output
#                   sinks that block finalization are explicitly out of scope.
#   -h, --help      print this header
#
# Per-script machine-parseable markers (stdout):
#   FM_TEST_BEGIN <iso8601> <script> family=<family> expected_gate_skip=<class>
#   FM_TEST_END <iso8601> <script> exit=<code> duration_ms=<n> gate_skip=<true|false>
#
# After all scripts (stdout):
#   FM_TEST_SUMMARY total=<n> failed=<n> skipped_gate=<n> duration_ms=<n>
#   FM_TEST_SUMMARY_FAMILY family=<name> count=<n> duration_ms=<n> failed=<n>
#   FM_TEST_SLOWEST rank=<k> script=<path> duration_ms=<n>
#   FM_TEST_BUDGET max_wall_ms=<n> duration_ms=<n>   (only with --max-wall-ms)
#
# Placement refusal:
#   A task worker is assigned an isolated worktree, and that placement is
#   checked only when its task starts. When FM_TASK_ID marks such a worker and
#   this runner resolves to the repository's PRIMARY checkout, every executing
#   mode refuses before selecting a suite: the suite creates and switches
#   branches, and the primary is the checkout every linked worktree resolves
#   against. Inspection modes execute nothing and stay available, and a run with
#   no FM_TASK_ID set is unchanged.
#
# Local broad-sweep refusal:
#   Exact-head CI is the regression evidence for broad suite sweeps. Outside CI
#   (neither GITHUB_ACTIONS=true nor CI=true), executing any sweep selection
#   mode (--all, --changed, --family, --lane, --proven-isolated) or an explicit
#   list of more than 8 scripts refuses before acquiring passes or running
#   scripts. Interactive non-worker runs may override with
#   FM_TEST_ALLOW_LOCAL_SWEEP=1; spawned task workers (FM_TASK_ID set) cannot
#   self-grant local sweeps. Inspection modes (--list, --list-scheduled,
#   --list-lanes, --check-coverage) and targeted touched script paths stay
#   available locally.
#
# Exit status is non-zero if any selected script exits non-zero, a configured
# --fail-on-gate-skip token appears, the measured duration exceeds
# --max-wall-ms, timing-artifact finalization fails, or a concurrent worker
# violates its isolation check. Other gate skips (first meaningful line
# matching ^skip:) remain successful and are counted as skipped_gate; each one
# is logged with its reason and recorded in the timing artifact.
#
# expected_gate_skip classes name why a family is allowed to skip: herdr (the
# pinned real-Herdr lane), optional-binary (a backend or tool whose binary is optional, such as the real treehouse),
# live-capability (a live-harness guard governed by fm_live_gate, which records
# unavailable tools and explicit policy skips; see tests/lib.sh), or none.
#
# Every selected script runs isolated from the host's global and system Git
# configuration, including one that sources no test helper of its own;
# tests/git-config-helpers.sh owns that contract and its limits.
#
# An unnested runner takes one pass per executed script from the host-wide pool
# (bin/fm-cpu-pass.sh; docs/cpu-pass-pool.md owns the protocol), outside its
# per-script bound, so participating test bursts across worktrees take turns.
# An unnested --check-coverage takes one pass for its whole scan.
# A runner already inside a pass (FM_CPU_PASS_HELD set) takes no additional pass
# and runs at most that many concurrent scripts, reporting a reduced --jobs on stderr.
# When the holder's reservation has tokens (FM_CPU_PASS_TOKENS, bin/fm-cpu-pass.py), each
# script leases its share of them (the count divided by --jobs, rounded down; the whole
# count for a script it runs alone) in the same acquisition as its slot (gate --passes N),
# waiting holding neither while sibling runners hold them, so runners that are siblings of
# this one draw on the same reservation and workers alive together never exceed the passes
# held. The script's own tree then has exactly the leased count. A holder that only exports the marker has no tokens: each script
# runs with its share of the count as its marker instead and the marker is trusted.
# The marker must be a nonnegative decimal integer (001 means 1) or every execution mode,
# --check-coverage included, exits 125; 0 denotes degraded work with no CPU-pass
# concurrency limit and is passed on unchanged.
# Without python3 or the pool tool beside it, scripts run without a CPU pass.
#
# Each executed script also takes one slot of its test.<script> key from the
# host-wide per-key gate (python3 bin/fm-duration.py gate), outside the per-script
# bound, so the same heavy suite started in several worktrees runs at most
# FM_TEST_KEY_SLOTS (default 2) copies at a time. An unnested runner has the gate take
# its CPU pass in the same acquisition (gate --cpu-pass), so a waiter holds neither and
# no slot holder waits for a pass. A waiter prints which key it waits on and who holds
# the slots on the CPU-pass log descriptor and waits until a holder ends, never admitted
# by elapsed time; a nested run of a key already held by its own ancestry
# (FM_TEST_SLOT_HELD) takes none, every other key counts all of its holders at any depth,
# FM_CPU_PASS_HELD never skips a slot, and only a wait cycle proven from the gates' own registrations admits a waiter
# early (bin/fm-duration.py's header owns the rule). The time a script queued for its
# slot is left out of its recorded duration and its FM_TEST_END duration_ms; the time it
# queued for a pass or a token lease stays in its FM_TEST_END duration_ms (as it did before
# the gate took the pass) but is left out of its test.<script> sample, which measures the
# script's own execution and records no start load (the load was read before the queue);
# the run's own wall time (--max-wall-ms, FM_TEST_SUMMARY) counts both.
# bin/fm-duration.py's header owns the protocol.
# FM_TEST_KEY_SLOTS=0, no python3 or helper beside this script, or a native
# Windows bash (uname MINGW, MSYS or CYGWIN) runs scripts without a slot.
#
# When the sibling bin/fm-proc-budget.sh is present and executable, every
# executed script runs through it; its header owns the process-budget contract.
# The budget is taken when the script starts, after any pass wait. If the budget
# cannot be set, that script fails with wrapper exit 125 rather than running
# unbudgeted. Without the executable wrapper, scripts run without this budget.
# With a usable pool, --jobs above its size still starts that many workers,
# but only pool-size scripts run at once.
#
# Family labels, the changed-file map, and production portable-shard composition
# live in this script only (one owner). The proven-isolated candidate set remains
# owned by bin/fm-test-isolation-proof.sh; portable parallel shards are a
# duration-balanced partition of that set minus PORTABLE_SERIAL_ONLY_TEST, packed
# from portable_parallel_weight_hints (see docs/fm-test-portable-shards.md).
# --check-coverage reports parallel_max_ms (the largest lane hint sum),
# parallel_imbalance_ms (the largest minus the smallest sum), and
# parallel_unhinted (the number of members missing a parallel hint).
# These sums exclude unhinted members and are estimates, not measured job wall
# times. The guard refuses any member missing a parallel hint and any
# imbalance above 5% of parallel_max_ms.
# It also reports parallel_jobs (PORTABLE_PARALLEL_JOBS, the count CI passes as
# --jobs), parallel_effective_jobs (the bins the model packs: the smaller of
# parallel_jobs and PORTABLE_PARALLEL_EFFECTIVE_JOBS), parallel_makespan_ms (the
# worst lane's longest-first makespan over the parallel hints packed into that
# many bins) and parallel_budget_ms (PORTABLE_PARALLEL_MAX_MSPAN_MS), refusing a
# lane whose modeled makespan is above that budget. These are modeled, not
# observed.
#
# portable-serial stays strictly serial. Its CI shards (portable-serial-<k>of<n>)
# split it across separate runners, so two of its stateful scripts still never
# share a machine. This script owns <n>: a lane whose <n> disagrees with the
# configured shard count is refused, so a CI matrix cannot silently drop a shard.
# --check-coverage also reports serial_max_ms (largest packed hint sum, including
# default weights), serial_budget_ms (the 20-minute packing target) and
# serial_indivisible_ms (the largest single serial script's hint). It refuses a
# shard whose own packed sum is above that target and above that shard's own
# largest script, so only a shard holding one script alone may exceed it.
# None of these figures is an execution timeout or proof of observed headroom:
# refresh growing files from CI measurements.
# portable-family-parallel holds the remaining members of
# list_concurrent_safe_families; its CI shards (portable-family-parallel-<k>of<n>)
# run at PORTABLE_FAMILY_PARALLEL_JOBS, each family in its own concurrent phase.
# real-herdr-gated-<k>of<n> splits the real-Herdr family across serial runners.
# This script owns both <n> values the same way, and --check-coverage reports
# family_parallel, family_parallel_shards, family_parallel_jobs, herdr, and
# herdr_shards (member and shard counts).
# --changed maps each changed path through a curated map of families and
# scripts. A path the map does not name is selected by the tests that name it,
# each as that SCRIPT and never widened to its family, because a reference is
# per-script evidence. A bin/ path with no curated family adds the curated
# selection of the bin/ scripts naming its basename; any other path adds the
# tests naming a bin/ script whose code names the path, or naming a $ROOT/
# directory above it and the rest of the path below it (file_readers). A skill
# or a doc the map names (AGENTS.md, CONTRIBUTING.md,
# docs/supervision-protocols/) is selected by the tests that read it
# (prose_readers), and selects nothing when no test does. Any doc file the
# documentation audience check classifies, and any removed path, also selects
# the suites that run that check (doc_check_readers). A
# changed path with no mapping and no reader makes the selection the complete
# suite, with a log line naming the path, instead of refusing.
# The vendored-skill arm for .agents/skills/hyper-jev/ selects no suite except
# for SKILL.md, which follows the skill rule, and the starter's src/core/
# client, which bin/fm-skill-pick.mjs imports. The verify-task-lifecycle,
# verify-vernant-dispatch, and verify-wake-queue model files likewise select no
# suite; each SKILL.md follows the skill rule.
# The base library (tests/lib.sh and the helpers it sources) and any file under
# a directory it puts on PATH select every suite, since every suite that loads
# the library reaches them without naming them. A removed path the guard
# registry names selects the suites that read that registry.
# tests/fixtures.sh, tests/*-helpers.sh and tests/*-fixture.sh are
# shared files that map to the suites naming them; a fixture under
# tests/fixtures/<dir>/ is mapped by that directory instead. The flat omp ANSI
# captures select their exact composer consumer. Curated family arms above
# those also name individual tests/ files explicitly.
# Deleted test assets still select remaining suites that reference them; an
# unreferenced retired asset selects nothing. Vendored bin/ten-levels/ files
# select the jev-guard behavior suite, and outside the core client and Level 5
# routers also the offline audit suite and every retirement test in
# docs/guards/retired.json that names bin/ten-levels/; the steering-inbox owner
# and the pure-contract arm holding bin/fm-operational-input.sh likewise add the
# retirement tests that name the changed path. The core client and Level 5 routers
# select the typed dispatch resolver suite, their only dispatch consumer.
set -eu

now_ms() {
  if command -v python3 >/dev/null 2>&1; then
    python3 -c 'import time; print(int(time.time() * 1000))'
  else
    echo $(($(date +%s) * 1000))
  fi
}

RUN_STARTED_ISO=$(date -u +%Y-%m-%dT%H:%M:%SZ)
RUN_STARTED_MS=$(now_ms)

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT" || exit 1
RUN_STARTED_LOAD=
if [ -r "$ROOT/bin/fm-duration-lib.sh" ]; then
  # shellcheck source=bin/fm-duration-lib.sh
  . "$ROOT/bin/fm-duration-lib.sh"
  RUN_STARTED_LOAD=$(fm_duration_load)
fi

ORIGINAL_ARGS=("$@")
MODE=
LIST_ONLY=0
CHANGED_MAPPED_ONLY=0
LIST_SCHEDULED=0
NO_INHERITED=0
LIST_FAMILIES=0
LIST_CONCURRENT_SAFE_FAMILIES=0
LIST_LANES=0
CHECK_COVERAGE=0
AGGREGATE_OUT=
ONLY_FILE=
ONLY_SCRIPTS=
FAMILY=
LANE=
BASE_REF=origin/main
JSON_PATH=
SCRIPTS=()
INHERITED_SCRIPTS=()
EXCLUDE_FAMILIES=()
FAIL_ON_GATE_SKIP=()
JOBS=1
JOBS_EXPLICIT=0
JOBS_MAX=8
MAX_WALL_MS=
PER_SCRIPT_TIMEOUT_SECS=0
# --changed and --lane apply a progress guard instead of a fixed per-script
# duration. bin/fm-duration.py run owns the stop rule, so a slow but working
# suite keeps its time while a genuinely wedged one fails with its output,
# locally and in every CI lane, instead of holding its job until the job's
# own timeout.
PROGRESS_GUARD=0

# How many separate-runner shards the true-serial portable remainder splits into.
# One owner: CI lane names carry this count and are refused when they disagree.
PORTABLE_SERIAL_SHARDS=19
PORTABLE_PARALLEL_SHARDS=3
# This suite remains proven isolated but runs in the serial lane, where it went
# when the unsplit suite's measured duration exceeded a portable parallel job's
# packing budget. With no parallel lane to sample it, it has only a serial hint.
PORTABLE_SERIAL_ONLY_TEST=tests/fm-test-run.test.sh

# How many separate-runner shards the concurrent-safe family remainder splits
# into, and the --jobs concurrency CI passes on each shard. Every member belongs
# to list_concurrent_safe_families, and the runner isolates distinct families
# into separate concurrent phases automatically.
PORTABLE_FAMILY_PARALLEL_SHARDS=8
PORTABLE_FAMILY_PARALLEL_JOBS=3

# How many separate-runner shards the real-Herdr family splits into.
REAL_HERDR_SHARDS=3

# How many scripts each portable-parallel job is modeled to run at once. The
# lane membership is the proven-isolated set minus PORTABLE_SERIAL_ONLY_TEST. That
# set's four-way proof ran on macOS, where fm-pi-primary-types gate-skipped and
# fm-pr-merge failed (docs/fm-test-isolation-proof.md). Three
# leaves a core for the runner itself on the four-vCPU CI image. CI passes this
# count as an explicit --jobs, which the proven-isolation admission accepts or
# refuses like any other count; tests/fm-ci-workflow.test.sh holds the workflow
# to this value, and the coverage guard packs min(this, the effective count
# below) bins.
PORTABLE_PARALLEL_JOBS=3

# How many of those scripts the makespan model packs at once. It now equals the
# job count because the parallel hints hold each script's measured wall under
# the real three-abreast schedule, so the model must not apply a second
# contention factor. Before 2026-10-24 the hints were serial-era samples and
# this value was two, standing in for a four-vCPU runner that saturates: the
# lane that summed 33.5 minutes serially ran 20 minutes three abreast and its
# per-script wall times rose to a 57.9 minute sum. Run 40121241146 measured the
# same effect on today's mix - lane 1's three-abreast work summed 1.85 times
# its serial-era hints (3453612 ms against 1864205 ms; per script 1.28 to
# 2.30) - and the two-bin model under-predicted that lane's 1231 s wall by 24
# percent. Packing the measured wall into the real
# slot count models the memberships that ran at 1209767 ms and 779131 ms, each
# about 1.7 percent under its 1231 s and 793 s wall.
# measured: value=3 date=2026-10-24 host=github-ubuntu-26.04 margin=1.02 (run 40121241146: lanes ran 1231 s and 793 s at three jobs; the model predicts 1209767 ms and 779131 ms for those memberships from their measured per-script wall)
PORTABLE_PARALLEL_EFFECTIVE_JOBS=3

# Modeled makespan budget for one portable-parallel job. The guard compares this
# with the modeled makespan, not with wall time. The hints are each script's
# measured three-abreast wall, so the model tracks a real lane within a few
# percent when the hints match the run: replaying the three 2026-10-26 refresh
# runs' own per-script durations through the membership that ran reads 0.997 to
# 1.030 times each recorded lane wall (run 40308410676: 1175963 ms and 834790 ms
# modeled against 1141598 ms and 836218 ms recorded). A later run of the same
# inventory can still swing one script by a third and a whole lane by more, so
# this bounds balanced packing rather than every future wall; run 40341624397
# measured that spread and docs/fm-test-portable-shards.md records it. So
# 1200000 ms bounds a real lane near 20 minutes, and a new member or a slow
# path fails the coverage guard instead of quietly stretching the workflow.
# Lane membership is not listed here: portable_parallel_assignments derives it,
# packing the proven-isolated set minus PORTABLE_SERIAL_ONLY_TEST
# longest-hint-first into PORTABLE_PARALLEL_SHARDS lanes over the
# portable-parallel hints. The group holding tests/fm-pi-primary-types.test.sh
# is labelled shard 1, because that is the job that installs the Pi package and
# the TypeScript compiler it typechecks with. Every member needs a
# portable-parallel hint, the lane hint sums may differ by at most 5% of the
# largest, and each lane's modeled makespan must fit this budget.
# --list --lane portable-parallel-<k> prints current membership,
# --check-coverage prints current figures, and docs/fm-test-portable-shards.md
# owns the refresh. The record below is dated evidence for the budget value.
# Like the serial target this is packing arithmetic, not an execution timeout.
# measured: value=1200000 date=2026-10-26 host=github-ubuntu-26.04 margin=1.16 (run 40308410676 recorded lane walls of 1141598 ms and 836218 ms; the refreshed three-run model reads 1030749 ms, and that run's own durations replayed through the new membership read 991414 ms)
PORTABLE_PARALLEL_MAX_MSPAN_MS=1200000

# Conservative balance hint for a portable-serial script with no measurement.
# Rounded above the current CI mean, including the capability-skipped scripts.
PORTABLE_SERIAL_DEFAULT_WEIGHT_MS=45000

# Packing target, not an execution timeout: it stays far inside the 60-minute
# normal CI tier so setup and runtime variance on a loaded runner never reach
# the job cap. --check-coverage refuses a modeled serial shard above this
# target when that shard's own sum is also above its own largest script, so the
# excess is packing. A shard holding one indivisible suite alone may exceed it;
# another shard never borrows that suite's size. The guard reports the largest
# single script as serial_indivisible_ms. The former indivisible members,
# tests/fm-watch-triage-waits.test.sh and tests/fm-control-relaunch.test.sh, are
# now split into separately packed groups (docs/fm-test-portable-shards.md,
# "Split watch-triage-waits and control-relaunch").
# The shard count is the fewest that pass and leave lane slack of at least one
# target. The 2026-10-29 hint refresh set twenty-five shards (and #480 briefly
# expanded the unsplit serial lane to twenty-seven); moving the concurrent-safe
# families to the portable family-parallel lane left 216 serial members whose
# hints and defaults sum to 11582904 ms, and twelve shards pack at
# serial_max_ms 965405 ms (docs/fm-test-portable-shards.md, "Portable serial CI
# shards").
PORTABLE_SERIAL_MAX_WEIGHT_MS=1200000

# Largest share of the serial lane allowed to run on the default weight above.
# Hints are what keep the shards balanced, so once too much of the lane is
# unmeasured the balance is guesswork and one shard can reach its CI job cap
# while another sits idle. The coverage guard refuses past this share, which
# leaves room for newly added tests while making a stale hint table fail loudly
# instead of silently. docs/fm-test-portable-shards.md owns the refresh.
PORTABLE_SERIAL_MAX_UNHINTED_PERCENT=15

usage() {
  awk '
    NR == 1 { next }
    /^#/ { sub(/^# ?/, ""); print; next }
    { exit }
  ' "$0" >&2
}

die() {
  printf 'fm-test-run: %s\n' "$*" >&2
  exit 2
}

log() {
  printf 'fm-test-run: %s\n' "$*" >&2
}

now_iso() {
  date -u +%Y-%m-%dT%H:%M:%SZ
}

# Enforce the placement refusal described in this script's header.
#
# The primary checkout is the working tree whose own git dir IS the repository's
# common git dir; every linked worktree has a git dir under it instead. That is
# the same predicate bin/fm-spawn.sh uses to keep a launch out of the primary,
# and unlike comparing top-level paths it still holds when the primary is
# reached through a different path. When git resolves neither directory - a
# non-repository fixture, a detached copy - nothing proves this is the primary,
# so the run proceeds.
refuse_primary_checkout_for_task() {
  local task_id git_dir common_dir top
  task_id=${FM_TASK_ID:-}
  [ -n "$task_id" ] || return 0
  git_dir=$(git -C "$ROOT" rev-parse --absolute-git-dir 2>/dev/null) \
    && git_dir=$(cd "$git_dir" 2>/dev/null && pwd -P) || git_dir=
  common_dir=$(git -C "$ROOT" rev-parse --path-format=absolute --git-common-dir 2>/dev/null) \
    && common_dir=$(cd "$common_dir" 2>/dev/null && pwd -P) || common_dir=
  [ -n "$git_dir" ] && [ -n "$common_dir" ] || return 0
  [ "$git_dir" = "$common_dir" ] || return 0
  top=$(cd "$ROOT" && pwd -P)
  die "refusing to run in the repository primary checkout $top while FM_TASK_ID=$task_id is set; run from the assigned task worktree instead"
}

# Refuse broad suite sweeps outside CI so local sessions run only targeted
# script paths and leave broad regression coverage to exact-head CI.
refuse_local_sweep() {
  [ "${GITHUB_ACTIONS:-}" != true ] || return 0
  [ "${CI:-}" != true ] || return 0
  local worker_id=${FM_TASK_ID:-}
  local override_hint=" (explicit override: FM_TEST_ALLOW_LOCAL_SWEEP=1)"
  local script_count=0 _s
  for _s in ${SCRIPTS[@]+"${SCRIPTS[@]}"}; do
    script_count=$((script_count + 1))
  done
  if [ -n "$worker_id" ]; then
    if [ "${FM_TEST_ALLOW_LOCAL_SWEEP:-0}" = 1 ]; then
      die "refused: local broad test sweep override (FM_TEST_ALLOW_LOCAL_SWEEP=1) is disabled for task worker FM_TASK_ID=$worker_id outside CI; run only targeted touched scripts without the override or push for exact-head CI"
    fi
    override_hint=" (task worker FM_TASK_ID=$worker_id cannot override locally)"
  elif [ "${FM_TEST_ALLOW_LOCAL_SWEEP:-0}" = 1 ]; then
    return 0
  fi
  case "${MODE:-}" in
    all|changed|family|lane|proven-isolated)
      die "refused: local broad test sweep (--$MODE, $script_count script(s)) is disabled outside CI because exact-head CI is the regression evidence; run only targeted scripts (bash bin/fm-test-run.sh tests/<subject>.test.sh), inspect with --list --$MODE, or push for CI$override_hint"
      ;;
    scripts)
      local explicit_count=${EXPLICIT_SCRIPT_COUNT:-$script_count}
      if [ "$explicit_count" -gt 8 ]; then
        die "refused: local broad test sweep ($explicit_count explicit script(s)) is disabled outside CI because exact-head CI is the regression evidence; run only targeted touched scripts (<=8 per invocation) or push for CI$override_hint"
      fi
      ;;
  esac
}

cpu_count() {
  local n
  n=$(getconf _NPROCESSORS_ONLN 2>/dev/null || sysctl -n hw.ncpu 2>/dev/null || echo 1)
  case "$n" in
    ''|*[!0-9]*) n=1 ;;
  esac
  [ "$n" -ge 1 ] || n=1
  printf '%s\n' "$n"
}

# Primary family for one tests/*.test.sh basename. Unmapped scripts are
# unclassified so new tests are still runnable and visible in summaries.
#
# `standalone` is the residual family: scripts that belong to no subsystem
# family above but each own their own surface. Its membership is enumerated
# rather than inherited from the `*)` catch-all precisely because the catch-all
# also swallows every test nobody has classified yet. Keeping the two separate
# is what lets `standalone` carry a concurrent proof while a brand-new test
# lands in `unclassified` and stays serial until someone proves it.
MANIFEST_DIR_REL="tests/manifests"
FAMILY_INDEX_LOADED=0
FAMILY_KEY=""

family_index_key() {
  local s=${1//_/_5f}
  s=${s//-/_2d}
  s=${s//./_2e}
  case "$s" in
    ''|*[!A-Za-z0-9_]*) FAMILY_KEY=""; return 1 ;;
  esac
  FAMILY_KEY="FM_FAM_$s"
}

load_family_index() {
  [ "$FAMILY_INDEX_LOADED" -eq 1 ] && return 0
  FAMILY_INDEX_LOADED=1
  local fam_dir="$ROOT/$MANIFEST_DIR_REL/families" f base fam
  local -a files=()
  if [ -d "$fam_dir" ]; then
    for f in "$fam_dir"/*.tests; do
      [ -f "$f" ] || continue
      files+=("$f")
    done
  fi
  if [ "${#files[@]}" -gt 0 ]; then
    while IFS=$'\t' read -r base fam; do
      [ -n "$base" ] && [ -n "$fam" ] || continue
      family_index_key "$base" || continue
      printf -v "$FAMILY_KEY" '%s' "$fam"
    done < <(awk '
      !/^[[:space:]]*#/ && NF {
        f = FILENAME
        sub(/^.*\//, "", f)
        sub(/\.tests$/, "", f)
        print $1 "\t" f
      }
    ' "${files[@]}")
  fi
}

family_for_basename() {
  load_family_index
  if family_index_key "$1"; then
    printf '%s\n' "${!FAMILY_KEY:-unclassified}"
  else
    printf '%s\n' unclassified
  fi
}

# Preload once in the parent shell so every $(family_for_basename ...) subshell
# inherits the populated index with zero forks.
load_family_index

expected_gate_skip_for_family() {
  case "$1" in
    real-herdr-gated) printf '%s\n' herdr ;;
    live-harness-optin) printf '%s\n' live-capability ;;
    cmux|zellij|orca) printf '%s\n' optional-binary ;;
    snapshot-bearings) printf '%s\n' optional-binary ;;
    real-treehouse) printf '%s\n' optional-binary ;;
    *) printf '%s\n' none ;;
  esac
}

list_known_families() {
  cat <<'EOF'
pure-contract-unit
watcher-wake-lock
real-herdr-gated
secondmate
session-bootstrap
live-harness-optin
backend-dispatch
pr-forge
afk
snapshot-bearings
cmux
zellij
orca
real-treehouse
standalone
unclassified
EOF
}

list_known_lanes() {
  local i
  for ((i=1; i<=PORTABLE_PARALLEL_SHARDS; i++)); do
    printf 'portable-parallel-%s\n' "$i"
  done
  printf '%s\n' portable-family-parallel
  i=1
  while [ "$i" -le "$PORTABLE_FAMILY_PARALLEL_SHARDS" ]; do
    printf 'portable-family-parallel-%sof%s\n' "$i" "$PORTABLE_FAMILY_PARALLEL_SHARDS"
    i=$((i + 1))
  done
  printf '%s\n' portable-serial
  i=1
  while [ "$i" -le "$PORTABLE_SERIAL_SHARDS" ]; do
    printf 'portable-serial-%sof%s\n' "$i" "$PORTABLE_SERIAL_SHARDS"
    i=$((i + 1))
  done
  printf '%s\n' real-herdr-gated
  i=1
  while [ "$i" -le "$REAL_HERDR_SHARDS" ]; do
    printf 'real-herdr-gated-%sof%s\n' "$i" "$REAL_HERDR_SHARDS"
    i=$((i + 1))
  done
}

# Exact proven-isolated candidate set (same paths as
# bin/fm-test-isolation-proof.sh --list). Do not expand without a new concurrent
# isolation proof archive.
list_proven_isolated() {
  cat <<'EOF'
tests/fm-arm-pretool-check.test.sh
tests/fm-backend-herdr.test.sh
tests/fm-brief.test.sh
tests/fm-captain-hold-archive.test.sh
tests/fm-captain-hold-cleanup.test.sh
tests/fm-captain-hold-keyed-answers.test.sh
tests/fm-captain-hold-lifecycle.test.sh
tests/fm-captain-hold-reconcile.test.sh
tests/fm-captain-hold-sweep.test.sh
tests/fm-composer-ghost.test.sh
tests/fm-composer-lib.test.sh
tests/fm-crew-state.test.sh
tests/fm-ensure-agents-md.test.sh
tests/fm-grok-harness.test.sh
tests/fm-herdr-lab.test.sh
tests/fm-lint-policy.test.sh
tests/fm-lint-report.test.sh
tests/fm-lint-slots.test.sh
tests/fm-lint.test.sh
tests/fm-pi-primary-types.test.sh
tests/fm-pr-merge.test.sh
tests/fm-review-diff.test.sh
tests/fm-send-popup-settle.test.sh
tests/fm-send-settle.test.sh
tests/fm-send-strict.test.sh
tests/fm-spawn-batch.test.sh
tests/fm-supervision-instructions.test.sh
tests/fm-test-run.test.sh
tests/fm-tmux-submit-busy.test.sh
tests/fm-transition-lib.test.sh
tests/fm-x-mode.test.sh
EOF
}

# Per-script three-abreast hints as "<path> <ms>" rows for portable parallel
# lanes. See docs/fm-test-portable-shards.md for refresh instructions.
weight_hints_file() {
  printf '%s/%s/weight-hints.tsv\n' "$ROOT" "$MANIFEST_DIR_REL"
}

read_weight_hints() {
  local lane=$1 f
  f=$(weight_hints_file)
  [ -f "$f" ] || return 0
  awk -F '\t' -v lane="$lane" '!/^[[:space:]]*#/ && NF >= 3 && $1 == lane { print $2, $3 }' "$f"
}

portable_parallel_weight_hints() {
  read_weight_hints portable-parallel
}

# Sum the hints above for the scripts read on stdin, and report how many of
# them had no hint at all, as "<summed_ms> <unhinted_count>".
portable_parallel_lane_weight() {
  awk '
    !members { if (NF) { hint[$1] = $2 } ; next }
    NF {
      if ($1 in hint) { total += hint[$1] } else { unhinted++ }
    }
    END { printf "%d %d\n", total + 0, unhinted + 0 }
  ' <(portable_parallel_weight_hints) members=1 -
}

list_portable_parallel_candidates() {
  local script proven
  proven=$(list_proven_isolated) || return 1
  while IFS= read -r script; do
    [ "$script" = "$PORTABLE_SERIAL_ONLY_TEST" ] || printf '%s\n' "$script" || return 1
  done <<<"$proven"
}

portable_parallel_assignments() {
  # Give shard 1 the group containing the Pi/TypeScript prerequisite consumer.
  balanced_script_shards "$PORTABLE_PARALLEL_SHARDS" portable_parallel_weight_hints \
    list_portable_parallel_candidates tests/fm-pi-primary-types.test.sh
}

# Families whose scripts are proven safe to run concurrently WITH EACH OTHER
# under the bounded scheduler. Deliberately separate from the proven-isolated
# set whose eligible members form the portable parallel shard union.
# These families form the tests-portable-family-parallel CI
# lane, which runs them with --jobs 3, and also gain concurrency locally.
#
# Membership is empirical, never assumed:
# `bin/fm-test-isolation-proof.sh --pool <family> --jobs 4` is the owner of the
# proof, and docs/fm-test-isolation-proof.md records the dated result.
list_concurrent_safe_families() {
  cat <<'EOF'
watcher-wake-lock
pure-contract-unit
pr-forge
secondmate
session-bootstrap
standalone
EOF
}

# Exact whole-line membership of <want> in the newline-separated <list>, with no
# process substitution. macOS /bin/bash 3.2 loses lines from later reads once one
# long-lived shell has run enough per-item "while read ... done < <(cmd)" loops
# (see list_portable_serial), so per-item membership tests must not use them.
list_has_line() {
  local want=$1 list=$2
  case $'\n'"$list"$'\n' in
    *$'\n'"$want"$'\n'*) return 0 ;;
  esac
  return 1
}

family_is_concurrent_safe() {
  list_has_line "$1" "$(list_concurrent_safe_families)"
}

concurrent_safe_family_jobs_max() {
  case "$1" in
    watcher-wake-lock|pure-contract-unit|pr-forge) printf '4\n' ;;
    secondmate|session-bootstrap|standalone) printf '4\n' ;;
    *) printf '1\n' ;;
  esac
}

# A script may run under --jobs when it is individually proven isolated or is
# an exact repository member of a family carrying a recorded concurrent proof.
script_allows_concurrency() {
  local s=$1 family
  is_proven_isolated_script "$s" && return 0
  family=$(family_for_basename "$(basename "$s")")
  family_is_concurrent_safe "$family" || return 1
  list_has_line "$s" "$(all_repo_tests)"
}

is_proven_isolated_script() {
  list_has_line "$1" "$(list_proven_isolated)"
}

# Concurrent-safe family remainder: every tests/*.test.sh that is not in the
# proven-isolated set and not real-herdr-gated, whose family carries a recorded
# concurrent proof (list_concurrent_safe_families).
list_portable_family_parallel_with_family() {
  local s base fam proven_set safe_fams all
  proven_set=$(list_proven_isolated)
  safe_fams=$(list_concurrent_safe_families)
  all=$(all_repo_tests) || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    base=${s##*/}
    fam=$(family_for_basename "$base")
    if [ "$fam" = "real-herdr-gated" ]; then
      continue
    fi
    if list_has_line "$s" "$proven_set"; then
      continue
    fi
    if ! list_has_line "$fam" "$safe_fams"; then
      continue
    fi
    printf '%s\t%s\n' "$fam" "$s" || return 1
  done <<<"$all"
}

list_portable_family_parallel() {
  list_portable_family_parallel_with_family | cut -f2-
}

# The portable serial remainder: keep the individually oversized proven
# suite in a serial job, plus every test not already assigned to a portable
# parallel, concurrent-safe family, or real-Herdr lane.
list_portable_serial() {
  local s base fam proven_set safe_fams all
  proven_set=$(list_proven_isolated)
  safe_fams=$(list_concurrent_safe_families)
  all=$(all_repo_tests) || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    if [ "$s" = "$PORTABLE_SERIAL_ONLY_TEST" ]; then
      printf '%s\n' "$s" || return 1
      continue
    fi
    base=${s##*/}
    fam=$(family_for_basename "$base")
    if [ "$fam" = "real-herdr-gated" ]; then
      continue
    fi
    if list_has_line "$s" "$proven_set"; then
      continue
    fi
    if list_has_line "$fam" "$safe_fams"; then
      continue
    fi
    printf '%s\n' "$s" || return 1
  done <<<"$all"
}

# Measured portable-serial script durations in milliseconds, from the CI timing
# artifacts recorded in docs/fm-test-portable-shards.md. Each value is the
# slowest successful sample in the referenced complete/partial runs, with the
# exceptions documented there.
# These are balance hints only: the shard
# partition stays complete and disjoint whatever they say, so a stale hint costs
# balance rather than coverage. That doc owns the refresh procedure.
portable_serial_weight_hints() {
  read_weight_hints portable-serial
}

# The portable-serial scripts with no measured hint, one per line. These fall
# back to PORTABLE_SERIAL_DEFAULT_WEIGHT_MS, so they are balanced on a guess
# rather than on evidence; the coverage guard bounds how many there may be.
portable_serial_unhinted() {
  local tmp
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-unhinted.XXXXXX") || return 1
  portable_serial_weight_hints | awk 'NF { print $1 }' | LC_ALL=C sort -u >"$tmp/hinted"
  list_portable_serial | LC_ALL=C sort -u >"$tmp/serial"
  comm -23 "$tmp/serial" "$tmp/hinted"
  rm -rf "$tmp"
}

# Sum serial weights for paths on stdin, including the unmeasured default,
# printing "<sum_ms> <largest_script_ms>".
portable_serial_lane_weight() {
  awk -v fallback="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
    !members { if (NF) { hint[$1] = $2 }; next }
    NF { ms = ($1 in hint) ? hint[$1] : fallback; total += ms; if (ms > max) max = ms }
    END { printf "%d %d\n", total + 0, max + 0 }
  ' <(portable_serial_weight_hints) members=1 -
}

# Bins the portable-parallel makespan model packs for <jobs> concurrent
# scripts: min(<jobs>, PORTABLE_PARALLEL_EFFECTIVE_JOBS), at least one. One owner
# for the packing and for the parallel_effective_jobs the guard reports.
portable_parallel_effective_jobs() {  # <jobs>
  local jobs=$1
  [ "$jobs" -ge 1 ] || jobs=1
  [ "$jobs" -le "$PORTABLE_PARALLEL_EFFECTIVE_JOBS" ] || jobs=$PORTABLE_PARALLEL_EFFECTIVE_JOBS
  printf '%s\n' "$jobs"
}

# Longest-processing-time makespan for one portable-parallel lane packed into
# <bins> bins, printing "<makespan_ms> <scripts>". The selection arrives on stdin
# and the hints come from portable_parallel_weight_hints, so the model moves with
# the same weights the lanes are composed from. A lane runs its scripts
# independently, but they share the runner's CPU, which is why the model packs
# the hinted work over <bins> bins rather than adding it up. Callers pass the
# count from portable_parallel_effective_jobs.
portable_parallel_lane_makespan() {  # <bins>
  local jobs=$1
  awk -v jobs="$jobs" -v def="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
    !members { if (NF) { hint[$1] = $2 }; next }
    NF { v[++n] = ($1 in hint) ? hint[$1] : def }
    END {
      if (jobs < 1) jobs = 1
      for (i = 2; i <= n; i++) {
        key = v[i]; j = i - 1
        while (j > 0 && v[j] < key) { v[j + 1] = v[j]; j-- }
        v[j + 1] = key
      }
      for (i = 1; i <= n; i++) {
        target = 1
        for (b = 2; b <= jobs; b++) if (bin[b] < bin[target]) target = b
        bin[target] += v[i]
      }
      makespan = 0
      for (b = 1; b <= jobs; b++) if (bin[b] > makespan) makespan = bin[b]
      printf "%d %d\n", makespan, n
    }
  ' <(portable_parallel_weight_hints) members=1 -
}

# The weight a selected script is started by, longest first. One owner for
# --list-scheduled and the concurrent scheduler: portable-parallel lanes use
# parallel hints, portable-family-parallel lanes use family-parallel hints, and
# every other selection uses serial weights.
scheduled_weight_for() {
  case "$MODE:$LANE" in
    lane:portable-parallel-*) portable_parallel_weight_for "$1" ;;
    lane:portable-family-parallel|lane:portable-family-parallel-*) portable_family_parallel_weight_for "$1" ;;
    *) portable_serial_weight_for "$1" ;;
  esac
}

portable_parallel_weight_for() {
  local want=$1 ms
  ms=$(portable_parallel_weight_hints | awk -v want="$want" '$1 == want { print $2; exit }')
  if [ -n "$ms" ]; then
    printf '%s\n' "$ms"
    return 0
  fi
  portable_serial_weight_for "$want"
}

portable_serial_weight_for() {
  local want=$1
  portable_serial_weight_hints | awk -v want="$want" -v def="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
    $1 == want { print $2; found = 1; exit }
    END { if (!found) print def }
  '
}

# Measured portable-family-parallel three-abreast script durations (ms) from
# green run 46192544400 fm-test-timing-aggregate.json, with the unmeasured
# exceptions documented in docs/fm-test-portable-shards.md. Used to balance and
# schedule portable-family-parallel-<k>of<n> shards at --jobs 3.
portable_family_parallel_weight_hints() {
  read_weight_hints portable-family-parallel
}

portable_family_parallel_weight_for() {
  local want=$1 ms
  ms=$(portable_family_parallel_weight_hints | awk -v want="$want" '$1 == want { print $2; exit }')
  if [ -n "$ms" ]; then
    printf '%s\n' "$ms"
    return 0
  fi
  portable_serial_weight_for "$want"
}

# Measured real-Herdr suite durations (ms) from green run 46192544400
# fm-test-timing-herdr-{1,2,3}.json.
real_herdr_weight_hints() {
  read_weight_hints real-herdr
}

# Family-pure slice allocation for portable-family-parallel shards. Because
# run_scripts executes distinct families in separate concurrent phases, mixing
# several families on one shard serializes them behind per-family barriers.
# When PORTABLE_FAMILY_PARALLEL_SHARDS >= number of non-empty families, each
# family gets one or more dedicated shards proportional to its measured
# three-abreast weight, and its scripts are LPT-packed across those shards.
# Falls back to whole-family LPT when fewer shards than families are configured.
portable_family_parallel_assignments() (
  set -o pipefail
  { portable_family_parallel_weight_hints || return 1; printf '%s\n' '--' || return 1; portable_serial_weight_hints || return 1; printf '%s\n' '--' || return 1; list_portable_family_parallel_with_family; } \
    | LC_ALL=C awk -F '\t' -v def="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" -v shards="$PORTABLE_FAMILY_PARALLEL_SHARDS" '
        BEGIN { def = def + 0; shards = shards + 0 }
        $0 == "--" { section++; next }
        section < 2 {
          split($0, a, /[ \t]+/)
          if (a[1] != "" && !(a[1] in w)) w[a[1]] = a[2] + 0
          next
        }
        NF >= 2 {
          fam = $1; path = $2
          wt = (path in w) ? w[path] : def
          n++
          s_fam[n] = fam; s_path[n] = path; s_w[n] = wt
          if (!(fam in f_seen)) {
            f_seen[fam] = 1; nf++; f_name[nf] = fam
          }
          f_sum[fam] += wt
          f_cnt[fam]++
        }
        END {
          if (n == 0) exit 0
          # Sort families by (-f_sum, f_name)
          for (i = 2; i <= nf; i++) {
            kf = f_name[i]; j = i - 1
            while (j > 0 && (f_sum[f_name[j]] < f_sum[kf] || (f_sum[f_name[j]] == f_sum[kf] && f_name[j] > kf))) {
              f_name[j + 1] = f_name[j]; j--
            }
            f_name[j + 1] = kf
          }
          # Sort scripts by (-s_w, s_path)
          for (i = 2; i <= n; i++) {
            kw = s_w[i]; kp = s_path[i]; kf = s_fam[i]; j = i - 1
            while (j > 0 && (s_w[j] < kw || (s_w[j] == kw && s_path[j] > kp))) {
              s_w[j + 1] = s_w[j]; s_path[j + 1] = s_path[j]; s_fam[j + 1] = s_fam[j]; j--
            }
            s_w[j + 1] = kw; s_path[j + 1] = kp; s_fam[j + 1] = kf
          }
          if (shards >= nf) {
            used = nf
            for (f = 1; f <= nf; f++) alloc[f_name[f]] = 1
            while (used < shards) {
              best_f = ""; best_avg = -1
              for (f = 1; f <= nf; f++) {
                fn = f_name[f]
                if (alloc[fn] >= f_cnt[fn]) continue
                avg = f_sum[fn] / alloc[fn]
                if (best_f == "" || avg > best_avg) {
                  best_f = fn; best_avg = avg
                }
              }
              if (best_f == "") break
              alloc[best_f]++
              used++
            }
            offset = 0
            for (f = 1; f <= nf; f++) {
              fn = f_name[f]; k = alloc[fn]
              for (b = 1; b <= k; b++) { loads[b] = 0; counts[b] = 0 }
              for (i = 1; i <= n; i++) {
                if (s_fam[i] != fn) continue
                best = 1
                for (b = 2; b <= k; b++) {
                  if (loads[b] < loads[best] || (loads[b] == loads[best] && counts[b] < counts[best])) best = b
                }
                loads[best] += s_w[i]
                counts[best]++
                printf "%d\t%s\n", offset + best, s_path[i]
              }
              offset += k
            }
          } else {
            for (b = 1; b <= shards; b++) { loads[b] = 0; counts[b] = 0 }
            for (f = 1; f <= nf; f++) {
              fn = f_name[f]; best = 1
              for (b = 2; b <= shards; b++) {
                if (loads[b] < loads[best] || (loads[b] == loads[best] && counts[b] < counts[best])) best = b
              }
              fam_bin[fn] = best
              loads[best] += f_sum[fn]
              counts[best] += f_cnt[fn]
            }
            for (i = 1; i <= n; i++) printf "%d\t%s\n", fam_bin[s_fam[i]], s_path[i]
          }
        }
      '
)

real_herdr_assignments() (
  set -o pipefail
  { real_herdr_weight_hints || return 1; printf '%s\n' '--' || return 1; select_family_list real-herdr-gated; } \
    | awk -v def="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
        $0 == "--" { scripts = 1; next }
        !scripts { if (NF && !($1 in w)) w[$1] = $2; next }
        NF { printf "%s\t%s\n", (($0 in w) ? w[$0] : def), $0 }
      ' \
    | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2 \
    | awk -F '\t' -v shards="$REAL_HERDR_SHARDS" '
        BEGIN { for (i = 1; i <= shards; i++) { loads[i] = 0; counts[i] = 0 } }
        {
          best = 1
          for (i = 2; i <= shards; i++)
            if (loads[i] < loads[best] || (loads[i] == loads[best] && counts[i] < counts[best])) best = i
          loads[best] += $1
          counts[best]++
          printf "%s\t%s\n", best, $2
        }
      '
)

select_family_list() {
  local want=$1 s base fam all
  all=$(all_repo_tests) || return 1
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    base=${s##*/}
    fam=$(family_for_basename "$base")
    if [ "$fam" = "$want" ]; then
      printf '%s\n' "$s"
    fi
  done <<<"$all"
}

parse_sharded_lane_index() {  # <lane> <prefix> <configured-shards>
  local lane=$1 prefix=$2 configured=$3 spec index count
  spec=${lane#"$prefix"}
  index=${spec%%of*}
  count=${spec#*of}
  case "$spec" in
    *of*) ;;
    *) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$index" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$count" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  if [ "$count" -ne "$configured" ]; then
    die "lane '$lane' asks for $count shards but this runner is configured for $configured (see --list-lanes)"
  fi
  if [ "$index" -lt 1 ] || [ "$index" -gt "$configured" ]; then
    die "lane '$lane' shard index is outside 1..$configured (see --list-lanes)"
  fi
  printf '%s\n' "$index"
}

# Longest-first assignment of candidate scripts, printing "<shard>\t<script>".
# Order by descending hint then path. Resolve equal loads by member count,
# then by shard number. An optional affinity only relabels the completed bins.
balanced_script_shards() (
  local shards=$1 hints=$2 candidates=$3 affinity=${4:-}
  # Keep pipeline failures visible without changing the caller's shell options.
  # Bash 3.2 builtin writes to an asynchronous pipe can fail with EINTR; let awk
  # own assignment output and require the complete producer to succeed.
  set -o pipefail
  { "$hints" || return 1; printf '%s\n' '--' || return 1; "$candidates"; } \
    | awk -v def="$PORTABLE_SERIAL_DEFAULT_WEIGHT_MS" '
        $0 == "--" { scripts = 1; next }
        !scripts { if (NF && !($1 in w)) w[$1] = $2; next }
        NF { printf "%s\t%s\n", (($0 in w) ? w[$0] : def), $0 }
      ' \
    | LC_ALL=C sort -t$'\t' -k1,1nr -k2,2 \
    | awk -F '\t' -v shards="$shards" -v affinity="$affinity" '
        BEGIN { for (i = 1; i <= shards; i++) { loads[i] = 0; counts[i] = 0 } }
        {
          best = 1
          for (i = 2; i <= shards; i++)
            if (loads[i] < loads[best] || (loads[i] == loads[best] && counts[i] < counts[best])) best = i
          loads[best] += $1
          counts[best]++
          if (affinity == "") {
            printf "%s\t%s\n", best, $2
          } else {
            assigned[NR] = best
            script[NR] = $2
            if ($2 == affinity) affinity_shard = best
          }
        }
        END {
          if (affinity == "") exit
          if (!affinity_shard) exit 1
          for (i = 1; i <= NR; i++) {
            shard = assigned[i]
            if (shard == affinity_shard) shard = 1
            else if (shard == 1) shard = affinity_shard
            printf "%s\t%s\n", shard, script[i]
          }
        }
      '
)

portable_serial_assignments() {
  balanced_script_shards "$PORTABLE_SERIAL_SHARDS" portable_serial_weight_hints list_portable_serial
}

# Parse "<k>of<n>" from a portable-serial shard lane and echo <k>, refusing when
# <n> disagrees with this script's configured count so a CI matrix built for a
# different shard count fails loudly instead of dropping tests.
portable_serial_shard_index() {
  local lane=$1 spec index count
  spec=${lane#portable-serial-}
  index=${spec%%of*}
  count=${spec#*of}
  case "$spec" in
    *of*) ;;
    *) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$index" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  case "$count" in
    ''|*[!0-9]*) die "unknown lane '$lane' (see --list-lanes)" ;;
  esac
  if [ "$count" -ne "$PORTABLE_SERIAL_SHARDS" ]; then
    die "lane '$lane' asks for $count portable serial shards but this runner is configured for $PORTABLE_SERIAL_SHARDS (see --list-lanes)"
  fi
  if [ "$index" -lt 1 ] || [ "$index" -gt "$PORTABLE_SERIAL_SHARDS" ]; then
    die "lane '$lane' shard index is outside 1..$PORTABLE_SERIAL_SHARDS (see --list-lanes)"
  fi
  printf '%s\n' "$index"
}

select_proven_isolated() {
  local s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    add_script "$s"
  done < <(list_proven_isolated)
}

select_lane() {
  local want=$1 s shard idx assignments found=0
  case "$want" in
    portable-parallel-*)
      shard=${want#portable-parallel-}
      case "$shard" in
        ''|0*|*[!0-9]*) die "unknown lane '$want' (see --list-lanes)" ;;
      esac
      [ "$shard" -le "$PORTABLE_PARALLEL_SHARDS" ] ||
        die "unknown lane '$want' (see --list-lanes)"
      assignments=$(portable_parallel_assignments) ||
        die "could not generate complete portable parallel shard assignments"
      while IFS=$'\t' read -r idx s; do
        [ "$idx" = "$shard" ] || continue
        add_script "$s"
        found=1
      done <<<"$assignments"
      ;;
    portable-family-parallel)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_family_parallel)
      ;;
    portable-family-parallel-*)
      shard=$(parse_sharded_lane_index "$want" "portable-family-parallel-" "$PORTABLE_FAMILY_PARALLEL_SHARDS")
      assignments=$(portable_family_parallel_assignments) \
        || die "could not generate complete portable family-parallel shard assignments"
      while IFS=$'\t' read -r idx s; do
        [ -n "$s" ] || continue
        if [ "$idx" = "$shard" ]; then
          add_script "$s"
          found=1
        fi
      done <<<"$assignments"
      ;;
    portable-serial)
      while IFS= read -r s; do
        [ -n "$s" ] || continue
        add_script "$s"
        found=1
      done < <(list_portable_serial)
      ;;
    portable-serial-*)
      # One separate-runner shard of the same remainder, still serial in itself.
      shard=$(portable_serial_shard_index "$want")
      assignments=$(portable_serial_assignments) \
        || die "could not generate complete portable serial shard assignments"
      while IFS=$'\t' read -r idx s; do
        [ -n "$s" ] || continue
        if [ "$idx" = "$shard" ]; then
          add_script "$s"
          found=1
        fi
      done <<<"$assignments"
      ;;
    real-herdr-gated)
      select_family real-herdr-gated
      found=1
      ;;
    real-herdr-gated-*)
      shard=$(parse_sharded_lane_index "$want" "real-herdr-gated-" "$REAL_HERDR_SHARDS")
      assignments=$(real_herdr_assignments) \
        || die "could not generate complete real-herdr-gated shard assignments"
      while IFS=$'\t' read -r idx s; do
        [ -n "$s" ] || continue
        if [ "$idx" = "$shard" ]; then
          add_script "$s"
          found=1
        fi
      done <<<"$assignments"
      ;;
    *)
      die "unknown lane '$want' (see --list-lanes)"
      ;;
  esac
  [ "$found" -eq 1 ] || die "lane '$want' selected no tests"
}

validate_test_manifests() {
  local fam_dir="$ROOT/$MANIFEST_DIR_REL/families" hints_file
  local f fam known bad=0 dups row
  hints_file=$(weight_hints_file)
  if [ ! -f "$hints_file" ]; then
    log "coverage guard: missing weight hints manifest: $hints_file"
    return 1
  fi
  if [ ! -d "$fam_dir" ]; then
    log "coverage guard: missing family manifest directory: $fam_dir"
    return 1
  fi
  known=$(list_known_families)
  local -a test_files=()
  for f in "$fam_dir"/*.tests; do
    [ -f "$f" ] || continue
    test_files+=("$f")
    fam=$(basename "$f" .tests)
    if ! grep -Fxq "$fam" <<<"$known"; then
      log "coverage guard: unknown family manifest: $f"
      bad=1
    fi
  done
  while IFS= read -r fam; do
    [ "$fam" = unclassified ] && continue
    if [ ! -f "$fam_dir/$fam.tests" ]; then
      log "coverage guard: missing family manifest: $fam_dir/$fam.tests"
      bad=1
    fi
  done <<<"$known"
  [ "${#test_files[@]}" -gt 0 ] || return 1
  if ! awk '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    $0 !~ /^[A-Za-z0-9._-]+\.test\.sh$/ { print FILENAME ": " $0 > "/dev/stderr"; bad = 1 }
    END { exit bad }
  ' "${test_files[@]}"; then
    log "coverage guard: family manifest rows must each be exactly one test basename"
    bad=1
  fi
  while IFS= read -r row; do
    if [ ! -f "$ROOT/tests/$row" ]; then
      log "coverage guard: family manifest names a missing test: $row"
      bad=1
    fi
  done < <(awk '!/^[[:space:]]*#/ && NF { print $1 }' "${test_files[@]}")
  dups=$(awk '!/^[[:space:]]*#/ && NF { print $1 }' "${test_files[@]}" | LC_ALL=C sort | uniq -d)
  if [ -n "$dups" ]; then
    log "coverage guard: duplicate test entries across family manifests:"
    printf '%s\n' "$dups" >&2
    bad=1
  fi
  for f in "$fam_dir"/*.paths; do
    [ -f "$f" ] || continue
    if ! grep -Fxq "$(basename "$f" .paths)" <<<"$known"; then
      log "coverage guard: unknown family path-rule manifest: $f"
      bad=1
    fi
    while IFS= read -r row || [ -n "$row" ]; do
      case "$row" in
        ''|'#'*) continue ;;
      esac
      if ! path_rule_is_valid "$row"; then
        log "coverage guard: invalid path rule in $f: $row"
        bad=1
      fi
    done <"$f"
  done
  if ! awk -F '\t' '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ { next }
    NF != 3 { print "bad column count on line " NR > "/dev/stderr"; exit 1 }
    $1 != "portable-parallel" && $1 != "portable-serial" && $1 != "portable-family-parallel" && $1 != "real-herdr" {
      print "unknown lane " $1 " on line " NR > "/dev/stderr"; exit 1
    }
    $2 !~ /^tests\/[A-Za-z0-9._-]+\.test\.sh$/ { print "invalid script " $2 " on line " NR > "/dev/stderr"; exit 1 }
    $3 !~ /^[1-9][0-9]*$/ { print "invalid duration " $3 " on line " NR > "/dev/stderr"; exit 1 }
    seen[$1 FS $2]++ { print "duplicate " $1 " row for " $2 " on line " NR > "/dev/stderr"; exit 1 }
  ' "$hints_file"; then
    log "coverage guard: malformed weight hints manifest: $hints_file"
    bad=1
  fi
  [ "$bad" -eq 0 ]
}

run_coverage_guard() {
  validate_test_manifests || return 1
  local tmp missing extra a b shard unhinted serial_total serial_ms serial_max_ms=0
  local serial_largest_ms serial_indivisible_ms=0 serial_over=
  local parallel_ms parallel_unhinted=0 shard_unhinted parallel_min_ms parallel_max_ms=0 parallel_imbalance_ms
  local shard_makespan_ms parallel_makespan_ms=0 parallel_effective_jobs
  local -a saved_scripts=()
  tmp=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-coverage.XXXXXX")

  all_repo_tests | LC_ALL=C sort -u >"$tmp/all"
  list_proven_isolated | LC_ALL=C sort -u >"$tmp/proven"
  list_portable_parallel_candidates | LC_ALL=C sort -u >"$tmp/parallel_candidates"
  if ! portable_parallel_assignments >"$tmp/parallel_assignments"; then
    log "coverage guard: could not generate complete portable parallel shard assignments"
    rm -rf "$tmp"
    return 1
  fi
  : >"$tmp/parallel_shards_raw"
  for ((shard=1; shard<=PORTABLE_PARALLEL_SHARDS; shard++)); do
    awk -F '\t' -v shard="$shard" '$1 == shard { print $2 }' "$tmp/parallel_assignments" >"$tmp/parallel_$shard"
    if [ ! -s "$tmp/parallel_$shard" ]; then
      log "coverage guard: portable parallel shard $shard is empty"
      rm -rf "$tmp"
      return 1
    fi
    cat "$tmp/parallel_$shard" >>"$tmp/parallel_shards_raw"
  done

  LC_ALL=C sort "$tmp/parallel_shards_raw" | uniq -d >"$tmp/shard_dups"
  if [ -s "$tmp/shard_dups" ]; then
    log "coverage guard: portable parallel shards share scripts:"
    cat "$tmp/shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/parallel_shards_raw" >"$tmp/shards_union"
  missing=$(comm -23 "$tmp/parallel_candidates" "$tmp/shards_union" || true)
  extra=$(comm -13 "$tmp/parallel_candidates" "$tmp/shards_union" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: portable shards must equal the eligible proven-isolated set"
    [ -z "$missing" ] || { log "missing from shards:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond proven:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  # Family-parallel, serial (whole lane and each CI shard), and Herdr shards
  # without disturbing a caller's selection.
  saved_scripts=("${SCRIPTS[@]+"${SCRIPTS[@]}"}")
  SCRIPTS=()
  select_lane portable-family-parallel
  printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | LC_ALL=C sort -u >"$tmp/family_parallel"
  : >"$tmp/family_parallel_shards_raw"
  shard=1
  while [ "$shard" -le "$PORTABLE_FAMILY_PARALLEL_SHARDS" ]; do
    SCRIPTS=()
    select_lane "portable-family-parallel-${shard}of${PORTABLE_FAMILY_PARALLEL_SHARDS}"
    if [ "${#SCRIPTS[@]}" -eq 0 ]; then
      log "coverage guard: portable family-parallel shard $shard of $PORTABLE_FAMILY_PARALLEL_SHARDS is empty"
      SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")
      rm -rf "$tmp"
      return 1
    fi
    printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" >>"$tmp/family_parallel_shards_raw"
    shard=$((shard + 1))
  done

  SCRIPTS=()
  select_lane portable-serial
  printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | LC_ALL=C sort -u >"$tmp/serial"
  : >"$tmp/serial_shards_raw"
  shard=1
  while [ "$shard" -le "$PORTABLE_SERIAL_SHARDS" ]; do
    SCRIPTS=()
    select_lane "portable-serial-${shard}of${PORTABLE_SERIAL_SHARDS}"
    if [ "${#SCRIPTS[@]}" -eq 0 ]; then
      log "coverage guard: portable serial shard $shard of $PORTABLE_SERIAL_SHARDS is empty"
      SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")
      rm -rf "$tmp"
      return 1
    fi
    printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" >>"$tmp/serial_shards_raw"
    read -r serial_ms serial_largest_ms <<<"$(printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | portable_serial_lane_weight)"
    [ "$serial_ms" -le "$serial_max_ms" ] || serial_max_ms=$serial_ms
    [ "$serial_largest_ms" -le "$serial_indivisible_ms" ] || serial_indivisible_ms=$serial_largest_ms
    # Only this shard's own largest script may carry it past the target.
    if [ -z "$serial_over" ] && [ "$serial_ms" -gt "$PORTABLE_SERIAL_MAX_WEIGHT_MS" ] \
      && [ "$serial_ms" -gt "$serial_largest_ms" ]; then
      serial_over="shard $shard of $PORTABLE_SERIAL_SHARDS packs ${serial_ms}ms above the ${PORTABLE_SERIAL_MAX_WEIGHT_MS}ms target and beyond its own largest script (${serial_largest_ms}ms)"
    fi
    shard=$((shard + 1))
  done
  SCRIPTS=()
  select_family real-herdr-gated
  printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" | LC_ALL=C sort -u >"$tmp/herdr"
  : >"$tmp/herdr_shards_raw"
  shard=1
  while [ "$shard" -le "$REAL_HERDR_SHARDS" ]; do
    SCRIPTS=()
    select_lane "real-herdr-gated-${shard}of${REAL_HERDR_SHARDS}"
    if [ "${#SCRIPTS[@]}" -eq 0 ]; then
      log "coverage guard: real-herdr-gated shard $shard of $REAL_HERDR_SHARDS is empty"
      SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")
      rm -rf "$tmp"
      return 1
    fi
    printf '%s\n' "${SCRIPTS[@]+"${SCRIPTS[@]}"}" >>"$tmp/herdr_shards_raw"
    shard=$((shard + 1))
  done
  SCRIPTS=("${saved_scripts[@]+"${saved_scripts[@]}"}")

  LC_ALL=C sort "$tmp/family_parallel_shards_raw" | uniq -d >"$tmp/family_parallel_shard_dups"
  if [ -s "$tmp/family_parallel_shard_dups" ]; then
    log "coverage guard: portable family-parallel shards share scripts:"
    cat "$tmp/family_parallel_shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/family_parallel_shards_raw" >"$tmp/family_parallel_shards"
  missing=$(comm -23 "$tmp/family_parallel" "$tmp/family_parallel_shards" || true)
  extra=$(comm -13 "$tmp/family_parallel" "$tmp/family_parallel_shards" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: portable family-parallel shards must equal the portable family-parallel lane"
    rm -rf "$tmp"
    return 1
  fi

  LC_ALL=C sort "$tmp/herdr_shards_raw" | uniq -d >"$tmp/herdr_shard_dups"
  if [ -s "$tmp/herdr_shard_dups" ]; then
    log "coverage guard: real-herdr-gated shards share scripts:"
    cat "$tmp/herdr_shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/herdr_shards_raw" >"$tmp/herdr_shards"
  missing=$(comm -23 "$tmp/herdr" "$tmp/herdr_shards" || true)
  extra=$(comm -13 "$tmp/herdr" "$tmp/herdr_shards" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: real-herdr-gated shards must equal the real-herdr-gated family"
    rm -rf "$tmp"
    return 1
  fi

  # Every serial script runs in exactly one CI shard: no duplicate work across
  # runners, and no script silently left out of the required lane.
  LC_ALL=C sort "$tmp/serial_shards_raw" | uniq -d >"$tmp/serial_shard_dups"
  if [ -s "$tmp/serial_shard_dups" ]; then
    log "coverage guard: portable serial shards share scripts:"
    cat "$tmp/serial_shard_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/serial_shards_raw" >"$tmp/serial_shards"
  missing=$(comm -23 "$tmp/serial" "$tmp/serial_shards" || true)
  extra=$(comm -13 "$tmp/serial" "$tmp/serial_shards" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: portable serial shards must equal the portable serial lane"
    [ -z "$missing" ] || { log "missing from serial shards:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond serial lane:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  for pair in "shards_union:family_parallel" "shards_union:serial" "shards_union:herdr" \
              "family_parallel:serial" "family_parallel:herdr" "serial:herdr"; do
    a=${pair%%:*}
    b=${pair#*:}
    comm -12 "$tmp/$a" "$tmp/$b" >"$tmp/overlap"
    if [ -s "$tmp/overlap" ]; then
      log "coverage guard: overlap between $a and $b:"
      cat "$tmp/overlap" >&2
      rm -rf "$tmp"
      return 1
    fi
  done

  cat "$tmp/shards_union" "$tmp/family_parallel" "$tmp/serial" "$tmp/herdr" | LC_ALL=C sort >"$tmp/union_raw"
  uniq -d "$tmp/union_raw" >"$tmp/union_dups"
  if [ -s "$tmp/union_dups" ]; then
    log "coverage guard: duplicate scripts across lanes:"
    cat "$tmp/union_dups" >&2
    rm -rf "$tmp"
    return 1
  fi
  LC_ALL=C sort -u "$tmp/union_raw" >"$tmp/union"
  missing=$(comm -23 "$tmp/all" "$tmp/union" || true)
  extra=$(comm -13 "$tmp/all" "$tmp/union" || true)
  if [ -n "$missing" ] || [ -n "$extra" ]; then
    log "coverage guard: union of portable shards + portable serial + Herdr must equal tests/*.test.sh"
    [ -z "$missing" ] || { log "missing from union:"; printf '%s\n' "$missing" >&2; }
    [ -z "$extra" ] || { log "extra beyond inventory:"; printf '%s\n' "$extra" >&2; }
    rm -rf "$tmp"
    return 1
  fi

  # Hint drift is what makes a balanced-looking partition run unbalanced: the
  # shards are packed from hints, so every unmeasured script is balanced on a
  # guess and enough of them let one shard reach its CI job cap while another
  # runner sits idle. Bound the unmeasured share here rather than waiting for a
  # shard to time out.
  portable_serial_unhinted >"$tmp/unhinted"
  unhinted=$(wc -l <"$tmp/unhinted" | tr -d ' ')
  serial_total=$(wc -l <"$tmp/serial" | tr -d ' ')
  if [ "$serial_total" -gt 0 ] &&
    [ "$((unhinted * 100))" -gt "$((serial_total * PORTABLE_SERIAL_MAX_UNHINTED_PERCENT))" ]; then
    log "coverage guard: $unhinted of $serial_total portable serial scripts have no measured duration hint (max ${PORTABLE_SERIAL_MAX_UNHINTED_PERCENT}%)"
    log "refresh the hints from a green run's timing artifacts: docs/fm-test-portable-shards.md"
    cat "$tmp/unhinted" >&2
    rm -rf "$tmp"
    return 1
  fi

  if [ -n "$serial_over" ]; then
    log "coverage guard: portable serial $serial_over, so the excess is packing"
    log "refresh CI hints and rebalance or add shards; do not raise the job timeout: docs/fm-test-portable-shards.md"
    rm -rf "$tmp"
    return 1
  fi

  if [ -x "$ROOT/bin/fm-test-isolation-proof.sh" ]; then
    "$ROOT/bin/fm-test-isolation-proof.sh" --list | LC_ALL=C sort -u >"$tmp/proof_list"
    if ! cmp -s "$tmp/proven" "$tmp/proof_list"; then
      log "coverage guard: embedded proven-isolated set diverges from bin/fm-test-isolation-proof.sh --list"
      comm -3 "$tmp/proven" "$tmp/proof_list" >&2 || true
      rm -rf "$tmp"
      return 1
    fi
  fi

  # Keep these estimates derived from the membership and hint owners; see the
  # header for the distinction between packed weights and measured job time.
  parallel_effective_jobs=$(portable_parallel_effective_jobs "$PORTABLE_PARALLEL_JOBS")
  for ((shard=1; shard<=PORTABLE_PARALLEL_SHARDS; shard++)); do
    read -r parallel_ms shard_unhinted <<<"$(portable_parallel_lane_weight <"$tmp/parallel_$shard")"
    read -r shard_makespan_ms _ <<<"$(portable_parallel_lane_makespan "$parallel_effective_jobs" <"$tmp/parallel_$shard")"
    parallel_unhinted=$((parallel_unhinted + shard_unhinted))
    if [ "$shard" -eq 1 ] || [ "$parallel_ms" -lt "$parallel_min_ms" ]; then
      parallel_min_ms=$parallel_ms
    fi
    [ "$parallel_ms" -le "$parallel_max_ms" ] || parallel_max_ms=$parallel_ms
    [ "$shard_makespan_ms" -le "$parallel_makespan_ms" ] || parallel_makespan_ms=$shard_makespan_ms
  done
  parallel_imbalance_ms=$((parallel_max_ms - parallel_min_ms))
  if [ "$parallel_unhinted" -gt 0 ]; then
    log "coverage guard: $parallel_unhinted portable parallel members have no portable-parallel hint, so the lanes are packed on a guess"
    rm -rf "$tmp"
    return 1
  fi
  if [ "$((parallel_imbalance_ms * 20))" -gt "$parallel_max_ms" ]; then
    log "coverage guard: portable parallel lanes differ by ${parallel_imbalance_ms}ms against a ${parallel_max_ms}ms worst lane, more than 5%"
    log "rebalance the portable parallel lanes over the current hints: docs/fm-test-portable-shards.md"
    rm -rf "$tmp"
    return 1
  fi

  if [ "$parallel_makespan_ms" -gt "$PORTABLE_PARALLEL_MAX_MSPAN_MS" ]; then
    log "coverage guard: portable parallel shard models a ${parallel_makespan_ms}ms makespan packed into ${parallel_effective_jobs} bins, above the ${PORTABLE_PARALLEL_MAX_MSPAN_MS}ms budget"
    log "move the heaviest member to the lighter lane, split the lane, or refresh the hints from CI measurements; a higher --jobs does not change the model: docs/fm-test-portable-shards.md"
    rm -rf "$tmp"
    return 1
  fi

  printf 'FM_TEST_COVERAGE ok total=%s parallel=%s parallel_max_ms=%s parallel_imbalance_ms=%s parallel_unhinted=%s parallel_jobs=%s parallel_effective_jobs=%s parallel_makespan_ms=%s parallel_budget_ms=%s family_parallel=%s family_parallel_shards=%s family_parallel_jobs=%s serial=%s serial_shards=%s serial_unhinted=%s serial_max_ms=%s serial_budget_ms=%s serial_indivisible_ms=%s herdr=%s herdr_shards=%s\n' \
    "$(wc -l <"$tmp/all" | tr -d ' ')" \
    "$(wc -l <"$tmp/shards_union" | tr -d ' ')" \
    "$parallel_max_ms" \
    "$parallel_imbalance_ms" \
    "$parallel_unhinted" \
    "$PORTABLE_PARALLEL_JOBS" \
    "$parallel_effective_jobs" \
    "$parallel_makespan_ms" \
    "$PORTABLE_PARALLEL_MAX_MSPAN_MS" \
    "$(wc -l <"$tmp/family_parallel" | tr -d ' ')" \
    "$PORTABLE_FAMILY_PARALLEL_SHARDS" \
    "$PORTABLE_FAMILY_PARALLEL_JOBS" \
    "$(wc -l <"$tmp/serial" | tr -d ' ')" \
    "$PORTABLE_SERIAL_SHARDS" \
    "$unhinted" \
    "$serial_max_ms" \
    "$PORTABLE_SERIAL_MAX_WEIGHT_MS" \
    "$serial_indivisible_ms" \
    "$(wc -l <"$tmp/herdr" | tr -d ' ')" \
    "$REAL_HERDR_SHARDS"
  rm -rf "$tmp"
  return 0
}

aggregate_timing_json() {
  local out=$1
  shift
  [ "$#" -gt 0 ] || die "--aggregate-json requires at least one input timing JSON"
  command -v python3 >/dev/null 2>&1 || die "--aggregate-json requires python3"
  python3 - "$out" "$@" <<'PY'
import json, sys
from pathlib import Path

out = Path(sys.argv[1])
inputs = [Path(p) for p in sys.argv[2:]]
lanes = []
all_scripts = []
failed = 0
skipped = 0
total = 0
wall_ms = 0
for path in inputs:
    doc = json.loads(path.read_text(encoding="utf-8"))
    summary = doc.get("summary") or {}
    lane = {
        "path": str(path),
        "run_id": doc.get("run_id"),
        "selection": doc.get("selection"),
        "started_at": doc.get("started_at"),
        "finished_at": doc.get("finished_at"),
        "summary": summary,
    }
    lanes.append(lane)
    total += int(summary.get("total") or 0)
    failed += int(summary.get("failed") or 0)
    skipped += int(summary.get("skipped_gate") or 0)
    wall_ms = max(wall_ms, int(summary.get("duration_ms") or 0))
    for s in doc.get("scripts") or []:
        row = dict(s)
        row["lane_selection"] = doc.get("selection")
        row["lane_run_id"] = doc.get("run_id")
        all_scripts.append(row)

all_scripts.sort(key=lambda s: (-int(s.get("duration_ms") or 0), s.get("path") or ""))
agg = {
    "kind": "aggregate",
    "lanes": lanes,
    "summary": {
        "lanes": len(lanes),
        "total": total,
        "failed": failed,
        "skipped_gate": skipped,
        "critical_path_duration_ms": wall_ms,
    },
    "scripts": all_scripts,
    "slowest": all_scripts[:15],
}
out.parent.mkdir(parents=True, exist_ok=True)
out.write_text(json.dumps(agg, indent=2, sort_keys=True) + "\n", encoding="utf-8")
print(f"FM_TEST_AGGREGATE lanes={len(lanes)} total={total} failed={failed} skipped_gate={skipped} critical_path_duration_ms={wall_ms}")
PY
}

all_repo_tests() {
  # Deterministic lexical order (same as bash glob expansion under LC_ALL=C).
  local f
  # shellcheck disable=SC2035
  for f in tests/*.test.sh; do
    [ -f "$f" ] || continue
    printf '%s\n' "$f" || return 1
  done | LC_ALL=C sort
}

normalize_script_path() {
  local p=$1
  case "$p" in
    /*) printf '%s\n' "$p" ;;
    tests/*|./tests/*)
      p=${p#./}
      printf '%s\n' "$p"
      ;;
    *.test.sh)
      if [ -f "tests/$p" ]; then
        printf 'tests/%s\n' "$p"
      else
        printf '%s\n' "$p"
      fi
      ;;
    *)
      printf '%s\n' "$p"
      ;;
  esac
}

# Append unique relative-or-absolute script paths to SCRIPTS. A script added here is named directly, so it is no
# longer inherited-only (INHERITED_SCRIPTS, add_inherited_script below).
add_script() {
  local p existing
  local -a kept=()
  p=$(normalize_script_path "$1")
  for existing in "${INHERITED_SCRIPTS[@]+"${INHERITED_SCRIPTS[@]}"}"; do
    [ "$existing" = "$p" ] || kept+=("$existing")
  done
  INHERITED_SCRIPTS=("${kept[@]+"${kept[@]}"}")
  for existing in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    [ "$existing" = "$p" ] && return 0
  done
  SCRIPTS+=("$p")
}

# script_is_inherited_only <path>: <path> entered the selection only through add_inherited_script.
script_is_inherited_only() {  # <path>
  local existing
  for existing in "${INHERITED_SCRIPTS[@]+"${INHERITED_SCRIPTS[@]}"}"; do
    [ "$existing" = "$1" ] && return 0
  done
  return 1
}

select_all() {
  local s
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    add_script "$s"
  done < <(all_repo_tests)
}

# moved_cases_script <basename>: the script that holds cases moved out of <basename> into the real-treehouse family,
# where only an installed Treehouse runs them. The one owner of that pairing: --family and --changed select the moved
# script wherever they select the script its cases came from, so a selection that ran a case before the move still runs
# it. Lanes keep each script in its own family's lane only, so CI still runs every script once.
moved_cases_script() {  # <basename>
  case "$1" in
    fm-spawn-pool-base-freshen.test.sh) printf '%s\n' fm-spawn-real-treehouse.test.sh ;;
    fm-spawn-acquisition-cleanup.test.sh) printf '%s\n' fm-spawn-acquisition-real-treehouse.test.sh ;;
    fm-control-relaunch-backends.test.sh) printf '%s\n' fm-control-relaunch-real-treehouse.test.sh ;;
    fm-teardown-pool.test.sh) printf '%s\n' fm-teardown-pool-real-treehouse.test.sh ;;
  esac
}

# add_inherited_script <path>: add <path> to SCRIPTS as inherited-only (if not already selected), so under an explicit
# --jobs it runs in the serial phase after every concurrent phase instead of being refused. A later add_script call
# promotes it to directly selected. Two routes call it: add_script_with_moved_cases, and select_changed for a
# real-treehouse script that a former owner's changed path selects through its family.
add_inherited_script() {  # <path>
  local p existing
  [ "$NO_INHERITED" -eq 0 ] || return 0
  p=$(normalize_script_path "$1")
  for existing in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    [ "$existing" = "$p" ] && return 0
  done
  SCRIPTS+=("$p")
  INHERITED_SCRIPTS+=("$p")
}

# add_script_with_moved_cases <path>: add_script, plus the script holding any cases moved out of <path>. A moved script
# not otherwise selected is recorded in INHERITED_SCRIPTS: under an explicit --jobs it is not refused for lacking a
# concurrency proof, because the caller did not name it; it runs in the serial phase after every concurrent phase.
add_script_with_moved_cases() {  # <path>
  local moved
  add_script "$1"
  moved=$(moved_cases_script "$(basename "$1")")
  [ -n "$moved" ] && [ -f "tests/$moved" ] || return 0
  add_inherited_script "tests/$moved"
}

select_family() {
  local want=$1 s base fam found=0
  [ -n "$want" ] || die "--family requires a name"
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    base=$(basename "$s")
    fam=$(family_for_basename "$base")
    if [ "$fam" = "$want" ]; then
      add_script_with_moved_cases "$s"
      found=1
    fi
  done < <(all_repo_tests)
  [ "$found" -eq 1 ] || die "no tests mapped to family '$want'"
}

# test_source_edges: one "E<TAB><file><TAB>tests/<name>.sh" line for each `.` or `source` line of a tests/*.sh file,
# naming the last <name>.sh on that line.
test_source_edges() {
  # shellcheck disable=SC2035
  grep -HE '^[[:space:]]*(\.|source)[[:space:]]' tests/*.sh 2>/dev/null | awk '{
    file = substr($0, 1, index($0, ":") - 1); rest = substr($0, index($0, ":") + 1)
    name = ""
    while (match(rest, /[A-Za-z0-9._-]+\.sh/)) { name = substr(rest, RSTART, RLENGTH); rest = substr(rest, RSTART + RLENGTH) }
    if (name != "") print "E\t" file "\ttests/" name
  }'
}

# base_libraries: reads test_source_edges on stdin and prints the base library: tests/lib.sh and every helper it
# sources, followed through helpers that source further helpers.
base_libraries() {
  awk -F'\t' '
    $1 == "E" { from[++n] = $2; to[n] = $3 }
    END {
      base["tests/lib.sh"] = 1
      changed = 1
      while (changed) {
        changed = 0
        for (i = 1; i <= n; i++) if (base[from[i]] && !base[to[i]]) { base[to[i]] = 1; changed = 1 }
      }
      for (f in base) if (base[f]) print f
    }'
}

# in_base_library_reach <path>: return 0 when <path> is a base library file,
# return 2 when <path> lies under a $ROOT/ directory that a code line of the
# base library puts on PATH, and return 1 otherwise. Every suite that loads the
# library runs that code, and a command on PATH runs by name, so its readers
# need not name it.
in_base_library_reach() {  # <path>
  local -a libs=()
  local lib entry
  while IFS= read -r lib; do
    [ "$lib" != "$1" ] || return 0
    [ -f "$lib" ] && libs+=("$lib")
  done < <(test_source_edges | base_libraries)
  [ "${#libs[@]}" -gt 0 ] || return 1
  while IFS= read -r entry; do
    case "$1" in "$entry"/*) return 2 ;; esac
  done < <(awk '/^[[:space:]]*#/ || !/PATH=/ { next }
    { s = $0
      while (match(s, /\$\{?ROOT\}?\/[A-Za-z0-9._\/-]+/)) {
        m = substr(s, RSTART, RLENGTH); sub(/^[^\/]*\//, "", m); sub(/\/+$/, "", m)
        print m; s = substr(s, RSTART + RLENGTH)
      } }' "${libs[@]}" 2>/dev/null)
  return 1
}

# tests_naming <needle>...: the tests/*.test.sh scripts that name a needle, in their own text or through a tests/*.sh
# helper. Two rules follow helpers. Rule 1, by name: a tests/*-helpers.sh file whose text names a needle, comment lines
# included, adds its own basename as a needle, repeated until no helper is added; every test that names any needle
# is selected, so a test whose comment or source line names the helper is reached. Rule 2, by source edge: a sourced
# file (a `.` or `source` line naming <name>.sh) for which tests/<name>.sh exists, whose code lines (comment lines are
# not read) name a needle, selects every test that sources it, followed through helpers that source further helpers.
# Neither rule follows the base library (base_libraries): every test loads it, so a reference there would select the
# complete suite for any needle it names; a change to a base file itself, or to what it puts on PATH, selects every
# suite (in_base_library_reach).
tests_naming() {  # <needle>...
  local needle f h edges base_libs seen=' ' grown=1
  local -a needles=() helpers=()
  for needle in "$@"; do needles+=(-e "$needle"); done
  edges=$(test_source_edges)
  base_libs=$(printf '%s\n' "$edges" | base_libraries)
  while [ "$grown" -eq 1 ]; do
    grown=0
    for h in tests/*-helpers.sh; do
      [ -f "$h" ] || continue
      case $'\n'"$base_libs"$'\n' in *$'\n'"$h"$'\n'*) continue ;; esac
      case $seen in *" $h "*) continue ;; esac
      if grep -Fq "${needles[@]}" "$h"; then
        needles+=(-e "${h##*/}")
        seen="$seen$h "
        grown=1
      fi
    done
  done
  # shellcheck disable=SC2035
  for f in tests/*.sh; do
    case "$f" in *.test.sh) ;; *) [ -f "$f" ] && helpers+=("$f") ;; esac
  done
  {
    # shellcheck disable=SC2035
    for f in tests/*.sh; do [ -f "$f" ] && printf 'F\t%s\n' "$f"; done
    printf '%s\n' "$base_libs" | awk 'NF { print "B\t" $0 }'
    # shellcheck disable=SC2035
    grep -lF "${needles[@]}" tests/*.test.sh 2>/dev/null | awk '{ print "M\t" $0 }'
    if [ "${#helpers[@]}" -gt 0 ]; then
      FM_TESTS_NAMING_NEEDLES=$(printf '%s\n' "$@") awk '
        BEGIN { count = split(ENVIRON["FM_TESTS_NAMING_NEEDLES"], needle, "\n") }
        /^[[:space:]]*#/ { next }
        { for (i = 1; i <= count; i++) if (needle[i] != "" && index($0, needle[i])) { print "M\t" FILENAME; nextfile } }
      ' "${helpers[@]}" 2>/dev/null
    fi
    printf '%s\n' "$edges"
  } | awk -F'\t' '
    $1 == "F" { exists[$2] = 1; next }
    $1 == "B" { base[$2] = 1; next }
    $1 == "M" { named[$2] = 1; next }
    $1 == "E" { from[++edges] = $2; to[edges] = $3 }
    END {
      changed = 1
      while (changed) {
        changed = 0
        for (i = 1; i <= edges; i++) if (exists[to[i]] && !base[to[i]] && named[to[i]] && !named[from[i]]) { named[from[i]] = 1; changed = 1 }
      }
      for (f in named) if (f ~ /\.test\.sh$/) print f
    }' | LC_ALL=C sort
}

# Tests that name a needle, selected as individual scripts rather than widened
# to each referencing test's whole family. A reference is per-script evidence:
# a family groups suites by how they may run together, not by what they read,
# so one real-Herdr E2E sourcing a shared helper must not drag in every other
# script of that expensive family. Fails when no test names a needle.
scripts_for_test_reference() {  # <needle>...
  local s
  local found=0
  while IFS= read -r s; do
    [ -n "$s" ] || continue
    printf '__script__:%s\n' "$(basename "$s")"
    found=1
  done < <(tests_naming "$@")
  [ "$found" -eq 1 ]
}

# Retirement tests listed in docs/guards/retired.json that name <needle>,
# selected per script. Reading the changelog keeps retired guard ids out of
# this file, where bin/fm-guard-refcheck.sh would count them as resurrected.
retirement_tests_for_reference() {
  local needle=$1 t
  local found=0
  [ -f docs/guards/retired.json ] || return 1
  while IFS= read -r t; do
    if [ -f "$t" ] && grep -Fq "$needle" "$t"; then
      printf '__script__:%s\n' "$(basename "$t")"
      found=1
    fi
  done < <(sed -nE 's/.*"retirement_test": *"([^"]+)".*/\1/p' docs/guards/retired.json | LC_ALL=C sort -u)
  [ "$found" -eq 1 ]
}

# bin/ scripts other than <needle> itself that name <needle>.
bin_consumers_of() {
  local needle=$1 b
  for b in bin/*.sh bin/backends/*.sh; do
    [ -f "$b" ] || continue
    [ "$(basename "$b")" = "$needle" ] || ! grep -Fq "$needle" "$b" || printf '%s\n' "$b"
  done
}

# An unmapped bin/ path has no curated family of its own. Its blast radius is
# the tests that name it, plus the curated families of the bin/ scripts that
# consume it. Direct test references resolve per script (above) while consumer
# scripts resolve back through the curated map, so genuine family-level
# coupling a maintainer recorded is preserved while an incidental single-script
# reference no longer selects that script's whole family.
BIN_FALLBACK_DEPTH=0
families_for_unmapped_bin() {
  local path=$1 needle consumer out found=0
  needle=$(basename "$path")
  if out=$(scripts_for_test_reference "$needle"); then
    printf '%s\n' "$out"
    found=1
  fi
  if [ "$BIN_FALLBACK_DEPTH" -lt 2 ]; then
    BIN_FALLBACK_DEPTH=$((BIN_FALLBACK_DEPTH + 1))
    while IFS= read -r consumer; do
      [ -n "$consumer" ] || continue
      out=$(families_for_changed_path "$consumer" | grep -v '^__unmapped__:' || true)
      if [ -n "$out" ]; then
        printf '%s\n' "$out"
        found=1
      fi
    done < <(bin_consumers_of "$needle")
    BIN_FALLBACK_DEPTH=$((BIN_FALLBACK_DEPTH - 1))
  fi
  [ "$found" -eq 1 ]
}

# doc_check_readers: the suites that run bin/fm-doc-audience-check.sh. That
# check requires every tracked *.md, *.mdx, *.rst, *.txt and docs/examples/
# file to be classified, and resolves every local link and anchor in every
# tracked Markdown file, so such a file, or any removed file a link may name,
# is read by those suites whether or not any of them names it. Computed once
# per run.
DOC_CHECK_READERS=''
doc_check_readers() {
  [ -n "$DOC_CHECK_READERS" ] || DOC_CHECK_READERS=$(scripts_for_test_reference fm-doc-audience-check.sh || printf -- '-')
  [ "$DOC_CHECK_READERS" != - ] || return 1
  printf '%s\n' "$DOC_CHECK_READERS"
}

# prose_readers <path> [<needle>...]: the suites that read a doc or skill at
# <path>: those naming <path> or a needle. A path the documentation audience
# inventory lists is also read by the inventory's check, which validates every
# listed surface's links, so the suites naming the inventory read it too. Fails
# when no suite reads the prose; the caller then selects nothing, since a doc
# no suite reads cannot fail one.
prose_readers() {  # <path> [<needle>...]
  local inventory=docs/documentation-audiences.json
  if [ -f "$inventory" ] && grep -Fq "\"$1\"" "$inventory"; then
    scripts_for_test_reference "$@" "$inventory"
  else
    scripts_for_test_reference "$@"
  fi
}

# file_readers <path>: the suites that read a file the map has no arm for:
# its prose readers, plus the suites naming a bin/ script whose code (comment
# lines are not read) names <path>, since a script that loads a config or data
# file is proven by its own suites, which need not name the file. This runner
# names paths only as patterns, so it is never such a script. A file under a
# source directory such as .opencode/ or .pi/ is also read through the files
# of that directory that import it by name, up to three imports deep, so the
# suites naming an importer read it too. A suite may also build the path
# (built_path_readers). Fails when no suite reads the file.
file_readers() {  # <path>
  local b reader found=1
  local -a scripts=() readers=()
  for b in bin/* bin/backends/*; do
    [ -f "$b" ] && [ "$b" != bin/fm-test-run.sh ] && scripts+=("$b")
  done
  while IFS= read -r reader; do
    readers+=("${reader##*/}")
  done < <(awk -v needle="$1" '/^[[:space:]]*(#|\/\/)/ { next } index($0, needle) { print FILENAME; nextfile }' \
    "${scripts[@]}" 2>/dev/null)
  while IFS= read -r reader; do
    readers+=("$reader")
  done < <(source_importers "$1")
  prose_readers "$1" "${readers[@]+"${readers[@]}"}" && found=0
  built_path_readers "$1" && found=0
  return "$found"
}

# built_path_readers <path>: the suites that build <path> from a repository
# directory above it and the rest of the path below that directory, as in
# fixtures=$ROOT/tests/fixtures and then "$fixtures/<name>": a suite naming
# both reads the file without naming its whole path. Fails when none does.
built_path_readers() {  # <path>
  local dir=$1 rest='' s found=1
  while [ "${dir%/*}" != "$dir" ]; do
    rest=${dir##*/}${rest:+/$rest}
    dir=${dir%/*}
    while IFS= read -r s; do
      printf '__script__:%s\n' "${s##*/}"
      found=0
    done < <(LC_ALL=C comm -12 <(tests_naming "\$ROOT/$dir" "\${ROOT}/$dir") <(tests_naming "$rest"))
  done
  return "$found"
}

# source_importers <path>: basenames of the files in <path>'s top-level source
# directory that import it by basename, directly or through up to two other
# importers. Markdown is prose, not an importer. Prints nothing for a
# top-level file or one under tests/ or docs/.
source_importers() {  # <path>
  local top=${1%%/*} depth f
  local -a files=() frontier=() importers=()
  case "$1" in */*) ;; *) return 0 ;; esac
  case "$top" in tests|docs) return 0 ;; esac
  while IFS= read -r f; do
    case "$f" in "$1" | *.md) continue ;; esac
    [ -f "$f" ] && files+=("$f")
  done < <(git ls-files -- "$top" 2>/dev/null)
  [ "${#files[@]}" -gt 0 ] || return 0
  frontier=("${1##*/}")
  for depth in 1 2 3; do
    importers=()
    while IFS= read -r f; do
      importers+=("$f")
    done < <(FM_NEEDLES=$(printf '%s\n' "${frontier[@]}") awk '
      BEGIN { n = split(ENVIRON["FM_NEEDLES"], needles, "\n") }
      /^[[:space:]]*(#|\/\/|\*)/ { next }
      { for (i = 1; i <= n; i++) if (needles[i] != "" && index($0, needles[i])) { print FILENAME; nextfile } }
    ' "${files[@]}" 2>/dev/null | sed 's|.*/||' | LC_ALL=C sort -u)
    [ "${#importers[@]}" -gt 0 ] || break
    printf '%s\n' "${importers[@]}"
    [ "$depth" -lt 3 ] || break
    frontier=("${importers[@]}")
  done
}

# Conservative path -> family map. Over-selects rather than under-selects. A
# path it cannot map (__unmapped__) makes select_changed take the complete
# suite.
path_rule_is_valid() {
  local pattern=${1%%$'\t'*} target=${1#*$'\t'}
  [ -n "$pattern" ] && [ "$pattern" != "$1" ] || return 1
  case "$target" in
    ''|*$'\t'*) return 1 ;;
    __script__:*) grep -Fxq "tests/${target#__script__:}" < <(all_repo_tests) ;;
    *) grep -Fxq "$target" < <(list_known_families) ;;
  esac
}

families_for_manifest_paths() {
  local path=$1 fam_dir="$ROOT/$MANIFEST_DIR_REL/families" f line pattern target matched=0
  [ -d "$fam_dir" ] || return 1
  for f in "$fam_dir"/*.paths; do
    [ -f "$f" ] || continue
    while IFS= read -r line || [ -n "$line" ]; do
      case "$line" in
        ''|'#'*) continue ;;
      esac
      pattern=${line%%$'\t'*}
      target=${line#*$'\t'}
      # shellcheck disable=SC2254
      case "$path" in
        $pattern)
          path_rule_is_valid "$line" || {
            log "invalid path rule in $f: $line"
            target="__invalid_rule__:$path"
          }
          printf '%s\n' "$target"
          matched=1
          ;;
      esac
    done <"$f"
  done
  [ "$matched" -eq 1 ]
}

# The runner contract groups that sit outside pure-contract-unit so they run
# serially, as the unsplit tests/fm-test-run.test.sh did. No family names
# them, so every selector arm that needs them names them here.
runner_contract_serial_scripts() {
  printf '__script__:%s\n' \
    fm-test-run-bounds.test.sh \
    fm-test-run-changed.test.sh \
    fm-test-run-parallel-lanes.test.sh \
    fm-test-run-scheduler.test.sh \
    fm-test-run-serial-shards.test.sh \
    fm-test-run-splits.test.sh
}

families_for_changed_path() {
  local path=$1 fixture_ref skill_dir b reach_rc=0
  local -a helper_needles=()
  in_base_library_reach "$path" || reach_rc=$?
  if [ "$reach_rc" -eq 0 ] || [ "$reach_rc" -eq 2 ]; then
    if [ "$CHANGED_MAPPED_ONLY" -eq 0 ]; then
      all_repo_tests | sed 's|^tests/|__script__:|'
      return 0
    fi
    # Under --changed-mapped-only, suppress blanket expansion for base library
    # files (covered by the canary), but fall through for PATH-exposed assets
    # (reach_rc == 2, e.g. tests/assets/fake-bin/df) so explicit readers stay mapped.
    [ "$reach_rc" -eq 0 ] && return 0
  fi
  # The guard registry names files by path, and the suites that read the real
  # registry check that each one resolves, so removing one fails them.
  if [ ! -e "$path" ] && [ -f docs/guards/registry.json ] && grep -Fq "$path" docs/guards/registry.json; then
    scripts_for_test_reference docs/guards/registry.json || true
  fi
  case "$path" in
    *.md | *.mdx | *.rst | *.txt | docs/examples/*) doc_check_readers || true ;;
    *) [ -e "$path" ] || doc_check_readers || true ;;
  esac
  case "$path" in
    tests/manifests/weight-hints.tsv)
      printf '%s\n' "__script__:fm-test-manifests.test.sh"
      printf '%s\n' "__script__:fm-ci-workflow.test.sh"
      return 0
      ;;
    tests/manifests/families/*.tests|tests/manifests/families/*.paths)
      printf '%s\n' "__script__:fm-test-manifests.test.sh"
      printf '%s\n' "__script__:fm-ci-workflow.test.sh"
      return 0
      ;;
    bin/fm-refresh-test-hints.sh|.github/workflows/refresh-test-hints.yml)
      printf '%s\n' "__script__:fm-test-manifests.test.sh"
      return 0
      ;;
  esac
  case "$path" in
    tests/fm-backend-herdr-eventwait.test.py)
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      ;;
    tests/omp_wake_turns.py)
      printf '%s\n' "__script__:fm-omp-wake-turns.test.sh"
      printf '%s\n' "__script__:fm-omp-stale-wake-live-e2e.test.sh"
      ;;
    tests/fm-jev-guard-native-assert.py|tests/fm-jev-guard-native-fixture.py)
      printf '%s\n' "__script__:fm-jev-guard-omp-live-e2e.test.sh"
      printf '%s\n' "__script__:fm-jev-guard-claude-live-e2e.test.sh"
      ;;
    tests/fm-git-hook-carrier-live-provider.py)
      printf '%s\n' "__script__:fm-git-hook-carrier-live-e2e.test.sh"
      ;;
    bin/fm-tier1-reap.sh)
      printf '%s\n' "__script__:fm-tier1-reap.test.sh"
      ;;
    tests/*.test.sh)
      # A single test file change selects only that script via basename family
      # resolution in the caller; emit a marker family of __script__
      printf '%s\n' "__script__:$(basename "$path")"
      ;;
    bin/ten-levels/src/core/*|bin/ten-levels/src/levels/level05/*|bin/ten-levels/tests/level05.test.ts)
      # The vendored core client and Level 5 routers (see SOURCE.md there) back
      # both the jev-guard and the typed dispatch resolver.
      printf '%s\n' "__script__:fm-jev-guard.test.sh"
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      ;;
    bin/ten-levels/*)
      # Vendored upstream jev-guard (see SOURCE.md there) and its Firstmate
      # report.ts are exercised through the jev-guard behavior suite; report.ts
      # also owns the audit row, which only the offline audit suite asserts.
      # Retirement tests that drive the installed guard through these files
      # prove its retired decision points stay gone.
      printf '%s\n' "__script__:fm-jev-guard.test.sh"
      printf '%s\n' "__script__:fm-jev-guard-audit.test.sh"
      retirement_tests_for_reference 'bin/ten-levels/' || true
      ;;
    tests/fm-pi-watch-loader-live.test.mjs)
      printf '%s\n' __script__:fm-pi-watch-loader-live.test.sh
      ;;
    tests/watch-lifecycle-expiry.mjs)
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-omp-harness.test.sh
      printf '%s\n' __script__:fm-omp-harness-watch.test.sh
      ;;
    bin/fm-open-loops-validate-lib.sh)
      printf '%s\n' watcher-wake-lock
      ;;
    bin/fm-test-size-guard.sh)
      printf '%s\n' __script__:fm-test-size-guard.test.sh
      ;;
    .omp/*)
      printf '%s\n' __script__:fm-omp-harness.test.sh
      printf '%s\n' __script__:fm-omp-harness-extensions.test.sh
      printf '%s\n' __script__:fm-omp-harness-watch.test.sh
      file_readers "$path" || true
      ;;
    bin/fm-slack*|bin/fm_slack*.py)
      printf '%s\n' __script__:fm-slack-watch.test.sh
      printf '%s\n' __script__:fm-slack-watch-edge.test.sh
      printf '%s\n' __script__:fm-slack-watch-intake.test.sh
      printf '%s\n' __script__:fm-slack-intake-unchanged.test.sh
      printf '%s\n' __script__:fm-slack-secret-scan.test.sh
      printf '%s\n' __script__:fm-slack-deadline.test.sh
      printf '%s\n' __script__:fm-slack-reply.test.sh
      printf '%s\n' __script__:fm-wake-queue.test.sh
      if [ -e "$path" ]; then
        families_for_unmapped_bin "$path" || true
      fi
      ;;
    tests/assets/gh-http-shim.sh)
      # The HTTP-faithful gh double behind fm_gh_http_shim.
      printf '%s\n' snapshot-bearings
      ;;
    bin/fm-test-run.sh)
      # Deliberately the WHOLE family, not just the two contract tests. This
      # runner executes every pure-contract-unit script, so a change to it is
      # only proven by running them: its own contract test passing says the
      # runner's logic is right, not that the suite it drives still runs.
      printf '%s\n' pure-contract-unit
      runner_contract_serial_scripts
      # Only this script wraps each suite in run_script_bounded's fixture Git
      # isolation, and only a standalone-family script proves it.
      printf '%s\n' "__script__:fm-test-fixtures.test.sh"
      ;;
    bin/fm-test-isolation-proof.sh)
      # Same reason as the runner above: the proof drives every
      # pure-contract-unit script. It runs each candidate directly, never
      # through run_script_bounded, so it cannot regress fixture Git isolation.
      printf '%s\n' pure-contract-unit
      ;;
    bin/backends/herdr*|bin/fm-herdr-lab.sh|tests/herdr-test-safety.sh|tests/herdr-client-pair-fixture.sh)
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-herdr-session-cleanup.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' real-herdr-gated
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      ;;
    bin/backends/zellij*|tests/zellij-test-safety.sh)
      printf '%s\n' zellij
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      ;;
    bin/backends/cmux*|tests/cmux-test-safety.sh)
      printf '%s\n' cmux
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      ;;
    bin/backends/orca*|bin/backends/tmux.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' orca
      ;;
    bin/fm-backend.sh|bin/fm-backend-hometag-lib.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-agent-process-lib.sh)
      # The shared harness-process classifier feeds both the tmux and Herdr
      # liveness verdicts, so a change to it is proven by both backends' suites.
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' real-herdr-gated
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-status-record-lib.sh|bin/fm-status-decision-lib.sh|\
    bin/fm-status-event-lib.sh|bin/fm-status-wake-lib.sh|bin/fm-status-io-lib.sh|bin/fm-file-identity-lib.sh|bin/fm-utc-lib.sh|\
    bin/fm-status-cap-lib.sh|bin/fm-status-cap-guard.sh|bin/fm-status-append.sh)
      printf '%s\n' pure-contract-unit
      printf '%s\n' standalone
      printf '%s\n' secondmate
      printf '%s\n' session-bootstrap
      printf '%s\n' afk
      printf '%s\n' watcher-wake-lock
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' pr-forge
      printf '%s\n' snapshot-bearings
      printf '%s\n' "__script__:fm-afk-pi-herdr-return-e2e.test.sh"
      printf '%s\n' "__script__:fm-backend-orca.test.sh"
      printf '%s\n' "__script__:fm-backend-zellij.test.sh"
      printf '%s\n' "__script__:fm-stat-shadowing.test.sh"
      if [ "$path" = bin/fm-utc-lib.sh ]; then
        printf '%s\n' "__script__:fm-afk-launch.test.sh"
      fi
      ;;
    bin/fm-open-loops.sh|bin/fm_open_loops.py)
      printf '%s\n' "__script__:fm-open-loops-steer-result.test.sh"
      printf '%s\n' "__script__:fm-open-loops-episodes.test.sh"
      printf '%s\n' "__script__:fm-open-loops.test.sh"
      printf '%s\n' "__script__:fm-open-loops-silence.test.sh"
      printf '%s\n' "__script__:fm-open-loops-inbox.test.sh"
      printf '%s\n' "__script__:fm-open-loops-drain.test.sh"
      printf '%s\n' "__script__:fm-open-loops-batch.test.sh"
      printf '%s\n' "__script__:fm-open-loops-delivery.test.sh"
      printf '%s\n' "__script__:fm-watch-open-loops.test.sh"
      printf '%s\n' "__script__:fm-custody.test.sh"
      ;;
    bin/fm-gh-rest.sh)
      # The conditional-read helper serves every REST reader.
      printf '%s\n' "__script__:fm-gh-rest.test.sh"
      printf '%s\n' "__script__:fm-open-loops.test.sh"
      printf '%s\n' snapshot-bearings
      ;;
    bin/fm-watch*|bin/fm-wake*|bin/fm-inactive-reconcile.sh|\
    bin/fm-classify-lib.sh|bin/fm-daemon*|bin/fm-turnend-guard*|bin/fm-guard.sh|bin/fm-supervision-lib.sh)
      printf '%s\n' watcher-wake-lock
      ;;
    bin/fm-afk*)
      printf '%s\n' afk
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-supervision-host.sh|bin/fm-supervision-engine-lib.sh|\
    bin/fm-branch-report.sh|bin/fm-branch-dispatch.mjs)
      # The supervision host and its parts: its own suite and live guard, plus
      # the Claude Stop hook that runs it.
      printf '%s\n' afk
      printf '%s\n' "__script__:fm-claude-stop-autoarm.test.sh"
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-supervisor-target-lib.sh)
      printf '%s\n' watcher-wake-lock
      printf '%s\n' real-herdr-gated
      printf '%s\n' live-harness-optin
      printf '%s\n' afk
      ;;
    bin/fm-startup-memory-budget.sh|bin/fm-startup-memory-budget-lib.sh)
      printf '%s\n' secondmate
      printf '%s\n' session-bootstrap
      ;;
    bin/fm-config-inherit-lib.sh|bin/fm-remote-inherit-push.sh|bin/fm-config-push.sh)
      printf '%s\n' secondmate
      printf '%s\n' "__script__:fm-model-index.test.sh"
      ;;
    bin/fm-secondmate*|bin/fm-remote*|bin/fm-on.sh|bin/fm-home-seed.sh|\
    bin/fm-backlog-handoff.sh|bin/fm-backlog-receive.sh|bin/fm-procevent-remote-reply.sh|\
    bin/fm-shared*|\
    bin/fm-stow-cascade.sh)
      printf '%s\n' secondmate
      ;;
    bin/fm-session-start.sh|bin/fm-fleet-sync.sh|\
    bin/fm-sessionstart-nudge.sh|bin/fm-startup-network.sh|bin/fm-tangle*|bin/fm-update.sh|\
    bin/fm-lock*)
      printf '%s\n' session-bootstrap
      ;;
    bin/fm-bootstrap.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-brief.test.sh"
      ;;
    bin/fm-dispatch-capacity*)
      printf '%s\n' "__script__:fm-dispatch-capacity.test.sh"
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      printf '%s\n' "__script__:fm-omp-harness.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-recovery.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-backends.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-real-treehouse.test.sh"
      printf '%s\n' "__script__:fm-session-end-relaunch.test.sh"
      ;;
    bin/fm-quota-axi-lib.sh)
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      ;;
    bin/fm-procevent-quota.sh)
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      ;;
    bin/fm-github-accounting.py|tests/fm-github-accounting.behavior.test.py)
      printf '%s\n' "__script__:fm-github-accounting.test.sh"
      printf '%s\n' "__script__:fm-watch-github-accounting.test.sh"
      ;;
    bin/fm-proc-guard.*|bin/fm-procevent-proc.sh|tests/fm-proc-guard.behavior.test.py)
      printf '%s\n' "__script__:fm-proc-guard.test.sh"
      printf '%s\n' "__script__:fm-procevent-proc.test.sh"
      ;;
    bin/fm-quota-choose.sh)
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      ;;
    bin/fm-dispatch-project.py)
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-brief.test.sh"
      printf '%s\n' "__script__:fm-bootstrap.test.sh"
      ;;
    bin/fm-dispatch-resolve.sh|bin/fm-dispatch-level5.ts)
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-dispatch-task-record.test.sh"
      ;;
    bin/fm-typesafe-lib.sh)
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-skill-pick.test.sh"
      printf '%s\n' "__script__:fm-typesafe-key-source.test.sh"
      printf '%s\n' "__script__:fm-typesafe-health.test.sh"
      ;;
    bin/fm-typesafe-health.sh)
      printf '%s\n' "__script__:fm-typesafe-health.test.sh"
      printf '%s\n' "__script__:fm-watch-typesafe-health.test.sh"
      ;;
    bin/fm-skill-pick.sh|bin/fm-skill-pick.mjs|\
    .agents/skills/hyper-jev/templates/starter/src/core/*.ts)
      # The picker imports the vendored hyper-jev client unchanged.
      printf '%s\n' "__script__:fm-skill-pick.test.sh"
      ;;
    bin/fm-model-index.sh)
      printf '%s\n' "__script__:fm-model-index.test.sh"
      printf '%s\n' "__script__:fm-model-index-live-e2e.test.sh"
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-spawn-dispatch-profile.test.sh"
      printf '%s\n' "__script__:fm-worker-account.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-recovery.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-backends.test.sh"
      printf '%s\n' "__script__:fm-control-relaunch-real-treehouse.test.sh"
      printf '%s\n' session-bootstrap
      ;;
    .dsh/fm-primary.mjs|bin/fm-dsh-primary.sh|bin/fm-dsh.py|bin/fm-dsh-lib.sh)
      printf '%s\n' __script__:fm-dsh-primary.test.sh
      printf '%s\n' __script__:fm-dsh-harness.test.sh
      printf '%s\n' __script__:fm-dsh-spawn.test.sh
      printf '%s\n' __script__:fm-dsh-primary-live-e2e.test.sh
      printf '%s\n' __script__:fm-dsh-live-e2e.test.sh
      ;;
    bin/fm-env-lib.sh)
      # The one .env accessor, sourced by bin/fm-x-lib.sh (Relay token) and
      # bin/fm-typesafe-lib.sh (dispatch and skill-pick TypeSafe and OpenRouter keys).
      printf '%s\n' pr-forge
      printf '%s\n' real-treehouse
      printf '%s\n' "__script__:fm-dispatch-resolve.test.sh"
      printf '%s\n' "__script__:fm-skill-pick.test.sh"
      ;;
    .pi/extensions/fm-branch-supervision.ts|.pi/extensions/lib/fm-async-exec.ts|\
    .pi/extensions/lib/fm-branch-dispatch.ts|.pi/extensions/lib/fm-native-contract.ts)
      # The portable suites that actually load these files, named one by one.
      printf '%s\n' __script__:fm-pi-branch-extension.test.sh
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-watch-recovery-loop.test.sh
      printf '%s\n' __script__:fm-wake-queue.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' __script__:fm-supervision-host.test.sh
      printf '%s\n' __script__:fm-supervision-host-hook.test.sh
      printf '%s\n' __script__:fm-primary-hook-scope.test.sh
      # Whether an arriving outcome still lets the captain type is a fact only
      # a real Pi TUI can answer, so the live guards are selected too.
      printf '%s\n' live-harness-optin
      ;;
    .pi/extensions/lib/fm-watch-lifecycle.ts)
      # The primary watcher extensions' shared lifecycle record and instance
      # registry: the suites that load either watcher extension, plus the Pi
      # typecheck and the live guards that load the real harness.
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-omp-harness.test.sh
      printf '%s\n' __script__:fm-omp-harness-watch.test.sh
      printf '%s\n' __script__:fm-watch-recovery-loop.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' live-harness-optin
      ;;
    .pi/extensions/lib/fm-operational-input.ts)
      # The same rule for the operational-input library, whose reach is wider:
      # every Pi extension that classifies or encodes operational text.
      printf '%s\n' __script__:fm-pi-windows-shell-invocation.test.sh
      printf '%s\n' __script__:fm-pi-branch-extension.test.sh
      printf '%s\n' __script__:fm-pi-watch-extension.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-watch-recovery-loop.test.sh
      printf '%s\n' __script__:fm-turnend-guard.test.sh
      printf '%s\n' __script__:fm-sessionstart-nudge.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' live-harness-optin
      ;;
    .claude/mods/firstmate-calm/*|.pi/extensions/lib/fm-calm-working-ship.ts|\
    .pi/extensions/lib/fm-calm-working-ship-sprite.ts)
      # The Claude Code Calm mod and the sprite core it shares with the Pi Calm
      # extension: the portable Node checks, the Pi suites that draw the shared
      # sprite, the Pi typecheck, and the Claude-dependent guards.
      printf '%s\n' __script__:fm-calm-claude-mod.test.sh
      printf '%s\n' __script__:fm-calm-pi-extension.test.sh
      printf '%s\n' __script__:fm-pi-primary-types.test.sh
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-sessionstart-run.sh|.claude/settings.json|.codex/hooks.json|\
    .pi/extensions/fm-primary-turnend-guard.ts)
      # The run tier's two harness-supplied facts (source vocabulary and
      # context-reset stdout injection) only show up against a real harness.
      printf '%s\n' __script__:fm-pi-windows-shell-invocation.test.sh
      printf '%s\n' session-bootstrap
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-extension.mjs|bin/fm-extension.sh|docs/examples/process-event-extension/*)
      printf '%s\n' __script__:fm-extension-binding.test.sh
      ;;
    bin/fm-procevent.sh|bin/fm-procevent-lib.sh|bin/fm-procevent-extension-capture.pl)
      printf '%s\n' __script__:fm-extension-binding.test.sh
      printf '%s\n' __script__:fm-procevent.test.sh
      printf '%s\n' __script__:fm-procevent-when.test.sh
      printf '%s\n' __script__:fm-remote-reply.test.sh
      ;;
    bin/fm-duration.py|bin/fm-duration-lib.sh|bin/fm-duration-existing-limits.tsv)
      printf '%s\n' __script__:fm-cpu-pass.test.sh
      printf '%s\n' __script__:fm-dod-contract.test.sh
      printf '%s\n' __script__:fm-duration.test.sh
      printf '%s\n' __script__:fm-duration-max-silent.test.sh
      printf '%s\n' __script__:fm-duration-max-silent-relay.test.sh
      printf '%s\n' __script__:fm-test-wait-until.test.sh
      printf '%s\n' __script__:fm-timeout-lib.test.sh
      printf '%s\n' __script__:fm-lint.test.sh
      printf '%s\n' __script__:fm-lint-policy.test.sh
      printf '%s\n' __script__:fm-lint-slots.test.sh
      printf '%s\n' __script__:fm-lint-report.test.sh
      printf '%s\n' __script__:fm-test-run.test.sh
      runner_contract_serial_scripts
      printf '%s\n' __script__:fm-test-run-moved-treehouse.test.sh
      ;;
    bin/fm-timeout-lib.sh)
      # The shared hard bound: session start's runtime bound, the fleet/bearings
      # snapshots, the vendor auth probe, the stow cascade's per-home step, and
      # the wedge detector's worktree write probe all depend on it.
      printf '%s\n' session-bootstrap
      printf '%s\n' snapshot-bearings
      printf '%s\n' pure-contract-unit
      printf '%s\n' secondmate
      printf '%s\n' watcher-wake-lock
      printf '%s\n' "__script__:fm-procevent-quota.test.sh"
      # The runner's per-script bound, exercised against the real file.
      printf '%s\n' __script__:fm-test-run-bounds.test.sh
      printf '%s\n' __script__:fm-test-run-scheduler.test.sh
      ;;
    bin/fm-merge-prune.sh|bin/fm-merge-prune-lib.sh)
      # The pool-copy prune after a merge, proven against a fake pool.
      printf '%s\n' "__script__:fm-merge-prune.test.sh"
      ;;
    bin/fm-pr-*|bin/fm-guard-readiness.py|bin/fm-merge-local.sh|bin/fm-teardown.sh|bin/fm-teardown-nested-lib.sh|bin/fm-idle-session-reap.sh|bin/fm-review-diff.sh|\
    bin/fm-x-*|bin/fm-check*)
      printf '%s\n' pr-forge
      printf '%s\n' real-treehouse
      ;;
    bin/fm-task-docker-lib.sh)
      # The task-owned Docker ownership rules, sourced by bin/fm-teardown.sh
      # (pr-forge) and proven against a real Docker by its live guard.
      printf '%s\n' pr-forge
      printf '%s\n' real-treehouse
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-task-copy-lib.sh)
      # Which local copy a task record may name: fm-spawn's isolation guard
      # (tangle guard), fm-teardown's record scan, and fm-control reassociate,
      # and the content rule bin/fm-custody.sh proves with.
      printf '%s\n' "__script__:fm-custody.test.sh"
      printf '%s\n' backend-dispatch
      printf '%s\n' pr-forge
      printf '%s\n' session-bootstrap
      printf '%s\n' secondmate
      printf '%s\n' real-treehouse
      ;;
    bin/fm-control-lib.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-quota-choose.test.sh"
      ;;
    bin/fm-launch-proof-lib.sh|bin/fm-reboot-recover.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-supervision-events.test.sh"
      printf '%s\n' "__script__:fm-omp-reboot-live-e2e.test.sh"
      printf '%s\n' "__script__:fm-omp-composer-box-live-e2e.test.sh"
      ;;
    bin/fm-composer-lib.sh)
      # The shared shape catalogue is vendor-rendered signal; a change to it
      # re-selects the live guard (fm-composer-matrix-live-e2e) alongside the
      # portable families.
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' pure-contract-unit
      printf '%s\n' live-harness-optin
      printf '%s\n' "__script__:fm-composer-native-band.test.sh"
      printf '%s\n' "__script__:fm-composer-native-continuation.test.sh"
      printf '%s\n' "__script__:fm-composer-native-idle-hint.test.sh"
      printf '%s\n' "__script__:fm-task-inbox.test.sh"
      printf '%s\n' "__script__:fm-wake-queue.test.sh"
      ;;
    bin/fm-spawn.sh)
      printf '%s\n' backend-dispatch
      printf '%s\n' pure-contract-unit
      printf '%s\n' real-treehouse
      printf '%s\n' "__script__:fm-skill-pick.test.sh"
      ;;
    bin/fm-send.sh|bin/fm-harness.sh|bin/fm-peek.sh|bin/fm-composer*)
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' pure-contract-unit
      ;;
    bin/fm-teamclaude-launch.sh)
      # The TeamClaude launcher reads the installed TeamClaude CLI's exports, so
      # a change re-selects its live guard alongside the launch-path suites.
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' live-harness-optin
      ;;
    bin/fm-task-inbox-lib.sh)
      # The steering-inbox record/doorbell/ladder owner: fm-send's data plane
      # (backend-dispatch), the watcher's re-ring check (watcher-wake-lock),
      # and the live doorbell guard against real harnesses.
      printf '%s\n' backend-dispatch
      printf '%s\n' real-treehouse
      printf '%s\n' watcher-wake-lock
      printf '%s\n' live-harness-optin
      retirement_tests_for_reference "$path" || true
      ;;
    bin/fm-bearings-snapshot.sh|bin/fm-fleet-snapshot.sh|bin/fm-fleet-view.sh|bin/fm-contributions.sh|bin/fm-contributions.jq|\
    bin/fm-home-summary-refresh.sh)
      printf '%s\n' snapshot-bearings
      if [ "$path" = bin/fm-fleet-snapshot.sh ]; then
        printf '%s\n' __script__:fm-open-loops.test.sh
        printf '%s\n' __script__:fm-open-loops-silence.test.sh
        printf '%s\n' __script__:fm-open-loops-inbox.test.sh
        printf '%s\n' __script__:fm-open-loops-drain.test.sh
        printf '%s\n' __script__:fm-open-loops-batch.test.sh
        printf '%s\n' __script__:fm-open-loops-delivery.test.sh
      fi
      ;;
    bin/fm-herdr-ci-cleanup.sh)
      printf '%s\n' pure-contract-unit
      # Cleanup changes also select the real-Herdr family so the required
      # lane's contract coverage re-runs.
      printf '%s\n' real-herdr-gated
      ;;
    bin/fm-dep-updates.py)
      printf '%s\n' "__script__:fm-dep-updates.test.sh"
      ;;
    bin/fm-tools.tsv|bin/fm-tools-lib.sh|bin/fm-tool.sh)
      printf '%s\n' pure-contract-unit
      printf '%s\n' real-herdr-gated
      printf '%s\n' session-bootstrap
      retirement_tests_for_reference "$path" || true
      ;;
    bin/fm-ci-install-tools.sh)
      printf '%s\n' pure-contract-unit
      printf '%s\n' "__script__:fm-pi-primary-types.test.sh"
      retirement_tests_for_reference "$path" || true
      ;;
    bin/fm-tasks-axi-lib.sh)
      printf '%s\n' pure-contract-unit
      printf '%s\n' session-bootstrap
      printf '%s\n' "__script__:fm-tasks-axi.test.sh"
      retirement_tests_for_reference "$path" || true
      ;;
    bin/fm-lint.sh|bin/fm-lint-workflows.sh|\
    bin/fm-brief.sh|bin/fm-ensure-agents-md.sh|bin/fm-crew-state.sh|\
    bin/fm-captain-hold.sh|bin/fm-hold-reason-lib.sh|bin/fm-supervision*|bin/fm-transition-lib.sh|\
    bin/fm-tmux-lib.sh|bin/fm-marker-lib.sh|bin/fm-operational-input.sh|\
    bin/fm-vendor-auth-probe.sh|\
    bin/fm-primary-scope-lib.sh|bin/fm-project-mode.sh|bin/fm-forge-detect.sh|bin/fm-promote.sh|\
    bin/fm-ff-lib.sh|bin/fm-gotmp*|bin/*pretool*)
      printf '%s\n' pure-contract-unit
      retirement_tests_for_reference "$path" || true
      ;;
    .agents/skills/*/SKILL.md|.agents/skills/harness-adapters/references/*)
      # A skill is read as a whole directory, so its readers are found by the
      # directory's path.
      skill_dir=${path#.agents/skills/}
      prose_readers "$path" ".agents/skills/${skill_dir%%/*}/" || true
      ;;
    .agents/skills/verify-task-lifecycle/* | .agents/skills/verify-vernant-dispatch/* | .agents/skills/verify-wake-queue/*)
      # A TLA+ model and its runner are checked by that skill's check.sh,
      # which needs Java and TLC; no firstmate suite consumes them.
      ;;
    .agents/skills/hyper-jev/*)
      # Other vendored upstream skill files (see SOURCE.md there) have no
      # firstmate test consumer, so they select no suite instead of refusing
      # as unmapped.
      ;;
    .github/workflows/ci.yml)
      printf '%s\n' pure-contract-unit
      printf '%s\n' real-herdr-gated
      # Parses the tests-herdr job timeouts from ci.yml.
      printf '%s\n' __script__:fm-test-run-bounds.test.sh
      ;;
    docs/supervision-protocols/*)
      # bin/fm-supervision-instructions.sh renders the directory.
      prose_readers "$path" docs/supervision-protocols fm-supervision-instructions.sh || true
      ;;
    AGENTS.md|CLAUDE.md|CONTRIBUTING.md|docs/configuration.md|\
    docs/fm-test-portable-shards.md|docs/fm-test-isolation-proof.md|docs/fm-test-isolation-proof.json)
      prose_readers "$path" || true
      ;;
    .github/*|.gitattributes|.tasks.toml)
      printf '%s\n' pure-contract-unit
      runner_contract_serial_scripts
      ;;
    tests/git-config-helpers.sh)
      # run_script_bounded sources this helper around every suite it runs, so
      # every suite reads it, whether or not the suite names it.
      [ "$CHANGED_MAPPED_ONLY" -eq 1 ] || all_repo_tests | sed 's|^tests/|__script__:|'
      ;;
    tests/fixtures/omp-bordered-empty.ansi|tests/fixtures/omp-bordered-pending.ansi)
      printf '%s\n' "__script__:fm-composer-lib.test.sh"
      ;;
    tests/fixtures/omp-native-band-empty.ansi|tests/fixtures/omp-native-band-pending.ansi|\
    tests/fixtures/omp-native-band-18.8.1-empty.ansi|tests/fixtures/omp-native-band-18.8.1-worktree-empty.ansi)
      printf '%s\n' "__script__:fm-composer-native-band.test.sh"
      ;;
    tests/fixtures/*/*)
      # A fixture belongs to whichever suite reads its directory, found by the
      # same reference scan used for shared helpers. Keyed on the directory
      # rather than the file so adding a fixture selects the same suite.
      # A removed fixture directory has no consuming suite left to select.
      fixture_ref=${path#tests/fixtures/}
      fixture_ref=${fixture_ref%%/*}
      if families_for_manifest_paths "$path"; then
        :
      elif [ -d "tests/fixtures/$fixture_ref" ]; then
        scripts_for_test_reference "fixtures/$fixture_ref" \
          || printf '%s\n' "__unmapped__:$path"
      fi
      ;;
    tests/wake-helpers.sh)
      # The supervision and triage groups inherit this helper through shared fixtures.
      scripts_for_test_reference wake-helpers.sh wake-helpers fm-supervision-host-helpers.sh fm-watch-triage-helpers.sh \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    tests/git-lock-helpers.sh)
      # tests/fm-teardown-helpers.sh sources this helper; the reference scan
      # follows that, and naming the module keeps the selection explicit.
      scripts_for_test_reference git-lock-helpers.sh git-lock-helpers fm-teardown-helpers.sh \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    tests/*-helpers.sh|tests/fixtures.sh|tests/*-fixture.sh)
      # Shared top-level test files, selected by the suites that name them.
      # Must stay below the tests/fixtures/*/* arm: a case glob's * spans /, so
      # tests/*-fixture.sh would otherwise swallow a nested
      # tests/fixtures/<dir>/<name>-fixture.sh and scan for its basename
      # instead of the fixture directory its readers actually name. A suite
      # may source a helper by its stem (for h in wake-helpers; do . "$h.sh"),
      # so a hyphenated stem is a needle too.
      b=$(basename "$path")
      helper_needles=("$b")
      case "$b" in *-helpers.sh | *-fixture.sh) helper_needles+=("${b%.sh}") ;; esac
      families_for_manifest_paths "$path" \
        || scripts_for_test_reference "${helper_needles[@]}" \
        || printf '%s\n' "__unmapped__:$path"
      ;;
    bin/*)
      # A deleted script has no consuming suite left to select, the same rule
      # the fixture case above applies. Refusing on its absent mapping would
      # make every retirement branch unable to select its changed tests.
      if families_for_manifest_paths "$path"; then
        :
      elif [ -e "$path" ]; then
        families_for_unmapped_bin "$path" \
          || printf '%s\n' "__unmapped__:$path"
      fi
      ;;
    README.md|VISION.md|LICENSE|assets/*|docs/*|.gitignore)
      ;;
    *)
      if families_for_manifest_paths "$path"; then
        :
      elif [ -e "$path" ]; then
        file_readers "$path" \
          || printf '%s\n' "__unmapped__:$path"
      else
        # A retired source path with no remaining test consumer cannot select
        # a runnable suite. Known source paths above retain their mappings,
        # and a still-referenced removal is found by the same reference scan.
        file_readers "$path" || true
      fi
      ;;
  esac
}

# add_running_tests: a suite that runs another suite from the real tree
# ("$ROOT/tests/<name>.test.sh" on a code line that is not a cp) reads
# everything that suite reads, so it joins the selection whenever the suite it
# runs does.
add_running_tests() {
  local edges invoker invoked grown=1 existing selected
  # shellcheck disable=SC2016  # the awk program matches a literal $ROOT
  edges=$(awk '/^[[:space:]]*#/ || /(^|[[:space:];&|(])cp[[:space:]]/ { next }
    { s = $0
      while (match(s, /\$\{?ROOT\}?\/tests\/[A-Za-z0-9_.-]+\.test\.sh/)) {
        m = substr(s, RSTART, RLENGTH); sub(/.*\/tests\//, "", m)
        print FILENAME "\t" m; s = substr(s, RSTART + RLENGTH)
      } }' tests/*.test.sh 2>/dev/null | LC_ALL=C sort -u)
  [ -n "$edges" ] || return 0
  while [ "$grown" -eq 1 ]; do
    grown=0
    while IFS=$'\t' read -r invoker invoked; do
      selected=0
      for existing in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
        [ "$existing" = "$invoker" ] && { selected=2; break; }
        [ "$existing" = "tests/$invoked" ] && selected=1
      done
      [ "$selected" -eq 1 ] || continue
      add_script_with_moved_cases "$invoker"
      grown=1
    done <<<"$edges"
  done
}

select_changed() {
  local base=$1 path entry fam script_name s unmapped=0
  local -a wanted_families=()
  local -a wanted_scripts=()

  if ! git -C "$ROOT" rev-parse --verify "$base" >/dev/null 2>&1; then
    die "changed-file base ref not found: $base (pass --base <ref>)"
  fi

  while IFS= read -r path; do
    [ -n "$path" ] || continue
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      case "$entry" in
        __script__:*)
          script_name=${entry#__script__:}
          wanted_scripts+=("$script_name")
          ;;
        __unmapped__:*)
          log "no changed-test mapping for source path: ${entry#__unmapped__:}"
          unmapped=1
          ;;
        __invalid_rule__:*)
          die "invalid path rule matched source path: ${entry#__invalid_rule__:}"
          ;;
        *)
          wanted_families+=("$entry")
          ;;
      esac
    done < <(families_for_changed_path "$path")
  done < <(git -C "$ROOT" diff --name-only "${base}...HEAD" 2>/dev/null; \
           git -C "$ROOT" diff --name-only HEAD 2>/dev/null; \
           git -C "$ROOT" ls-files --others --exclude-standard 2>/dev/null)

  # Nothing proves which suites read an unmapped path, so the plan is the
  # complete suite unless --changed-mapped-only asked for only mapped suites.
  if [ "$unmapped" -eq 1 ] && [ "$CHANGED_MAPPED_ONLY" -eq 0 ]; then
    log "selecting the complete suite"
    select_all
    return 0
  fi

  # Dedup families
  local f seen_f
  local -a unique_families=()
  for f in "${wanted_families[@]+"${wanted_families[@]}"}"; do
    seen_f=0
    for u in "${unique_families[@]+"${unique_families[@]}"}"; do
      [ "$u" = "$f" ] && { seen_f=1; break; }
    done
    [ "$seen_f" -eq 0 ] && unique_families+=("$f")
  done

  for f in "${unique_families[@]+"${unique_families[@]}"}"; do
    while IFS= read -r s; do
      [ -n "$s" ] || continue
      if [ "$(family_for_basename "$(basename "$s")")" = "$f" ]; then
        if [ "$f" = real-treehouse ]; then
          # Entered only via a former owner's changed-path mapping (moved real-Treehouse cases);
          # if a real-treehouse test script itself changed, wanted_scripts below promotes it via add_script.
          add_inherited_script "$s"
        else
          add_script_with_moved_cases "$s"
        fi
      fi
    done < <(all_repo_tests)
  done

  for script_name in "${wanted_scripts[@]+"${wanted_scripts[@]}"}"; do
    if [ -f "tests/$script_name" ]; then
      add_script_with_moved_cases "tests/$script_name"
    fi
  done
  add_running_tests

  if [ "${#SCRIPTS[@]}" -eq 0 ]; then
    log "no tests selected for changes vs $base (map is conservative; use --all for the complete suite)"
  fi
}

detect_gate_skip() {
  # True when the first non-empty output line is a skip: gate message.
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  case "$first" in
    skip:*) return 0 ;;
    *) return 1 ;;
  esac
}

# Echo the reason a gate skip gave, i.e. the first meaningful output line with
# its leading "skip:" removed. Tabs and stray whitespace are folded so the
# reason stays one field of the tab-separated record the JSON artifact is built
# from. Callers only use this once detect_gate_skip has already said yes.
gate_skip_reason() {
  local file=$1 first
  first=$(awk 'NF { print; exit }' "$file" 2>/dev/null || true)
  first=${first#skip:}
  printf '%s\n' "$first" | tr '\t' ' ' | sed -e 's/^ *//' -e 's/ *$//'
}

# True when any output line contains "skip: <token>" (token may contain spaces).
detect_gate_skip_token() {
  local file=$1 token=$2
  [ -n "$token" ] || return 1
  grep -F -q "skip: $token" "$file" 2>/dev/null
}

# Print the --only-file list as normalized script paths, refusing an unreadable
# file or an entry that is not an existing tests/*.test.sh script.
read_only_file() {
  local file=$1 line p
  [ -f "$file" ] && [ -r "$file" ] || die "--only-file list not readable: $file"
  while IFS= read -r line || [ -n "$line" ]; do
    [ -n "$line" ] || continue
    p=$(normalize_script_path "$line")
    case "$p" in
      tests/*.test.sh) [ -f "$p" ] || die "--only-file lists a test script that does not exist: $line" ;;
      *) die "--only-file lists a path that is not a tests/*.test.sh script: $line" ;;
    esac
    printf '%s\n' "$p"
  done <"$file"
}

# True when the --only-file list names the script.
only_scripts_include() {
  case $'\n'"$ONLY_SCRIPTS"$'\n' in
    *$'\n'"$1"$'\n'*) return 0 ;;
  esac
  return 1
}

apply_only_scripts() {
  local s
  local -a kept=()
  for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    only_scripts_include "$s" && kept+=("$s")
  done
  SCRIPTS=("${kept[@]+"${kept[@]}"}")
}

# --list-lanes --only-file: the lanes --list-lanes prints that hold a listed
# script, where a whole lane holds one when any of its shards does. The
# coverage guard proves the shard lanes partition every test, so each listed
# script is in exactly one of them.
list_lanes_holding_only_scripts() {
  local assignments format idx s lane held=$'\n'
  for format in 'portable-parallel-%s' "portable-family-parallel-%sof$PORTABLE_FAMILY_PARALLEL_SHARDS" \
    "portable-serial-%sof$PORTABLE_SERIAL_SHARDS" "real-herdr-gated-%sof$REAL_HERDR_SHARDS"; do
    case "$format" in
      portable-parallel-*) assignments=$(portable_parallel_assignments) ;;
      portable-family-parallel-*) assignments=$(portable_family_parallel_assignments) ;;
      portable-serial-*) assignments=$(portable_serial_assignments) ;;
      *) assignments=$(real_herdr_assignments) ;;
    esac || die "could not generate complete shard assignments for ${format%%-%s*}"
    while IFS=$'\t' read -r idx s; do
      [ -n "$s" ] || continue
      # shellcheck disable=SC2059  # the lane format is this function's own literal
      only_scripts_include "$s" && held+="$(printf "$format" "$idx")"$'\n'
    done <<<"$assignments"
  done
  list_known_lanes | while IFS= read -r lane; do
    case "$held" in
      *$'\n'"$lane"$'\n'*|*$'\n'"$lane"-*) printf '%s\n' "$lane" ;;
    esac
  done
}

apply_exclude_families() {
  local s fam keep ex
  local -a kept=()
  [ "${#EXCLUDE_FAMILIES[@]}" -gt 0 ] || return 0
  for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
    fam=$(family_for_basename "$(basename "$s")")
    keep=1
    for ex in "${EXCLUDE_FAMILIES[@]+"${EXCLUDE_FAMILIES[@]}"}"; do
      if [ "$fam" = "$ex" ]; then
        keep=0
        break
      fi
    done
    [ "$keep" -eq 1 ] && kept+=("$s")
  done
  SCRIPTS=("${kept[@]+"${kept[@]}"}")
}

write_json_artifact() {
  local out=$1
  local started=$2
  local finished=$3
  local run_id=$4
  local total=$5
  local failed=$6
  local skipped=$7
  local duration=$8
  local selection=$9
  local records_file=${10}
  local families_file=${11}

  if ! command -v python3 >/dev/null 2>&1; then
    die "--json requires python3 to emit a valid timing artifact"
  fi

  python3 - "$out" "$started" "$finished" "$run_id" "$total" "$failed" "$skipped" "$duration" "$selection" "$records_file" "$families_file" <<'PY'
import json, sys

out, started, finished, run_id, total, failed, skipped, duration, selection, records_file, families_file = sys.argv[1:]

scripts = []
with open(records_file, encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        path, family, expected, exit_s, dur_s, gate, reason, cpu_s = line.split("\t")
        scripts.append({
            "path": path,
            "family": family,
            "expected_gate_skip": expected,
            "duration_ms": int(dur_s),
            "cpu_ms": int(cpu_s) if cpu_s else None,
            "exit": int(exit_s),
            "gate_skip": gate == "true",
            "gate_skip_reason": reason,
        })

families = []
with open(families_file, encoding="utf-8") as fh:
    for line in fh:
        line = line.rstrip("\n")
        if not line:
            continue
        name, count_s, dur_s, failed_s = line.split("\t")
        families.append({
            "name": name,
            "count": int(count_s),
            "duration_ms": int(dur_s),
            "failed": int(failed_s),
        })

doc = {
    "run_id": run_id,
    "started_at": started,
    "finished_at": finished,
    "selection": selection,
    "summary": {
        "total": int(total),
        "failed": int(failed),
        "skipped_gate": int(skipped),
        "duration_ms": int(duration),
    },
    "scripts": scripts,
    "families": families,
}
with open(out, "w", encoding="utf-8") as fh:
    json.dump(doc, fh, indent=2, sort_keys=True)
    fh.write("\n")
PY
}

while [ "$#" -gt 0 ]; do
  case "$1" in
    --all)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=all
      shift
      ;;
    --family)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      [ "$#" -gt 1 ] || die "--family requires a name"
      MODE=family
      FAMILY=$2
      shift 2
      ;;
    --family=*)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=family
      FAMILY=${1#--family=}
      shift
      ;;
    --lane)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      [ "$#" -gt 1 ] || die "--lane requires a name (see --list-lanes)"
      MODE=lane
      LANE=$2
      shift 2
      ;;
    --lane=*)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=lane
      LANE=${1#--lane=}
      shift
      ;;
    --proven-isolated)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE='proven-isolated'
      shift
      ;;
    --changed)
      [ -z "$MODE" ] || die "only one selection mode is allowed"
      MODE=changed
      shift
      ;;
    --changed-mapped-only)
      CHANGED_MAPPED_ONLY=1
      shift
      ;;
    --base)
      [ "$#" -gt 1 ] || die "--base requires a git ref"
      BASE_REF=$2
      shift 2
      ;;
    --base=*)
      BASE_REF=${1#--base=}
      shift
      ;;
    --json)
      [ "$#" -gt 1 ] || die "--json requires a path"
      JSON_PATH=$2
      shift 2
      ;;
    --json=*)
      JSON_PATH=${1#--json=}
      shift
      ;;
    --jobs)
      [ "$#" -gt 1 ] || die "--jobs requires a positive integer"
      JOBS=$2
      JOBS_EXPLICIT=1
      shift 2
      ;;
    --jobs=*)
      JOBS=${1#--jobs=}
      JOBS_EXPLICIT=1
      shift
      ;;
    --max-wall-ms)
      [ "$#" -gt 1 ] || die "--max-wall-ms requires a positive integer"
      MAX_WALL_MS=$2
      shift 2
      ;;
    --max-wall-ms=*)
      MAX_WALL_MS=${1#--max-wall-ms=}
      shift
      ;;
    --per-script-timeout-secs)
      [ "$#" -gt 1 ] || die "--per-script-timeout-secs requires a whole number of seconds"
      PER_SCRIPT_TIMEOUT_SECS=$2
      shift 2
      ;;
    --per-script-timeout-secs=*)
      PER_SCRIPT_TIMEOUT_SECS=${1#--per-script-timeout-secs=}
      shift
      ;;
    --list)
      LIST_ONLY=1
      shift
      ;;
    --list-scheduled)
      LIST_SCHEDULED=1
      shift
      ;;
    --no-inherited)
      NO_INHERITED=1
      shift
      ;;
    --only-file)
      [ "$#" -gt 1 ] || die "--only-file requires a path"
      ONLY_FILE=$2
      shift 2
      ;;
    --only-file=*)
      ONLY_FILE=${1#--only-file=}
      shift
      ;;
    --list-families)
      LIST_FAMILIES=1
      shift
      ;;
    --list-concurrent-safe-families)
      LIST_CONCURRENT_SAFE_FAMILIES=1
      shift
      ;;
    --concurrent-safe-family-jobs-max)
      [ "$#" -gt 1 ] || die "--concurrent-safe-family-jobs-max requires a family name"
      concurrent_safe_family_jobs_max "$2"
      exit 0
      ;;
    --concurrent-safe-family-jobs-max=*)
      concurrent_safe_family_jobs_max "${1#--concurrent-safe-family-jobs-max=}"
      exit 0
      ;;
    --list-lanes)
      LIST_LANES=1
      shift
      ;;
    --check-coverage)
      CHECK_COVERAGE=1
      shift
      ;;
    --aggregate-json)
      [ "$#" -gt 1 ] || die "--aggregate-json requires an output path"
      AGGREGATE_OUT=$2
      shift 2
      # Remaining args after options will be collected as inputs below via MODE.
      # For aggregation we accept only input JSON paths as free args after this.
      MODE=aggregate
      ;;
    --exclude-family)
      [ "$#" -gt 1 ] || die "--exclude-family requires a name"
      EXCLUDE_FAMILIES+=("$2")
      shift 2
      ;;
    --exclude-family=*)
      EXCLUDE_FAMILIES+=("${1#--exclude-family=}")
      shift
      ;;
    --fail-on-gate-skip)
      [ "$#" -gt 1 ] || die "--fail-on-gate-skip requires a token (e.g. 'herdr not found')"
      FAIL_ON_GATE_SKIP+=("$2")
      shift 2
      ;;
    --fail-on-gate-skip=*)
      FAIL_ON_GATE_SKIP+=("${1#--fail-on-gate-skip=}")
      shift
      ;;
    -h|--help)
      usage
      exit 0
      ;;
    --)
      shift
      while [ "$#" -gt 0 ]; do
        SCRIPTS+=("$1")
        shift
      done
      ;;
    -*)
      die "unknown option: $1"
      ;;
    *)
      if [ "${MODE:-}" = "aggregate" ]; then
        SCRIPTS+=("$1")
      elif [ -z "$MODE" ] || [ "$MODE" = scripts ]; then
        MODE=scripts
        SCRIPTS+=("$1")
      else
        die "script paths cannot be combined with --$MODE"
      fi
      shift
      ;;
  esac
done

if [ "$LIST_FAMILIES" -eq 1 ]; then
  list_known_families
  exit 0
fi

if [ "$LIST_CONCURRENT_SAFE_FAMILIES" -eq 1 ]; then
  list_concurrent_safe_families
  exit 0
fi

if [ -n "$ONLY_FILE" ]; then
  ONLY_SCRIPTS=$(read_only_file "$ONLY_FILE") || exit $?
fi

if [ "$LIST_LANES" -eq 1 ]; then
  if [ -n "$ONLY_FILE" ]; then
    list_lanes_holding_only_scripts
  else
    list_known_lanes
  fi
  exit 0
fi

# Every execution mode, including the coverage scan, refuses a malformed inherited marker.
if [ -n "${FM_CPU_PASS_HELD+x}" ]; then
  case "$FM_CPU_PASS_HELD" in
    ''|*[!0-9]*)
      log "FM_CPU_PASS_HELD must be a nonnegative decimal integer"
      exit 125 ;;
  esac
fi

if [ "$CHECK_COVERAGE" -eq 1 ]; then
  # The guard is one long sequential scan of the test inventory (measured 20 CPU seconds
  # over 37 s), so an unnested run takes one pass of the host-wide pool like a script does.
  if [ -z "${FM_CPU_PASS_HELD+x}" ] && [ -x "$ROOT/bin/fm-cpu-pass.sh" ] \
    && [ -r "$ROOT/bin/fm-cpu-pass.py" ] && command -v python3 >/dev/null 2>&1; then
    exec "$ROOT/bin/fm-cpu-pass.sh" run --label "fm-test-run --check-coverage" -- \
      "$ROOT/bin/fm-test-run.sh" ${ORIGINAL_ARGS[@]+"${ORIGINAL_ARGS[@]}"}
  fi
  run_coverage_guard
  exit $?
fi

if [ "${MODE:-}" = "aggregate" ]; then
  [ -n "$AGGREGATE_OUT" ] || die "--aggregate-json requires an output path"
  [ "${#SCRIPTS[@]}" -gt 0 ] || die "--aggregate-json requires at least one input timing JSON"
  for s in "${SCRIPTS[@]}"; do
    [ -f "$s" ] || die "aggregate input not found: $s"
  done
  aggregate_timing_json "$AGGREGATE_OUT" "${SCRIPTS[@]}"
  exit 0
fi

case "$JOBS" in
  ''|*[!0-9]*) die "--jobs must be a positive integer" ;;
esac
[ "$JOBS" -ge 1 ] || die "--jobs must be >= 1"
[ "$JOBS" -le "$JOBS_MAX" ] || die "--jobs is capped at $JOBS_MAX (got $JOBS)"

if [ -n "$MAX_WALL_MS" ]; then
  case "$MAX_WALL_MS" in
    ''|*[!0-9]*) die "--max-wall-ms requires a positive integer" ;;
  esac
  [ "$MAX_WALL_MS" -gt 0 ] || die "--max-wall-ms requires a positive integer"
fi

case "$PER_SCRIPT_TIMEOUT_SECS" in
  ''|*[!0-9]*) die "--per-script-timeout-secs requires a whole number of seconds (0 disables)" ;;
esac

# Refuse before any suite is selected or run. The inspection modes execute
# nothing: --list-families, --list-concurrent-safe-families, --list-lanes,
# --check-coverage, --concurrent-safe-family-jobs-max and --aggregate-json have
# already exited above, and --list and --list-scheduled print their selection
# and exit below. An unset MODE still falls through to the usage error, so a caller
# who named no selection mode is told that rather than this.
if [ -n "${MODE:-}" ] && [ "$LIST_ONLY" -eq 0 ] && [ "$LIST_SCHEDULED" -eq 0 ]; then
  refuse_primary_checkout_for_task
fi

case "${MODE:-}" in
  all)
    select_all
    SELECTION_DESC="all"
    ;;
  family)
    select_family "$FAMILY"
    SELECTION_DESC="family=$FAMILY"
    ;;
  lane)
    select_lane "$LANE"
    SELECTION_DESC="lane=$LANE"
    ;;
  proven-isolated)
    select_proven_isolated
    SELECTION_DESC="proven-isolated"
    ;;
  changed)
    select_changed "$BASE_REF"
    SELECTION_DESC="changed:base=$BASE_REF"
    ;;
  scripts)
    # Normalize and re-add through add_script for consistent paths.
    raw=("${SCRIPTS[@]+"${SCRIPTS[@]}"}")
    SCRIPTS=()
    EXPLICIT_SCRIPT_COUNT=0
    for s in "${raw[@]}"; do
      add_script "$s"
    done
    for _s in ${SCRIPTS[@]+"${SCRIPTS[@]}"}; do
      EXPLICIT_SCRIPT_COUNT=$((EXPLICIT_SCRIPT_COUNT + 1))
    done
    SELECTION_DESC="scripts"
    ;;
  *)
    die "select with --all, --family <name>, --lane <name>, --proven-isolated, --changed, or one or more script paths (see --help)"
    ;;
esac

apply_exclude_families
if [ "${#EXCLUDE_FAMILIES[@]}" -gt 0 ]; then
  SELECTION_DESC="${SELECTION_DESC};exclude-family=$(IFS=,; printf '%s' "${EXCLUDE_FAMILIES[*]}")"
fi
if [ -n "$ONLY_FILE" ]; then
  apply_only_scripts
  SELECTION_DESC="${SELECTION_DESC};only-file"
fi
for token in "${FAIL_ON_GATE_SKIP[@]+"${FAIL_ON_GATE_SKIP[@]}"}"; do
  SELECTION_DESC="${SELECTION_DESC};fail-on-gate-skip=$token"
done
if [ "$LIST_ONLY" -eq 1 ] || [ "$LIST_SCHEDULED" -eq 1 ]; then
  if [ "$LIST_SCHEDULED" -eq 1 ]; then
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      printf '%s\t%s\n' "$(scheduled_weight_for "$s")" "$s"
    done | LC_ALL=C sort -t"$(printf '\t')" -k1,1nr -k2,2 | cut -f2-
  else
    for s in "${SCRIPTS[@]+"${SCRIPTS[@]}"}"; do
      printf '%s\n' "$s"
    done
  fi
  exit 0
fi

refuse_local_sweep

# An empty selection is a clean result, not a no-op that falls through. Exiting
# here also keeps every array expansion below off the empty-array path: under
# `set -u`, bash 3.2 (the stock macOS shell) treats "${arr[@]}" on an empty
# array as an unbound-variable error, while bash 4.4+ makes it a harmless no-op.
# A contributor on stock macOS who changes only documentation must still get
# total=0 and exit 0 rather than a crash.
if [ "${#SCRIPTS[@]}" -eq 0 ]; then
  log "nothing to run"
  empty_finished_ms=$(now_ms)
  empty_duration=$((empty_finished_ms - RUN_STARTED_MS))
  [ "$empty_duration" -ge 0 ] || empty_duration=0
  empty_rc=0
  printf 'FM_TEST_SUMMARY total=0 failed=0 skipped_gate=0 duration_ms=%s\n' "$empty_duration"
  # The budget covers the whole invocation, so a selection phase that outran it
  # still fails - reporting zero work is not the same as reporting no time.
  if [ -n "$MAX_WALL_MS" ]; then
    printf 'FM_TEST_BUDGET max_wall_ms=%s duration_ms=%s\n' "$MAX_WALL_MS" "$empty_duration"
    if [ "$empty_duration" -gt "$MAX_WALL_MS" ]; then
      log "wall-clock budget exceeded: ${empty_duration}ms > ${MAX_WALL_MS}ms for $SELECTION_DESC"
      empty_rc=1
    fi
  fi
  if [ -n "$JSON_PATH" ]; then
    empty_rec=$(mktemp)
    empty_fam=$(mktemp)
    : >"$empty_rec"
    : >"$empty_fam"
    empty_finished_iso=$(now_iso)
    mkdir -p "$(dirname "$JSON_PATH")"
    write_json_artifact "$JSON_PATH" "$RUN_STARTED_ISO" "$empty_finished_iso" \
      "fm-test-run-${RUN_STARTED_MS}-$$" 0 0 0 "$empty_duration" \
      "$SELECTION_DESC" "$empty_rec" "$empty_fam"
    rm -f "$empty_rec" "$empty_fam"
  fi
  exit "$empty_rc"
fi

# Verify selected scripts exist before starting.
for s in "${SCRIPTS[@]}"; do
  [ -f "$s" ] || die "test script not found: $s"
  [ -x "$s" ] || [ -r "$s" ] || die "test script not readable: $s"
done

# --changed and every --lane run each script under the progress guard (see
# PROGRESS_GUARD), unless a fixed --per-script-timeout-secs bound replaces it.
case "$MODE" in
  changed|lane)
    if [ "${#SCRIPTS[@]}" -gt 0 ] && [ "$PER_SCRIPT_TIMEOUT_SECS" -eq 0 ]; then
      PROGRESS_GUARD=1
    fi
    ;;
esac

# Plain --changed and a plain list of script paths both use the bounded
# representative-suite scheduler; numeric --jobs retains the strict all-script
# admission rule below. Naming scripts is how a local verification round asks
# for exactly those subjects, so it gets bounded concurrency rather than a
# serial chain of separate runs.
# The curated selections stay untouched: --lane composes CI shards whose serial
# lane must stay strictly serial, --family is what the required Herdr lane runs,
# and --all is a deliberate complete regression.
AUTO_CONCURRENCY=0
if { [ "$MODE" = changed ] || [ "$MODE" = scripts ]; } && [ "$JOBS_EXPLICIT" -eq 0 ]; then
  auto_admissible=0
  for s in "${SCRIPTS[@]}"; do
    script_allows_concurrency "$s" && auto_admissible=$((auto_admissible + 1))
  done
  if [ "$auto_admissible" -gt 1 ]; then
    JOBS=$(cpu_count)
    [ "$JOBS" -le 4 ] || JOBS=4
    [ "$JOBS" -ge 1 ] || JOBS=1
    [ "$JOBS" -eq 1 ] || AUTO_CONCURRENCY=1
  fi
fi

# An explicit --jobs names a concurrency for exactly the selection given, so an
# unproven script in it is a refusal rather than something to schedule around.
# The one exception is an inherited-only script (add_inherited_script): the
# caller never named it, so it runs serially.
if [ "$JOBS" -gt 1 ] && [ "$AUTO_CONCURRENCY" -eq 0 ]; then
  # A single heavy suite can occupy a whole serial shard. Its family may have
  # a separate concurrency proof, but that never changes this lane's contract.
  if [ "$MODE" = lane ]; then
    case "$LANE" in
      portable-serial|portable-serial-*) die "--jobs $JOBS refused: portable serial lanes stay serial; use --jobs 1" ;;
    esac
  fi
  for s in "${SCRIPTS[@]}"; do
    if ! script_allows_concurrency "$s" && script_is_inherited_only "$s"; then
      log "$s entered this selection only as the holder of cases moved out of a selected script and has no concurrency proof, so it runs in the serial phase after every concurrent phase"
      continue
    fi
    if ! script_allows_concurrency "$s"; then
      die "--jobs $JOBS refused: $s is not in the proven-isolated set (see bin/fm-test-isolation-proof.sh --list) and its family has no recorded concurrent proof. Unproven stateful scripts stay serial."
    fi
    if ! is_proven_isolated_script "$s"; then
      family=$(family_for_basename "$(basename "$s")")
      family_jobs_max=$(concurrent_safe_family_jobs_max "$family")
      [ "$JOBS" -le "$family_jobs_max" ] \
        || die "--jobs $JOBS refused: family $family is proven only up to $family_jobs_max concurrent workers"
    fi
  done
fi

CPU_PASS_ACTIVE=1
CPU_PASS_LOG_FD=8
exec 8>&2
# The scripts of a runner inside passes get their share of the inherited count; see run_script_bounded.
RUN_PASS_SHARE=
CONCURRENT_PASS_SHARE=
NESTED_LEASE=0
if [ -n "${FM_CPU_PASS_HELD+x}" ]; then
  # Validated above, before any execution mode ran; only a positive count is normalized here.
  inherited_passes=$FM_CPU_PASS_HELD
  while [ "${inherited_passes#0}" != "$inherited_passes" ]; do
    inherited_passes=${inherited_passes#0}
  done
  if [ -n "$inherited_passes" ] && [ "${#inherited_passes}" -le "${#JOBS}" ] \
    && [ "$inherited_passes" -lt "$JOBS" ]; then
    printf 'fm-test-run: reducing --jobs %s to inherited FM_CPU_PASS_HELD=%s\n' \
      "$JOBS" "$inherited_passes" >&"$CPU_PASS_LOG_FD"
    JOBS=$inherited_passes
  fi
  if [ -n "$inherited_passes" ]; then
    RUN_PASS_SHARE=$inherited_passes
    CONCURRENT_PASS_SHARE=$inherited_passes
    if [ "${#inherited_passes}" -le 6 ] && [ "${#JOBS}" -le 6 ]; then
      CONCURRENT_PASS_SHARE=$((inherited_passes / JOBS))
      # The holder's reservation has tokens (bin/fm-cpu-pass.py): each script leases its share of them, so runners
      # that are siblings of this one draw on the same reservation and the passes held stay one worker each.
      if [ -n "${FM_CPU_PASS_TOKENS:-}" ] && [ -d "$FM_CPU_PASS_TOKENS" ] \
        && [ -x "$ROOT/bin/fm-cpu-pass.sh" ] && [ -r "$ROOT/bin/fm-cpu-pass.py" ] && command -v python3 >/dev/null 2>&1; then
        NESTED_LEASE=1
      fi
    fi
  fi
  CPU_PASS_ACTIVE=0
elif [ ! -x "$ROOT/bin/fm-cpu-pass.sh" ] || [ ! -r "$ROOT/bin/fm-cpu-pass.py" ]; then
  CPU_PASS_ACTIVE=0
elif ! command -v python3 >/dev/null 2>&1; then
  CPU_PASS_ACTIVE=0
  log "running without CPU passes: python3 not found"
fi
TEST_SLOT_ACTIVE=1
if [ "${FM_TEST_KEY_SLOTS-}" = 0 ] || [ ! -r "$ROOT/bin/fm-duration.py" ] \
  || ! command -v python3 >/dev/null 2>&1; then
  TEST_SLOT_ACTIVE=0
fi
case "$(uname -s)" in
  MINGW*|MSYS*|CYGWIN*) TEST_SLOT_ACTIVE=0; PROGRESS_GUARD=0 ;;
esac
PROC_BUDGET_ACTIVE=1
if [ ! -x "$ROOT/bin/fm-proc-budget.sh" ]; then
  PROC_BUDGET_ACTIVE=0
fi
if [ "$JOBS" -gt 1 ] || [ "$MODE" = changed ] || [ "$MODE" = scripts ]; then
  SELECTION_DESC="${SELECTION_DESC};jobs=$JOBS"
fi

# Split the run into proven concurrent phases and an unproven remainder.
# Individually proven scripts share one phase. Scripts admitted only by a family
# proof get a separate phase per family, because that proof establishes safety
# only among members of that family. The serial remainder runs after every
# concurrent phase, never beside another test.
CONCURRENT_SCRIPTS=()
SERIAL_TAIL_SCRIPTS=()
CONCURRENT_PHASE_BREAK=__fm_test_concurrent_phase_break__
if [ "$JOBS" -gt 1 ]; then
  SCHEDULE_TMP=$(mktemp "${TMPDIR:-/tmp}/fm-test-sched.XXXXXX")
  : >"$SCHEDULE_TMP"
  for s in "${SCRIPTS[@]}"; do
    if script_allows_concurrency "$s"; then
      if is_proven_isolated_script "$s"; then
        phase=0
      else
        family=$(family_for_basename "$(basename "$s")")
        phase=1
        while IFS= read -r admitted_family; do
          [ "$family" = "$admitted_family" ] && break
          phase=$((phase + 1))
        done < <(list_concurrent_safe_families)
      fi
      # Longest first within each isolation phase: workers are handed scripts
      # in order, so starting the longest last strands it at the tail.
      printf '%s\t%s\t%s\n' "$phase" "$(scheduled_weight_for "$s")" "$s" >>"$SCHEDULE_TMP"
    else
      SERIAL_TAIL_SCRIPTS+=("$s")
    fi
  done
  previous_phase=
  while IFS=$'\t' read -r phase _weight s; do
    [ -n "$s" ] || continue
    if [ -n "$previous_phase" ] && [ "$phase" != "$previous_phase" ]; then
      CONCURRENT_SCRIPTS+=("$CONCURRENT_PHASE_BREAK")
    fi
    CONCURRENT_SCRIPTS+=("$s")
    previous_phase=$phase
  done < <(LC_ALL=C sort -t"$(printf '\t')" -k1,1n -k2,2nr -k3,3 "$SCHEDULE_TMP")
  rm -f "$SCHEDULE_TMP"
fi

if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ]; then
  [ -r "$ROOT/bin/fm-timeout-lib.sh" ] || die "per-script timeout helper not found: bin/fm-timeout-lib.sh"
fi
if [ "$PROGRESS_GUARD" -eq 1 ]; then
  [ -r "$ROOT/bin/fm-duration.py" ] || die "progress guard helper not found: bin/fm-duration.py"
  command -v python3 >/dev/null 2>&1 || die "progress guard needs python3"
fi

RUN_TMP=$(mktemp -d "${TMPDIR:-/tmp}/fm-test-run.XXXXXX")
RECORDS="$RUN_TMP/records.tsv"
FAMILIES_TSV="$RUN_TMP/families.tsv"
: >"$RECORDS"
declare -a WORKER_PIDS=()
declare -a WORKER_IDX=()
declare -a WORKER_SCRIPTS=()

# Invoked indirectly by the EXIT trap below.
# shellcheck disable=SC2329
cleanup_run() {
  chmod -R u+w "$RUN_TMP" 2>/dev/null || true
  rm -rf "$RUN_TMP"
}

trap cleanup_run EXIT
trap 'exit 129' HUP
trap 'exit 130' INT
trap 'exit 143' TERM

# One wide sweep per run: it also removes roots and registries an older layout
# left behind. Each script's own sweep afterwards is the narrow one; the comment
# above fm_test_reap_orphans in tests/lib.sh owns what it reads and what it costs.
FM_TEST_SWEEP_ALL=1 bash -c '. "$1/tests/lib.sh"' _ "$ROOT" >/dev/null 2>&1 || true

RUN_ID="fm-test-run-${RUN_STARTED_MS}-$$"
TOTAL=0
FAILED=0
SKIPPED_GATE=0
AGG_RC=0

# Family accumulators as TSV lines updated in-memory via temp files.
# family -> count, duration_ms, failed
family_bump() {
  local fam=$1 dur=$2 failed_delta=$3
  local line name count duration failed_count rest
  local found=0
  local tmp="$RUN_TMP/families.new"
  : >"$tmp"
  if [ -s "$FAMILIES_TSV" ]; then
    while IFS= read -r line; do
      name=${line%%$'\t'*}
      rest=${line#*$'\t'}
      count=${rest%%$'\t'*}
      rest=${rest#*$'\t'}
      duration=${rest%%$'\t'*}
      failed_count=${rest#*$'\t'}
      if [ "$name" = "$fam" ]; then
        count=$((count + 1))
        duration=$((duration + dur))
        failed_count=$((failed_count + failed_delta))
        found=1
      fi
      printf '%s\t%s\t%s\t%s\n' "$name" "$count" "$duration" "$failed_count" >>"$tmp"
    done <"$FAMILIES_TSV"
  fi
  if [ "$found" -eq 0 ]; then
    printf '%s\t%s\t%s\t%s\n' "$fam" 1 "$dur" "$failed_delta" >>"$tmp"
  fi
  mv "$tmp" "$FAMILIES_TSV"
}

record_script_result() {
  local script=$1 rc=$2 duration=$3 out=$4 end_iso=$5 load_start=${6:-}
  local base family expected gate_skip gate_reason fail_delta token sample timed_out=0 cpu_ms=
  # CPU comes from the slot gate's single process-tree sample, so it is present
  # when that wrapper ran and empty otherwise. See docs "Timing artifacts":
  # this is measurement evidence, not a verdict on why a suite took as long as
  # it did. When the per-script bound fired, its killed process group was
  # reparented before anything waited for it, so that CPU never reached the
  # wrapper and any value would understate exactly the suites profiling targets.
  if [ "$rc" -eq 124 ] && [ -e "$out.expired" ]; then
    :
  elif [ -f "$out.cpu" ]; then
    cpu_ms=$(head -n 1 "$out.cpu" 2>/dev/null || true)
    case "$cpu_ms" in ''|*[!0-9]*) cpu_ms= ;; esac
  fi
  base=$(basename "$script")
  family=$(family_for_basename "$base")
  expected=$(expected_gate_skip_for_family "$family")

  for token in "${FAIL_ON_GATE_SKIP[@]+"${FAIL_ON_GATE_SKIP[@]}"}"; do
    if detect_gate_skip_token "$out" "$token"; then
      log "required gate skip token seen in $script: skip: $token"
      rc=1
    fi
  done

  gate_skip=false
  gate_reason=
  if [ "$rc" -eq 0 ] && detect_gate_skip "$out"; then
    gate_skip=true
    gate_reason=$(gate_skip_reason "$out")
    SKIPPED_GATE=$((SKIPPED_GATE + 1))
    # A capability skip is the runner's only record of what this host could not
    # exercise, so name it rather than leaving a silent green.
    log "gate skip: $script: ${gate_reason:-<no reason given>}"
  fi

  printf 'FM_TEST_END %s %s exit=%s duration_ms=%s gate_skip=%s\n' \
    "$end_iso" "$script" "$rc" "$duration" "$gate_skip"

  fail_delta=0
  if [ "$rc" -ne 0 ]; then
    FAILED=$((FAILED + 1))
    fail_delta=1
    AGG_RC=1
  fi

  printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
    "$script" "$family" "$expected" "$rc" "$duration" "$gate_skip" "$gate_reason" "$cpu_ms" >>"$RECORDS"
  if [ "$gate_skip" = false ] && declare -F fm_duration_record >/dev/null 2>&1 && [ ! -e "$out.guarded" ]; then
    if [ "$rc" -eq 124 ] && [ -e "$out.expired" ]; then
      timed_out=1
    fi
    # The sample measures the script's own execution: the time it waited for a pass or a lease is left out
    # of it as the slot wait already is (the FM_TEST_END duration above keeps the pass wait).
    sample=$((duration - $(pass_wait_ms "$out")))
    if [ "$sample" -lt 0 ]; then
      sample=0
    fi
    if [ "$(slot_wait_ms "$out")" -gt 0 ] || [ "$(pass_wait_ms "$out")" -gt 0 ]; then
      load_start=
    fi
    fm_duration_record "test.$script" "$sample" "$rc" '' 1 "$load_start" "$timed_out"
  fi
  family_bump "$family" "$duration" "$fail_delta"
  TOTAL=$((TOTAL + 1))
}

# Run the header's leftovers sweep before this worker moves to its next script.
reap_script_leftovers() {  # <script>
  local reaper="$ROOT/bin/fm-test-reap-orphans.sh" line base=${TMPDIR:-/tmp}
  local -a owners=()
  [ -x "$reaper" ] || return 0
  [ ! -e "${base%/}/.git" ] || base=/tmp
  owners=(--owners "${base%/}/fm-test-owners")
  [ "${base%/}" = /tmp ] || owners+=(--owners /tmp/fm-test-owners)
  while IFS= read -r line; do
    [ -z "$line" ] || log "reaped after $1: $line"
  done < <("$reaper" "${owners[@]}" 2>/dev/null || true)
  return 0
}

# Milliseconds the script that wrote <out> queued for its slot, 0 when it did not.
slot_wait_ms() {  # <out>
  local waited=0
  if [ -r "$1.slotwait" ]; then
    read -r waited <"$1.slotwait" || true
  fi
  case "$waited" in
    ''|*[!0-9]*) waited=0 ;;
  esac
  printf '%s\n' "$waited"
}

# Milliseconds the script that wrote <out> waited for a CPU pass or a token lease, 0 when it did not (the
# gate's --pass-wait-file).
pass_wait_ms() {  # <out>
  local waited=0
  if [ -r "$1.passwait" ]; then
    read -r waited <"$1.passwait" || true
  fi
  case "$waited" in
    ''|*[!0-9]*) waited=0 ;;
  esac
  printf '%s\n' "$waited"
}

# Runs <script> with its combined output in <out> and on standard output, where
# the progress runner counts it as progress, and, when the script is a clean gate
# skip, marks the runner's sample as not calibration-eligible, as a skipped run
# never was. The progress runner re-declares this function and detect_gate_skip
# in its child shell, so only the script's own output reaches <out> and the
# runner's telemetry stays on its standard error.
# shellcheck disable=SC2329 # Run only from the child shell run_script_bounded builds.
run_guarded_script() {  # <script> <out>
  local rc
  bash "$1" 2>&1 | tee "$2"
  rc=${PIPESTATUS[0]}
  if [ "$rc" -eq 0 ] && [ -n "${FM_DURATION_CALIBRATION_FILE:-}" ] && detect_gate_skip "$2"; then
    printf '0\n' >"$FM_DURATION_CALIBRATION_FILE"
  fi
  return "$rc"
}

# Run <script>, capturing output to <out>. <stream> 1 also echoes it live.
# <id> only has to be unique within this run. When PER_SCRIPT_TIMEOUT_SECS is
# positive, a script that outruns it is terminated and reported as exit 124: a
# hung script must become a bounded failure rather than an unbounded suite,
# because an unbounded suite is what silently outruns its caller's budget.
# When the CPU pass pool is active (see the header) the script's pass is taken
# outside the per-script bound, so waiting for a pass never counts toward it;
# the recorded duration and --max-wall-ms still include the pass wait.
run_script_bounded() {  # <script> <out> <stream> <id>
  local script=$1 out=$2 stream=$3 id=$4
  # Declaring the variables local first keeps the helper's export scoped to this
  # call and its child script, so the runner's own environment is left as the
  # caller had it.
  local GIT_CONFIG_GLOBAL GIT_CONFIG_NOSYSTEM
  # shellcheck source=tests/git-config-helpers.sh
  . "$ROOT/tests/git-config-helpers.sh" || return
  local rc script_seconds=$PER_SCRIPT_TIMEOUT_SECS
  local lease=
  if [ -n "${RUN_PASS_SHARE:-}" ]; then
    if [ "$NESTED_LEASE" -eq 1 ]; then
      # The script leases its share of the holder's tokens below and its tree gets exactly that reservation.
      lease=$RUN_PASS_SHARE
    else
      # No tokens (a holder that only exports the marker): lets this script's own nested runners use only its
      # share of the count, so scripts running together never each spend the whole inherited count. Declared
      # local so the runner's own marker is left as the caller had it.
      local FM_CPU_PASS_HELD
      export FM_CPU_PASS_HELD=$RUN_PASS_SHARE
    fi
  fi
  if [ "$script_seconds" -gt 0 ] && declare -F fm_duration_limit >/dev/null 2>&1; then
    script_seconds=$(fm_duration_limit "test.$script" "$script_seconds" 99) || return $?
  fi
  local -a cmd pass_option
  : "$id"
  if [ "$PROGRESS_GUARD" -eq 1 ]; then
    # Expansion is intentionally deferred to the child bash passed to -c.
    # shellcheck disable=SC2016
    cmd=(bash -c "$(declare -f detect_gate_skip run_guarded_script)"'; run_guarded_script "$@"' _ "$script" "$out")
  elif [ "$stream" -eq 1 ]; then
    # Expansion is intentionally deferred to the child bash passed to -c.
    # shellcheck disable=SC2016
    cmd=(bash -c 'bash "$1" 2>&1 | tee "$2"; exit "${PIPESTATUS[0]}"' _ "$script" "$out")
  else
    cmd=(bash "$script")
  fi
  if [ "$PROC_BUDGET_ACTIVE" -eq 1 ]; then
    # Innermost, so the budget is taken when the script starts, not before a
    # pass wait or after another script has already grown the process count.
    cmd=("$ROOT/bin/fm-proc-budget.sh" -- "${cmd[@]}")
  fi
  if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ]; then
    # The bound runs inside the pass holder so the pass wait stays outside it.
    # A script's own exit 124 is not a timeout: <out>.expired marks only a 124
    # after the bound's full span, which record_script_result reports.
    # shellcheck disable=SC2016
    cmd=(bash -c '. "$1" || exit 125; expired=$2; shift 2
      ms() { perl -MTime::HiRes=time -e "printf q(%.0f), time * 1000"; }
      started=$(ms); fm_run_timed "$@"; rc=$?
      [ "$rc" -ne 124 ] || [ $(($(ms) - started)) -lt $(($1 * 1000)) ] || : >"$expired"
      exit "$rc"' _ "$ROOT/bin/fm-timeout-lib.sh" "$out.expired" "$script_seconds" "${cmd[@]}")
  fi
  if [ "$PROGRESS_GUARD" -eq 1 ]; then
    # The progress runner owns this script's sample and any no-progress stop, so
    # <out>.guarded tells record_script_result not to record the same run twice.
    : >"$out.guarded"
    cmd=(python3 "$ROOT/bin/fm-duration.py" run "test.$script" -- "${cmd[@]}")
  fi
  if [ "$TEST_SLOT_ACTIVE" -eq 1 ]; then
    # Outermost: a waiter holds neither a CPU pass nor any part of the bound. The gate
    # takes the slot and the pass as one acquisition, so no process waits for a pass
    # while it holds a slot (bin/fm-duration.py's header owns the protocol).
    pass_option=()
    if [ "$CPU_PASS_ACTIVE" -eq 1 ]; then
      pass_option=(--cpu-pass "fm-test-run $script")
    elif [ -n "$lease" ]; then
      # Inside a holder with tokens: the gate leases the script's share together with its slot.
      pass_option=(--cpu-pass "fm-test-run $script" --passes "$lease")
      lease=
    fi
    cmd=(python3 "$ROOT/bin/fm-duration.py" gate --log-fd "$CPU_PASS_LOG_FD" \
      --wait-file "$out.slotwait" --pass-wait-file "$out.passwait" --cpu-file "$out.cpu" ${pass_option[@]+"${pass_option[@]}"} \
      "test.$script" -- "${cmd[@]}")
  elif [ "$CPU_PASS_ACTIVE" -eq 1 ]; then
    # The wait file keeps the pass wait out of the script's sample on this route too (FM_TEST_KEY_SLOTS=0 has no gate).
    cmd=("$ROOT/bin/fm-cpu-pass.sh" run --label "fm-test-run $script" \
      --log-fd "$CPU_PASS_LOG_FD" --wait-file "$out.passwait" -- "${cmd[@]}")
  fi
  if [ -n "$lease" ]; then
    # No per-key gate to lease through (slots off or no helper): lease the share around the script itself.
    cmd=("$ROOT/bin/fm-cpu-pass.sh" run --passes "$lease" --label "fm-test-run $script" \
      --log-fd "$CPU_PASS_LOG_FD" --wait-file "$out.passwait" -- "${cmd[@]}")
  fi
  set +e
  if [ "$stream" -eq 1 ]; then
    "${cmd[@]}"
  elif [ "$PROGRESS_GUARD" -eq 1 ]; then
    "${cmd[@]}" >/dev/null
  else
    "${cmd[@]}" >"$out" 2>&1
  fi
  rc=$?
  if [ "$PER_SCRIPT_TIMEOUT_SECS" -gt 0 ] && [ "$rc" -eq 124 ]; then
    printf 'not ok - %s exceeded the per-script bound of %ss and was terminated\n' \
      "$script" "$script_seconds" >>"$out"
    [ "$stream" -eq 1 ] && tail -1 "$out"
  fi
  if [ "$PROGRESS_GUARD" -eq 1 ] && [ "$rc" -eq 124 ]; then
    # The guard's own no_progress line on stderr carries its verdict and snapshot;
    # this line keeps the script and where it stalled in the script's own output.
    printf 'not ok - %s exited 124 under the no-progress guard; last output line: %s\n' \
      "$script" "$(awk 'NF { last = $0 } END { print (last == "" ? "<none>" : last) }' "$out")" >>"$out"
    [ "$stream" -eq 1 ] && tail -1 "$out"
  fi
  reap_script_leftovers "$script"
  return "$rc"
}

run_one_serial() {
  local script=$1
  local base family expected out begin_iso begin_ms end_ms end_iso duration rc load_start=
  base=$(basename "$script")
  family=$(family_for_basename "$base")
  expected=$(expected_gate_skip_for_family "$family")
  out="$RUN_TMP/out.$TOTAL"
  begin_iso=$(now_iso)
  if declare -F fm_duration_load >/dev/null 2>&1; then
    load_start=$(fm_duration_load)
  fi
  begin_ms=$(now_ms)

  printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
    "$begin_iso" "$script" "$family" "$expected"

  set +e
  # Stream live output while retaining a copy for gate-skip detection.
  run_script_bounded "$script" "$out" 1 "s$TOTAL"
  rc=$?
  set -e
  : "${rc:=1}"

  end_ms=$(now_ms)
  end_iso=$(now_iso)
  duration=$((end_ms - begin_ms - $(slot_wait_ms "$out")))
  if [ "$duration" -lt 0 ]; then
    duration=0
  fi
  record_script_result "$script" "$rc" "$duration" "$out" "$end_iso" "$load_start"
}

if [ "$JOBS" -eq 1 ]; then
  for script in "${SCRIPTS[@]}"; do
    run_one_serial "$script"
  done
else
  # Bounded concurrent execution for admitted scripts. Each worker gets a
  # private mode-0700 TMPDIR so mktemp roots cannot collide. Native Windows
  # Bash layers report synthetic POSIX modes, so retain chmod there but enforce
  # its observed mode only where the host reports real POSIX permissions.
  # Retries are never used as a green strategy.
  worker_n=0
  active_workers=0
  # Workers drop the home overrides below, so pin the one duration table that
  # both their limit reads and this parent's records use.
  if [ -z "${FM_DURATION_FILE:-}" ] && [ -r "$ROOT/bin/fm-duration.py" ] && command -v python3 >/dev/null 2>&1; then
    if FM_DURATION_FILE=$(python3 "$ROOT/bin/fm-duration.py" path); then
      export FM_DURATION_FILE
    else
      unset FM_DURATION_FILE
    fi
  fi

  worker_root_mode_is_enforceable() {
    case "$(uname -s)" in
      MINGW*|MSYS*) return 1 ;;
      *) return 0 ;;
    esac
  }

  wait_one_job_worker() {
    local slot=$1 pid idx work script rc duration mode out end_iso
    pid=${WORKER_PIDS[$slot]}
    idx=${WORKER_IDX[$slot]}
    script=${WORKER_SCRIPTS[$slot]}
    set +e
    wait "$pid"
    set -e
    unset 'WORKER_PIDS[slot]'
    unset 'WORKER_IDX[slot]'
    unset 'WORKER_SCRIPTS[slot]'
    active_workers=$((active_workers - 1))
    work="$RUN_TMP/w$idx"
    rc=$(cat "$work/exit" 2>/dev/null || echo 1)
    duration=$(cat "$work/duration_ms" 2>/dev/null || echo 0)
    out="$work/output"
    end_iso=$(now_iso)
    # Replay captured output after the worker finishes so markers stay ordered.
    if [ -s "$out" ]; then
      cat "$out"
    fi
    if worker_root_mode_is_enforceable; then
      mode=$(stat -c %a "$work" 2>/dev/null || /usr/bin/stat -f %Lp "$work" 2>/dev/null || echo unknown)
      case "$mode" in
        700|0700) ;;
        *)
          log "isolation failure: worker root mode is $mode, expected 0700 ($work)"
          rc=1
          ;;
      esac
    fi
    record_script_result "$script" "$rc" "$duration" "$out" "$end_iso" "$(cat "$work/load_start" 2>/dev/null || true)"
  }

  worker_pid_is_running() {
    local want=$1 running inventory="$RUN_TMP/running-pids"
    # Keep `jobs` in this shell. A process substitution runs it in a subshell
    # without this shell's job table on Bash 3.2/5.x, falsely reporting every
    # worker complete and making the scheduler wait for the oldest PID.
    jobs -r -p >"$inventory"
    while IFS= read -r running; do
      [ "$running" = "$want" ] && return 0
    done <"$inventory"
    return 1
  }

  wait_one_completed_job_worker() {
    local slot work
    while :; do
      for slot in "${!WORKER_PIDS[@]}"; do
        work="$RUN_TMP/w${WORKER_IDX[$slot]}"
        if [ -f "$work/exit" ] || ! worker_pid_is_running "${WORKER_PIDS[$slot]}"; then
          wait_one_job_worker "$slot"
          return
        fi
      done
      sleep 0.01
    done
  }

  for script in "${CONCURRENT_SCRIPTS[@]+"${CONCURRENT_SCRIPTS[@]}"}"; do
    if [ "$script" = "$CONCURRENT_PHASE_BREAK" ]; then
      while [ "$active_workers" -gt 0 ]; do
        wait_one_completed_job_worker
      done
      continue
    fi
    while [ "$active_workers" -ge "$JOBS" ]; do
      wait_one_completed_job_worker
    done
    worker_n=$((worker_n + 1))
    work="$RUN_TMP/w$worker_n"
    mkdir -p "$work/tmp"
    chmod 0700 "$work" "$work/tmp" || die "could not chmod 0700 worker root $work"
    base=$(basename "$script")
    family=$(family_for_basename "$base")
    expected=$(expected_gate_skip_for_family "$family")
    printf 'FM_TEST_BEGIN %s %s family=%s expected_gate_skip=%s\n' \
      "$(now_iso)" "$script" "$family" "$expected"
    (
      trap - EXIT HUP INT TERM
      set +e
      unset FM_HOME FM_STATE_OVERRIDE FM_DATA_OVERRIDE FM_ROOT_OVERRIDE \
        FM_PROJECTS_OVERRIDE FM_CONFIG_OVERRIDE FM_BACKEND FM_TASK_ID 2>/dev/null || true
      cd "$ROOT" || exit 1
      if declare -F fm_duration_load >/dev/null 2>&1; then
        fm_duration_load >"$work/load_start"
      fi
      begin_ms=$(now_ms)
      set +e
      RUN_PASS_SHARE=$CONCURRENT_PASS_SHARE
      TMPDIR="$work/tmp" TMP="$work/tmp" run_script_bounded "$script" "$work/output" 0 "w$worker_n"
      rc=$?
      set -e
      end_ms=$(now_ms)
      duration=$((end_ms - begin_ms - $(slot_wait_ms "$work/output")))
      if [ "$duration" -lt 0 ]; then
        duration=0
      fi
      printf '%s\n' "$duration" >"$work/duration_ms"
      printf '%s\n' "$rc" >"$work/exit"
      exit 0
    ) &
    worker_pid=$!
    WORKER_PIDS[worker_n]=$worker_pid
    WORKER_IDX[worker_n]=$worker_n
    WORKER_SCRIPTS[worker_n]=$script
    active_workers=$((active_workers + 1))
  done
  while [ "$active_workers" -gt 0 ]; do
    wait_one_completed_job_worker
  done
  # Unproven remainder, after every concurrent worker has finished.
  for script in "${SERIAL_TAIL_SCRIPTS[@]+"${SERIAL_TAIL_SCRIPTS[@]}"}"; do
    run_one_serial "$script"
  done
fi

RUN_FINISHED_ISO=$(now_iso)
RUN_FINISHED_MS=$(now_ms)
RUN_DURATION=$((RUN_FINISHED_MS - RUN_STARTED_MS))
if [ "$RUN_DURATION" -lt 0 ]; then
  RUN_DURATION=0
fi

printf 'FM_TEST_SUMMARY total=%s failed=%s skipped_gate=%s duration_ms=%s\n' \
  "$TOTAL" "$FAILED" "$SKIPPED_GATE" "$RUN_DURATION"

if [ -s "$FAMILIES_TSV" ]; then
  # Stable family summary order by name.
  sort -t$'\t' -k1,1 "$FAMILIES_TSV" | while IFS=$'\t' read -r name count duration failed_count; do
    printf 'FM_TEST_SUMMARY_FAMILY family=%s count=%s duration_ms=%s failed=%s\n' \
      "$name" "$count" "$duration" "$failed_count"
  done
fi

# Slowest scripts (top 15) from records.
if [ -s "$RECORDS" ]; then
  rank=1
  sort -t$'\t' -k5,5nr "$RECORDS" | head -n 15 | while IFS=$'\t' read -r path _family _expected _rc duration _gate; do
    printf 'FM_TEST_SLOWEST rank=%s script=%s duration_ms=%s\n' \
      "$rank" "$path" "$duration"
    rank=$((rank + 1))
  done
fi

if [ -n "$JSON_PATH" ]; then
  mkdir -p "$(dirname "$JSON_PATH")"
  # Families file may be unsorted; write_json reads as-is (deterministic sort in python).
  if [ -s "$FAMILIES_TSV" ]; then
    sort -t$'\t' -k1,1 "$FAMILIES_TSV" -o "$FAMILIES_TSV"
  else
    : >"$FAMILIES_TSV"
  fi
  set +e
  write_json_artifact "$JSON_PATH" \
    "$RUN_STARTED_ISO" "$RUN_FINISHED_ISO" "$RUN_ID" \
    "$TOTAL" "$FAILED" "$SKIPPED_GATE" "$RUN_DURATION" \
    "$SELECTION_DESC" "$RECORDS" "$FAMILIES_TSV"
  json_rc=$?
  set -e
  if [ "$json_rc" -eq 0 ]; then
    log "wrote timing artifact: $JSON_PATH"
  else
    log "timing artifact finalization failed: $JSON_PATH"
    AGG_RC=1
  fi
fi

if [ -n "$MAX_WALL_MS" ]; then
  printf 'FM_TEST_BUDGET max_wall_ms=%s duration_ms=%s\n' "$MAX_WALL_MS" "$RUN_DURATION"
  if [ "$RUN_DURATION" -gt "$MAX_WALL_MS" ]; then
    log "wall-clock budget exceeded: ${RUN_DURATION}ms > ${MAX_WALL_MS}ms for $SELECTION_DESC"
    AGG_RC=1
  fi
fi

if declare -F fm_duration_record >/dev/null 2>&1; then
  fm_duration_record "test-suite.$SELECTION_DESC" "$RUN_DURATION" "$AGG_RC" '' 1 "$RUN_STARTED_LOAD" 0
fi
exit "$AGG_RC"
